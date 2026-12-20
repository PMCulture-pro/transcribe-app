#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
dictation_server.py — сервер распознавания для диктовки (FEAT-9, вариант A).

Держит модель GigaAM в памяти (по умолчанию v4_rnnt, голова e2e — с пунктуацией), чтобы
короткая фраза распознавалась за доли секунды, а не за 2–3 с загрузки модели на каждый
запуск. Запускается интерпретатором из venv GigaAM:

    python dictation_server.py [--socket PATH] [--model v4_rnnt] [--device auto|mps|cpu]
                               [--unload-after SEC] [--context-ms 160|320|640]
    python dictation_server.py --client file.wav            # распознать файл целиком
    python dictation_server.py --client --stream file.wav   # «как с микрофона»: поток + чистовик
    python dictation_server.py --client --ping | --quit

Только локально: слушает unix-сокет (файл, права 0600, папка 0700), в сеть не ходит.
Веса берутся из --models-dir (их кладёт установщик); если их там нет — ошибка, а не
скачивание.

Память (--unload-after): -1 — держать модель всегда; 0 — выгружать сразу после каждого
запроса; N > 0 — выгружать после N секунд простоя. Выгрузка внутри процесса освобождает
только веса (~330 из ~880 МБ: библиотеки PyTorch остаются). С --exit-idle вместо выгрузки
сервер завершается целиком (освобождает всё); заново его запускает программа диктовки
(холодный старт — несколько секунд).

Протокол. Соединение начинается строкой JSON:
    {"cmd": "transcribe", "wav": "/путь.wav"}  ← {"ok": true, "text": "…", "secs": 0.21, "audio": 3.4}
    {"cmd": "ping"}                            ← {"ok": true, "model": …, "loaded": true, …}
    {"cmd": "quit"}                            ← {"ok": true}
    {"cmd": "stream", "context_ms": 320}       ← {"type": "ready"}, затем поток (ниже)
Поток — бинарные кадры клиента: 1 байт типа + 4 байта длины (big-endian) + данные:
    b"A" — звук: int16 little-endian, моно, 16 кГц, любой длины;
    b"E" — конец фразы: сервер распознаёт её целиком заново (чистовик);
    b"C" — отмена.
Сервер отвечает строками JSON:
    {"type": "partial", "text": "весь черновик на данный момент"}   — по мере распознавания;
    {"type": "final", "text": "…", "draft": "…", "secs": 0.4, "audio": 5.1}
    {"type": "cancelled"} | {"type": "error", "error": "…"}
Ошибка в простом запросе: {"ok": false, "error": "…"}.
"""
import argparse
import gc
import json
import os
import socket
import struct
import sys
import time

# Нарезка, склейка фраз и загрузка модели — общие с файловой транскрибацией.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gigaam_transcribe as gt  # noqa: E402  (ставит PYTORCH_ENABLE_MPS_FALLBACK до torch)
import numpy as np  # noqa: E402
import torch  # noqa: E402

INSTALL_DIR = os.path.expanduser("~/Library/Application Support/Transcribe")
DEFAULT_SOCKET = os.path.join(INSTALL_DIR, "run", "dictation.sock")
DEFAULT_MODELS = os.path.join(INSTALL_DIR, "models", "gigaam")
DEFAULT_MODEL = "v4_rnnt"
SINGLE_PASS_S = 25.0   # короче — одним куском, без VAD; длиннее — режем как в файловом режиме
MAX_LINE = 64 * 1024
MAX_FRAME = 16 * 1024 * 1024   # кадр звука не больше ~8 мин int16 — защита от мусора в сокете
MAX_STREAM_S = 30 * 60         # одна фраза-диктовка не длиннее 30 минут
CONTEXTS_MS = (160, 320, 640)


def log(msg):
    print(time.strftime("%H:%M:%S ") + msg, file=sys.stderr, flush=True)


# --- Модель ------------------------------------------------------------------
def weights_present(model, models_dir):
    ckpt = os.path.join(models_dir, model + ".ckpt")
    if model == "v4_rnnt":
        toks = [os.path.join(models_dir, "v4_rnnt_%s_tokenizer.model" % h) for h in ("e2e", "raw")]
    elif "e2e" in model:
        toks = [os.path.join(models_dir, model + "_tokenizer.model")]
    else:
        toks = []
    return all(os.path.isfile(p) for p in [ckpt] + toks)


class Recognizer:
    """Модель GigaAM с ленивой загрузкой и выгрузкой. Поток и чистовик — на одной копии весов."""

    def __init__(self, model, device, models_dir, head, context_ms):
        self.name, self.head, self.models_dir = model, head, models_dir
        self.device_arg, self.device = device, gt.pick_device(device)
        self.context_ms = context_ms
        self.model = None
        self.streamer = None
        self._full_chunk_size = None
        self.last_used = time.time()

    @property
    def loaded(self):
        return self.model is not None

    def ensure_loaded(self):
        if self.model is not None:
            return
        t0 = time.time()
        try:
            self.model = gt.load_model(self.name, self.device, self.models_dir, False)
            self._warmup()
        except Exception as exc:  # noqa: BLE001
            self.model = None
            if self.device == "cpu" or self.device_arg != "auto":
                raise
            log("%s не сработал (%r) — гружу на CPU" % (self.device, exc))
            self.device = "cpu"
            self.model = gt.load_model(self.name, self.device, self.models_dir, False)
            self._warmup()
        log("модель %s (%s) загружена на %s за %.1f с" % (self.name, self.head, self.device, time.time() - t0))

    def unload(self):
        if self.model is None:
            return
        self.model = self.streamer = None
        self._full_chunk_size = None
        gc.collect()
        if self.device == "mps" and hasattr(torch, "mps"):
            torch.mps.empty_cache()
        log("модель выгружена из памяти")

    def _warmup(self):
        # Первый проход на MPS компилирует Metal-ядра (секунды) — делаем его до первой фразы.
        enc = getattr(self.model, "encoder", None)
        self._full_chunk_size = getattr(enc, "chunk_size", None)
        self._recognize(torch.zeros(gt.SR))
        if self._supports_streaming():
            st = self._streamer()
            st.transcribe_partial(torch.zeros(int(gt.SR * self.context_ms / 1000)))
            st.flush()
            self._restore_full_mode()

    # -- распознавание целиком (чистовик и файлы)
    def _restore_full_mode(self):
        # GigaAMStreaming меняет encoder.chunk_size; без восстановления распознавание целиком
        # у некоторых энкодеров пошло бы кусками (хуже качество).
        if self._full_chunk_size is not None:
            self.model.encoder.chunk_size = self._full_chunk_size

    def _recognize(self, wav):
        self._restore_full_mode()
        total_s = wav.numel() / gt.SR
        if total_s <= SINGLE_PASS_S:
            chunks = [(0.0, total_s, False)]
        else:
            regions = gt.speech_regions(wav) or [(s, e) for s, e, _ in gt.fixed_windows(total_s)]
            chunks = gt.merge_regions(regions)
        if not chunks or total_s < 0.1:
            return ""
        with open(os.devnull, "w") as devnull:  # transcribe_chunks печатает progress = NN%
            stdout, sys.stdout = sys.stdout, devnull
            try:
                texts = gt.transcribe_chunks(self.model, wav, chunks, 4, self.head)
            finally:
                sys.stdout = stdout
        items = gt.heal_boundaries(chunks, texts)
        out = []
        for _, text, cont in items:
            if cont and out:
                out[-1] += " " + text
            else:
                out.append(text)
        return " ".join(out).strip()

    def transcribe_wav(self, wav):
        self.ensure_loaded()
        t0 = time.time()
        text = self._recognize(wav)
        self.last_used = time.time()
        return text, time.time() - t0

    # -- поток (черновик)
    def _supports_streaming(self):
        return bool(self.model.cfg.get("streaming", {}).get("contexts"))

    def _streamer(self):
        from gigaam import GigaAMStreaming
        if self.streamer is None:
            self.streamer = GigaAMStreaming(self.model, self.context_ms)
        return self.streamer

    def start_stream(self, context_ms):
        self.ensure_loaded()
        if not self._supports_streaming():
            return None  # v3: черновика нет, будет только чистовик
        st = self._streamer()
        ms = context_ms if context_ms in st.supported_future_context_ms else self.context_ms
        st.set_future_context_ms(ms)  # заодно сбрасывает состояние прошлой фразы
        return st

    def stream_piece(self, st, samples):
        out = st.transcribe_partial(samples)
        if isinstance(out, dict):
            out = out.get(self.head) or next(iter(out.values()))
        return out.text

    def stream_flush(self, st):
        out = st.flush()
        if isinstance(out, dict):
            out = out.get(self.head) or next(iter(out.values()))
        return out.text


# --- Сокет -------------------------------------------------------------------
def prepare_socket(path):
    folder = os.path.dirname(path)
    os.makedirs(folder, mode=0o700, exist_ok=True)
    os.chmod(folder, 0o700)
    if os.path.exists(path):
        # Живой сервер на этом сокете — не перехватываем; мёртвый файл — убираем.
        probe = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            probe.connect(path)
        except OSError:
            os.unlink(path)
        else:
            probe.close()
            raise SystemExit("сервер диктовки уже запущен: %s" % path)
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    old = os.umask(0o177)
    try:
        srv.bind(path)
    finally:
        os.umask(old)
    os.chmod(path, 0o600)
    srv.listen(4)
    return srv


class Conn:
    """Чтение строки JSON и бинарных кадров из одного соединения (с общим буфером)."""

    def __init__(self, sock):
        self.sock, self.buf = sock, b""

    def _fill(self):
        part = self.sock.recv(65536)
        if not part:
            raise ConnectionError("клиент закрыл соединение")
        self.buf += part

    def read_line(self):
        while b"\n" not in self.buf:
            if len(self.buf) > MAX_LINE:
                raise ValueError("слишком длинная строка запроса")
            self._fill()
        line, self.buf = self.buf.split(b"\n", 1)
        return json.loads(line.decode("utf-8"))

    def read_exact(self, n):
        while len(self.buf) < n:
            self._fill()
        data, self.buf = self.buf[:n], self.buf[n:]
        return data

    def read_frame(self):
        kind, size = struct.unpack(">cI", self.read_exact(5))
        if size > MAX_FRAME:
            raise ValueError("кадр слишком большой: %d байт" % size)
        return kind, self.read_exact(size) if size else b""

    def send(self, obj):
        self.sock.sendall((json.dumps(obj, ensure_ascii=False) + "\n").encode("utf-8"))


# --- Обработка запросов ------------------------------------------------------
def handle_stream(conn, rec, req):
    st = rec.start_stream(int(req.get("context_ms") or rec.context_ms))
    conn.send({"type": "ready", "draft": st is not None})
    pieces, total, draft = [], 0, ""
    t_first = None
    while True:
        kind, data = conn.read_frame()
        if kind == b"A":
            samples = np.frombuffer(data, dtype="<i2").astype(np.float32) / 32768.0
            if not samples.size:
                continue
            total += samples.size
            if total > MAX_STREAM_S * gt.SR:
                raise ValueError("фраза длиннее %d мин" % (MAX_STREAM_S // 60))
            chunk = torch.from_numpy(samples)
            pieces.append(chunk)
            if st is not None:
                if t_first is None:
                    t_first = time.time()
                add = rec.stream_piece(st, chunk)
                if add:
                    draft += add
                    conn.send({"type": "partial", "text": draft})
        elif kind == b"E":
            if st is not None:
                add = rec.stream_flush(st)
                if add:
                    draft += add
                    conn.send({"type": "partial", "text": draft})
            wav = torch.cat(pieces) if pieces else torch.zeros(0)
            text, secs = rec.transcribe_wav(wav)
            audio = wav.numel() / gt.SR
            conn.send({"type": "final", "text": text, "draft": draft.strip(),
                       "secs": round(secs, 3), "audio": round(audio, 2)})
            log("диктовка %.1f с → чистовик за %.2f с, %d симв." % (audio, secs, len(text)))
            return
        elif kind == b"C":
            conn.send({"type": "cancelled"})
            log("диктовка отменена (%.1f с звука)" % (total / gt.SR))
            return
        else:
            raise ValueError("неизвестный тип кадра %r" % kind)


def handle(conn, rec):
    """Один запрос. Возвращает True, если сервер должен остановиться."""
    req = conn.read_line()
    cmd = req.get("cmd")
    if cmd == "stream":
        try:
            handle_stream(conn, rec, req)
        except ConnectionError:
            log("клиент отключился посреди диктовки")
        except Exception as exc:  # noqa: BLE001
            log("ошибка потока: %r" % (exc,))
            try:
                conn.send({"type": "error", "error": repr(exc)})
            except OSError:
                pass
        rec.last_used = time.time()
        return False
    try:
        if cmd == "transcribe":
            wav = gt.load_wav(req["wav"])
            text, secs = rec.transcribe_wav(wav)
            conn.send({"ok": True, "text": text, "secs": round(secs, 3), "audio": round(wav.numel() / gt.SR, 2)})
            log("файл %.1f с → %.2f с, %d симв." % (wav.numel() / gt.SR, secs, len(text)))
        elif cmd == "ping":
            conn.send({"ok": True, "model": rec.name, "head": rec.head, "device": rec.device,
                       "loaded": rec.loaded, "context_ms": rec.context_ms})
        elif cmd == "quit":
            conn.send({"ok": True})
            log("остановка по команде quit")
            return True
        else:
            conn.send({"ok": False, "error": "неизвестная команда %r" % (cmd,)})
    except Exception as exc:  # noqa: BLE001
        log("ошибка запроса: %r" % (exc,))
        conn.send({"ok": False, "error": repr(exc)})
    return False


def serve(args):
    if not weights_present(args.model, args.models_dir):
        raise SystemExit("веса %s не найдены в %s — установка: WITH_GIGAAM_V4=1 install.sh"
                         % (args.model, args.models_dir))
    rec = Recognizer(args.model, args.device, args.models_dir, args.head, args.context_ms)
    if args.unload_after != 0 and not args.lazy:
        rec.ensure_loaded()  # держим наготове; при 0 и --lazy — грузим по первому запросу
    srv = prepare_socket(args.socket)
    srv.settimeout(5.0)  # просыпаемся проверить простой
    policy = {-1: "держать всегда", 0: "выгружать после каждого запроса"}.get(
        args.unload_after, "выгружать после %d с простоя" % args.unload_after)
    log("слушаю %s (память: %s)" % (args.socket, policy))
    try:
        while True:
            try:
                sock, _ = srv.accept()
            except socket.timeout:
                if args.unload_after > 0 and time.time() - rec.last_used >= args.unload_after:
                    if args.exit_idle:
                        log("простой %d с — завершаюсь (--exit-idle)" % args.unload_after)
                        return 0
                    if rec.loaded:
                        rec.unload()
                continue
            sock.settimeout(None)
            with sock:
                try:
                    stop = handle(Conn(sock), rec)
                except (ConnectionError, ValueError, json.JSONDecodeError) as exc:
                    log("плохой запрос: %r" % (exc,))
                    stop = False
            if stop:
                return 0
            if args.unload_after == 0:
                if args.exit_idle:
                    log("запрос выполнен — завершаюсь (--exit-idle)")
                    return 0
                rec.unload()
    finally:
        srv.close()
        try:
            os.unlink(args.socket)
        except OSError:
            pass


# --- Клиент для проверки -----------------------------------------------------
def _connect(path):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(path)
    return Conn(s)


def client_stream(args):
    """Подаёт WAV кусками по --chunk-ms в реальном времени — как с микрофона."""
    wav = gt.load_wav(args.wav).numpy()
    pcm = (np.clip(wav, -1, 1) * 32767).astype("<i2")
    step = int(gt.SR * args.chunk_ms / 1000)
    conn = _connect(args.socket)
    t0 = time.time()
    conn.send({"cmd": "stream", "context_ms": args.context_ms})
    print(json.dumps(conn.read_line(), ensure_ascii=False))
    import select
    sent = 0
    for i in range(0, len(pcm), step):
        data = pcm[i:i + step].tobytes()
        conn.sock.sendall(struct.pack(">cI", b"A", len(data)) + data)
        sent += len(pcm[i:i + step])
        deadline = t0 + sent / gt.SR
        while True:  # печатаем черновики, пока ждём «реального времени»
            wait = deadline - time.time()
            r, _, _ = select.select([conn.sock], [], [], max(0.0, wait))
            if r:
                conn._fill()
                while b"\n" in conn.buf:
                    line, conn.buf = conn.buf.split(b"\n", 1)
                    msg = json.loads(line)
                    print("%5.2f с  %s" % (time.time() - t0, msg.get("text", msg)))
            if wait <= 0:
                break
    t_end = time.time()
    conn.sock.sendall(struct.pack(">cI", b"E", 0))
    while True:
        msg = conn.read_line()
        if msg.get("type") == "final":
            msg["after_stop"] = round(time.time() - t_end, 3)
            print(json.dumps(msg, ensure_ascii=False))
            return 0
        if msg.get("type") == "error":
            print(json.dumps(msg, ensure_ascii=False))
            return 1
        print("%5.2f с  %s" % (time.time() - t0, msg.get("text", msg)))


def client(args):
    if args.stream:
        return client_stream(args)
    if args.ping:
        req = {"cmd": "ping"}
    elif args.quit:
        req = {"cmd": "quit"}
    elif args.wav:
        req = {"cmd": "transcribe", "wav": os.path.abspath(args.wav)}
    else:
        raise SystemExit("--client: укажите файл WAV, --ping или --quit")
    t0 = time.time()
    conn = _connect(args.socket)
    conn.send(req)
    resp = conn.read_line()
    resp["roundtrip"] = round(time.time() - t0, 3)
    print(json.dumps(resp, ensure_ascii=False))
    return 0 if resp.get("ok") else 1


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--socket", default=DEFAULT_SOCKET)
    ap.add_argument("--model", default=DEFAULT_MODEL, help="v4_rnnt (по умолчанию) или v3_e2e_rnnt")
    ap.add_argument("--head", default="e2e", choices=["e2e", "raw"])
    ap.add_argument("--device", default="auto", choices=["auto", "mps", "cpu"])
    ap.add_argument("--models-dir", default=DEFAULT_MODELS)
    ap.add_argument("--context-ms", type=int, default=320, choices=CONTEXTS_MS,
                    help="задержка черновика в потоке: меньше — быстрее, но больше ошибок")
    ap.add_argument("--unload-after", type=int, default=-1,
                    help="-1 — держать модель всегда, 0 — выгружать после запроса, N — после N с простоя")
    ap.add_argument("--lazy", action="store_true", help="не грузить модель при старте, только по запросу")
    ap.add_argument("--exit-idle", action="store_true",
                    help="вместо выгрузки модели завершать процесс целиком (освобождает всю память)")
    ap.add_argument("--client", action="store_true", help="режим клиента (для проверки)")
    ap.add_argument("--stream", action="store_true", help="с --client: подать WAV потоком в реальном времени")
    ap.add_argument("--chunk-ms", type=int, default=100, help="с --stream: размер кусков звука")
    ap.add_argument("--ping", action="store_true")
    ap.add_argument("--quit", action="store_true")
    ap.add_argument("wav", nargs="?", help="с --client: файл для распознавания")
    args = ap.parse_args()
    return client(args) if args.client else serve(args)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(0)

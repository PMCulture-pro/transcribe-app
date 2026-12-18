#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
dictation_server.py — сервер распознавания для диктовки (FEAT-9, вариант A).

Держит модель GigaAM в памяти (по умолчанию v4_rnnt, голова e2e — с пунктуацией), чтобы
короткая фраза распознавалась за доли секунды, а не за 2–3 с загрузки модели на каждый
запуск. Запускается интерпретатором из venv GigaAM:

    python dictation_server.py [--socket PATH] [--model v4_rnnt] [--device auto|mps|cpu]
    python dictation_server.py --client file.wav     # проверка: распознать файл через сервер
    python dictation_server.py --client --ping       # жив ли сервер
    python dictation_server.py --client --quit       # остановить сервер

Только локально: слушает unix-сокет (файл, права 0600, папка 0700), в сеть не ходит.
Веса берутся из --models-dir (их кладёт установщик); если их там нет — ошибка, а не
скачивание.

Протокол — по строке JSON в каждую сторону, одно соединение = один запрос:
    → {"cmd": "transcribe", "wav": "/путь/к/файлу.wav"}   ← {"ok": true, "text": "…", "secs": 0.21, "audio": 3.4}
    → {"cmd": "ping"}                                     ← {"ok": true, "model": "v4_rnnt", "device": "mps"}
    → {"cmd": "quit"}                                     ← {"ok": true}
Ошибка: {"ok": false, "error": "…"}. WAV — любой, что читает soundfile (16 кГц моно — без пересэмплирования).
"""
import argparse
import json
import os
import socket
import sys
import time

# Нарезка, склейка фраз и загрузка модели — общие с файловой транскрибацией.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gigaam_transcribe as gt  # noqa: E402  (ставит PYTORCH_ENABLE_MPS_FALLBACK до torch)
import torch  # noqa: E402

INSTALL_DIR = os.path.expanduser("~/Library/Application Support/Transcribe")
DEFAULT_SOCKET = os.path.join(INSTALL_DIR, "run", "dictation.sock")
DEFAULT_MODELS = os.path.join(INSTALL_DIR, "models", "gigaam")
DEFAULT_MODEL = "v4_rnnt"
SINGLE_PASS_S = 25.0   # короче — одним куском, без VAD; длиннее — режем как в файловом режиме
MAX_REQUEST = 64 * 1024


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
    def __init__(self, model, device, models_dir, head):
        self.name, self.head = model, head
        self.device = gt.pick_device(device)
        t0 = time.time()
        try:
            self.model = gt.load_model(model, self.device, models_dir, False)
            self._warmup()
        except Exception as exc:  # noqa: BLE001
            if self.device == "cpu" or device != "auto":
                raise
            log("%s не сработал (%r) — гружу на CPU" % (self.device, exc))
            self.device = "cpu"
            self.model = gt.load_model(model, self.device, models_dir, False)
            self._warmup()
        log("модель %s (%s) готова на %s за %.1f с" % (model, head, self.device, time.time() - t0))

    def _warmup(self):
        # Первый проход на MPS компилирует Metal-ядра (секунды) — делаем его до первой фразы.
        silence = torch.zeros(gt.SR)
        self._recognize(silence)

    def _recognize(self, wav):
        total_s = wav.numel() / gt.SR
        if total_s <= SINGLE_PASS_S:
            chunks = [(0.0, total_s, False)]
        else:
            regions = gt.speech_regions(wav) or [(s, e) for s, e, _ in gt.fixed_windows(total_s)]
            chunks = gt.merge_regions(regions)
        if not chunks:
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

    def transcribe_file(self, path):
        wav = gt.load_wav(path)
        t0 = time.time()
        text = self._recognize(wav)
        return text, time.time() - t0, wav.numel() / gt.SR


# --- Сервер ------------------------------------------------------------------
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


def read_request(conn):
    buf = b""
    while b"\n" not in buf and len(buf) < MAX_REQUEST:
        part = conn.recv(4096)
        if not part:
            break
        buf += part
    return json.loads(buf.split(b"\n", 1)[0].decode("utf-8"))


def serve(args):
    if not weights_present(args.model, args.models_dir):
        raise SystemExit("веса %s не найдены в %s — установка: WITH_GIGAAM_V4=1 install.sh"
                         % (args.model, args.models_dir))
    rec = Recognizer(args.model, args.device, args.models_dir, args.head)
    srv = prepare_socket(args.socket)
    log("слушаю %s" % args.socket)
    try:
        while True:
            conn, _ = srv.accept()
            with conn:
                try:
                    req = read_request(conn)
                    cmd = req.get("cmd")
                    if cmd == "transcribe":
                        text, secs, audio = rec.transcribe_file(req["wav"])
                        resp = {"ok": True, "text": text, "secs": round(secs, 3), "audio": round(audio, 2)}
                        log("фраза %.1f с → %.2f с, %d симв." % (audio, secs, len(text)))
                    elif cmd == "ping":
                        resp = {"ok": True, "model": rec.name, "head": rec.head, "device": rec.device}
                    elif cmd == "quit":
                        conn.sendall(b'{"ok": true}\n')
                        log("остановка по команде quit")
                        return 0
                    else:
                        resp = {"ok": False, "error": "неизвестная команда %r" % (cmd,)}
                except Exception as exc:  # noqa: BLE001
                    resp = {"ok": False, "error": repr(exc)}
                    log("ошибка запроса: %r" % (exc,))
                conn.sendall((json.dumps(resp, ensure_ascii=False) + "\n").encode("utf-8"))
    finally:
        srv.close()
        try:
            os.unlink(args.socket)
        except OSError:
            pass


# --- Клиент для проверки -----------------------------------------------------
def client(args):
    if args.ping:
        req = {"cmd": "ping"}
    elif args.quit:
        req = {"cmd": "quit"}
    elif args.wav:
        req = {"cmd": "transcribe", "wav": os.path.abspath(args.wav)}
    else:
        raise SystemExit("--client: укажите файл WAV, --ping или --quit")
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    t0 = time.time()
    s.connect(args.socket)
    s.sendall((json.dumps(req, ensure_ascii=False) + "\n").encode("utf-8"))
    data = b""
    while not data.endswith(b"\n"):
        part = s.recv(65536)
        if not part:
            break
        data += part
    s.close()
    resp = json.loads(data.decode("utf-8"))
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
    ap.add_argument("--client", action="store_true", help="режим клиента (для проверки)")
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

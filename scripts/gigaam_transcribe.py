#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
gigaam_transcribe.py — распознавание WAV (16 кГц, моно) моделью GigaAM
(v3 E2E-RNN-T по умолчанию или v4 RNN-T — см. --model).

Вызывается из transcribe.sh интерпретатором из venv (…/Transcribe/gigaam/venv):

    python gigaam_transcribe.py --wav in.wav --out /tmp/base [--srt]
                                [--device auto|mps|cpu] [--model v3_e2e_rnnt|v4_rnnt]
                                [--head e2e|raw]
                                [--models-dir DIR] [--batch-size N]
                                [--turns turns.tsv] [--max-gap SEC]

Пишет:
    <out>.txt  — расшифровка, одна реплика (VAD-чанк) в строке;
    <out>.srt  — (с --srt) те же реплики с таймкодами — для TIMESTAMPS=1 / READABLE=1;
    <out>.meta — device=…, chunks=…, model=… (для шапки результата).
В stdout печатает строки «progress = NN%» — их ловит пингер уведомлений в transcribe.sh.

Почему своя нарезка: у GigaAM .transcribe() принимает аудио только до 25 с, а штатный
.transcribe_longform() требует pyannote.audio и токен Hugging Face. Здесь речь режется
Silero VAD (веса лежат внутри pip-пакета, токен не нужен) на чанки ≤ 22 с и распознаётся
пачками — та же схема, что внутри transcribe_longform, но без внешних зависимостей.

Для таймкодов и спикеров (--srt) чанк дополнительно закрывается на паузе длиннее --max-gap
(иначе реплики через паузу получали бы один таймкод на 15–22 с) и на смене спикера из
--turns (вывод diarize.py) — так каждый чанк принадлежит одному спикеру, а склейка фраз
через смену спикера не делается.

Модели: v3_e2e_rnnt — одна «голова», сразу текст с пунктуацией и заглавными. v4_rnnt
(пакет gigaam ≥ 1.0) — две головы на общем энкодере: e2e (пунктуация, заглавные, цифры)
и raw (строчные слова без знаков); берём одну, по умолчанию e2e.
"""
import argparse
import logging
import math
import os
import re
import sys
import time

# Неподдержанные MPS-операции исполнять на CPU, а не падать (нужно до import torch).
os.environ.setdefault("PYTORCH_ENABLE_MPS_FALLBACK", "1")

import numpy as np  # noqa: E402
import soundfile as sf  # noqa: E402
import torch  # noqa: E402

SR = 16000
MAX_CHUNK_S = 22.0   # как в gigaam.vad_utils.segment_audio_file
MIN_CHUNK_S = 15.0   # чанк «достаточно длинный» — можно закрывать
HARD_LIMIT_S = 25.0  # порог .transcribe(); длиннее — режем поровну
DEFAULT_MODEL = "v3_e2e_rnnt"
DEFAULT_HEAD = "e2e"  # для двуглавых моделей (v4_rnnt): e2e — с пунктуацией, raw — без


def log(msg):
    print(msg, file=sys.stderr, flush=True)


def progress(pct):
    print("progress = %d%%" % int(pct), flush=True)


# --- Аудио -------------------------------------------------------------------
def load_wav(path):
    data, sr = sf.read(path, dtype="float32", always_2d=True)
    mono = data.mean(axis=1) if data.shape[1] > 1 else data[:, 0]
    wav = torch.from_numpy(np.ascontiguousarray(mono))
    if sr != SR:
        import torchaudio
        wav = torchaudio.functional.resample(wav, sr, SR)
    return wav.contiguous()


# --- Нарезка на чанки --------------------------------------------------------
def speech_regions(wav):
    """[(start_s, end_s), …] речевых участков по Silero VAD. None — VAD недоступен."""
    threads = torch.get_num_threads()
    try:
        # ВАЖНО: импорт silero_vad делает torch.set_num_threads(1) — возвращаем потоки ниже.
        from silero_vad import get_speech_timestamps, load_silero_vad
        try:
            vad = load_silero_vad()
        except AttributeError as exc:
            # torch ≥ 2.16 убрал torch.jit.load (TorchScript), а JIT-веса Silero грузятся через
            # него. ONNX-веса лежат в том же пакете, onnxruntime ставится вместе с gigaam.
            log("silero-vad: JIT не загрузился (%r) — беру ONNX-версию" % (exc,))
            vad = load_silero_vad(onnx=True)
        stamps = get_speech_timestamps(
            wav, vad, sampling_rate=SR, threshold=0.5,
            min_speech_duration_ms=250, min_silence_duration_ms=300,
            speech_pad_ms=150, max_speech_duration_s=MAX_CHUNK_S,
        )
    except Exception as exc:  # noqa: BLE001
        log("silero-vad недоступен (%r) — режу окнами по %.0f с" % (exc, MAX_CHUNK_S))
        return None
    finally:
        torch.set_num_threads(max(threads, os.cpu_count() or 1))
    return [(t["start"] / SR, t["end"] / SR) for t in stamps]


def load_turns(path):
    """[(start, end, speaker), …] из TSV diarize.py; пустой список, если файла нет."""
    turns = []
    if path and os.path.isfile(path):
        with open(path, encoding="utf-8") as f:
            for line in f:
                parts = line.split("\t")
                if len(parts) >= 3:
                    turns.append((float(parts[0]), float(parts[1]), parts[2].strip()))
    return sorted(turns)


def speaker_cuts(turns):
    """Моменты смены спикера: середина между концом реплики и началом реплики другого спикера."""
    cuts = []
    for (s1, e1, a), (s2, _, b) in zip(turns, turns[1:]):
        if a != b:
            cuts.append((min(e1, s2) + max(e1, s2)) / 2)
    return cuts


def split_at(regions, cuts):
    """Режем речевые участки в точках смены спикера; отмечаем, что после разреза — новый спикер."""
    out = []  # (start, end, starts_new_speaker)
    for start, end in regions:
        inner = [c for c in cuts if start < c < end]
        edges = [start] + inner + [end]
        for i, (a, b) in enumerate(zip(edges, edges[1:])):
            if b - a >= 0.05:
                out.append((a, b, i > 0))
    # участок, перед которым (в паузе) была смена спикера, тоже начинает нового спикера
    res, prev_end = [], None
    for a, b, cut in out:
        if not cut and prev_end is not None and any(prev_end <= c <= a for c in cuts):
            cut = True
        res.append((a, b, cut))
        prev_end = b
    return res


def merge_regions(regions, cuts=(), max_gap=None):
    """Склеиваем речевые участки в чанки: охват ≤ MAX_CHUNK_S, по возможности ≥ MIN_CHUNK_S.

    Чанк закрывается также на смене спикера (cuts) и на паузе > max_gap (если задано).
    Возвращает [(start, end, starts_new_speaker), …].
    """
    chunks = []
    cur_start = cur_end = None
    cur_cut = False
    for start, end, cut in split_at(regions, list(cuts)):
        if cur_start is None:
            cur_start, cur_end, cur_cut = start, end, cut
            continue
        long_pause = max_gap is not None and (start - cur_end) > max_gap
        if cut or long_pause or (end - cur_start) > MAX_CHUNK_S or (cur_end - cur_start) > MIN_CHUNK_S:
            chunks.append((cur_start, cur_end, cur_cut))
            cur_start, cur_cut = start, cut
        cur_end = end
    if cur_start is not None:
        chunks.append((cur_start, cur_end, cur_cut))

    out = []  # страховка: чанк длиннее HARD_LIMIT_S делим поровну
    for start, end, cut in chunks:
        parts = math.ceil((end - start) / MAX_CHUNK_S) if (end - start) > HARD_LIMIT_S else 1
        step = (end - start) / parts
        out.extend((start + i * step, start + (i + 1) * step, cut and i == 0) for i in range(parts))
    return out


def fixed_windows(total_s):
    n = max(1, math.ceil(total_s / MAX_CHUNK_S))
    step = total_s / n
    return [(i * step, (i + 1) * step, False) for i in range(n)]


# --- Модель ------------------------------------------------------------------
def pick_device(arg):
    if arg == "auto":
        return "mps" if torch.backends.mps.is_available() else "cpu"
    return arg


def load_model(name, device, models_dir, fp16):
    import gigaam
    logging.getLogger().setLevel(logging.WARNING)
    os.makedirs(models_dir, exist_ok=True)
    return gigaam.load_model(name, device=device, download_root=models_dir, fp16_encoder=fp16)


def is_unknown_model(exc):
    """Старый пакет gigaam (0.x) не знает имени модели — load_model бросает ValueError."""
    return isinstance(exc, ValueError) and "not found" in str(exc) and "Available model names" in str(exc)


def decode(model, encoded, encoded_len, wav_lens, head=DEFAULT_HEAD):
    """Список текстов для батча. Основной путь — как в transcribe_longform пакета.

    Двуглавые модели (v4) возвращают {"e2e": [...], "raw": [...]} — берём нужную голову.
    """
    if hasattr(model, "_decode"):
        out = model._decode(encoded, encoded_len, wav_lens, False)
        if isinstance(out, dict):
            if head not in out:
                raise ValueError("у модели нет головы %r (есть: %s)" % (head, ", ".join(out)))
            out = out[head]
        return [text for text, _ in out]
    return [item[0] for item in model.decoding.decode(model.head, encoded, encoded_len)]


def transcribe_chunks(model, wav, chunks, batch_size, head=DEFAULT_HEAD):
    device, dtype = model._device, model._dtype
    # По длине — меньше паддинга в батче; результат раскладываем обратно по индексам.
    order = sorted(range(len(chunks)), key=lambda i: chunks[i][1] - chunks[i][0])
    texts = [""] * len(chunks)
    done = 0
    for b in range(0, len(order), batch_size):
        idxs = order[b:b + batch_size]
        segs = [wav[int(chunks[i][0] * SR):int(chunks[i][1] * SR)] for i in idxs]
        lens = torch.tensor([s.numel() for s in segs])
        pad = torch.nn.utils.rnn.pad_sequence(segs, batch_first=True)
        with torch.inference_mode():
            enc, enc_len = model.forward(pad.to(device).to(dtype), lens.to(device))
            batch_texts = decode(model, enc, enc_len, lens.to(device), head)
        for i, text in zip(idxs, batch_texts):
            texts[i] = " ".join(text.split())
        done += len(idxs)
        progress(100.0 * done / len(chunks))
    return texts


# --- Склейка фраз, разорванных границей чанка --------------------------------
# Нарезка по VAD режет речь по паузам ≥ 100 мс, и предложение часто попадает в два
# чанка; модель каждый чанк начинает с заглавной, а иногда — с «...». Если предыдущий
# чанк не закончен знаком .!? и пауза до следующего короткая — это продолжение:
# убираем ведущее многоточие и заглавную, а в .txt пишем в одну строку.
def is_finished(text):
    tail = text.rstrip("»\")' ")
    return tail.endswith((".", "!", "?")) and not tail.endswith("...")


def heal_boundaries(chunks, texts, max_gap=1.5):
    """[(chunk, text, is_continuation), …] — пустые чанки выбрасываются."""
    items, prev_text, prev_end = [], None, None
    for (start, end, new_speaker), text in zip(chunks, texts):
        if not text:
            continue
        cont = False
        if (prev_text is not None and not new_speaker and (start - prev_end) <= max_gap
                and not is_finished(prev_text)):
            text = re.sub(r"^(?:\.{2,}|…)\s*", "", text)
            first = text.split()[0] if text.split() else ""
            # Заглавную снимаем, если это не аббревиатура вроде «НСИ»/«CRM».
            if first[:1].isupper() and not first[1:2].isupper():
                text = text[0].lower() + text[1:]
            cont = True
        if text:
            items.append(((start, end), text, cont))
            prev_text, prev_end = text, end
    return items


# --- Вывод -------------------------------------------------------------------
def srt_time(sec):
    ms = int(round(sec * 1000))
    h, ms = divmod(ms, 3600000)
    m, ms = divmod(ms, 60000)
    s, ms = divmod(ms, 1000)
    return "%02d:%02d:%02d,%03d" % (h, m, s, ms)


def write_outputs(out, items, want_srt, meta):
    lines = []
    for _, text, cont in items:
        if cont and lines:
            lines[-1] += " " + text
        else:
            lines.append(text)
    with open(out + ".txt", "w", encoding="utf-8") as f:
        for text in lines:
            f.write(text + "\n")
    if want_srt:  # в .srt чанки остаются отдельными репликами — точные таймкоды важнее
        with open(out + ".srt", "w", encoding="utf-8") as f:
            for n, ((start, end), text, _) in enumerate(items, 1):
                f.write("%d\n%s --> %s\n%s\n\n" % (n, srt_time(start), srt_time(end), text))
    with open(out + ".meta", "w", encoding="utf-8") as f:
        for k, v in meta.items():
            f.write("%s=%s\n" % (k, v))


# --- main --------------------------------------------------------------------
def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--wav", required=True, help="WAV 16 кГц моно (из ffmpeg)")
    ap.add_argument("--out", required=True, help="база имени выходных файлов (без расширения)")
    ap.add_argument("--srt", action="store_true", help="дополнительно писать <out>.srt")
    ap.add_argument("--device", default="auto", choices=["auto", "mps", "cpu"])
    ap.add_argument("--model", default=DEFAULT_MODEL, help="v3_e2e_rnnt (по умолчанию) или v4_rnnt")
    ap.add_argument("--head", default=DEFAULT_HEAD, choices=["e2e", "raw"],
                    help="голова двуглавой модели (v4): e2e — с пунктуацией, raw — без")
    ap.add_argument("--models-dir", default=os.path.expanduser("~/.cache/gigaam"))
    ap.add_argument("--batch-size", type=int, default=4)
    ap.add_argument("--fp16", action="store_true", help="fp16-энкодер на GPU (по умолчанию fp32)")
    ap.add_argument("--no-heal", action="store_true", help="не склеивать фразы, разорванные границей чанка")
    ap.add_argument("--turns", help="TSV диаризации (diarize.py): резать чанки на смене спикера")
    ap.add_argument("--max-gap", type=float, default=1.0,
                    help="с --srt: закрывать чанк на паузе длиннее (сек), чтобы таймкоды были по репликам")
    args = ap.parse_args()

    t0 = time.time()
    wav = load_wav(args.wav)
    total_s = wav.numel() / SR

    regions = speech_regions(wav)
    turns = load_turns(args.turns)
    cuts = speaker_cuts(turns)
    if regions is None:
        # без VAD режем окнами, но смену спикера всё равно учитываем
        regions = [(s, e) for s, e, _ in fixed_windows(total_s)]
        vad_kind = "windows"
    else:
        vad_kind = "silero"
    chunks = merge_regions(regions, cuts, args.max_gap if args.srt else None)
    log("аудио %.1f с → %d чанков (%s), VAD %.1f с" % (total_s, len(chunks), vad_kind, time.time() - t0))

    device = pick_device(args.device)
    if not chunks:
        log("речь не найдена — пустой результат")
        write_outputs(args.out, [], args.srt, {"device": device, "chunks": 0, "model": args.model, "vad": vad_kind})
        progress(100)
        return 0

    t1 = time.time()
    try:
        model = load_model(args.model, device, args.models_dir, args.fp16 and device != "cpu")
        log("модель %s загружена на %s за %.1f с" % (args.model, device, time.time() - t1))
        texts = transcribe_chunks(model, wav, chunks, args.batch_size, args.head)
    except Exception as exc:  # noqa: BLE001
        if is_unknown_model(exc):
            raise RuntimeError("модель %s не поддерживается установленным пакетом gigaam — "
                               "обновите: WITH_GIGAAM_V4=1 install.sh" % args.model) from exc
        if device == "cpu" or args.device != "auto":
            raise
        log("%s не сработал (%r) — повторяю на CPU" % (device, exc))
        device = "cpu"
        model = load_model(args.model, device, args.models_dir, False)
        texts = transcribe_chunks(model, wav, chunks, args.batch_size, args.head)

    elapsed = time.time() - t0
    if args.no_heal:
        items = [((c[0], c[1]), t, False) for c, t in zip(chunks, texts) if t]
    else:
        items = heal_boundaries(chunks, texts)
    healed = sum(1 for _, _, cont in items if cont)
    write_outputs(args.out, items, args.srt,
                  {"device": device, "chunks": len(chunks), "model": args.model, "head": args.head, "vad": vad_kind,
                   "healed": healed, "elapsed": "%.1f" % elapsed})
    log("склеено разорванных фраз: %d" % healed)
    log("готово: %d чанков за %.1f с (%.1fx realtime)" % (len(chunks), elapsed, total_s / max(elapsed, 1e-6)))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:  # noqa: BLE001
        log("ОШИБКА GigaAM: %r" % (exc,))
        sys.exit(1)

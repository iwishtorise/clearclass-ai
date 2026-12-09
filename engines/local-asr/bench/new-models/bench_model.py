#!/usr/bin/env python3
"""Benchmark isolado de um modelo ASR num único WAV (sem pipeline de produção).

Mede load, inferência (após warmup), RTF, memória do processo e memória MPS.
Não altera nenhum ficheiro do projeto; escreve apenas o JSON pedido em --out.

Uso:
  python bench_model.py --kind whisper --model <dir> --audio /tmp/clearclass-30cm.wav \
      --device mps --dtype float16 --warmup 1 --runs 2 --out results/neo_ep.mps.json
  python bench_model.py --kind qwen --model models/bench/Qwen3-ASR-0.6B-PT ...
"""

from __future__ import annotations

import argparse
import json
import statistics
import sys
import time
import wave
from pathlib import Path

import numpy as np
import psutil
import torch


def read_wav(path: str) -> tuple[np.ndarray, int]:
    with wave.open(path, "rb") as w:
        if w.getnchannels() != 1 or w.getsampwidth() != 2:
            raise SystemExit("esperado WAV mono 16-bit")
        sr = w.getframerate()
        audio = np.frombuffer(w.readframes(w.getnframes()), dtype="<i2").astype(np.float32) / 32768.0
    return audio, sr


def pickle_dtype(name: str) -> torch.dtype:
    return {"float16": torch.float16, "bfloat16": torch.bfloat16, "float32": torch.float32}[name]


def sync(device: torch.device) -> None:
    if device.type == "mps":
        torch.mps.synchronize()
    elif device.type == "cuda":
        torch.cuda.synchronize()


def memory_snapshot(device: torch.device) -> dict:
    proc = psutil.Process()
    out = {
        "rss_mb": round(proc.memory_info().rss / 1024**2, 1),
        "peak_rss_mb": round(proc.memory_info().peak_wset / 1024**2, 1) if hasattr(proc.memory_info(), "peak_wset") else None,
    }
    if device.type == "mps":
        try:
            out["mps_allocated_mb"] = round(torch.mps.current_allocated_memory() / 1024**2, 1)
            out["mps_driver_mb"] = round(torch.mps.driver_allocated_memory() / 1024**2, 1)
        except Exception:
            pass
    return out


def run_whisper(args, audio: np.ndarray, sr: int, device: torch.device) -> dict:
    from transformers import AutoProcessor, WhisperForConditionalGeneration

    dtype = pickle_dtype(args.dtype)
    t0 = time.perf_counter()
    # O Neo_EP publica tokenizer_config no formato do transformers 5
    # (extra_special_tokens como lista); 4.57 espera um dict.
    processor = AutoProcessor.from_pretrained(args.model, extra_special_tokens={})
    load_kwargs = dict(dtype=dtype)
    if args.device_map:
        load_kwargs.update(device_map=args.device_map, low_cpu_mem_usage=True)
    if args.attn:
        load_kwargs["attn_implementation"] = args.attn
    model = WhisperForConditionalGeneration.from_pretrained(args.model, **load_kwargs)
    if not args.device_map:
        model.to(device)
    model.eval()
    sync(device)
    load_s = time.perf_counter() - t0

    inputs = processor(audio, sampling_rate=sr, return_tensors="pt")
    feats = inputs.input_features.to(device=device, dtype=dtype)
    gen_kwargs = dict(language="pt", task="transcribe", num_beams=1, do_sample=False, max_new_tokens=440)

    def infer() -> str:
        with torch.no_grad():
            ids = model.generate(feats, **gen_kwargs)
        sync(device)
        return processor.batch_decode(ids, skip_special_tokens=True)[0].strip()

    return {
        "load_s": round(load_s, 3),
        "params_m": round(sum(p.numel() for p in model.parameters()) / 1e6, 1),
        "model_device": str(model.device),
        "infer": infer,
    }


def run_qwen(args, audio: np.ndarray, sr: int, device: torch.device) -> dict:
    from qwen_asr import Qwen3ASRModel

    dtype = pickle_dtype(args.dtype)
    t0 = time.perf_counter()
    wrapper = Qwen3ASRModel.from_pretrained(
        args.model,
        dtype=dtype,
        device_map=args.device_map or None,
        max_inference_batch_size=-1,
        max_new_tokens=256,
    )
    if not args.device_map:
        wrapper.model.to(device)
    wrapper.model.eval()
    sync(device)
    load_s = time.perf_counter() - t0

    def infer() -> str:
        sync(device)
        result = wrapper.transcribe(audio=(audio, sr), language="Portuguese")
        sync(device)
        return result[0].text.strip()

    return {
        "load_s": round(load_s, 3),
        "params_m": round(sum(p.numel() for p in wrapper.model.parameters()) / 1e6, 1),
        "dtype_effective": str(next(wrapper.model.parameters()).dtype),
        "model_device": str(wrapper.model.device),
        "infer": infer,
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--kind", choices=["whisper", "qwen"], required=True)
    ap.add_argument("--model", required=True)
    ap.add_argument("--audio", required=True)
    ap.add_argument("--device", default="mps")
    ap.add_argument("--dtype", default="float16")
    ap.add_argument("--device-map", default="")
    ap.add_argument("--attn", default="")
    ap.add_argument("--warmup", type=int, default=1)
    ap.add_argument("--runs", type=int, default=2)
    ap.add_argument("--out", default="")
    args = ap.parse_args()

    device = torch.device(args.device)
    if device.type == "mps" and not torch.backends.mps.is_available():
        raise SystemExit("MPS indisponível")

    audio, sr = read_wav(args.audio)
    audio_s = len(audio) / sr

    def emit(payload: dict) -> None:
        print(json.dumps(payload, ensure_ascii=False), flush=True)
        if args.out:
            Path(args.out).parent.mkdir(parents=True, exist_ok=True)
            Path(args.out).write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n")

    base = {
        "kind": args.kind,
        "model": args.model,
        "audio": args.audio,
        "audio_s": round(audio_s, 3),
        "device": str(device),
        "dtype": args.dtype,
        "torch": torch.__version__,
        "mps_available": bool(torch.backends.mps.is_available()),
        "machine": "Apple M1 / 8 GB",
    }

    try:
        runner = run_whisper if args.kind == "whisper" else run_qwen
        setup = runner(args, audio, sr, device)
        infer = setup.pop("infer")

        texts: list[str] = []
        times: list[float] = []
        for i in range(args.warmup + args.runs):
            t0 = time.perf_counter()
            text = infer()
            dt = time.perf_counter() - t0
            if i < args.warmup:
                print(f"warmup {i + 1}: {dt:.2f}s", file=sys.stderr, flush=True)
                continue
            texts.append(text)
            times.append(dt)
            print(f"run {i - args.warmup + 1}: {dt:.2f}s", file=sys.stderr, flush=True)

        emit({
            **base,
            **setup,
            "inference_s": [round(t, 3) for t in times],
            "inference_median_s": round(statistics.median(times), 3),
            "inference_best_s": round(min(times), 3),
            "rtf_median": round(statistics.median(times) / audio_s, 3),
            "rtf_best": round(min(times) / audio_s, 3),
            "text": texts[0],
            "texts": texts,
            "memory": memory_snapshot(device),
            "ok": True,
        })
        return 0
    except Exception as exc:  # noqa: BLE001 - o objetivo é registar a limitação
        import traceback
        traceback.print_exc()
        emit({**base, "ok": False, "error": f"{type(exc).__name__}: {exc}"})
        return 1


if __name__ == "__main__":
    raise SystemExit(main())

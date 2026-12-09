#!/usr/bin/env python3
"""Descarrega os dois modelos de benchmark para models/bench/ (retomável)."""
import time
from huggingface_hub import snapshot_download

JOBS = [
    ("Neoscopio-SA/Neo_EP", "models/bench/Neo_EP"),
    ("yuriyvnv/Qwen3-ASR-0.6B-PT", "models/bench/Qwen3-ASR-0.6B-PT"),
]

for repo, dest in JOBS:
    print(f"== {repo} -> {dest}", flush=True)
    t = time.time()
    try:
        path = snapshot_download(repo_id=repo, local_dir=dest, max_workers=4)
        print(f"OK {path} {time.time() - t:.1f}s", flush=True)
    except Exception as exc:  # noqa: BLE001
        print(f"ERROR {repo}: {type(exc).__name__}: {exc}", flush=True)
print("ALL DONE", flush=True)

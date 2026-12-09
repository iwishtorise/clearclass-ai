#!/usr/bin/env python3
"""WER/S/D/I com a mesma normalização de apps/desktop/src/engines/wer.ts.

Lê um JSON do bench_model.py (ou texto por argumento) e imprime o resultado.
Também verifica as expressões-chave pedidas e sinaliza repetições.
"""

from __future__ import annotations

import argparse
import json
import re
import unicodedata


def words(text: str) -> list[str]:
    text = text.lower()
    text = unicodedata.normalize("NFD", text)
    text = "".join(ch for ch in text if not unicodedata.combining(ch))
    text = re.sub(r"[^\w\s]", " ", text, flags=re.UNICODE)
    return [w for w in text.split() if w]


def align(ref: list[str], hyp: list[str]) -> dict:
    rows, cols = len(ref) + 1, len(hyp) + 1
    d = [[0] * cols for _ in range(rows)]
    for i in range(rows):
        d[i][0] = i
    for j in range(cols):
        d[0][j] = j
    for i in range(1, rows):
        for j in range(1, cols):
            d[i][j] = min(
                d[i - 1][j] + 1,
                d[i][j - 1] + 1,
                d[i - 1][j - 1] + (0 if ref[i - 1] == hyp[j - 1] else 1),
            )
    i, j = len(ref), len(hyp)
    s = de = ins = 0
    ops: list[tuple[str, str, str]] = []
    while i > 0 or j > 0:
        if i > 0 and j > 0 and ref[i - 1] == hyp[j - 1] and d[i][j] == d[i - 1][j - 1]:
            i, j = i - 1, j - 1
            continue
        if i > 0 and j > 0 and d[i][j] == d[i - 1][j - 1] + 1:
            s += 1
            ops.append(("S", ref[i - 1], hyp[j - 1]))
            i, j = i - 1, j - 1
            continue
        if i > 0 and d[i][j] == d[i - 1][j] + 1:
            de += 1
            ops.append(("D", ref[i - 1], ""))
            i -= 1
            continue
        if j > 0:
            ins += 1
            ops.append(("I", "", hyp[j - 1]))
            j -= 1
    ops.reverse()
    errors = s + de + ins
    return {
        "wer": errors / len(ref) if ref else (0.0 if errors == 0 else 1.0),
        "S": s, "D": de, "I": ins, "errors": errors, "words": len(ref),
        "correct": len(ref) - s - de,
        "ops": ops,
    }


def repeated_ngrams(text: str, n: int = 4) -> list[str]:
    w = words(text)
    seen: dict[tuple[str, ...], int] = {}
    for i in range(len(w) - n + 1):
        t = tuple(w[i : i + n])
        seen[t] = seen.get(t, 0) + 1
    return [" ".join(k) for k, v in seen.items() if v >= 3]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--json", required=True)
    ap.add_argument("--reference", required=True)
    ap.add_argument("--out", default="")
    args = ap.parse_args()

    data = json.loads(open(args.json, encoding="utf-8").read())
    text = data.get("text", "")
    ref = words(args.reference)
    hyp = words(text)
    m = align(ref, hyp)
    keywords = [
        "bases de dados relacionais",
        "chave primaria",
        "registo",
        "de forma unica",
        "escrever consultas",
    ]
    norm_text = " ".join(hyp)
    payload = {
        "model": data.get("model"),
        "kind": data.get("kind"),
        "device": data.get("device"),
        "dtype": data.get("dtype"),
        "text": text,
        "wer": m["wer"], "S": m["S"], "D": m["D"], "I": m["I"],
        "errors": m["errors"], "ref_words": m["words"],
        "ops": m["ops"],
        "keywords": {k: (k in norm_text) for k in keywords},
        "repeated_4grams": repeated_ngrams(text),
        "timing": {
            "load_s": data.get("load_s"),
            "inference_median_s": data.get("inference_median_s"),
            "rtf_median": data.get("rtf_median"),
            "audio_s": data.get("audio_s"),
        },
        "memory": data.get("memory"),
        "backend": {
            "device": data.get("device"),
            "dtype_effective": data.get("dtype_effective"),
            "mps_available": data.get("mps_available"),
        },
    }
    out = json.dumps(payload, ensure_ascii=False, indent=2)
    print(out)
    if args.out:
        open(args.out, "w", encoding="utf-8").write(out + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

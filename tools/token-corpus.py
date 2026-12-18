#!/usr/bin/env python3
"""Cross-check Swift's BPE upper bound against both reference tokenizers.

Optional real-note tests output only counts and hashes, never source text.
Tokenizer tables originate from OpenAI tiktoken (MIT):
cl100k_base 223921b76ee99bde995b7ff738513eef100fb51d18c93597a113bcffe865b2a7
o200k_base 446a9538cb6c348e3516120d7c08b09f57c36495e2acfffe59a5bf8b0cfb1a2d
"""

from __future__ import annotations

import argparse
import hashlib
import json
import random
import subprocess
import tempfile
from pathlib import Path

import tiktoken

ROOT = Path(__file__).resolve().parent.parent


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--real-notes", type=Path)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    corpus = [
        "hello world",
        "fixture " * 750,
        "记忆" * 3000,
        'let value = try fetch(path: "/tmp/test")\n' * 30,
        "👩🏽‍💻🧑‍🚀✨🏴‍☠️" * 80,
        "AaBbCcABC123#$%^!‽\u0301\u200d\r\n\t",
        "特殊字符𠮷龘麤𰻞和中文约束。",
    ]
    random.seed(17)
    corpus += [
        "".join(random.choices("azAZ09_[]{}();!@#$%^&*中中文表情🙂\n \t", k=300))
        for _ in range(30)
    ]
    if args.real_notes:
        corpus += [
            p.read_text(errors="replace")
            for p in sorted(args.real_notes.glob("*/memory/*.md"))
            if p.name != "MEMORY.md"
        ]
    encodings = [tiktoken.get_encoding(n) for n in ("cl100k_base", "o200k_base")]
    failures, exact = [], 0
    with tempfile.TemporaryDirectory(prefix="memopier-token-corpus-") as tmp:
        path = Path(tmp) / "input.txt"
        for index, text in enumerate(corpus):
            path.write_text(text)
            result = subprocess.run(
                [str(ROOT / ".build/release/memopier"), "tokens", "--input", str(path)],
                capture_output=True,
                text=True,
                check=True,
            )
            swift = json.loads(result.stdout)["counts"]
            reference = [
                len(enc.encode(text, disallowed_special=())) for enc in encodings
            ]
            exact += swift == reference
            if any(a < b for a, b in zip(swift, reference)):
                failures.append(
                    {
                        "case": index,
                        "sha256": hashlib.sha256(text.encode()).hexdigest(),
                        "swift": swift,
                        "reference": reference,
                    }
                )
    output = {
        "evidence_level": "Swift_vs_reference_tokenizers",
        "cases": len(corpus),
        "exact_counts": exact,
        "conservative_counts": len(corpus) - exact,
        "undercounts": failures,
    }
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(output, indent=2) + "\n")
    print(json.dumps({"cases": len(corpus), "undercounts": len(failures)}))
    if failures:
        raise SystemExit(2)


if __name__ == "__main__":
    main()

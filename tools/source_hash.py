#!/usr/bin/env python3
"""Hash runtime inputs regardless of Git ignore rules, excluding generated debris."""

from __future__ import annotations

import argparse
import hashlib
import os
from pathlib import Path


def runtime_input(path: Path) -> bool:
    return (path != Path("Sources/MemoPierKit/BuildInfo.swift")
            and '__pycache__' not in path.parts and path.suffix not in ('.pyc', '.pyo')
            and path.name != '.DS_Store')


def source_hash(root: Path) -> str:
    root = root.resolve()
    # SwiftPM builds files on disk even when Git ignores them. Archives and
    # checkouts must hash the same inputs; Git cleanliness is a separate gate.
    paths = {
        Path("Package.swift"),
        *(p.relative_to(root) for p in (root / "Sources").rglob("*")),
    }
    digest = hashlib.sha256()
    for path in sorted(paths):
        file = root / path
        if file.is_file() and runtime_input(path):
            digest.update(os.fsencode(str(path)) + b"\0" + file.read_bytes())
    return digest.hexdigest()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path.cwd())
    print(source_hash(parser.parse_args().root))

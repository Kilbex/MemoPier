#!/usr/bin/env python3
"""Refresh generated engine identity before SwiftPM or Xcode compiles it."""
import argparse
from pathlib import Path

from runtime_bundle import build_version, validate_version
from source_hash import source_hash


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--version', help='SemVer to embed, defaulting to the current BuildInfo version')
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    file = root / 'Sources/MemoPierKit/BuildInfo.swift'
    try:
        version = build_version(root) if args.version is None else validate_version(args.version)
    except ValueError as error:
        parser.error(str(error))
    body = ('public enum BuildInfo {\n'
            f'    public static let version = "{version}"\n'
            f'    public static let sourceHash = "{source_hash(root)}"\n'
            '}\n')
    if not file.exists() or file.read_text() != body:
        file.write_text(body)


if __name__ == '__main__':
    main()

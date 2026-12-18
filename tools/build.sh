#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
python3 -B tools/prepare-build.py
swift build -c release
python3 -B tools/runtime_bundle.py --bundle .build/release/MemoPier_MemoPierKit.bundle

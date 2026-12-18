#!/usr/bin/env python3
"""Prepare and verify the exact runtime resource allowlist before code signing."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess

from source_hash import source_hash

FOLDERS = ('TokenizerResources', 'RuleResources', 'SelfTestResources', 'ThirdPartyNotices')


def validate_version(version):
    number = r'(?:0|[1-9][0-9]*)'
    pre = rf'(?:{number}|[0-9]*[a-zA-Z-][0-9a-zA-Z-]*)'
    pattern = (rf'{number}\.{number}\.{number}(?:-{pre}(?:\.{pre})*)?'
               r'(?:\+[0-9a-zA-Z-]+(?:\.[0-9a-zA-Z-]+)*)?')
    if not re.fullmatch(pattern, version):
        raise ValueError('Expected a semantic version such as 0.4.0 or 0.4.0-rc.1')
    return version


def build_version(root):
    file = root / 'Sources/MemoPierKit/BuildInfo.swift'
    match = re.search(r'version = "([^"]+)"', file.read_text()) if file.is_file() else None
    if not match:
        raise ValueError('Missing BuildInfo.version. Supply --version to prepare-build.py.')
    return validate_version(match[1])


def inventory(root):
    result = {}
    for folder in FOLDERS:
        for file in (root / 'Sources' / folder).rglob('*'):
            if (file.is_file() and '__pycache__' not in file.parts
                    and file.suffix not in ('.pyc', '.pyo') and file.name != '.DS_Store'):
                result[str(file.relative_to(root / 'Sources'))] = hashlib.sha256(file.read_bytes()).hexdigest()
    return result


def source_revision(root, *, standalone=False):
    # Only standalone source distributions use this manifest. Herdway calls
    # identity/prepare with the defaults and retains its Git checkout gate.
    manifest = root / 'release-metadata.json'
    if standalone and not (root / '.git').exists() and manifest.is_file():
        receipt = json.loads(manifest.read_text())
        if (not isinstance(receipt, dict) or receipt.get('format') != 1
                or receipt.get('sourceHash') != source_hash(root)
                or receipt.get('version') != build_version(root)
                or type(receipt.get('sourceDirty')) is not bool
                or not (receipt['sourceDirty'] and receipt.get('commit') is None
                        or re.fullmatch('[0-9a-f]{40}', str(receipt.get('commit'))))):
            raise ValueError('Source archive does not match its release metadata.')
        return receipt.get('commit'), receipt['sourceDirty']
    try:
        git = ['git', '-C', str(root)]
        top = subprocess.check_output(git + ['rev-parse', '--show-toplevel'], text=True,
                                      stderr=subprocess.DEVNULL).strip()
        if Path(top).resolve() != root.resolve():
            raise ValueError('Package is an archive, not a Git checkout')
        commit = subprocess.check_output(git + ['rev-parse', 'HEAD'], text=True).strip()
        dirty = bool(subprocess.check_output(['git', '-C', str(root), 'status', '--porcelain',
                     '--untracked-files=all', '--', 'Package.swift', 'Sources',
                     ':(exclude)Sources/MemoPierKit/BuildInfo.swift'], text=True).strip())
    except (subprocess.CalledProcessError, ValueError):
        commit, dirty = None, True
    return commit, dirty


def identity(root, *, standalone=False):
    actual = source_hash(root)
    generated = re.search(r'sourceHash = "([0-9a-f]{64})"',
                          (root / 'Sources/MemoPierKit/BuildInfo.swift').read_text())
    if not generated or generated[1] != actual:
        raise ValueError('Stale MemoPier build identity. Run python3 tools/prepare-build.py before building.')
    commit, dirty = source_revision(root, standalone=standalone)
    return dict(sourceHash=actual, commit=commit, sourceDirty=dirty)


def resource_directory(bundle):
    """Xcode and Swift Build use a macOS bundle. Native SwiftPM copies resources at its root."""
    nested = bundle / 'Contents/Resources'
    if not nested.is_dir() and (bundle / 'RuleResources').is_dir():
        return bundle
    return nested


def verify(bundle, expected, metadata):
    resources = resource_directory(bundle)
    actual = {str(p.relative_to(resources)): p for p in resources.rglob('*') if p.is_file()}
    if set(actual) != set(expected) | {'build-info.json'}:
        raise ValueError('Runtime resource allowlist mismatch: ' + str(sorted(set(actual) ^ (set(expected) | {'build-info.json'}))))
    for name, digest in expected.items():
        if actual[name].is_symlink() or hashlib.sha256(actual[name].read_bytes()).hexdigest() != digest:
            raise ValueError('Unexpected runtime resource: ' + name)
    if json.loads(actual['build-info.json'].read_text()) != metadata:
        raise ValueError('Runtime build metadata mismatch')


def prepare(root, bundle, *, standalone=False):
    metadata = identity(root, standalone=standalone)
    # Directory-copy resources can carry caches created by previous Python runs.
    # Clean only generated build outputs, never source or user files.
    for cache in bundle.rglob('__pycache__'):
        shutil.rmtree(cache)
    for pattern in ('*.pyc', '*.pyo', '.DS_Store'):
        for file in bundle.rglob(pattern):
            file.unlink()
    (bundle / 'build-info.json').unlink(missing_ok=True)
    file = resource_directory(bundle) / 'build-info.json'
    file.write_text(json.dumps(metadata, sort_keys=True) + '\n')
    file.chmod(0o644)
    verify(bundle, inventory(root), metadata)
    return metadata


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bundle', type=Path, required=True)
    args = parser.parse_args()
    prepare(Path(__file__).resolve().parents[1], args.bundle, standalone=True)

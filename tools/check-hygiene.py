#!/usr/bin/env python3
"""Check all committable files for hygiene, and optionally copy a history-free preview."""
import argparse
import hashlib
from pathlib import Path
import re
import shutil
import subprocess
from urllib.parse import unquote, urlsplit

ROOT = Path(__file__).resolve().parents[1]
HOME = re.compile(r"/(?:Users|home)/(?!example(?:/|\b))[A-Za-z0-9_.-]+|[-]Users-(?!example-)[a-zA-Z0-9_]+-")
VOLUME = re.compile(r"/(?:Volumes)/(?!memopier-|example(?:/|\b))[A-Za-z0-9_][A-Za-z0-9_.-]*")
LINK = re.compile(r"!?\[[^]\n]*\]\(([^)\s]+)(?:\s+[^)]*)?\)")
TOKEN = re.compile(r"[A-Za-z0-9]+")
CAMEL = re.compile(r"(?<=[a-z])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])")
ALPHA = re.compile(r"[A-Za-z]+")
# SHA-256 prefixes (16 hex chars) of normalized private project, host, and personal markers.
BLOCKED_MARKER_DIGESTS = frozenset({
    '0b4176022afcc2dc',
    '147661f31393f65c',
    '19638a3ead19e593',
    '1c6aaa6e3fca76b8',
    '1eeecf96e02ab5b6',
    '1f8f4b311ca78f1f',
    '21e7b1a98ed30a1c',
    '24aa1db28941fe1a',
    '3014637776d42a85',
    '3198ee510fddf20c',
    '3323ac9905d54a73',
    '338b714cc741438d',
    '35ba11093aa16d3e',
    '48e79a726f696884',
    '549a1a99f3365938',
    '5792d2981981be5a',
    '59dc2de60f943e7d',
    '6112ab67d3aa9ee5',
    '6781e9f7422b523b',
    '86bfc7ab0d73eb05',
    'a856795c4268073f',
    'a90d7ac366d0fdec',
    'b03f56f6a0ca7b30',
    'b7cc01f5ca062818',
    'be101da8672cd7e3',
    'c5165083befc92b4',
    'c8f6954fbf109f9a',
    'd1e87c8f777bac5a',
    'd42e50441f8ac78d',
    'dec522bb874f7750',
    'efa106266f21865a',
    'f1221d16c67b153a',
    'f68cd59bd74e44dc',
    'fc7b9caff69982ee',
    'fe7c897bb05343ff',
})
REQUIRED = {
    'LICENSE', 'NOTICE', 'CHANGELOG.md', 'CONTRIBUTING.md', 'SECURITY.md',
    'README.md', 'README.zh-CN.md', 'docs/getting-started.md', 'docs/contributing-agents.md',
    'docs/porting-linux.md', '.github/workflows/ci.yml', '.github/workflows/release.yml',
    'tools/install-standalone.sh', 'tools/package-release.sh', 'packaging/homebrew/memopier.rb',
    'qualification/test_standalone.py', 'qualification/stage3_costs.py',
    *(f'qualification/fixtures/work-notes/{name}.txt'
      for name in ('full', 'single-prompt', 'recap', 'over-budget', 'stale')),
}


def has_blocked_marker(line):
    matches = list(TOKEN.finditer(line))
    candidates = set()
    for match in matches:
        raw = match.group(0)
        candidates.add(raw.lower())
        for part in CAMEL.split(raw):
            if part:
                candidates.add(part.lower())
        for part in ALPHA.findall(raw):
            candidates.add(part.lower())
    for first, second in zip(matches, matches[1:]):
        separator = line[first.end():second.start()]
        if separator in ('-', '_', ' ') or (separator and set(separator) <= {' ', '\t'}):
            norm = ' ' if set(separator) <= {' ', '\t'} else separator
            candidates.add(f'{first.group(0).lower()}{norm}{second.group(0).lower()}')
    return any(
        hashlib.sha256(candidate.encode('utf-8')).hexdigest()[:16] in BLOCKED_MARKER_DIGESTS
        for candidate in candidates
    )


def public_files():
    if not (ROOT / '.git').exists():
        return {p for p in ROOT.rglob('*') if p.is_file() and
                not set(p.relative_to(ROOT).parts) & {'.build', 'build', '.swiftpm', '.local', '.venv', '.ruff_cache', '.claude', '__pycache__'}}
    # Scan every committable file (tracked and untracked non-ignored), never skipping export-ignore.
    files = subprocess.check_output(
        ['git', 'ls-files', '-z', '--cached', '--others', '--exclude-standard'], cwd=ROOT)
    deleted = subprocess.check_output(['git', 'ls-files', '-z', '--deleted'], cwd=ROOT)
    deleted_paths = {Path(name.decode()) for name in deleted.split(b'\0') if name}
    paths = {Path(name.decode()) for name in files.split(b'\0') if name} - deleted_paths
    return {ROOT / p for p in paths}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--export', type=Path, metavar='NEW_DIRECTORY', help='Copy checked working files for local review')
    args = parser.parse_args()
    files = public_files()
    problems = []
    for name in sorted(REQUIRED):
        if ROOT / name not in files:
            problems.append(f'Missing public file {name}')
    directories = {parent for p in files for parent in p.parents if parent.is_relative_to(ROOT)}
    for path in sorted(files):
        name = path.relative_to(ROOT)
        if (path.is_symlink() or not path.is_file() or not path.resolve().is_relative_to(ROOT)
                or '__pycache__' in name.parts or path.suffix in {'.pyc', '.pyo'} or path.name == '.DS_Store'):
            problems.append(f'Unexpected public file {name}')
            continue
        if path.suffix.lower() in {'.bpe', '.png', '.jpg', '.jpeg', '.webp', '.gif'}:
            continue
        content = path.read_bytes().decode('utf-8', errors='replace')
        for n, line in enumerate(content.splitlines(), 1):
            if HOME.search(line):
                problems.append(f'{name}:{n} contains a home path')
            if VOLUME.search(line):
                problems.append(f'{name}:{n} contains a volume path')
            if has_blocked_marker(line):
                problems.append(f'{name}:{n} contains a blocked private marker')
        if path.suffix != '.md':
            continue
        for link in LINK.findall(content):
            url = urlsplit(link)
            if url.scheme or url.netloc or not url.path:
                continue
            target = (path.parent / unquote(url.path)).resolve()
            if target not in files and target not in directories:
                problems.append(f'{name} links outside the public files: {link}')
    if problems:
        raise SystemExit('\n'.join(problems))
    if args.export:
        args.export.mkdir(parents=True, exist_ok=False)
        for path in sorted(files):
            destination = args.export / path.relative_to(ROOT)
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(path, destination)
            shutil.copymode(path, destination)
    print(f'Checked {len(files)} committable files.')


if __name__ == '__main__':
    main()

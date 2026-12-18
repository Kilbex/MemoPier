"""Build standalone macOS release artifacts from one isolated source snapshot."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile

from runtime_bundle import build_version, prepare, source_revision, validate_version
from source_hash import source_hash

ROOT = Path(__file__).resolve().parents[1]
BUNDLE = 'MemoPier_MemoPierKit.bundle'
PROGRAMS = ('memopier', 'memopier-writer')


def archive(directory, output):
    def anonymous(member):
        # Never include the builder's local user or group in a public archive.
        member.uid = member.gid = 0
        member.uname = member.gname = ''
        return member

    with tarfile.open(output, 'w:gz') as tar:
        tar.add(directory, arcname=directory.name, filter=anonymous)


def stage_source(directory, version):
    # Leave tracked BuildInfo.swift and concurrent development builds untouched.
    commit, dirty = source_revision(ROOT, standalone=True)
    directory.mkdir()
    for filename in ('Package.swift', 'LICENSE', 'NOTICE'):
        shutil.copy(ROOT / filename, directory)
    for folder in ('Sources', 'Tests'):
        shutil.copytree(ROOT / folder, directory / folder,
                        ignore=shutil.ignore_patterns('__pycache__', '*.py[co]', '.DS_Store'))
    # The Swift work-note delivery tests compare exact, committed quote fixtures.
    fixtures = Path('qualification/fixtures/work-notes')
    (directory / fixtures).mkdir(parents=True)
    for name in ('full.txt', 'single-prompt.txt', 'recap.txt', 'over-budget.txt', 'stale.txt'):
        shutil.copy(ROOT / fixtures / name, directory / fixtures)
    tools = directory / 'tools'
    tools.mkdir()
    for name in ('source_hash.py', 'runtime_bundle.py', 'prepare-build.py', 'build.sh',
                 'install.sh', 'install-standalone.sh'):
        shutil.copy(ROOT / 'tools' / name, tools)
    subprocess.run([sys.executable, '-B', tools / 'prepare-build.py', '--version', version], check=True)
    digest = source_hash(directory)
    if digest != source_hash(ROOT):
        raise ValueError('Sources changed while staging the release.')
    metadata = dict(format=1, version=version, sourceHash=digest, commit=commit, sourceDirty=dirty)
    (directory / 'release-metadata.json').write_text(json.dumps(metadata, sort_keys=True) + '\n')


def build(source, destination, signing, profile):
    command = ['swift', 'build', '-c', 'release', '--arch', 'arm64', '--arch', 'x86_64']
    subprocess.run(command, cwd=source, check=True)
    products = Path(subprocess.check_output(command + ['--show-bin-path'], cwd=source, text=True).strip())
    libexec = destination / 'libexec'
    bin_dir = destination / 'bin'
    libexec.mkdir(parents=True)
    bin_dir.mkdir()
    for name in ('LICENSE', 'NOTICE'):
        shutil.copy(source / name, destination)
    shutil.copytree(products / BUNDLE, libexec / BUNDLE)
    metadata = prepare(source, libexec / BUNDLE, standalone=True)
    for name in PROGRAMS:
        executable = libexec / name
        shutil.copy(products / name, executable)
        archs = subprocess.check_output(['lipo', '-archs', executable], text=True).split()
        if set(archs) != {'arm64', 'x86_64'}:
            raise ValueError(f'{name} is not universal: {archs}')
        # Remove local object paths before signing. Do not distribute the
        # builder's private temporary directory or Swift debug map.
        subprocess.run(['xcrun', 'strip', '-S', '-x', executable], check=True)
        raw = executable.read_bytes()
        for marker in ('/Users/', '/home/', str(source.parent)):
            if any(marker.encode(encoding) in raw for encoding in ('utf-8', 'utf-16-le', 'utf-16-be')):
                raise ValueError(f'{name} contains a local build path.')
        flags = ['--timestamp=none'] if signing == '-' else ['--options', 'runtime', '--timestamp']
        subprocess.run(['codesign', '--force', '--sign', signing, *flags, executable], check=True)
        subprocess.run(['codesign', '--verify', '--strict', '--all-architectures', executable], check=True)
        (bin_dir / name).symlink_to('../libexec/' + name)
    version = subprocess.check_output([bin_dir / 'memopier', '--version'], text=True).strip()
    if version != f"memopier {build_version(source)} source={metadata['sourceHash']}":
        raise ValueError('The release executable does not match the source receipt.')
    subprocess.run([bin_dir / 'memopier', 'verify-resources'], check=True)
    subprocess.run([bin_dir / 'memopier-writer', '--version'], check=True)
    if profile:
        # notarytool accepts ZIPs. The signed command bytes in the tarballs are identical.
        upload = destination.parent / 'notarization.zip'
        subprocess.run(['ditto', '-c', '-k', '--keepParent', destination, upload], check=True)
        receipt = json.loads(subprocess.check_output([
            'xcrun', 'notarytool', 'submit', upload, '--keychain-profile', profile,
            '--wait', '--output-format', 'json'], text=True))
        if receipt.get('status') != 'Accepted':
            raise ValueError('Notarization failed. Inspect submission ' + receipt.get('id', 'unknown'))


def checksum(file):
    return hashlib.sha256(file.read_bytes()).hexdigest()


def homebrew(binary, output, version, repo, source_archive):
    # A real bottle lets Homebrew handle --build-from-source with its usual source URL.
    template = (ROOT / 'packaging/homebrew/memopier.rb').read_text()
    formula = (template.replace('@REPOSITORY@', repo).replace('@VERSION@', version)
               .replace('@SOURCE_SHA256@', checksum(source_archive)))
    keg = binary.parent / 'memopier' / version
    shutil.copytree(binary, keg, symlinks=True)
    (keg / '.brew').mkdir()
    # The embedded formula precedes bottling and cannot contain its own digest.
    (keg / '.brew/memopier.rb').write_text(re.sub(r'  bottle do\n.*?  end\n\n', '', formula, flags=re.S))
    (keg / 'INSTALL_RECEIPT.json').write_text(json.dumps({
        'source': {'spec': 'stable', 'versions': {'stable': version, 'version_scheme': 0}},
        'runtime_dependencies': [], 'changed_files': [], 'compiler': 'clang', 'built_as_bottle': True,
    }) + '\n')
    bottle = output / f'memopier-{version}.all.bottle.tar.gz'
    archive(keg.parent, bottle)
    (output / 'memopier.rb').write_text(formula.replace('@BOTTLE_SHA256@', checksum(bottle)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('version', nargs='?', help='Release version or v-prefixed tag')
    parser.add_argument('--output', type=Path, default=ROOT / 'build/release')
    parser.add_argument('--release', action='store_true',
                        help='Require a clean Git checkout whose BuildInfo.version matches the release version')
    args = parser.parse_args()
    tag = args.version or build_version(ROOT)
    version = validate_version(tag[1:] if tag.startswith('v') else tag)
    repo = os.environ.get('MEMOPIER_REPOSITORY') or os.environ.get('GITHUB_REPOSITORY')
    if repo and not re.fullmatch('[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9_.-]*', repo):
        parser.error('Set MEMOPIER_REPOSITORY to owner/repository.')
    signing = os.environ.get('MEMOPIER_SIGN_IDENTITY') or '-'
    profile = os.environ.get('MEMOPIER_NOTARY_PROFILE')
    if profile and signing == '-':
        parser.error('Notarization requires MEMOPIER_SIGN_IDENTITY.')
    strict_release = args.release or bool(profile) or os.environ.get('MEMOPIER_RELEASE') == '1'
    if strict_release:
        _, dirty = source_revision(ROOT, standalone=True)
        if dirty:
            raise ValueError('Release packaging requires a clean Git checkout with no uncommitted changes.')
        tracked_version = build_version(ROOT)
        if tracked_version != version:
            raise ValueError(
                f'BuildInfo.swift version ({tracked_version}) does not match release version ({version}).'
            )
    with tempfile.TemporaryDirectory(prefix='memopier-release-') as temp:
        scratch = Path(temp)
        source = scratch / f'memopier-{version}-source'
        binary = scratch / f'memopier-{version}-macos-universal'
        output = scratch / 'artifacts'
        output.mkdir()
        stage_source(source, version)
        source_archive = output / (source.name + '.tar.gz')
        archive(source, source_archive)
        build(source, binary, signing, profile)
        archive(binary, output / (binary.name + '.tar.gz'))
        if repo:
            homebrew(binary, output, version, repo, source_archive)
        checksums = ''.join(f'{checksum(path)}  {path.name}\n' for path in sorted(output.iterdir()))
        (output / 'SHA256SUMS.txt').write_text(checksums)
        args.output.mkdir(parents=True, exist_ok=True)
        for stale in list(args.output.glob('memopier-*.tar.gz')) + [
            args.output / 'memopier.rb', args.output / 'SHA256SUMS.txt'
        ]:
            if stale.exists():
                stale.unlink()
        for file in output.iterdir():
            shutil.copy(file, args.output)
        print(f'Created {args.output}\n{checksums}', end='')


if __name__ == '__main__':
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))

#!/bin/sh
# Install only the standalone CLI and optional work-note helper. No host is started.
set -eu

fail() { printf '%s\n' "$*" >&2; exit 1; }
usage() {
  echo "Usage: sh tools/install-standalone.sh --from-source | --from-release VERSION"
  echo "Set MEMOPIER_REPOSITORY=owner/repository for GitHub Releases."
  echo "Set MEMOPIER_PREFIX to an absolute directory (default \$HOME/.local)."
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  --from-source) [ "$#" -eq 1 ] || { usage >&2; exit 1; } ;;
  --from-release)
    [ "$#" -eq 2 ] || { usage >&2; exit 1; }
    version=${2#v}
    repo=${MEMOPIER_REPOSITORY:-}
    case "$version$repo" in *'
'*) fail "Invalid version or repository." ;; esac
    printf '%s\n' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.-]+)?(\+[A-Za-z0-9.-]+)?$' ||
      fail "Use an explicit release version, such as 0.4.0."
    printf '%s\n' "$repo" | grep -Eq '^[[:alnum:]][[:alnum:]-]*/[[:alnum:]][[:alnum:]_.-]*$' ||
      fail "Set MEMOPIER_REPOSITORY=owner/repository to select a GitHub release source."
    ;;
  *) usage >&2; exit 1 ;;
esac

prefix=${MEMOPIER_PREFIX:-"$HOME/.local"}
case "$prefix" in
  *:*|*'
'*) fail "MEMOPIER_PREFIX cannot contain a colon or newline." ;;
  /*) ;;
  *) fail "MEMOPIER_PREFIX must be an absolute path." ;;
esac
bin=${prefix%/}/bin
lib=${prefix%/}/libexec
dest=$lib/memopier
bundle=MemoPier_MemoPierKit.bundle
tools="memopier memopier-writer"
[ ! -L "$bin" ] && [ ! -L "$lib" ] || fail "Refusing to install into a linked bin or libexec directory."
mkdir -p "$bin" "$lib"
work=$(mktemp -d "$lib/.memopier.XXXXXXXX")
new=$work/new
swapped=
linked=
locked=
cleanup() {
  status=$?
  set +e
  trap '' HUP INT TERM
  trap - EXIT
  if [ "$status" -ne 0 ]; then
    for tool in $linked; do
      if [ "$(readlink "$bin/$tool" 2>/dev/null || :)" = "../libexec/memopier/$tool" ]; then
        rm -f "$bin/$tool"
      fi
    done
    if [ -n "$swapped" ] && [ -d "$dest" ] && [ ! -e "$new" ]; then
      mv "$dest" "$new"
    fi
    if [ -d "$work/previous" ] && [ ! -e "$dest" ]; then
      mv "$work/previous" "$dest"
    fi
  fi
  if [ -n "$locked" ]; then rmdir "$lib/.memopier-install.lock"; fi
  rm -rf "$work"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

if [ "$1" = --from-source ]; then
  root=$(cd "$(dirname "$0")/.." && pwd)
  sh "$root/tools/build.sh"
  payload=$root/.build/release
  notices=$root
else
  release=memopier-$version-macos-universal
  archive=$release.tar.gz
  base=https://github.com/$repo/releases/download/v$version
  for file in SHA256SUMS.txt "$archive"; do
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
      --retry 3 --output "$work/$file" "$base/$file"
  done
  expected=$(awk -v file="$archive" '$2 == file { print $1 }' "$work/SHA256SUMS.txt")
  actual=$(shasum -a 256 "$work/$archive" | awk '{print $1}')
  [ -n "$actual" ] && [ "$expected" = "$actual" ] || fail "SHA-256 mismatch for $archive."
  tar -xzf "$work/$archive" -C "$work" "$release/libexec" "$release/LICENSE" "$release/NOTICE"
  notices=$work/$release
  payload=$notices/libexec
fi

mkdir "$new"
cp -R "$payload/$bundle" "$new/"
cp "$notices/LICENSE" "$notices/NOTICE" "$new/"
for tool in $tools; do
  cp "$payload/$tool" "$new/$tool"
  chmod 755 "$new/$tool"
done
touch "$new/.memopier-standalone"
# Keep both old launchers operational until all incoming files have passed verification.
"$new/memopier" verify-resources >/dev/null
"$new/memopier-writer" --version >/dev/null
if [ "$1" = --from-release ]; then
  case "$("$new/memopier" --version)" in
    "memopier $version source="*) ;;
    *) fail "The archive does not contain MemoPier $version." ;;
  esac
fi

mkdir "$lib/.memopier-install.lock" || fail "Another installation is updating $dest."
locked=yes
if [ -L "$dest" ] || { [ -e "$dest" ] && [ ! -f "$dest/.memopier-standalone" ]; }; then
  fail "Refusing to replace an unmanaged installation at $dest."
fi
for tool in $tools; do
  if [ -L "$bin/$tool" ] || [ -e "$bin/$tool" ]; then
    [ "$(readlink "$bin/$tool" 2>/dev/null || :)" = "../libexec/memopier/$tool" ] ||
      fail "Refusing to replace an unrelated launcher at $bin/$tool."
  fi
done
swapped=yes
if [ -d "$dest" ]; then mv "$dest" "$work/previous"; fi
mv "$new" "$dest"
for tool in $tools; do
  if [ ! -L "$bin/$tool" ]; then
    ln -s "../libexec/memopier/$tool" "$bin/$tool"
    linked="$linked $tool"
  fi
done
"$bin/memopier" --version
"$bin/memopier" verify-resources
"$bin/memopier-writer" --version >/dev/null
printf 'Installed MemoPier in %s\n' "$bin"
case ":${PATH:-}:" in
  *":$bin:"*) ;;
  *) escaped=$(printf '%s' "$bin" | sed "s/'/'\\\\''/g")
     printf "export PATH='%s':\"\$PATH\"\n" "$escaped" ;;
esac

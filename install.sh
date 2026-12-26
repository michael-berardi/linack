#!/bin/sh
# Installs Linack from a GitHub release after verifying its SHA-256 checksum.
# Usage: sh install.sh
# Optional env: LINACK_REPO, LINACK_VERSION, LINACK_BIN_DIR
set -eu

repo="${LINACK_REPO:-michael-berardi/linack}"
bin_dir="${LINACK_BIN_DIR:-$HOME/.local/bin}"
case "${1:-}" in
  "") ;;
  -h|--help) echo "Usage: sh install.sh"; exit 0 ;;
  *) echo "install: unknown option $1" >&2; exit 2 ;;
esac

fetch() { curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --tlsv1.2 "$@"; }

[ "$(uname -s)-$(uname -m)" = Darwin-arm64 ] || { echo "install: Linack needs a Mac with Apple silicon" >&2; exit 1; }

version="${LINACK_VERSION:-}"
if [ -z "$version" ]; then
  record="$(fetch "https://api.github.com/repos/$repo/releases/latest")"
  version="$(printf '%s' "$record" | sed -n 's/.*"tag_name": *"v\{0,1\}\([0-9][0-9.]*\)".*/\1/p' | head -n 1)"
fi
[ -n "$version" ] || { echo "install: cannot read the latest release version" >&2; exit 1; }

base="https://github.com/$repo/releases/download/v$version"
name="linack-$version-macos-arm64.tar.gz"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"; rm -f "$bin_dir/linack.new"' EXIT INT TERM

fetch --output "$tmp/SHA256SUMS" "$base/SHA256SUMS"
fetch --output "$tmp/$name" "$base/$name"
expected="$(awk -v n="$name" '$2 == n || $2 == "*" n { print $1 }' "$tmp/SHA256SUMS")"
actual="$(shasum -a 256 "$tmp/$name" | awk '{ print $1 }')"
[ -n "$expected" ] && [ "$expected" = "$actual" ] || { echo "install: checksum mismatch for $name" >&2; exit 1; }

mkdir -p "$tmp/unpacked" "$bin_dir"
tar -xzf "$tmp/$name" -C "$tmp/unpacked"
cp "$tmp/unpacked/linack" "$bin_dir/linack.new"
chmod 755 "$bin_dir/linack.new"
if [ -f "$bin_dir/linack" ]; then cp "$bin_dir/linack" "$bin_dir/linack.previous"; fi
mv -f "$bin_dir/linack.new" "$bin_dir/linack"
echo "installed linack $version to $bin_dir/linack"
case ":$PATH:" in *":$bin_dir:"*) ;; *) echo "add $bin_dir to your PATH to use it" ;; esac

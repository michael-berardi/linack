#!/usr/bin/env bash
# Builds the release files in dist/release-<version>: linack-<version>-macos-arm64.tar.gz and SHA256SUMS.
# CODESIGN_IDENTITY signs with a Developer ID, NOTARY_PROFILE (a keychain profile) sends the binary to Apple for notarization.
set -euo pipefail

export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
[ "$(uname -s)-$(uname -m)" = Darwin-arm64 ] || { echo "release: build on a Mac with Apple silicon" >&2; exit 1; }
VERSION="$(sed -n 's/^version = "\([^"]*\)"/\1/p' clack.toml | head -n 1)"
grep -Fqx "pub const VERSION: &str = \"$VERSION\";" src/update.cl || { echo "release: src/update.cl has another version than clack.toml" >&2; exit 1; }
SOURCE="$(shasum -a 256 platform/linux/linack_ns.c | cut -d' ' -f1)"
grep -q "source-sha256: $SOURCE" platform/linux/linack_agent.inc || { echo "release: run scripts/build_agent.sh first" >&2; exit 1; }

DIST="$ROOT/dist/release-$VERSION"
rm -rf "$DIST"
STAGE="$DIST/stage"
mkdir -p "$STAGE"

echo "==> Building linack $VERSION"
clack build --release .
cp .clack-out/linack "$STAGE/linack"
ENTITLEMENTS="platform/macos/linack.entitlements"
if [ -n "${CODESIGN_IDENTITY:-}" ] && [ "$CODESIGN_IDENTITY" != "-" ]; then
    codesign --force --options runtime --timestamp --entitlements "$ENTITLEMENTS" --sign "$CODESIGN_IDENTITY" "$STAGE/linack"
    if [ -n "${NOTARY_PROFILE:-}" ]; then
        echo "==> Notarizing"
        ditto -c -k "$STAGE/linack" "$DIST/notary.zip"
        xcrun notarytool submit "$DIST/notary.zip" --keychain-profile "$NOTARY_PROFILE" --wait
        rm -f "$DIST/notary.zip"
    fi
else
    codesign --force --entitlements "$ENTITLEMENTS" --sign - "$STAGE/linack"
fi
codesign --verify --strict "$STAGE/linack"
[ "$("$STAGE/linack" --version)" = "linack $VERSION" ] || { echo "release: binary version does not match clack.toml" >&2; exit 1; }
codesign --display --entitlements - "$STAGE/linack" 2>/dev/null | grep -q com.apple.security.virtualization || { echo "release: the virtualization entitlement is missing" >&2; exit 1; }
if strings "$STAGE/linack" | grep -F "$HOME" >/dev/null; then echo "release: the binary contains a path of this computer" >&2; exit 1; fi

cp platform/zstd/LICENSE "$STAGE/ZSTD-LICENSE"
cp LICENSE PRIVACY.md README.md "$STAGE/"
NAME="linack-$VERSION-macos-arm64.tar.gz"
COPYFILE_DISABLE=1 tar --uid 0 --gid 0 --uname root --gname wheel -czf "$DIST/$NAME" -C "$STAGE" .
rm -rf "$STAGE"
if tar -tzvf "$DIST/$NAME" | grep -qv 'root *wheel'; then echo "release: the archive names a local user" >&2; exit 1; fi
(cd "$DIST" && shasum -a 256 "$NAME" >SHA256SUMS && cat SHA256SUMS)
echo "==> Ready in $DIST"

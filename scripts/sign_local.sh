#!/bin/sh
# Signs a binary for this Mac, so that macOS lets it use the Virtualization framework.
# Usage: sh scripts/sign_local.sh [BINARY]     CODESIGN_IDENTITY names a certificate; without it the signature is ad hoc.
set -eu
cd "$(dirname "$0")/.."
bin="${1:-.clack-out/linack}"
[ "$(uname -s)" = Darwin ] || exit 0
codesign --force --sign "${CODESIGN_IDENTITY:--}" --entitlements platform/macos/linack.entitlements "$bin"
codesign --display --entitlements - "$bin" 2>/dev/null | grep -q com.apple.security.virtualization || { echo "sign: the virtualization entitlement is missing" >&2; exit 1; }

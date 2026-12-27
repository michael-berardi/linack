#!/bin/sh
# Rebuilds the guest agent that is embedded in Linack: platform/linux/linack_agent.inc.
# Needs clang and ld.lld (brew install lld). Run it after each change of platform/linux/linack_ns.c.
set -eu
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT INT TERM
clang --target=aarch64-linux-gnu -DLINACK_GUEST -std=gnu11 -Os -ffreestanding -fno-builtin -fno-stack-protector -fno-pic \
  -fno-unwind-tables -fno-asynchronous-unwind-tables -Wall -Wextra -Wno-unused-parameter -nostdlib -c platform/linux/linack_ns.c -o "$tmp/agent.o"
ld.lld -static -s --gc-sections -z noseparate-code -z stack-size=8388608 --build-id=none -o "$tmp/agent" "$tmp/agent.o"
agent_sha="$(shasum -a 256 "$tmp/agent" | cut -d' ' -f1)"
{
  echo "/* Made by scripts/build_agent.sh from linack_ns.c. source-sha256: $(shasum -a 256 platform/linux/linack_ns.c | cut -d' ' -f1) */"
  xxd -i <"$tmp/agent"
} >platform/linux/linack_agent.inc
printf '"%s"\n' "$agent_sha" >platform/linux/linack_agent_sha.inc
ls -l "$tmp/agent" | awk '{ print "guest agent: " $5 " bytes" }'

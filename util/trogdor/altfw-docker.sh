#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Run altfw.sh in a container, for hosts that cannot build cbfstool (macOS).
#
# Usage: bash altfw-docker.sh TROGDOR.fd RW_LEGACY [NAME]
# Output: util/trogdor/build/altfw/NAME/rw_legacy.bin
# Needs: git submodule update --init --checkout 3rdparty/vboot
set -euo pipefail

[[ $# -eq 2 || $# -eq 3 ]] || { sed -n '3,7p' "$0" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
top=$(cd "$here/../.." && pwd)
fd=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
orig=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
test -f "$fd"
test -f "$orig"
test -f "$top/3rdparty/vboot/Makefile"
out=$here/build/altfw/${3:-default}
mkdir -p "$out"

# The trees are mounted read-only, only $out is written.
docker run --rm -i -v "$top:/coreboot:ro" -v "$fd:/TROGDOR.fd:ro" -v "$orig:/orig.bin:ro" \
    -v "$out:/out" ubuntu:24.04 bash -s <<'EOF'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
{
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends build-essential libssl-dev \
        pkg-config gcc-aarch64-linux-gnu device-tree-compiler python3
    mkdir -p /b/3rdparty
    cp -r /coreboot/util /coreboot/src /b/
    cp -r /coreboot/3rdparty/vboot /b/3rdparty/
    make -C /b/util/cbfstool -j"$(nproc)" cbfstool
} >/tmp/log 2>&1 </dev/null || { tail -30 /tmp/log; exit 1; }
CBFSTOOL=/b/util/cbfstool/cbfstool bash /coreboot/util/trogdor/altfw.sh /TROGDOR.fd /orig.bin /out
EOF
echo "$out/rw_legacy.bin"

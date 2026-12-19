#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Add an EDK II Trogdor FD to the alternate firmware of a device.
#
# RW_LEGACY is the region as read from the device:
#   flashrom -p internal -r -i RW_LEGACY:rw_legacy.orig.bin
# The output keeps what is in there. Start from the original region and not
# from an empty CBFS, which has no master header. This never accesses an AP.
set -euo pipefail

usage() {
    echo "Usage: CBFSTOOL=path/to/cbfstool bash altfw.sh TROGDOR.fd RW_LEGACY OUT_DIR" >&2
    exit 2
}

[[ $# -eq 3 ]] || usage
here=$(dirname "$(realpath "$0")")
cbfstool=${CBFSTOOL:-cbfstool}
fd=$(realpath "$1")
orig=$(realpath "$2")
name=edk2

test "$(stat -c %s "$fd")" -eq $((0x200000))
mkdir -p "$3"
out=$(realpath "$3")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"

bash "$here/wrap.sh" "$fd"

cp "$orig" rw_legacy.bin
files() { "$cbfstool" rw_legacy.bin print | awk 'NR > 2 { print $1 }'; }

# Number 0 is what dev_default_boot=altfw starts, the others are in the menu.
# EDK II becomes the default, the former entries follow it.
printf '%s\n' "0;$name;EDK2;EDK II" "1;$name;EDK2;EDK II" >list
if files | grep -qx altfw/list; then
    "$cbfstool" rw_legacy.bin extract -n altfw/list -f list.orig
    tr -d '\0' <list.orig | awk -F';' -v OFS=';' -v name="$name" \
        '$1 > 0 && NF >= 4 && $2 != name { $1 = ++n + 1; print }' >>list
    "$cbfstool" rw_legacy.bin remove -n altfw/list
fi
if files | grep -qx "$name"; then "$cbfstool" rw_legacy.bin remove -n "$name"; fi

"$cbfstool" rw_legacy.bin add -f list -n altfw/list -t raw
"$cbfstool" rw_legacy.bin add-payload -f trogdor.elf -n "$name" -c lzma

# Read everything back.
"$cbfstool" rw_legacy.bin extract -m arm64 -n "$name" -f check.elf
# objcopy rejects the minimal section table cbfstool writes, so compare what
# gets loaded: entry point and PT_LOAD segments.
python3 -c 'import struct, sys
def load(path):
    d = open(path, "rb").read()
    entry, phoff = struct.unpack_from("<QQ", d, 24)
    size, num = struct.unpack_from("<HH", d, 54)
    segs = []
    for i in range(num):
        t, _, off, _, pa, fsz, msz, _ = struct.unpack_from("<IIQQQQQQ", d, phoff + i * size)
        if t == 1:
            segs.append((pa, msz, d[off:off + fsz]))
    return entry, segs
want, got = load(sys.argv[1]), load(sys.argv[2])
assert want[0] == 0xb4000000 and want[1] and want == got, "payload differs"
' trogdor.elf check.elf
"$cbfstool" rw_legacy.bin extract -n altfw/list -f check.list
cmp list check.list
test "$(stat -c %s rw_legacy.bin)" -eq "$(stat -c %s "$orig")"

"$cbfstool" rw_legacy.bin print
cp rw_legacy.bin "$out/"
(cd "$out" && sha256sum rw_legacy.bin)

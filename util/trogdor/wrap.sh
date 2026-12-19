#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Wrap TROGDOR.fd so that Depthcharge can start it as alternate firmware.
# Derived from util/homestar/wrap.sh.
#
# Usage: bash wrap.sh TROGDOR.fd [qemu]
# Output: trogdor.elf and trogdor.Image in the current directory, for a
# device or for QEMU.
set -euo pipefail

[[ $# -eq 1 || ( $# -eq 2 && $2 == qemu ) ]] || { sed -n '6,8p' "$0" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
test "$(wc -c <"$1")" -eq $((0x200000))
[[ $1 -ef TROGDOR.fd ]] || cp "$1" TROGDOR.fd

opts=()
if [[ ${2:-} == qemu ]]; then
    opts=(-DQEMU)
    sed -e 's/a88000/9000000/g;s/0x4000>/0x1000>/;s/qcom,geni-debug-uart/arm,pl011/' \
        -e 's/17a00000/8000000/g;s/17a60000/80a0000/;s/0x100000>/0xf60000>/' \
        -e 's/<1 1 8>, <1 2 8>, <1 3 8>, <1 0 8>/<1 13 8>, <1 14 8>, <1 11 8>, <1 10 8>/' \
        "$here/serial.dts" >low.dts
else
    cp "$here/serial.dts" low.dts
fi
sed 's/a4000000/ac000000/g' low.dts >high.dts
for bank in low high; do
    dtc -Wno-unit_address_vs_reg -I dts -O dtb -o "$bank.dtb" "$bank.dts"
done

# entry.S patches the "coreboot" node reg placeholder at this DTB offset.
reg_offset() {
    python3 -c 'import sys
d = open(sys.argv[1], "rb").read()
m = bytes.fromhex("c0eb7ab1c0eb7ab2c0eb7ab3c0eb7ab4")
i = d.find(m)
assert d.count(m) == 1 and i % 4 == 0, sys.argv[1]
print(i)' "$1"
}
reg=$(reg_offset low.dtb)
test "$reg" = "$(reg_offset high.dtb)"
opts+=(-DCOREBOOT_REG_OFFSET="$reg")

aarch64-linux-gnu-gcc "${opts[@]}" -c "$here/entry.S" -o trogdor.o
# Load nothing but the image. By default linkers also put the ELF headers in a
# segment, which LLD places at 0x200000, where SC7180 has no RAM.
cat >trogdor.ld <<'EOF'
ENTRY(_start)
PHDRS { image PT_LOAD FLAGS(5); }
SECTIONS { . = 0xb4000000; .text : { *(.text) } :image }
EOF
aarch64-linux-gnu-ld -T trogdor.ld -o trogdor.elf trogdor.o
python3 -c 'import struct
d = open("trogdor.elf", "rb").read()
off, = struct.unpack_from("<Q", d, 32)
size, num = struct.unpack_from("<HH", d, 54)
segs = [struct.unpack_from("<IIQQQQQQ", d, off + i * size) for i in range(num)]
load = [hex(s[4]) for s in segs if s[0] == 1 and s[6]]
assert load == ["0xb4000000"], load'
aarch64-linux-gnu-objcopy -O binary trogdor.elf trogdor.Image

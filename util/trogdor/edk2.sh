#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Build the EDK II firmware with the tools from toolchain.sh.
#
# Usage: bash edk2.sh [DEBUG|RELEASE] [Trogdor.dsc]
# EDK2 is the EDK II tree, by default "edk2" next to the coreboot tree.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
edk2=$(cd "${EDK2:-$here/../../../edk2}" && pwd)
target=${1:-DEBUG}
dsc=${2:-Trogdor.dsc}
jobs=${JOBS:-8}
tc=$here/build/tc
log=$here/build/edk2-${dsc%.dsc}-$target.log
test -x "$tc/clang" || { echo "Run toolchain.sh first" >&2; exit 1; }

defs=()
if [[ $dsc == Trogdor.dsc ]]; then
    bash "$here/dtb.sh"
    defs=(-D "TROGDOR_DTBS=$here/build/dtb/trogdor.dtbs")
fi

cd "$edk2"
for sub in BaseTools/Source/C/BrotliCompress/brotli \
           MdeModulePkg/Library/BrotliCustomDecompressLib/brotli \
           MdePkg/Library/BaseFdtLib/libfdt MdePkg/Library/MipiSysTLib/mipisyst \
           CryptoPkg/Library/OpensslLib/openssl CryptoPkg/Library/MbedTlsLib/mbedtls \
           SecurityPkg/DeviceSecurity/SpdmLib/libspdm; do
    # Leave a submodule that is there alone, it may be in use.
    [[ -e $sub/.git ]] || git submodule update --init --depth 1 "$sub"
done

# Keep the configuration here instead of touching Conf in the EDK II tree.
export WORKSPACE=$edk2 EDK_TOOLS_PATH=$edk2/BaseTools CONF_PATH=$here/build/Conf
export PYTHON_COMMAND=python3 CLANGDWARF_BIN=$tc/
mkdir -p "$CONF_PATH"
for f in build_rule tools_def target; do
    cp "BaseTools/Conf/$f.template" "$CONF_PATH/$f.txt"
done
# Recent clang warns about enum range checks in code that is not ours.
python3 - "$CONF_PATH/tools_def.txt" <<'EOF'
import re, sys
s = open(sys.argv[1], 'rb').read()
s, n = re.subn(rb'(?m)^(DEFINE CLANGDWARF_WARNING_OVERRIDES[^\r\n]*)',
               rb'\1 -Wno-tautological-constant-out-of-range-compare', s)
assert n == 1
open(sys.argv[1], 'wb').write(s)
EOF

if [[ ! -x BaseTools/Source/C/bin/GenFw ]]; then
    host=()
    if [[ $(uname) == Darwin ]]; then host=(CC=/usr/bin/clang CXX=/usr/bin/clang++); fi
    "$tc/make" -C BaseTools -j"$jobs" ${host[@]+"${host[@]}"} >"$here/build/basetools.log" 2>&1 ||
        { tail -30 "$here/build/basetools.log"; exit 1; }
fi

export PATH=$edk2/BaseTools/BinWrappers/PosixLike:$tc:$PATH
set +eu
set --
source ./edksetup.sh >/dev/null
set -eu
if ! build -a AARCH64 -t CLANGDWARF -b "$target" -p "ArmVirtPkg/$dsc" -n "$jobs" \
        --conf="$CONF_PATH" ${defs[@]+"${defs[@]}"} >"$log" 2>&1; then
    grep -nE ': (fatal )?error|error [0-9A-F]{4}|undefined symbol' "$log" | head -20
    tail -8 "$log"
    echo "Failed, see $log" >&2
    exit 1
fi
ls -l "$edk2/Build/${dsc%.dsc}-AARCH64/${target}_CLANGDWARF/FV/"*.fd

#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Find the installed tools edk2.sh and test/run.py need and link them in
# build/tc. This installs nothing.
#
# LLVM_BIN is a directory to prefer for the LLVM tools, such as
# /usr/lib/llvm-18/bin. Otherwise they come from Homebrew or the PATH.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tc=$here/build/tc

# Homebrew does not put its LLVM in the PATH.
IFS=: read -r -a dirs <<<"${LLVM_BIN:+$LLVM_BIN:}/opt/homebrew/opt/llvm/bin:/opt/homebrew/opt/lld/bin:/usr/local/opt/llvm/bin:/usr/local/opt/lld/bin:$PATH"

find_tool() {
    local dir
    for dir in "${dirs[@]}"; do
        # Do not pick up what an earlier run made.
        [[ $dir != "$tc" && -f $dir/$1 && -x $dir/$1 ]] || continue
        # The clang of Xcode comes without the rest of LLVM.
        if [[ $1 == clang ]] && "$dir/$1" --version 2>/dev/null | grep -q '^Apple'; then
            continue
        fi
        echo "$dir/$1"
        return
    done
    return 1
}

new=$(mktemp -d)
trap 'rm -rf "$new"' EXIT
missing=()
for tool in clang ld.lld llvm-ar llvm-objcopy iasl dtc make; do
    if path=$(find_tool "$tool"); then
        ln -s "$path" "$new/$tool"
        echo "$tool: $path"
    else
        missing+=("$tool")
    fi
done
if ((${#missing[@]})); then
    cat >&2 <<EOF
Missing: ${missing[*]}
  Debian/Ubuntu: apt install clang lld llvm acpica-tools device-tree-compiler make
  Homebrew:      brew install llvm lld acpica dtc
EOF
    exit 1
fi

# wrap.sh wants a GNU cross toolchain, LLVM can stand in for it.
shim() {
    printf '#!/bin/bash\nexec "$(dirname "$0")/%s "$@"\n' "$2" >"$new/aarch64-linux-gnu-$1"
    chmod +x "$new/aarch64-linux-gnu-$1"
}
shim gcc 'clang" -target aarch64-linux-gnu -Wno-unused-command-line-argument'
shim ld 'ld.lld"'
shim objcopy 'llvm-objcopy"'

"$new/clang" --version | head -1
mkdir -p "$here/build"
rm -rf "$tc"
cp -RP "$new" "$tc"
chmod 755 "$tc"

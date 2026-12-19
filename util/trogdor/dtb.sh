#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Build the device trees that go into the EDK II firmware from Linux sources.
#
# Usage: bash dtb.sh
# Output: trogdor.dtbs and NOTICE.txt in build/dtb. Ship the notice with images.
# DT_SRC is a devicetree-rebasing tree to use instead of fetching one.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tc=$here/build/tc
out=$here/build/dtb
url=https://git.kernel.org/pub/scm/linux/kernel/git/devicetree/devicetree-rebasing.git
tag=v7.3-dts
commit=44ab80381f4714c7e073a85fe9796f1cff8801c0
trees=(coachz-r1 coachz-r1-lte coachz-r3 coachz-r3-lte homestar-r2 homestar-r3 homestar-r4)
test -x "$tc/dtc" || { echo "Run toolchain.sh first" >&2; exit 1; }

mkdir -p "$out"
src=${DT_SRC:-$out/linux-dts}
if [[ -z ${DT_SRC:-} && ! -d $src ]]; then
    rm -rf "$src.new"
    git -c advice.detachedHead=false clone -q --depth 1 --branch "$tag" \
        --filter=blob:none --sparse "$url" "$src.new"
    git -C "$src.new" sparse-checkout set src/arm src/arm64/qcom include/dt-bindings
    mv "$src.new" "$src"
fi
if [[ $(git -C "$src" rev-parse HEAD) != "$commit" || -n $(git -C "$src" status --porcelain) ]]; then
    echo "$src is not a clean $tag ($commit)" >&2
    exit 1
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
for tree in "${trees[@]}"; do
    name=sc7180-trogdor-$tree
    "$tc/clang" -E -nostdinc -undef -D__DTS__ -x assembler-with-cpp \
        -MD -MT x -MF "$work/$tree.d" -I "$src/include" -I "$src/src" \
        -o "$work/$tree.dts" "$src/src/arm64/qcom/$name.dts"
    # Like Linux, which only shows these warnings with W=1.
    "$tc/dtc" -q -I dts -O dtb -o "$work/$tree.dtb" "$work/$tree.dts"
done

python3 - "$src" "$work" "$out" "$here/../../LICENSES" "$url" "$tag" "$commit" "${trees[@]}" <<'EOF'
from pathlib import Path
import re
import sys
src, work, out, licenses = map(Path, sys.argv[1:5])
url, tag, commit, *trees = sys.argv[5:]

blob = b''
files = set()
for tree in trees:
    dtb = (work / f'{tree}.dtb').read_bytes()
    # TrogdorDtbDxe expects each tree at a multiple of 8 bytes.
    blob += dtb + bytes(-len(dtb) % 8)
    deps = (work / f'{tree}.d').read_text().replace('\\\n', ' ').split(':', 1)[1]
    files |= {Path(p).resolve() for p in deps.split()}

# Every source has to be available under a license that allows binaries
# without their source. The bindings are only constants.
notice = [f'''The firmware contains device trees built from Linux:
  {url}
  {tag}, commit {commit}

They are used under the MIT, BSD-3-Clause or X11 license, as each file allows.
''']
for path in sorted(files):
    name = path.relative_to(src.resolve())
    if name.parts[0] == 'include':
        continue
    text = path.read_text()
    spdx = re.search(r'SPDX-License-Identifier: *(.*?) *(\*/)?$', text, re.M)
    if not spdx:
        # An older file that has the whole license at the top.
        head = text[text.index('/*'):text.index('*/') + 2]
        if 'Permission is hereby granted, free of charge' not in head:
            sys.exit(f'{name}: no known license')
        notice.append(f'{name}\n{head}')
        continue
    if not re.search(r'\b(MIT|BSD-3-Clause|X11)\b', spdx[1]):
        sys.exit(f'{name}: license {spdx[1]}')
    notice.append(f'{name}\n  {spdx[1]}')
    notice += ['  ' + line.strip(' */') for line in text.splitlines()
               if re.search(r'copyright', line, re.I)]
for name in ('MIT', 'BSD-3-Clause', 'X11'):
    notice.append(f'\n---- {name} ----\n\n' + (licenses / f'{name}.txt').read_text())
(out / 'NOTICE.txt').write_text('\n'.join(notice))
(out / 'trogdor.dtbs').write_bytes(blob)
print(f'{out}/trogdor.dtbs: {len(trees)} trees, {len(blob)} bytes')
EOF

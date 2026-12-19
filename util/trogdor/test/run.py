#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Boot a DEBUG TROGDOR.fd in QEMU with made-up handoffs and check the result.

Usage: python3 test/run.py [--fd TROGDOR.fd] [CASE...]

Run toolchain.sh and edk2.sh first. QEMU has none of the SC7180 devices, so
this covers the handoff, SMBIOS, GOP, xHCI registration and the choice of the
device tree, not the hardware.
Logs and screenshots are in build/test.
"""
import argparse
import os
from pathlib import Path
import re
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
import zlib

TROGDOR = Path(__file__).resolve().parent.parent
OUT = TROGDOR / 'build/test'
TC = TROGDOR / 'build/tc'
WRAP = TROGDOR / 'wrap.sh'
FD = (Path(os.environ.get('EDK2', TROGDOR.parents[2] / 'edk2')) /
      'Build/Trogdor-AARCH64/DEBUG_CLANGDWARF/FV/TROGDOR.fd')

QEMU = ['qemu-system-aarch64', '-cpu', 'cortex-a57', '-m', '2048', '-nic', 'none',
        '-display', 'none', '-device', 'qemu-xhci,addr=1']
MACHINE = 'virt,highmem=off,gic-version=3'

# QEMU has RAM at 0x40000000-0xbfffffff. The device tree made here only gives
# 1.5 GiB of it to UEFI, so what is above 0xa0000000 is not system memory.
FD_BASE = 0x41080000
DTB_BASE = 0x4F000000
STUB_BASE = 0x4E000000
TABLE = 0xA0000000
TABLE2 = 0xA0010000
TABLE_IN_RAM = 0x48000000
SCANOUT = 0xA1000000
SCANOUT_IN_RAM = 0x60000000
# Where wrap.sh links to, and what the Homestar full ROM uses.
WRAP_BASE = 0xB4000000
WRAP_TABLE = 0xB5000000
WRAP_SCANOUT = 0xB6000000
HFS1_SCANOUT = 0xB8000000
HFS1_MARKER = 0xB87FF000


def checksum(data):
    total = 0
    for i, byte in enumerate(data):
        total += byte << 8 if i % 2 else byte
        total = (total & 0xFFFF) + (total >> 16)
    return ~total & 0xFFFF


def table(*records, broken=False):
    body = b''.join(records)

    def header(own):
        return b'LBIO' + struct.pack('<5I', 24, own, len(body),
                                     checksum(body) ^ broken, len(records))
    return header(checksum(header(0))) + body


def record(tag, data):
    data += bytes(-len(data) % 4)
    return struct.pack('<II', tag, len(data) + 8) + data


def board(vendor, part):
    vendor = vendor.encode() + b'\0'
    return record(3, bytes([0, len(vendor)]) + vendor + part.encode() + b'\0')


def framebuffer(base, width, height):
    return record(0x12, struct.pack('<QIII9B', base, width, height, width * 4,
                                    32, 16, 8, 8, 8, 0, 8, 24, 8))


# 4 GiB, with the kinds of holes a real table has.
MEMORY = record(1, b''.join(struct.pack('<QQI', *r) for r in (
    (0x80000000, 0x900000, 2), (0x80900000, 0xFF600000, 1), (0x17FF00000, 0x80000, 16))))


def ids(revision, sku):
    return record(0x40, struct.pack('<QIII', 0, revision, 0, sku))


def old_ids(revision, sku):
    """What coreboot had before it put them in one record."""
    return record(0x25, struct.pack('<I', revision)) + record(0x2D, struct.pack('<I', sku))


def coachz(base, *more, broken=False):
    return table(record(4, b'fake\0'), MEMORY, board('Google', 'Coachz'),
                 framebuffer(base, 2160, 1440), *more, broken=broken)


def homestar(revision):
    return table(MEMORY, board('Google', 'Homestar'), framebuffer(SCANOUT, 1920, 1080),
                 ids(revision, 1))


def stub(x0, entry):
    """ldr x0, =x0; ldr x1, =entry; br x1"""
    return struct.pack('<4I2Q', 0x58000080, 0x580000B0, 0xD61F0200, 0xD503201F, x0, entry)


def make_dtb(node):
    """The device tree of QEMU with less memory and maybe a coreboot node."""
    dtc = str(TC / 'dtc')
    with tempfile.TemporaryDirectory() as td:
        blob = td + '/virt.dtb'
        subprocess.run([*QEMU, '-M', f'{MACHINE},dumpdtb={blob}'], check=True,
                       stderr=subprocess.DEVNULL)
        dts = subprocess.run([dtc, '-q', '-I', 'dtb', '-O', 'dts', blob],
                             capture_output=True, text=True, check=True).stdout
    dts, count = re.subn(r'(memory@40000000 \{[^}]*reg = )<[^>]*>',
                         r'\1<0 0x40000000 0 0x60000000>', dts)
    assert count == 1
    if node is not None:
        end = dts.rindex('};')
        dts = (dts[:end] + '\tcoreboot { compatible = "coreboot"; '
               f'reg = <0 {node:#x} 0 0x10000>; }};\n' + dts[end:])
    return subprocess.run([dtc, '-q', '-I', 'dts', '-O', 'dtb'], input=dts.encode(),
                          stdout=subprocess.PIPE, check=True).stdout


def make_wrapper(fd):
    """Wrap the FD with the variant of entry.S for QEMU."""
    work = OUT / 'wrap'
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    env = dict(os.environ, PATH=f'{TC}:{os.environ["PATH"]}')
    subprocess.run(['bash', str(WRAP), str(fd.resolve()), 'qemu'], cwd=work, env=env, check=True)
    return (work / 'trogdor.Image').read_bytes()


def png(raw, width, height):
    rows = bytearray()
    for y in range(height):
        line = raw[y * width * 4:(y + 1) * width * 4]
        rgb = bytearray(width * 3)
        rgb[0::3], rgb[1::3], rgb[2::3] = line[2::4], line[1::4], line[0::4]
        rows += b'\0' + rgb

    def chunk(kind, data):
        return (struct.pack('>I', len(data)) + kind + data +
                struct.pack('>I', zlib.crc32(kind + data)))
    return (b'\x89PNG\r\n\x1a\n' +
            chunk(b'IHDR', struct.pack('>IIBBBBB', width, height, 8, 2, 0, 0, 0)) +
            chunk(b'IDAT', zlib.compress(bytes(rows))) + chunk(b'IEND', b''))


def boot(name, args, shot):
    """Run to the shell, return the log and whether anything was drawn."""
    log = OUT / f'{name}.log'
    drawn = None
    with tempfile.TemporaryDirectory() as td, open(log, 'wb') as out:
        monitor = td + '/monitor'
        proc = subprocess.Popen(
            [*QEMU, '-M', MACHINE, '-device', 'usb-kbd', '-serial', 'stdio',
             '-monitor', f'unix:{monitor},server,nowait', *args],
            stdin=subprocess.PIPE, stdout=out, stderr=subprocess.STDOUT)

        def text():
            data = log.read_bytes().decode('latin1')
            return re.sub(r'\x1b\[[0-9;=?]*[A-Za-z]', '', data).replace('\r', '')

        def wait(prompts, timeout, poke=False):
            end = time.monotonic() + timeout
            while text().count('Shell> ') < prompts:
                if proc.poll() is not None or time.monotonic() > end:
                    return False
                if poke and re.search('Press|seconds', text()):
                    proc.stdin.write(b'\r')
                    proc.stdin.flush()
                time.sleep(1)
            return True

        try:
            if wait(1, 90, poke=True):
                for command in ('smbiosview -t 1', 'smbiosview -t 17'):
                    time.sleep(1)
                    prompts = text().count('Shell> ')
                    proc.stdin.write(command.encode() + b'\r')
                    proc.stdin.flush()
                    wait(prompts + 1, 20)
                if shot:
                    base, width, height = shot
                    size = width * height * 4
                    raw = Path(td, 'raw')
                    with socket.socket(socket.AF_UNIX) as sock:
                        sock.connect(monitor)
                        sock.sendall(f'pmemsave {base:#x} {size} "{raw}"\n'.encode())
                        end = time.monotonic() + 20
                        while not (raw.exists() and raw.stat().st_size == size):
                            if time.monotonic() > end:
                                raise RuntimeError('no screenshot')
                            time.sleep(.2)
                    pixels = raw.read_bytes()
                    (OUT / f'{name}.png').write_bytes(png(pixels, width, height))
                    drawn = any(pixels)
        finally:
            proc.kill()
            proc.wait()
        return text(), drawn


NONE = ('none', 'Google', 'Trogdor', 2048)
COACHZ = ('coreboot table', 'HP', 'Chromebook x2 11 (Coachz)', 4096)
HOMESTAR = ('Homestar marker', 'Lenovo', 'Duet 5 Chromebook (Homestar)', 8192)
HOMESTAR_TABLE = ('coreboot table', *HOMESTAR[1:3], 4096)
LAZOR = ('coreboot table', 'Google', 'Lazor', 4096)

# name: (how to start, coreboot node or x0, blobs, screen, expected result)
CASES = {
    'plain': ('kernel', None, {}, None, NONE),
    'coachz_forward': ('dtb', TABLE, {TABLE: table(record(0x11, struct.pack('<Q', TABLE2))),
                                      TABLE2: coachz(SCANOUT)}, (SCANOUT, 2160, 1440), COACHZ),
    'coachz_in_ram': ('dtb', TABLE_IN_RAM, {TABLE_IN_RAM: coachz(SCANOUT)},
                      (SCANOUT, 2160, 1440), COACHZ),
    'bad_checksum': ('dtb', TABLE2, {TABLE2: coachz(SCANOUT, broken=True)}, None, NONE),
    'scanout_in_ram': ('dtb', TABLE2, {TABLE2: coachz(SCANOUT_IN_RAM)}, None, COACHZ),
    'unknown_board': ('dtb', TABLE2, {TABLE2: table(MEMORY, board('Google', 'Lazor'),
                                                    framebuffer(SCANOUT, 1366, 768))},
                      (SCANOUT, 1366, 768), LAZOR),
    'homestar_marker': ('dtb', None, {HFS1_MARKER: b'HFS1' + struct.pack('<I', 8192)},
                        (HFS1_SCANOUT, 1920, 1080), HOMESTAR),
    'wrapper_coachz': ('wrapper', WRAP_TABLE, {WRAP_TABLE: coachz(WRAP_SCANOUT)},
                       (WRAP_SCANOUT, 2160, 1440), COACHZ),
    'wrapper_no_table': ('wrapper', 0, {}, None, NONE),
}
# The same with the IDs of a board: name, records, name of the tree to expect.
for _name, _table, _result, _size in (
        ('coachz_rev3', coachz(SCANOUT, ids(3, 1)), COACHZ, (2160, 1440)),
        ('coachz_rev3_lte', coachz(SCANOUT, ids(3, 0)), COACHZ, (2160, 1440)),
        ('coachz_rev2_lte', coachz(SCANOUT, ids(2, 0)), COACHZ, (2160, 1440)),
        ('coachz_old_ids', coachz(SCANOUT, old_ids(1, 4)), COACHZ, (2160, 1440)),
        ('homestar_rev23', homestar(23), HOMESTAR_TABLE, (1920, 1080)),
        ('homestar_rev3', homestar(3), HOMESTAR_TABLE, (1920, 1080)),
        ('homestar_rev4', homestar(4), HOMESTAR_TABLE, (1920, 1080))):
    CASES[_name] = ('dtb', TABLE2, {TABLE2: _table}, (SCANOUT, *_size), _result)

# The name of the device tree that the operating system gets, or 'none' with a
# warning. Cases without a board get nothing.
DTBS = {
    'coachz_forward': 'google,coachz', 'coachz_in_ram': 'google,coachz',
    'scanout_in_ram': 'google,coachz', 'wrapper_coachz': 'google,coachz',
    'homestar_marker': 'google,homestar', 'unknown_board': 'none',
    'coachz_rev3': 'google,coachz', 'coachz_rev3_lte': 'google,coachz-sku0',
    'coachz_rev2_lte': 'google,coachz-rev2-sku0', 'coachz_old_ids': 'google,coachz-rev1',
    'homestar_rev23': 'google,homestar-rev23',
    'homestar_rev3': 'google,homestar-rev3', 'homestar_rev4': 'google,homestar',
}


def dtb_used(log):
    found = re.findall(r'^Trogdor DTB: found (.*)$', log, re.M)
    installed = 'Trogdor DTB: install: Success' in log
    if 'This firmware has no device tree for google,' in log:
        return 'both' if installed else 'none'
    return found[0] if installed and len(found) == 1 else None


def check(name, fd, wrapper):
    how, node, blobs, shot, (handoff, vendor, product, size) = CASES[name]
    with tempfile.TemporaryDirectory() as td:
        if how == 'kernel':
            args = ['-kernel', str(fd)]
        else:
            if how == 'dtb':
                blobs = {**blobs, FD_BASE: fd.read_bytes(), DTB_BASE: make_dtb(node),
                         STUB_BASE: stub(DTB_BASE, FD_BASE)}
            else:
                blobs = {**blobs, WRAP_BASE: wrapper, STUB_BASE: stub(node, WRAP_BASE)}
            args = []
            for base, data in blobs.items():
                path = Path(td, f'{base:x}')
                path.write_bytes(data)
                args += ['-device', f'loader,file={path},addr={base:#x},force-raw=on']
            args += ['-device', f'loader,addr={STUB_BASE:#x},cpu-num=0']
        log, drawn = boot(name, args, shot)

    def has(pattern):
        return re.search(pattern, log, re.M) is not None
    return [what for what, good in (
        ('shell', has('Shell> ')),
        ('no assertion or exception', not has(r'^ASSERT|\bASSERT[ _(\[]|Synchronous Exception')),
        ('handoff', set(re.findall(r'^Trogdor handoff: (.*)$', log, re.M)) == {handoff}),
        ('SMBIOS', len(re.findall(r'^Trogdor SMBIOS type \d+: Success$', log, re.M)) == 4),
        ('manufacturer', has(f'^Manufacturer: {re.escape(vendor)}$')),
        ('product', has(f'^ProductName: {re.escape(product)}$')),
        ('memory size', has(f'^Size: {size}$')),
        ('xHCI', has('^TrogdorPlatformEntry: xHCI: Success$')),
        ('graphics console', has('^Graphics Console Started') == bool(shot)),
        ('screen buffer in RAM rejected',
         has('^TrogdorGopEntry: cannot map') == (name == 'scanout_in_ram')),
        ('device tree', dtb_used(log) == DTBS.get(name)),
        ('screen contents', drawn is not False and (drawn is None) == (shot is None)),
    ) if not good]


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--fd', type=Path, default=FD)
    parser.add_argument('cases', nargs='*', metavar='CASE', help=', '.join(CASES))
    args = parser.parse_args()
    if unknown := set(args.cases) - set(CASES):
        parser.error(f'unknown case: {", ".join(unknown)}')
    if not args.fd.is_file():
        parser.error(f'{args.fd} not found, run edk2.sh')
    OUT.mkdir(parents=True, exist_ok=True)
    cases = args.cases or list(CASES)
    wrapper = None
    if any(CASES[c][0] == 'wrapper' for c in cases):
        wrapper = make_wrapper(args.fd)
    failed = 0
    for name in cases:
        bad = check(name, args.fd, wrapper)
        failed += bool(bad)
        print(f'{name:18}', 'FAIL: ' + ', '.join(bad) if bad else 'ok', flush=True)
    print(f'{len(cases) - failed}/{len(cases)} passed, logs in {OUT}')
    return failed != 0


if __name__ == '__main__':
    sys.exit(main())

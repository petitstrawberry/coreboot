// SPDX-License-Identifier: BSD-2-Clause-Patent
// ARM64 Image header and entry of the CBFS ELF for Trogdor boards.
// Derived from util/homestar/entry.S.
.section .text
.global _start
_start:
    b entry
    .word 0
    .quad 0
    .quad end_image - _start
    .quad 8
    .space 24
    .ascii "ARM\x64"
    .word 0
entry:
    msr daifset, #0xf
    // coreboot and Depthcharge alternate firmware pass the coreboot table.
    mov x8, x0
#ifdef QEMU
    // Match the BL31 handoff (SPSR 0x8, EL2t).
    msr spsel, #0
#endif
    // DXE installs a separate SP_EL0 exception stack. Enter PrePi using
    // SP_ELx before it allocates the first stack, even when BL31 used EL2t.
    msr spsel, #1
    isb
    // Alternate firmware may inherit Depthcharge's identity map at EL2.
    mrs x3, CurrentEL
    cmp x3, #8
    b.ne 1f
    mrs x3, sctlr_el2
    tbz x3, #0, 1f
    dsb sy
    bic x3, x3, #1
    bic x3, x3, #4
    msr sctlr_el2, x3
    isb
    tlbi alle2
    dsb sy
    isb
1:
    // Depthcharge only cleans the data cache before it starts alternate
    // firmware. What stays behind would hide what PrePi writes before it
    // enables the cache again, so clean and invalidate all of it by set/way.
    mrs x0, clidr_el1
    ubfx w1, w0, #24, #3    // Level of Coherency
    mov w2, #0              // level
.Llevel:
    cmp w2, w1
    b.hs .Lflushed
    add w3, w2, w2, lsl #1
    lsr w3, w0, w3
    and w3, w3, #7
    cmp w3, #2              // no data cache at this level
    b.lo .Lnext_level
    lsl w4, w2, #1
    msr csselr_el1, x4
    isb
    mrs x5, ccsidr_el1
    and w6, w5, #7
    add w6, w6, #4          // set shift
    ubfx w7, w5, #3, #10    // last way
    clz w9, w7              // way shift
    ubfx w10, w5, #13, #15  // set, from the last one down
.Lset:
    mov w11, w7
.Lway:
    lsl w12, w11, w9
    lsl w13, w10, w6
    orr w12, w12, w13
    orr w12, w12, w4
    dc cisw, x12
    subs w11, w11, #1
    b.ge .Lway
    subs w10, w10, #1
    b.ge .Lset
.Lnext_level:
    add w2, w2, #1
    b .Llevel
.Lflushed:
    msr csselr_el1, xzr
    dsb sy
    isb
#ifndef QEMU
    // SC7180 TLMM north GPIO44 TX, GPIO45 RX, QUP1 function 1.
    ldr x4, =0x0392c000
    ldr w5, [x4]
    bic w5, w5, #0x3ff
    mov w6, #0x207
    orr w5, w5, w6
    str w5, [x4]
    add x4, x4, #0x1000
    ldr w5, [x4]
    bic w5, w5, #0x3ff
    orr w5, w5, #7
    str w5, [x4]
    dsb sy
#endif
    // Pick a 96 MiB arena which cannot overlap the 2 MiB FD.
    adr x0, low
    adr x1, payload
    mov x2, #0xa3e00000
    cmp x1, x2
    b.lo 2f
    mov x2, #0xaa000000
    cmp x1, x2
    b.hs 2f
    adr x0, high
2:
    // Record the coreboot table in the chosen DT, or clear the placeholder.
    // Only dereference x0 if it may be a table in DRAM: a Depthcharge FIT
    // boot passes a DT there and QEMU passes nothing.
    mov x9, xzr
    mov x10, xzr
    ldr w12, =0x4f49424c // "LBIO"
    tst x8, #7
    b.ne .Lscan
#ifdef QEMU
    mov x11, #0x40000000
#else
    mov x11, #0x80000000
#endif
    cmp x8, x11
    b.lo .Lscan
    mov x11, #0x200000000
    cmp x8, x11
    b.hs .Lscan
    ldr w11, [x8]
    cmp w11, w12
    b.eq .Lfound
.Lscan:
#if !defined(QEMU) || defined(QEMU_SCAN)
    // Depthcharge of the Trogdor firmware branch enters alternate firmware
    // without an argument. CBMEM, with the table in it, ends at 4 GiB.
    mov x8, #0xff800000
    mov x13, #0x100000000
    mov w14, #0x100000
.Lscan_next:
    ldr w11, [x8]
    cmp w11, w12
    b.ne .Lscan_step
    ldr w11, [x8, #4]    // header_bytes
    cmp w11, #24
    b.ne .Lscan_step
    ldr w11, [x8, #12]   // table_bytes
    sub w11, w11, #1
    cmp w11, w14
    b.lo .Lfound
.Lscan_step:
    add x8, x8, #16
    cmp x8, x13
    b.lo .Lscan_next
#endif
    b 3f
.Lfound:
    ldr w11, [x8, #4]    // header_bytes
    ldr w12, [x8, #12]   // table_bytes
    add x10, x11, x12
    mov x9, x8
3:
    ldr x11, =COREBOOT_REG_OFFSET
    add x11, x0, x11
    // Caches are off. Drop any stale line before the uncached stores.
    add x12, x11, #15
    dc ivac, x11
    dc ivac, x12
    dsb sy
    // The DT is big-endian: <addr-hi addr-lo size-hi size-lo>.
    lsr x12, x9, #32
    rev w12, w12
    str w12, [x11]
    rev w12, w9
    str w12, [x11, #4]
    lsr x12, x10, #32
    rev w12, w12
    str w12, [x11, #8]
    rev w12, w10
    str w12, [x11, #12]
    dsb sy
    b payload
.ltorg
.balign 8
low: .incbin "low.dtb"
.balign 8
high: .incbin "high.dtb"
.org 4096
payload: .incbin "TROGDOR.fd"
end_image:

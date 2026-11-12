/* rkttls_rec_asm.S -- GENERATED from asm/rkttls_rec.asm; do not edit by hand.
   Regenerate: ./rktasm.sh asm/rkttls_rec.asm build/rkttls_rec.s, then replace the body below;
   `make asmcheck` fails when this file and the generator output differ.
   Portable C versions: src/rkttls_rec.c (used on every other target); test/rec.c compares them. */
#if defined(__aarch64__) && defined(__APPLE__)

.text


.globl _rkttls_ct_eq
.p2align 2
_rkttls_ct_eq:
    mov w3, #0
    cbz x2, Lrkttls_ct_eq$done
Lrkttls_ct_eq$loop:
    ldrb w4, [x0], #1
    ldrb w5, [x1], #1
    eor w4, w4, w5
    orr w3, w3, w4
    subs x2, x2, #1
    b.ne Lrkttls_ct_eq$loop
Lrkttls_ct_eq$done:
    cmp w3, #0
    cset w0, EQ
    ret

.globl _rkttls_inner_strip
.p2align 2
_rkttls_inner_strip:
    cbz x1, Lrkttls_inner_strip$none
Lrkttls_inner_strip$scan:
    sub x1, x1, #1
    ldrb w2, [x0, x1]
    cbnz w2, Lrkttls_inner_strip$found
    cbnz x1, Lrkttls_inner_strip$scan
Lrkttls_inner_strip$none:
    movn x0, #0
    ret
Lrkttls_inner_strip$found:
    mov x0, x1
    ret

.globl _rkttls_rec_hdr
.p2align 2
_rkttls_rec_hdr:
    ldrb w1, [x0]
    ldrb w2, [x0, #3]
    ldrb w3, [x0, #4]
    orr w0, w3, w2, LSL #8
    orr w0, w0, w1, LSL #16
    ret

.subsections_via_symbols
#endif

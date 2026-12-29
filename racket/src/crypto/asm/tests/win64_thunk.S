/* Calls a kernel that follows the Microsoft x64 calling convention from System V code, and
   checks that the kernel keeps the registers that convention says a function keeps.
   x86-64 ELF only (regen-x86.sh gate-win64): the kernels are the win64 variant emitted in ELF,
   their functions renamed NAME__w64; WIN64_THUNK NAME defines NAME as the System V entry.

   The thunk takes six integer arguments whatever the kernel takes (rdi rsi rdx rcx r8 r9; every
   kernel function has at most six, all integers or pointers) and passes them the Microsoft
   way: rcx rdx r8 r9, the fifth and sixth at [rsp + 32] and [rsp + 40] above the 32 bytes of
   shadow space, rsp a multiple of 16 at the call. Before the call it loads rbx rbp rdi rsi
   r12-r15 and xmm6-xmm15 with the values below; after it, it compares. A register that changed
   counts in win64_thunk_violations and sets its bit in NAME's record; every call counts in the
   record too (asm/tests/win64_thunk_report.c prints the records when the program ends).
   The result (rax) is passed through. */
#if defined(__x86_64__) && defined(__ELF__)
        .intel_syntax noprefix

        .section .rodata
        .p2align 4
win64_thunk_xmm:        /* xmm6 .. xmm15 */
        .quad 0x0606060606060606, 0x6060606060606060
        .quad 0x0707070707070707, 0x7070707070707070
        .quad 0x0808080808080808, 0x8080808080808080
        .quad 0x0909090909090909, 0x9090909090909090
        .quad 0x0a0a0a0a0a0a0a0a, 0xa0a0a0a0a0a0a0a0
        .quad 0x0b0b0b0b0b0b0b0b, 0xb0b0b0b0b0b0b0b0
        .quad 0x0c0c0c0c0c0c0c0c, 0xc0c0c0c0c0c0c0c0
        .quad 0x0d0d0d0d0d0d0d0d, 0xd0d0d0d0d0d0d0d0
        .quad 0x0e0e0e0e0e0e0e0e, 0xe0e0e0e0e0e0e0e0
        .quad 0x0f0f0f0f0f0f0f0f, 0xf0f0f0f0f0f0f0f0

/* one counter for the program: a second object made from this file defines
   WIN64_THUNK_SHARED_COUNTER and uses the first one's */
#ifndef WIN64_THUNK_SHARED_COUNTER
        .bss
        .globl  win64_thunk_violations
        .p2align 3
win64_thunk_violations:
        .zero   8
#endif

        .text
/* bit of a register in a record's mask */
#define W64_RBX 0
#define W64_RBP 1
#define W64_RDI 2
#define W64_RSI 3
#define W64_R12 4
#define W64_R13 5
#define W64_R14 6
#define W64_R15 7
#define W64_XMM6 8      /* xmm6 + i: bit 8 + i */

.macro W64_CHECK_GPR reg, value, bit
        mov     r10, \value
        cmp     \reg, r10
        je      1f
        or      r11, 1 << \bit
1:
.endm
.macro W64_CHECK_XMM n, bit
        pcmpeqb xmm\n, xmmword ptr [rip + win64_thunk_xmm + 16 * (\n - 6)]
        pmovmskb r10d, xmm\n
        cmp     r10d, 0xffff
        je      1f
        or      r11, 1 << \bit
1:
.endm

.macro WIN64_THUNK name
        /* the record: name, calls, mask of the registers that ever came back changed */
        .section .rodata
9:      .asciz  "\name"
        .section win64_thunk_records, "aw", @progbits
        .p2align 3
8:      .quad   9b, 0, 0
        .text
        .globl  \name
        .type   \name, @function
        .p2align 4
\name:
        push    rbp
        push    rbx
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, 56                 /* 32 shadow, two arguments, 8 to align */
        mov     qword ptr [rsp + 32], r8
        mov     qword ptr [rsp + 40], r9
        mov     r9, rcx
        mov     r8, rdx
        mov     rdx, rsi
        mov     rcx, rdi
        mov     rbx, 0xb1b1b1b1b1b1b1b1
        mov     rbp, 0xb2b2b2b2b2b2b2b2
        mov     rdi, 0xd1d1d1d1d1d1d1d1
        mov     rsi, 0x5151515151515151
        mov     r12, 0x1212121212121212
        mov     r13, 0x1313131313131313
        mov     r14, 0x1414141414141414
        mov     r15, 0x1515151515151515
        movdqa  xmm6, xmmword ptr [rip + win64_thunk_xmm + 0]
        movdqa  xmm7, xmmword ptr [rip + win64_thunk_xmm + 16]
        movdqa  xmm8, xmmword ptr [rip + win64_thunk_xmm + 32]
        movdqa  xmm9, xmmword ptr [rip + win64_thunk_xmm + 48]
        movdqa  xmm10, xmmword ptr [rip + win64_thunk_xmm + 64]
        movdqa  xmm11, xmmword ptr [rip + win64_thunk_xmm + 80]
        movdqa  xmm12, xmmword ptr [rip + win64_thunk_xmm + 96]
        movdqa  xmm13, xmmword ptr [rip + win64_thunk_xmm + 112]
        movdqa  xmm14, xmmword ptr [rip + win64_thunk_xmm + 128]
        movdqa  xmm15, xmmword ptr [rip + win64_thunk_xmm + 144]
        call    \name\()__w64
        xor     r11d, r11d
        W64_CHECK_GPR rbx, 0xb1b1b1b1b1b1b1b1, W64_RBX
        W64_CHECK_GPR rbp, 0xb2b2b2b2b2b2b2b2, W64_RBP
        W64_CHECK_GPR rdi, 0xd1d1d1d1d1d1d1d1, W64_RDI
        W64_CHECK_GPR rsi, 0x5151515151515151, W64_RSI
        W64_CHECK_GPR r12, 0x1212121212121212, W64_R12
        W64_CHECK_GPR r13, 0x1313131313131313, W64_R13
        W64_CHECK_GPR r14, 0x1414141414141414, W64_R14
        W64_CHECK_GPR r15, 0x1515151515151515, W64_R15
        W64_CHECK_XMM 6, 8
        W64_CHECK_XMM 7, 9
        W64_CHECK_XMM 8, 10
        W64_CHECK_XMM 9, 11
        W64_CHECK_XMM 10, 12
        W64_CHECK_XMM 11, 13
        W64_CHECK_XMM 12, 14
        W64_CHECK_XMM 13, 15
        W64_CHECK_XMM 14, 16
        W64_CHECK_XMM 15, 17
        lock inc qword ptr [rip + 8b + 8]
        test    r11, r11
        jz      2f
        lock or qword ptr [rip + 8b + 16], r11
        lock inc qword ptr [rip + win64_thunk_violations]
2:
        add     rsp, 56
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        pop     rbp
        ret
        .size   \name, .-\name
.endm

        .section .note.GNU-stack,"",@progbits
        .text
#endif

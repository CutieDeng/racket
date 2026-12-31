#lang racket/base
(require "../../driver/wiring-x86.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)
;; Host-side checks of the XED-table x86 decoder (no x86 hardware, no LLVM needed):
;;   racket test/x86/decode-tests.rkt
;; Expected texts are LLVM 23's for the same bytes (test/x86/llvm-disasm.rkt), except where the
;; comment says XED and LLVM differ on purpose (docs/x86-decoder.md §5); branch targets are
;; absolute for an instruction at 0x1000.
(require racket/string racket/list rackunit
         "../../x86/util/decode.rkt" "../../x86/util/disasm.rkt")

;; The decoder table x86/data/xed-decode.rktd is generated from the pinned Intel XED release by
;; driver/x86-xed-decode-gen.rkt and IS in the tree (x86/data/README.md): without it the checkout
;; is incomplete, so skip and say how to write it.
(unless (x86-decode-ready?)
  (printf "SKIP (未运行): decode-tests: x86/data/xed-decode.rktd 不存在 (生成表, 应已入库; 用 sh x86/data/prepare-xed.sh regen 再生成)\n")
  (when (getenv "ASMP_REQUIRE_NATIVE")
    (eprintf "ASMP_REQUIRE_NATIVE 已设, 但 decode-tests 跑不了\n")
    (exit 1))
  (exit 0))

;; rackunit reports failures and continues; count them so the run exits non-zero. Groups are
;; plain blocks (a test-case would catch the failure before current-check-handler sees it).
(define failures 0)
(current-check-handler (let ([h (current-check-handler)]) (lambda (e) (set! failures (add1 failures)) (h e))))
(define-syntax-rule (group name body ...) (let () body ... (void)))

;; The table can be loaded on demand, without decoding anything: that is how a driver reports a
;; missing one before it reads its input (driver/x86-disasm.rkt), and the only part of the
;; interface that says whether the table could be *loaded* rather than whether it is there.
(check-not-exn (lambda () (x86-decode-load!)))

(define (hx s) (apply bytes (for/list ([h (string-split s)]) (string->number h 16))))
(define (text-of s [addr #x1000])
  (define-values (i why) (x86-decode-one (hx s) 0))
  (and i (regexp-replace* #px"\\s+" (insn->intel i addr) " ")))
(define (length-of s) (let-values ([(i why) (x86-decode-one (hx s) 0)]) (and i (insn-length i))))
(define (error-of s) (let-values ([(i why) (x86-decode-one (hx s) 0)]) (and (not i) why)))

(group "legacy: ModRM, SIB, displacement, RIP, moffs, immediates"
  (check-equal? (text-of "48 01 d8") "add rax, rbx")
  (check-equal? (text-of "48 8b 44 24 f8") "mov rax, qword ptr [rsp - 0x8]")
  (check-equal? (text-of "48 8d 05 01 00 00 00") "lea rax, [rip + 0x1]")
  (check-equal? (text-of "48 a1 ef cd ab 89 67 45 23 01") "movabs rax, qword ptr [0x123456789abcdef]")
  (check-equal? (text-of "65 48 8b 04 25 f8 ff ff ff") "mov rax, qword ptr gs:[-0x8]")
  (check-equal? (text-of "83 f8 ff") "cmp eax, -0x1")
  (check-equal? (text-of "25 ed fb ff ff") "and eax, 0xfffffbed"))

(group "opcode bits in the pattern (0x0F 0b11001 SRM[rrr], 0b01010 SRM[rrr])"
  (check-equal? (text-of "48 0f c8") "bswap rax")
  (check-equal? (text-of "41 54") "push r12"))

(group "branches: displacement read after the form is chosen"
  (check-equal? (text-of "e8 00 00 00 00") "call 0x1005")
  (check-equal? (text-of "74 05") "je 0x1007")
  ;; XED follows Intel: 66 on a near Jcc in 64-bit mode is ignored, rel32 stays (LLVM: rel16, 5 bytes)
  (check-equal? (length-of "66 0f 84 01 00 00 00") 7))

(group "VERSION replacement and decoder controls: F3 0F BC is TZCNT, one form"
  (check-equal? (text-of "f3 48 0f bc c1") "tzcnt rax, rcx")
  (let-values ([(i why) (x86-decode-one (hx "f3 48 0f bc c1") 0)])
    (check-equal? (insn-ambiguous i) 0)))

(group "VEX: 2/3-byte forms, is4 register in the immediate, BMI2"
  (check-equal? (text-of "c5 fd 6f 07") "vmovdqa ymm0, ymmword ptr [rdi]")
  (check-equal? (text-of "c4 e3 5d 4c 26 00") "vpblendvb ymm4, ymm4, ymmword ptr [rsi], ymm0")
  (check-equal? (text-of "c4 e2 79 f7 c1") "shlx eax, ecx, eax")
  (check-equal? (text-of "c4 c3 71 44 ab 90 01 00 00 11") "vpclmulqdq xmm5, xmm1, xmmword ptr [r11 + 0x190], 0x11"))

(group "EVEX: disp8*N, write mask, zeroing, broadcast, rounding, predicate alias"
  (check-equal? (text-of "62 f1 7d 49 fe 4c 24 02") "vpaddd zmm1 {k1}, zmm0, zmmword ptr [rsp + 0x80]")
  (check-equal? (text-of "62 f1 7d 58 fe 08") "vpaddd zmm1, zmm0, dword ptr [rax]{1to16}")
  (check-equal? (text-of "62 f1 7d c9 fe c2") "vpaddd zmm0 {k1} {z}, zmm0, zmm2")
  (check-equal? (text-of "62 f1 7c 18 58 c2") "vaddps zmm0, zmm0, zmm2, {rn-sae}")
  (check-equal? (text-of "62 f3 bd 48 1e ca 01") "vpcmpltuq k1, zmm8, zmm2"))

(group "SHA, string instructions, x87"
  (check-equal? (text-of "0f 38 cb f7") "sha256rnds2 xmm6, xmm7, xmm0")
  (check-equal? (text-of "f3 a4") "rep movsb byte ptr es:[rdi], byte ptr [rsi]")
  (check-equal? (text-of "dd d8") "fstp st(0)")
  (check-equal? (text-of "db e9") "fucomi st, st(1)"))

(group "APX REX2"
  (check-equal? (text-of "d5 18 01 c8") "add r16, rcx"))

(group "VEX maps 5 and 7 (the table's vex map descriptions, not a fixed 1/2/3)"
  (check-equal? (text-of "c4 e7 7b f8 c0 11 22 33 44") "urdmsr rax, 0x44332211")
  (check-equal? (text-of "c4 e7 7a f8 c0 11 22 33 44") "uwrmsr 0x44332211, rax")
  (check-equal? (text-of "c4 e7 7b f6 c0 11 22 33 44") "rdmsr rax, 0x44332211")
  (check-equal? (text-of "c4 e7 7a f6 c0 11 22 33 44") "wrmsrns 0x44332211, rax")
  (check-equal? (text-of "c4 e5 68 fd c1") "tdpbf8ps tmm0, tmm1, tmm2")
  (check-equal? (error-of "c4 e4 78 49 c0") 'bad-map)            ; VEX map 4: not a VEX map
  (check-equal? (error-of "c4 e6 78 49 c0") 'bad-map))           ; VEX map 6: EVEX only

;; the texts below are llvm-mc's (LLVM 23) for the same bytes
(group "SIB without index: riz, eiz under 67, also in EVEX"
  (check-equal? (text-of "67 48 8d 04 a5 00 00 00 00") "lea rax, [4*eiz]")
  (check-equal? (text-of "67 8d 44 20 01") "lea eax, [eax + eiz + 0x1]")
  (check-equal? (text-of "62 f1 7c 48 58 04 60") "vaddps zmm0, zmm0, zmmword ptr [rax + 2*riz]")
  (check-equal? (text-of "62 f1 7c 48 58 04 a5 00 00 00 00") "vaddps zmm0, zmm0, zmmword ptr [4*riz]")
  ;; SIB base 100 is rsp / r12 only without REX2.B4: r20 / r28 show riz
  (check-equal? (text-of "d5 94 6e 6c 24 56") "movd mm5, dword ptr [r20 + riz + 0x56]")
  (check-equal? (text-of "41 8b 44 24 01") "mov eax, dword ptr [r12 + 0x1]"))

(group "{1toN} is the broadcast count, not VL / element size"
  (check-equal? (text-of "62 f5 7c 58 5a 44 24 01") "vcvtph2pd zmm0, word ptr [rsp + 0x2]{1to8}")
  (check-equal? (text-of "62 f1 7e 58 e6 44 24 01") "vcvtdq2pd zmm0, dword ptr [rsp + 0x4]{1to8}")
  (check-equal? (text-of "62 f1 7c 58 58 44 24 01") "vaddps zmm0, zmm0, dword ptr [rsp + 0x4]{1to16}"))

(group "xchg with the accumulator (90 with REX.B too), far call / jmp"
  (check-equal? (text-of "41 90") "xchg eax, r8d")
  (check-equal? (text-of "49 90") "xchg rax, r8")
  (check-equal? (text-of "91") "xchg eax, ecx")
  (check-equal? (text-of "48 ff 18") "lcall [rax]")
  (check-equal? (text-of "66 ff 28") "ljmp [rax]")
  (check-equal? (text-of "ff 18") "call [rax]"))

(group "string instructions with F2: LLVM names the prefix byte"
  (check-equal? (text-of "f2 a4") "repne movsb byte ptr es:[rdi], byte ptr [rsi]")
  (check-equal? (text-of "f2 aa") "repne stosb byte ptr es:[rdi], al")
  (check-equal? (text-of "f2 ac") "repne lodsb al, byte ptr [rsi]")
  (check-equal? (text-of "f2 48 a5") "repne movsq qword ptr es:[rdi], qword ptr [rsi]"))

(group "16-bit immediates: 66 push / ret imm16 unsigned, plain ret imm16 signed"
  (check-equal? (text-of "66 68 00 80") "push 0x8000")
  (check-equal? (text-of "66 c2 00 80") "ret 0x8000")
  (check-equal? (text-of "c2 00 80") "ret -0x8000"))

(group "moffs under 67 is unsigned"
  (check-equal? (text-of "67 a1 f8 ff ff ff") "mov eax, dword ptr [0xfffffff8]"))

(group "prefixes LLVM shows: rep / repne, addr32, lock, xacquire / xrelease"
  (check-equal? (text-of "f3 c3") "rep ret")
  (check-equal? (text-of "f2 c3") "repne ret")
  (check-equal? (text-of "f3 90") "pause")
  (check-equal? (text-of "f3 3e 0f 90 c0") "seto al")              ; F3 with opcode byte 90: no rep
  (check-equal? (text-of "f3 0f b8 c0") "popcnt eax, eax")
  (check-equal? (text-of "f3 65 0f b8 c0") "rep popcnt eax, eax")   ; F3 not next to 0F
  (check-equal? (text-of "f2 48 0f af c0") "imul rax, rax")        ; LLVM: mandatory (REX, 0F map)
  (check-equal? (text-of "f2 66 3e 0f a0") "push fs")              ; LLVM: mandatory (66, 0F map)
  (check-equal? (text-of "f3 49 5b") "rep pop r11")                ; one-byte opcode: never mandatory
  (check-equal? (text-of "f3 66 9c") "rep pushf")
  (check-equal? (text-of "67 90") "addr32 nop")
  (check-equal? (text-of "67 d7") "addr32 xlatb")
  (check-equal? (text-of "67 8b 04 25 f8 ff ff ff") "addr32 mov eax, dword ptr [-0x8]")
  (check-equal? (text-of "67 8d 00") "lea eax, [eax]")
  (check-equal? (text-of "67 a4") "movsb byte ptr es:[edi], byte ptr [esi]")
  (check-equal? (text-of "67 e3 10") "jecxz 0x1013")
  (check-equal? (text-of "f0 86 00") "lock xchg byte ptr [rax], al")
  (check-equal? (text-of "f2 87 08") "xacquire xchg dword ptr [rax], ecx")
  (check-equal? (text-of "f3 89 00") "xrelease mov dword ptr [rax], eax")
  (check-equal? (text-of "f2 f0 01 00") "xacquire lock add dword ptr [rax], eax")
  (check-equal? (text-of "67 f2 96") "addr32 xacquire xchg eax, esi")      ; 67 ahead of the hint byte
  (check-equal? (text-of "67 f3 88 c3") "addr32 xrelease mov bl, al")
  ;; an address-size register operand (XED A_GPR_B) shows the 32-bit address: no addr32
  (check-equal? (text-of "67 f3 0f ae f0") "umonitor eax")
  (check-equal? (text-of "67 f3 0f ae f1") "umonitor ecx")
  (check-equal? (text-of "f3 0f ae f0") "umonitor rax"))

(group "rejected encodings (XED semantics)"
  (check-equal? (error-of "f0 90") 'bad-lock-prefix)          ; lock on a non-lockable instruction
  (check-equal? (error-of "66 c5 fd 6f 07") 'bad-legacy-prefix) ; 66 before VEX
  (check-equal? (error-of "62 f1 7d 88 fe c1") 'bad-z-aaa)     ; EVEX.z with k0
  (check-equal? (error-of "0f 22 e8") 'bad-register)           ; mov cr5, rax
  (check-equal? (error-of "c5") 'too-short))

(printf "decode-tests: ~a failure(s)\n" failures)
(when (> failures 0) (exit 1))

#lang racket/base
(require "../../driver/wiring-x86.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)
;; Host-side checks of the XED-table x86 decoder (no x86 hardware, no LLVM needed):
;;   racket test/x86/decode-tests.rkt
;; Expected texts are LLVM 23's for the same bytes (test/x86/llvm-disasm.rkt), except where the
;; comment says XED and LLVM differ on purpose (docs/x86-decoder.md §5); branch targets are
;; absolute for an instruction at 0x1000.
(require racket/string racket/list rackunit
         "../../x86/util/decode.rkt" "../../x86/util/disasm.rkt")

;; The decoder table x86/data/xed-decode.rktd is generated from a checkout of Intel XED by
;; driver/x86-xed-decode-gen.rkt and is not in the tree (.gitignore): without it, skip.
(unless (x86-decode-ready?)
  (printf "SKIP (未运行): decode-tests: x86/data/xed-decode.rktd 不存在 (由 Intel XED 检出生成, 不入库)\n")
  (when (getenv "ASMP_REQUIRE_NATIVE")
    (eprintf "ASMP_REQUIRE_NATIVE 已设, 但 decode-tests 跑不了\n")
    (exit 1))
  (exit 0))

;; rackunit reports failures and continues; count them so the run exits non-zero. Groups are
;; plain blocks (a test-case would catch the failure before current-check-handler sees it).
(define failures 0)
(current-check-handler (let ([h (current-check-handler)]) (lambda (e) (set! failures (add1 failures)) (h e))))
(define-syntax-rule (group name body ...) (let () body ... (void)))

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

(group "rejected encodings (XED semantics)"
  (check-equal? (error-of "f0 90") 'bad-lock-prefix)          ; lock on a non-lockable instruction
  (check-equal? (error-of "66 c5 fd 6f 07") 'bad-legacy-prefix) ; 66 before VEX
  (check-equal? (error-of "62 f1 7d 88 fe c1") 'bad-z-aaa)     ; EVEX.z with k0
  (check-equal? (error-of "0f 22 e8") 'bad-register)           ; mov cr5, rax
  (check-equal? (error-of "c5") 'too-short))

(printf "decode-tests: ~a failure(s)\n" failures)
(when (> failures 0) (exit 1))

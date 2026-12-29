#lang racket/base

;; Parser for the x86-64 kernel DSL (Intel operand order, GAS Intel syntax).
;;
;;   ;; comment  // comment  # comment
;;   .function NAME [export] (          ; managed function with a signature
;;     in: rdi, rsi, rdx                ;   physical or virtual registers
;;   )
;;   label:
;;     mnemonic dst, src, ...           ; operands: rax / q.name / 12 / 0x1f / [rsi + rcx*8 + 16]
;;     .save all | .save none           ; callee-saved registers (default: all used)
;;     .simd sse | avx2 | avx512        ; vector register pool: avx512 adds xmm16-31 (EVEX-only mnemonics)
;;     .frame N                         ; N bytes of stack scratch, addressed as [rsp + off] (0 <= off < N)
;;   .macro NAME p1, p2 ... .endm      ; parameterised text macro (\\p1 in the body), invoked as NAME(a, b)
;;   ${expr}                          ; compile-time integer expression, evaluated on every line
;;   .call NAME(a, b, ...)            ; SysV call: args to rdi rsi rdx rcx r8 r9 (lea for [mem]), result in rax,
;;                                    ;   every caller-saved register (and all vector/mask registers) clobbered
;;   .end
;;   .rodata NAME [align=N]             ; constant block: .byte .word .short .long .int .quad lines
;;     .long 1, 2, 3
;;   .end
;;
;; Virtual registers: q.name d.name w.name b.name (GPR views), xmm.name ymm.name zmm.name, k.name.
;; Memory: [base + index*scale + disp] with optional "size ptr" prefix, or [rip + block + disp].
;; The operand syntax is a closed grammar (x86/util/parse.rkt has it): what it does not derive
;; is an error, and the emitter prints the parsed structures, never the source text.

(require "../util/parse.rkt")   ; 纯定义 (P2b)
(require racket/string racket/list racket/match racket/path "../util/spec.rkt" "../../parser/util/unroll.rkt" "../util/macro.rkt")
(provide parse-file parse-string fn-schedule-request
         (struct-out fn) (struct-out rodata) (struct-out instr) (struct-out label))

(define (parse-file path) (parse-string (call-with-input-file path (lambda (p) (let loop ([acc '()]) (define l (read-line p)) (if (eof-object? l) (string-join (reverse acc) "\n") (loop (cons l acc)))))) (string->symbol (path->string (file-name-from-path path)))))

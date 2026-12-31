#lang racket/base
(require "../../driver/wiring-x86.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)
;; Host-side checks for the x86 module (no x86 hardware needed):
;;   racket test/x86/alloc-tests.rkt
;; Parser + spec matching + register allocation on small kernels, asserting the
;; properties the SHA-256 bring-up relies on.
(require racket/list racket/match racket/string racket/system racket/port rackunit "../../x86/util/parse.rkt" "../../x86/component/spec.rkt" "../../x86/util/regalloc.rkt" "../../x86/util/emit.rkt" "../../x86/util/object-format.rkt" "../../x86/component/object-format.rkt" "../../x86/component/abi.rkt" "../../x86/util/abi.rkt" "../../x86/component/diag.rkt" "../../x86/util/diag-policy.rkt" racket/runtime-path)
(require (only-in "../../x86/util/spec.rkt" widen-address-reads datum->isa-classes datum->assembler-names) racket/file
         "../../x86/util/data-file.rkt")

;; The instruction table x86/data/xed-x86.rktd is generated from the pinned Intel XED release by
;; driver/x86-xed-convert.rkt and IS in the tree (x86/data/README.md), so it is there in a
;; complete checkout. Without it nothing here can run: say so and stop, as a skip.
(let ([spec (build-path (let-values ([(base name dir?) (split-path (resolved-module-path-name
                                                                     (variable-reference->resolved-module-path
                                                                      (#%variable-reference))))])
                          base)
                        'up 'up "x86" "data" "xed-x86.rktd")])
  (unless (file-exists? spec)
    (printf "SKIP (未运行): alloc-tests: ~a 不存在 (生成表, 应已入库; 用 sh x86/data/prepare-xed.sh regen 再生成)\n"
            (simplify-path spec))
    (when (getenv "ASMP_REQUIRE_NATIVE")
      (eprintf "ASMP_REQUIRE_NATIVE 已设, 但 alloc-tests 跑不了\n")
      (exit 1))
    (exit 0)))

;; rackunit reports failures and continues; count them so the run exits non-zero
(define failures 0)
(current-check-handler (let ([h (current-check-handler)]) (lambda (e) (set! failures (add1 failures)) (h e))))

;; the calling conventions and the default actions for suspicious records are data
(define-runtime-path x86-config-dir "../../config")
(define (x86-abi name) (load-x86-abi (build-path x86-config-dir "x86-abi.rktd") name))
(define (x86-format name) (load-x86-object-format (build-path x86-config-dir "x86-object-formats.rktd") name))
(define diag-table (load-diagnostic-table (build-path x86-config-dir "x86-diagnostics.rktd")))
(define (alloc src)
  (define items (parse-string src 'test))
  (define f (findf fn? items))
  (allocate-fn f (x86-abi 'sysv)))
(define (mapping-ref r name) (cdr (assq name (alloc-result-mapping r))))
(define (emitted r)
  (define o (open-output-string))
  (emit-module (list (alloc-result-fn r)) o #:abi (x86-abi 'sysv) #:format (x86-format 'elf))
  (get-output-string o))

;; 1. arguments are precolored by SysV position; q./d. views share one register
(let ([r (alloc "
.function f export (
  in: q.a, q.b
  out: q.r
)
  mov q.r, q.a
  add d.r, d.b
  ret
.end")])
  (check-equal? (mapping-ref r 'a) 'rdi)
  (check-equal? (mapping-ref r 'b) 'rsi)
  (check-equal? (mapping-ref r 'r) 'rax)
  (check-true (regexp-match? #rx"add eax, esi" (emitted r))))

;; 2. a vreg live across a redefinition of xmm0 (sha256rnds2's implicit operand) never lands on xmm0;
;;    a vreg whose value xmm0 merely carries may share it (the copy is then removed)
(let ([r (alloc "
.function g export (
  in: q.p
)
  movdqu xmm.keep, xmmword ptr [q.p]
  movdqa xmm.s1, xmmword ptr [q.p + 16]
  movdqa xmm.s0, xmmword ptr [q.p + 32]
  movdqa xmm0, xmm.s1
  sha256rnds2 xmm.s1, xmm.s0
  movdqa xmm0, xmm.s0
  sha256rnds2 xmm.s0, xmm.s1
  paddd xmm.s1, xmm.keep
  movdqu xmmword ptr [q.p], xmm.s1
  ret
.end")])
  (check-not-equal? (mapping-ref r 'keep) 'xmm0)
  (check-not-equal? (mapping-ref r 's0) 'xmm0)
  (check-not-equal? (mapping-ref r 's1) 'xmm0))

;; 3. a dead-by-then vreg may reuse xmm0 (liveness is instruction-level, not whole-function)
(let ([r (alloc "
.function h export (
  in: q.p
)
  movdqu xmm.t, xmmword ptr [q.p]
  paddd xmm.t, xmm.t
  movdqu xmmword ptr [q.p + 16], xmm.t
  movdqa xmm0, xmmword ptr [q.p]
  movdqa xmm.s1, xmmword ptr [q.p + 16]
  movdqa xmm.s0, xmmword ptr [q.p + 32]
  sha256rnds2 xmm.s1, xmm.s0
  movdqu xmmword ptr [q.p], xmm.s1
  ret
.end")])
  (check-equal? (mapping-ref r 't) 'xmm0))

;; 4. copies coalesce when the source dies at the copy
(let ([r (alloc "
.function c export (
  in: q.p
)
  mov q.x, qword ptr [q.p]
  mov q.y, q.x
  add q.y, 1
  mov qword ptr [q.p], q.y
  ret
.end")])
  (check-equal? (mapping-ref r 'x) (mapping-ref r 'y))
  ;; the coalesced copy is gone: only one mov from memory, one add, one store remain
  (check-equal? (length (filter instr? (fn-body (alloc-result-fn r)))) 4))

;; 5. seventeen live xmm values in an SSE function spill at xmm width (movdqu, 16-byte slots): no
;;    AVX-512 instruction may appear in a kernel that does not declare .simd avx512
(let* ([r (alloc (string-append "
.function big export (
  in: q.p
)
"
      (string-join (for/list ([i 17]) (format "  movdqu xmm.v~a, xmmword ptr [q.p + ~a]" i (* 16 i))) "\n")
      "\n"
      (string-join (for/list ([i 17]) (format "  movdqu xmmword ptr [q.p + ~a], xmm.v~a" (* 16 i) i)) "\n")
      "\n  ret\n.end"))]
       [text (emitted r)])
  (check-true (pair? (alloc-result-spills r)))
  (check-true (regexp-match? #rx"movdqu xmm[0-9]+, xmmword ptr \\[rsp" text))
  (check-false (regexp-match? #rx"zmm|vmovdqu" text)))

;; 6. loop liveness: a value defined before a loop and used after it stays allocated across the body
(let ([r (alloc "
.function l export (
  in: q.p, q.n
)
  movdqa xmm.acc, xmmword ptr [q.p]
  pxor xmm.zero, xmm.zero
top:
  movdqu xmm.x, xmmword ptr [q.p]
  paddd xmm.acc, xmm.x
  add q.p, 16
  sub q.n, 1
  jnz top
  paddd xmm.acc, xmm.zero
  movdqu xmmword ptr [q.p], xmm.acc
  ret
.end")])
  (check-not-equal? (mapping-ref r 'zero) (mapping-ref r 'x))
  (check-not-equal? (mapping-ref r 'acc) (mapping-ref r 'x)))

;; 7. width views select the form: a 32-bit vreg view must not match a 64-bit-only operand
(check-false (match-form 'movq (list '(vreg gpr a d) '(vreg xmm b xmm))))
(check-true (and (match-form 'movq (list '(vreg gpr a q) '(vreg xmm b xmm))) #t))

(displayln "alloc-tests: all checks passed")

;; 8. .simd avx512 widens the vector pool to 32; without it the same kernel is out of registers
(define (wide-kernel simd)
  (string-append "
.function w export (
  in: q.p
)
" (if simd "  .simd avx512\n" "")
    (string-join (for/list ([i 24]) (format "  vmovdqu64 zmm.v~a, zmmword ptr [q.p + ~a]" i (* 64 i))) "\n") "\n"
    (string-join (for/list ([i 24]) (format "  vmovdqu64 zmmword ptr [q.p + ~a], zmm.v~a" (* 64 i) i)) "\n")
    "\n  ret\n.end"))
;; without .simd avx512 the pool is xmm0-15: 24 zmm values spill (at zmm width); with it they fit
(check-true (pair? (alloc-result-spills (alloc (wide-kernel #f)))))
(let ([r (alloc (wide-kernel #t))])
  (check-true (null? (alloc-result-spills r)))
  (check-true (and (for/or ([m (alloc-result-mapping r)]) (memq (cdr m) '(xmm16 xmm17 xmm18 xmm19 xmm20 xmm21 xmm22 xmm23))) #t)))
(check-true (operands-need-evex? '((reg zmm16) (reg zmm1))))
(check-false (operands-need-evex? '((reg zmm15) (reg zmm1))))

(displayln "alloc-tests: simd checks passed")

;; 9. .frame N allocates stack scratch after the pushes and frees it before every ret; rsp stays
;;    16-byte aligned in the body (return address + pushes + frame)
(let* ([r (alloc "
.function fr export (
  in: q.p
)
  .frame 24
  mov q.x, qword ptr [q.p]
  mov qword ptr [rsp + 8], q.x
  mov q.y, qword ptr [rsp + 8]
  add q.y, qword ptr [rsp]
  mov qword ptr [q.p], q.y
  ret
.end")]
       [text (emitted r)])
  ;; no callee-saved pushes here: return address (8) + frame must be a multiple of 16 -> 24 rounds to 32, +8 = 40
  (check-true (regexp-match? #rx"sub     rsp, 40\n" text))
  (check-true (regexp-match? #rx"add     rsp, 40\n        ret" text)))
(displayln "alloc-tests: frame checks passed")

;; 10. .macro: parameter substitution, per-expansion labels (\@), nesting, and .for inside a body
(let* ([r (alloc "
.macro ADD3 d, a, b
  mov \\d, \\a
  add \\d, \\b
.endm
.macro CLAMP x
  test \\x, \\x
  jns ok\\@
  neg \\x
ok\\@:
.endm
.macro TWICE d, a, b
  ADD3(\\d, \\a, \\b)
  .for k, 0, 2
  CLAMP(\\d)
  .endfor
.endm
.function m export (
  in: q.a, q.b
  out: q.r
)
  TWICE(q.r, q.a, qword ptr [q.b + 8])
  ret
.end")]
       [body (filter instr? (fn-body (alloc-result-fn r)))])
  ;; mov, add, two CLAMP expansions of three instructions each, ret
  (check-equal? (length body) 9)
  (check-equal? (map instr-mnemonic body) '(mov add test jns neg test jns neg ret))
  (check-equal? (length (filter label? (fn-body (alloc-result-fn r)))) 2))
(check-exn #rx"expects 2 argument" (lambda () (alloc "
.macro P a, b
  mov \\a, \\b
.endm
.function e export (
  in: q.a
)
  P(q.a)
  ret
.end")))
(displayln "alloc-tests: macro checks passed")

;; 11. ${expr} is evaluated outside .for as well (macros with arithmetic on their arguments)
(let* ([r (alloc "
.macro LOADK d, i
  mov \\d, qword ptr [q.p + ${8 * (\\i + 1)}]
.endm
.function tl export (
  in: q.p
  out: q.r
)
  LOADK(q.r, 2)
  add q.r, ${1 << 4}
  ret
.end")]
       [text (emitted r)])
  (check-true (regexp-match? #rx"\\[rdi \\+ 24\\]" text))
  (check-true (regexp-match? #rx"add     rax, 0x10|add rax, 0x10" text)))
(displayln "alloc-tests: top-level expression checks passed")

;; 12. xor r, r is a definition, not a use: an out register zeroed at one exit is not live from entry
(let ([r (alloc "
.function zr export (
  in: q.p
  out: q.ret
)
  mov q.a, qword ptr [q.p]
  test q.a, q.a
  jz other
  xor d.ret, d.ret
  ret
other:
  mov d.ret, 2
  ret
.end")])
  ;; the result register is not live from entry, so the first value takes rax (first-fit)
  (check-equal? (mapping-ref r 'a) 'rax))
(displayln "alloc-tests: zeroing idiom checks passed")

;; 13. spilling: twenty simultaneously live GPR values allocate with frame slots (loads before
;;     uses, stores after definitions), and the frame is sized for them
(let* ([src (string-append "
.function spf export (
  in: q.p
)
" (string-join (for/list ([i 20]) (format "  mov q.v~a, qword ptr [q.p + ~a]" i (* 8 i))) "\n") "\n"
   (string-join (for/list ([i 20]) (format "  add q.v~a, q.v~a" (modulo (+ i 1) 20) i)) "\n") "\n"
   (string-join (for/list ([i 20]) (format "  mov qword ptr [q.p + ~a], q.v~a" (* 8 i) i)) "\n")
   "\n  ret\n.end")]
       [r (alloc src)]
       [text (emitted r)])
  (check-true (pair? (alloc-result-spills r)))
  (check-true (regexp-match? #rx"mov [a-z0-9]+, qword ptr \\[rsp \\+ [0-9]+\\]" text))
  (check-true (regexp-match? #rx"mov qword ptr \\[rsp \\+ [0-9]+\\], [a-z0-9]+" text))
  (check-true (regexp-match? #rx"sub     rsp, [0-9]+" text)))
;; vector spills use 64-byte slots with vmovdqu64 and leave the .frame area intact
(let* ([src (string-append "
.function spv export (
  in: q.p
)
  .frame 40
" (string-join (for/list ([i 18]) (format "  vmovdqu64 zmm.v~a, zmmword ptr [q.p + ~a]" i (* 64 i))) "\n") "\n"
   (string-join (for/list ([i 18]) (format "  vpaddq zmm.v~a, zmm.v~a, zmm.v~a" (modulo (+ i 1) 18) i (modulo (+ i 2) 18))) "\n") "\n"
   (string-join (for/list ([i 18]) (format "  vmovdqu64 zmmword ptr [q.p + ~a], zmm.v~a" (* 64 i) i)) "\n")
   "\n  ret\n.end")]
       [r (alloc src)]
       [text (emitted r)])
  (check-true (pair? (alloc-result-spills r)))
  ;; the spill base is the .frame size rounded up to 64, so every slot address is >= 64
  (check-true (regexp-match? #rx"vmovdqu64 zmm[0-9]+, zmmword ptr \\[rsp \\+ (6[4-9]|[7-9][0-9]|[1-9][0-9][0-9]+)\\]" text)))
(displayln "alloc-tests: spill checks passed")

;; 14. .call: arguments go to rdi/rsi (lea for a memory operand), a value live across the call
;;     lands in a callee-saved register, the frame keeps rsp 16-byte aligned, and the result is rax
(let* ([r (alloc "
.function clf export (
  in: q.p, q.n
  out: q.res
)
  mov q.keep, qword ptr [q.p]
  .call helper(q.n, qword ptr [q.p + 8])
  add q.keep, rax
  mov q.res, q.keep
  ret
.end")]
       [text (emitted r)])
  (check-not-false (memq (mapping-ref r 'keep) '(rbx rbp r12 r13 r14 r15)))
  ;; the address is taken into a temporary, then the arguments land in rdi/rsi
  (check-true (regexp-match? #rx"lea [a-z0-9]+, \\[rdi \\+ 8\\]" text))
  (check-true (regexp-match? #rx"mov rdi, rsi" text))
  (check-true (regexp-match? #rx"call    helper@PLT" text))
  ;; one callee-saved push leaves rsp 16-byte aligned at the call: no padding
  (check-true (regexp-match? #rx"push    rbx" text))
  (check-false (regexp-match? #rx"sub     rsp" text)))
(displayln "alloc-tests: call checks passed")

;; 15. def-use webs: a scratch name reused in two phases is two values. Here x0..x15 are live in
;;     phase A (with scratch t), all 32 state values are live in the middle, and y0..y15 in phase B
;;     (scratch t again): as one node t would interfere with all 32 state registers and spill.
(let* ([src (string-append "
.function webs export (
  in: q.p
)
  .simd avx512
" (string-join (for/list ([i 16]) (format "  vmovdqu64 zmm.x~a, zmmword ptr [q.p + ~a]" i (* 64 i))) "\n") "
  vpxorq zmm.t, zmm.x0, zmm.x1
  vpxorq zmm.x2, zmm.x2, zmm.t
" (string-join (for/list ([i 16]) (format "  vmovdqu64 zmm.y~a, zmmword ptr [q.p + ~a]" i (+ 1024 (* 64 i)))) "\n") "
" (string-join (for/list ([i 16]) (format "  vpxorq zmm.x~a, zmm.x~a, zmm.y~a" i i i)) "\n") "
" (string-join (for/list ([i 16]) (format "  vmovdqu64 zmmword ptr [q.p + ~a], zmm.x~a" (* 64 i) i)) "\n") "
  vpxorq zmm.t, zmm.y0, zmm.y1
  vpxorq zmm.y2, zmm.y2, zmm.t
" (string-join (for/list ([i 16]) (format "  vmovdqu64 zmmword ptr [q.p + ~a], zmm.y~a" (+ 1024 (* 64 i)) i)) "\n") "
  ret
.end")]
       [r (alloc src)])
  (check-true (null? (alloc-result-spills r)))
  ;; both webs are allocated; the second one carries a ~w suffix
  (check-not-false (assq 't (alloc-result-mapping r)))
  (check-not-false (assq 't~w1 (alloc-result-mapping r))))
(displayln "alloc-tests: def-use web checks passed")

;; A copy narrower than the registers it connects is not the identity on one physical register
;; and stays in the output. Each of these was coalesced and deleted.
;;   mov eax, eax clears bits 32-63 (the lea then reads the whole register)
(let ([r (alloc "
.function f export (
  in: q.p, q.t
  out: q.r
)
  mov q.b, qword ptr [q.p]
  mov d.a, d.b
  lea q.r, [q.t + q.a*4]
  ret
.end")])
  (check-true (regexp-match? #rx"mov e([a-z0-9]+), e" (emitted r)) (emitted r)))
;;   kmovb clears bits 8-63
(let ([r (alloc "
.function f export (
  in: q.p
  out: q.r
)
  kmovq k.b, qword ptr [q.p]
  kmovb k.a, k.b
  kmovq q.r, k.a
  ret
.end")])
  (check-true (regexp-match? #rx"kmovb k[1-7], k[1-7]" (emitted r)) (emitted r)))
;;   the VEX xmm move clears bits 128 and up (the store reads ymm)
(let ([r (alloc "
.function f export (
  in: q.p
)
  vmovdqu ymm.b, ymmword ptr [q.p]
  vmovdqa xmm.a, xmm.b
  vmovdqu ymmword ptr [q.p], ymm.a
  ret
.end")])
  (check-true (regexp-match? #rx"vmovdqa xmm[0-9]+, xmm[0-9]+" (emitted r)) (emitted r)))
;;   a 32-bit copy into a physical register: its upper half has readers not visible here.
;;   d.x arrives in rdx (third argument) with unspecified upper bits; mulx reads all of rdx
(let ([r (alloc "
.function f export (
  in: q.p, q.t, d.x
)
  mov edx, d.x
  mulx q.hi, q.lo, qword ptr [q.p]
  mov qword ptr [q.p], q.hi
  mov qword ptr [q.p + 8], q.lo
  ret
.end")])
  (check-equal? (mapping-ref r 'x) 'rdx)
  (check-true (regexp-match? #rx"mov edx, edx" (emitted r)) (emitted r)))
;; (control) copies as wide as both registers are ever used still coalesce: 32-bit values
;; only used through d views, whole xmm values, kmovq
(let ([r (alloc "
.function f export (
  in: q.p
)
  mov d.b, dword ptr [q.p]
  mov d.a, d.b
  add d.a, 1
  mov dword ptr [q.p], d.a
  movdqu xmm.u, xmmword ptr [q.p]
  movdqa xmm.v, xmm.u
  paddd xmm.v, xmm.v
  movdqu xmmword ptr [q.p], xmm.v
  kmovq k.m, qword ptr [q.p]
  kmovq k.n, k.m
  kmovq qword ptr [q.p], k.n
  ret
.end")])
  (check-equal? (mapping-ref r 'a) (mapping-ref r 'b))
  (check-equal? (mapping-ref r 'u) (mapping-ref r 'v))
  (check-equal? (mapping-ref r 'm) (mapping-ref r 'n))
  (check-false (regexp-match? #rx"mov e[a-z0-9]+, e|movdqa xmm[0-9]+, xmm|kmovq k[1-7], k[1-7]" (emitted r)) (emitted r)))
;;   a masked move is not a copy: with a and b in one register the zeroing write destroys b,
;;   which is stored afterwards
(let ([r (alloc "
.function f export (
  in: q.p
)
.simd avx512
  vmovdqu64 zmm.b, zmmword ptr [q.p]
  kmovq k.m, qword ptr [q.p + 64]
  vmovdqa64 zmm.a{k.m}{z}, zmm.b
  vmovdqu64 zmmword ptr [q.p], zmm.a
  vmovdqu64 zmmword ptr [q.p + 64], zmm.b
  ret
.end")])
  (check-not-equal? (mapping-ref r 'a) (mapping-ref r 'b)))
;;   a result declared through a narrower view (out: d.r) that cannot stay in rax is copied
;;   into rax before ret; it was taken for a parameter and copied from rax at entry instead,
;;   so the add never reached the returned value
(let* ([r (alloc "
.function f export (
  in: q.p
  out: d.r
)
  mov rax, qword ptr [q.p]
  mov d.r, eax
  mov qword ptr [q.p + 8], rax
  add d.r, 1
  ret
.end")]
       [text (emitted r)]
       [m (regexp-match #rx"add e([a-z0-9]+), (0x)?1\n[ \t]*mov rax, r([a-z0-9]+)\n[ \t]*ret" text)])
  (check-not-false m text)
  (check-false (regexp-match? #rx"mov r[a-z0-9]+, rax\n[ \t]*mov rax, qword" text) text))
;;   (control) a legacy SSE move into a physical xmm register still coalesces
(let ([r (alloc "
.function g export (
  in: q.p
)
  movdqa xmm.s1, xmmword ptr [q.p + 16]
  movdqa xmm.s0, xmmword ptr [q.p + 32]
  movdqa xmm0, xmm.s1
  sha256rnds2 xmm.s1, xmm.s0
  movdqu xmmword ptr [q.p], xmm.s1
  ret
.end")])
  (check-false (regexp-match? #rx"movdqa xmm[0-9]+, xmm[0-9]+" (emitted r)) (emitted r)))
(displayln "alloc-tests: narrow copy checks passed")

;; ---- writes through a 16- or 8-bit view keep the rest of the register
;; The destination of mov w.a, w.b (mov b.a, b.b, setcc b.a, xor w.a, w.a) still holds its old
;; bits 16-63 (8-63): when a wider view is read afterwards, the earlier value of a is live across
;; the narrow write and is the same web. As a plain definition the earlier mov q.a was a dead
;; web of its own, put in rax under the load of rax, and the store read upper bits of a
;; register nothing had written.
(define (narrow-kernel . writes)
  (format "
.function f export (
  in: q.p
)
  mov q.b, qword ptr [q.p + 8]
  mov q.a, qword ptr [q.p]
  mov rax, qword ptr [q.p + 16]
  cmp q.b, 1
~a
  mov qword ptr [q.p], q.a
  mov qword ptr [q.p + 8], q.b
  mov qword ptr [q.p + 16], rax
  ret
.end" (string-join (for/list ([w writes]) (string-append "  " w)) "\n")))
;; the register loaded from [p] is the one stored back, and it is neither rax (loaded in
;; between) nor the register of b (live to the end)
(define (check-kept-across r what)
  (define text (emitted r))
  (define m (regexp-match #rx"mov (r[a-z0-9]+), qword ptr \\[rdi\\]\n" text))
  (check-not-false m text)
  (when m
    (check-true (regexp-match? (regexp (format "mov qword ptr \\[rdi\\], ~a\n" (cadr m))) text) (string-append what "\n" text))
    (check-not-equal? (cadr m) "rax" what)
    (check-not-equal? (cadr m) (symbol->string (mapping-ref r 'b)) what)))
(for ([write '("mov w.a, w.b" "mov b.a, b.b" "setc b.a" "sete b.a" "xor w.a, w.a" "movzx w.a, b.b"
               "lea w.a, [q.b + 1]" "popcnt w.a, w.b" "imul w.a, w.b, 3" "mov w.a, 7")])
  (check-kept-across (alloc (narrow-kernel write)) write))
;;   an instruction that reads and writes a narrow view (add b.a, 1; xor w.a, w.b; cmovc; xchg;
;;   inc/neg/not/shl) does not end the demand for the upper bits either: a pure narrow write
;;   before it is still a use of the old value
(for ([writes '(("setc b.a" "add b.a, 1") ("mov w.a, w.b" "xor w.a, w.b") ("mov w.a, 7" "cmovc w.a, w.b")
                ("mov b.a, 7" "xchg b.a, b.b") ("mov w.a, w.b" "inc w.a") ("mov b.a, b.b" "neg b.a")
                ("mov w.a, w.b" "not w.a") ("mov b.a, b.b" "shl b.a, 1") ("mov w.a, w.b" "adc w.a, w.b")
                ("mov b.a, 1" "add w.a, 2" "sub b.a, 3"))])
  (check-kept-across (alloc (apply narrow-kernel writes)) (string-join writes "; ")))
;;   the same around a loop: the narrow read-modify-write in the body, the wide read after it
(check-kept-across (alloc "
.function f export (
  in: q.p
)
  mov q.b, qword ptr [q.p + 8]
  mov q.a, qword ptr [q.p]
  mov rax, qword ptr [q.p + 16]
  mov w.a, w.b
lp:
  add w.a, 1
  dec q.b
  jnz lp
  mov qword ptr [q.p], q.a
  mov qword ptr [q.p + 8], q.b
  mov qword ptr [q.p + 16], rax
  ret
.end") "loop")
;;   a kernel that fits the 15 GPRs exactly when the old value of a is dead under x (p, v0-v12
;;   and x are live together) and needs a spill when it is live there. The "no spill" checks
;;   below assert the precision of the analysis (it does not keep a dead value alive), not the
;;   correctness of the output: an allocator that spilled there would still be right.
(define (tight-kernel write read)
  (define vs (for/list ([i 13]) (format "v~a" i)))
  (string-append "
.function f export (
  in: q.p
)
  mov q.a, qword ptr [q.p]
  mov qword ptr [q.p + 8], q.a
"
   (apply string-append (for/list ([v vs] [i (in-naturals)]) (format "  mov q.~a, qword ptr [q.p + ~a]\n" v (* 8 (+ 2 i)))))
   "  mov q.x, qword ptr [q.p + 128]
  add q.x, 1
  mov qword ptr [q.p + 128], q.x
  cmp q.v0, 1
  " write "\n  " read "\n"
   (apply string-append (for/list ([v vs] [i (in-naturals)]) (format "  mov qword ptr [q.p + ~a], q.~a\n" (* 8 (+ 2 i)) v)))
   "  ret
.end"))
;;   a 32-bit write clears bits 32-63: a plain definition, the old value is dead before it; so
;;   is a narrow write when nothing reads above it afterwards
(for ([c '(("mov d.a, d.v0" "mov qword ptr [q.p], q.a") ("movzx d.a, b.v0" "mov qword ptr [q.p], q.a")
           ("mov q.a, q.v0" "mov qword ptr [q.p], q.a")
           ("setc b.a" "mov byte ptr [q.p], b.a") ("mov w.a, w.v0" "mov word ptr [q.p], w.a")
           ("mov w.a, w.v0" "add w.a, 1") ("mov b.a, b.v0" "cmp b.a, 1"))])
  (check-true (null? (alloc-result-spills (alloc (apply tight-kernel c)))) (car c)))
;;   with a wider read after the narrow write the old value is live under x: one value too many
(for ([c '(("mov w.a, w.v0" "mov qword ptr [q.p], q.a") ("setc b.a" "mov word ptr [q.p], w.a")
           ("mov b.a, b.v0" "mov dword ptr [q.p], d.a"))])
  (check-true (pair? (alloc-result-spills (alloc (apply tight-kernel c)))) (car c)))
;;   the result is read at ret through its declared view: out: q.r reads the bits setc b.r kept,
;;   so rax is not free for t before the setc
(let ([r (alloc "
.function f export (
  in: q.p
  out: q.r
)
  mov q.t, qword ptr [q.p]
  add q.t, 1
  mov qword ptr [q.p], q.t
  setc b.r
  ret
.end")])
  (check-not-equal? (mapping-ref r 't) 'rax))
;;   physical registers: mov ax, … / setz al / in al, dx keep the rest of rax, cwd keeps the
;;   rest of rdx. t is dead before the narrow write, yet may not take the register in between.
(define (busy-loads busy)
  (string-join (for/list ([b busy] [i (in-naturals)]) (format "  mov ~a, qword ptr [q.p + ~a]" b (* 8 (+ 4 i)))) "\n"))
(define (busy-stores busy)
  (string-join (for/list ([b busy] [i (in-naturals)]) (format "  mov qword ptr [q.p + ~a], ~a" (* 8 (+ 4 i)) b)) "\n"))
(define (phys-narrow-kernel reg busy . writes)
  (format "
.function f export (
  in: q.p
)
  mov ~a, qword ptr [q.p]
~a
  mov q.t, qword ptr [q.p + 8]
  mov q.u, qword ptr [q.p + 16]
  add q.t, 1
  mov qword ptr [q.p + 8], q.t
~a
  mov qword ptr [q.p], ~a
  mov qword ptr [q.p + 16], q.u
~a
  ret
.end" reg (busy-loads busy) (string-join (for/list ([w writes]) (string-append "  " w)) "\n") reg (busy-stores busy)))
(for ([c '((rax () "mov ax, w.u") (rax () "mov al, b.u") (rax () "setz al") (rax () "in al, dx")
           (rax () "xor ax, ax") (rcx (rax) "mov cx, w.u") (rdx (rax rcx) "cwd")
           ;; narrow read-modify-writes after the pure write
           (rax () "mov al, 1" "add al, 2") (rax () "mov ax, 7" "add ah, 1") (rax () "mov ax, w.u" "xchg al, ah")
           (rax () "setz al" "not al") (rcx (rax) "mov cl, b.u" "shl cx, 1"))])
  (define r (alloc (apply phys-narrow-kernel c)))
  (define what (string-join (cddr c) "; "))
  (check-not-equal? (mapping-ref r 't) (car c) what)
  (check-not-equal? (mapping-ref r 'u) (car c) what))
;;   a spilled value: the temporary is loaded from the slot before the narrow write and stored
;;   back to the same slot after it
(define (word-name r64)
  (cond [(assoc r64 '(("rax" . "ax") ("rcx" . "cx") ("rdx" . "dx") ("rbx" . "bx") ("rsi" . "si") ("rdi" . "di") ("rbp" . "bp"))) => cdr]
        [else (string-append r64 "w")]))
(let* ([names (for/list ([i 16]) (format "v~a" i))]
       [r (alloc (string-append "
.function f export (
  in: q.p
)
  mov q.s, qword ptr [q.p]
"
                  (apply string-append (for/list ([v names] [i (in-naturals)]) (format "  mov q.~a, qword ptr [q.p + ~a]\n" v (* 8 (add1 i)))))
                  "  mov w.s, w.v0\n"
                  (apply string-append (for/list ([v names] [i (in-naturals)]) (format "  mov qword ptr [q.p + ~a], q.~a\n" (* 8 (add1 i)) v)))
                  "  mov qword ptr [q.p], q.s
  ret
.end"))]
       [text (emitted r)]
       [slot (assq 's (alloc-result-spills r))]
       ;; load, 16-bit write, store: one temporary, one slot
       [m (regexp-match #px"mov (r[a-z0-9]+), (qword ptr \\[rsp[^\n]*\\])\n[ \t]*mov ([a-z0-9]+), [a-z0-9]+\n[ \t]*mov (qword ptr \\[rsp[^\n]*\\]), (r[a-z0-9]+)\n" text)])
  (check-not-false slot text)
  (check-not-false m text)
  (when m
    (match-define (list _ load-reg load-slot written store-slot store-reg) m)
    (check-equal? load-reg store-reg text)
    (check-equal? load-slot store-slot text)
    (check-equal? written (word-name load-reg) text)))
(displayln "alloc-tests: narrow write checks passed")

;; ---- ah ch dh bh are bits 8-15 of rax rcx rdx rbx
;; Their numbers in the register table (4-7) are encoding numbers; taken as register numbers
;; they made ah part of rsp (never recorded), ch of rbp, dh of rsi, bh of rdi.
(define high-regs '((ah rax ()) (ch rcx (rax)) (dh rdx (rax rcx)) (bh rbx (rax rcx rdx rsi r8 r9 r10 r11))))
;; a write defines the register: t is live across it and may not sit there (the registers ahead
;; of it in the pool are occupied, so it would)
(for ([h high-regs])
  (match-define (list high base busy) h)
  (define r (alloc (format "
.function f export (
  in: q.p
)
~a
  mov q.t, qword ptr [q.p]
  mov ~a, 1
  mov byte ptr [q.p + 8], ~a
  mov qword ptr [q.p], q.t
~a
  ret
.end" (busy-loads busy) high high (busy-stores busy))))
  (check-not-equal? (mapping-ref r 't) base (symbol->string high)))
;; a read uses the register: its value is live up to the read, t may not take it in between
(for ([h high-regs])
  (match-define (list high base busy) h)
  (define r (alloc (format "
.function f export (
  in: q.p
)
~a
  mov ~a, qword ptr [q.p]
  mov q.t, qword ptr [q.p + 8]
  add q.t, 1
  mov qword ptr [q.p + 8], q.t
  mov byte ptr [q.p + 16], ~a
~a
  ret
.end" (busy-loads busy) base high (busy-stores busy))))
  (check-not-equal? (mapping-ref r 't) base (symbol->string high)))
;; (control) a write keeps the rest of the register: the value loaded before it is still read
;; after it (held before too, when the write was not recorded at all)
(for ([h high-regs])
  (match-define (list high base busy) h)
  (define r (alloc (format "
.function f export (
  in: q.p
)
~a
  mov ~a, qword ptr [q.p]
  mov q.t, qword ptr [q.p + 8]
  add q.t, 1
  mov qword ptr [q.p + 8], q.t
  mov ~a, 1
  mov qword ptr [q.p], ~a
~a
  ret
.end" (busy-loads busy) base high base (busy-stores busy))))
  (check-not-equal? (mapping-ref r 't) base (symbol->string high)))
;; al and ah are different parts of one register: xor al, ah / sub al, ah are not the zeroing
;; idiom (they read rax, so t may not take it before them), and nothing between the two parts
;; is a removable self-copy
(for ([line '("xor al, ah" "sub al, ah" "xor ah, al" "mov al, ah" "mov ah, al" "xchg al, ah" "cmp al, ah" "test ah, al")])
  (define r (alloc (format "
.function f export (
  in: q.p
)
  mov rax, qword ptr [q.p]
  mov q.t, qword ptr [q.p + 8]
  add q.t, 1
  mov qword ptr [q.p + 8], q.t
  ~a
  mov byte ptr [q.p + 16], al
  ret
.end" line)))
  (check-not-equal? (mapping-ref r 't) 'rax line)
  (check-true (regexp-match? (regexp (string-append "\n[ \t]*" (regexp-quote line) "\n")) (emitted r)) line))
;; callee-saved registers follow the real base: bh is rbx (saved), ch is not rbp
(let ([text (emitted (alloc "
.function f export (
  in: q.p
)
  mov bh, byte ptr [q.p]
  mov ch, bh
  mov byte ptr [q.p], ch
  ret
.end"))])
  (check-true (regexp-match? #rx"push[ \t]+rbx" text) text)
  (check-false (regexp-match? #rx"push[ \t]+rbp" text) text))
;; no REX prefix next to ah ch dh bh: a virtual register in the same instruction stays out of
;; r8-r15 and, as a byte operand, out of rsi rdi rbp (sil dil bpl); a parameter that arrives
;; there is copied out at entry
(let ([text (emitted (alloc "
.function f export (
  in: q.p, q.x
)
  mov ah, b.x
  mov byte ptr [q.p], ah
  ret
.end"))])
  (check-true (regexp-match? #rx"mov ah, [abcd]l\n" text) text))
;; (an address register too: copied from r8 it would be coalesced into r8)
(let ([r (alloc "
.function f export (
  in: q.p
)
  mov r8, qword ptr [q.p]
  mov q.x, r8
  mov byte ptr [q.x], dh
  ret
.end")])
  (check-false (regexp-match? #rx"^r[0-9]" (symbol->string (mapping-ref r 'x))) (emitted r)))
;; what cannot be encoded is an error, not output for the assembler to reject
(for ([line '("mov ah, r8b" "mov sil, ah" "movzx rax, ah" "mov byte ptr [r9], ch" "movzx q.t, bh")])
  (check-exn #rx"cannot be encoded together with [abcd]h"
             (lambda () (alloc (format "
.function f export (
  in: q.p
)
  xor eax, eax
  xor ebx, ebx
  ~a
  ret
.end" line)))
             line))
(displayln "alloc-tests: high-byte register checks passed")

;; ---- an in/out parameter that cannot stay in its ABI register
;; It would have to be copied out at entry and back before every ret. Only the copy out was
;; made, so the caller got the register unchanged: refused instead, whether the conflict is a
;; redefinition of the register or its exclusion next to ah ch dh bh.
(for ([body '("  mov rsi, qword ptr [q.p]\n  add q.x, rsi"
              "  mov ah, b.x\n  mov byte ptr [q.p], ah\n  add q.x, 1")])
  (check-exn #rx"inout register x cannot stay in rsi"
             (lambda () (alloc (format "
.function f export (
  in: q.p
  inout: q.x
)
~a
  ret
.end" body)))
             body))
;;   (control) an in/out parameter that stays in its register is updated in place
(let ([text (emitted (alloc "
.function f export (
  in: q.p
  inout: q.x
)
  add q.x, qword ptr [q.p]
  ret
.end"))])
  (check-true (regexp-match? #rx"add rsi, qword ptr \\[rdi\\]\n[ \t]*ret" text) text))
(displayln "alloc-tests: inout checks passed")

;; ---- registers an instruction touches without naming them
;; mul/div/imul use rdx:rax at the operand size, the string instructions rsi rdi (and rcx under
;; rep), loop and jrcxz rcx, cmpxchg rax. v0-v7 are loaded after `before` and stored after
;; `after`, so they are live across `instr` and may sit in none of `regs`.
(define (across-kernel before instr after)
  (define vs (for/list ([i 8]) (format "v~a" i)))
  (string-append "
.function f export (
  in: q.p
)
" before "\n"
   (apply string-append (for/list ([v vs] [i (in-naturals)]) (format "  mov q.~a, qword ptr [q.p + ~a]\n" v (* 8 i))))
   instr "\n" after "\n"
   (apply string-append (for/list ([v vs] [i (in-naturals)]) (format "  mov qword ptr [q.p + ~a], q.~a\n" (* 8 i) v)))
   "  ret
.end"))
(define (check-across before instr after regs)
  (define r (alloc (across-kernel before instr after)))
  (for ([i 8])
    (define v (string->symbol (format "v~a" i)))
    (check-false (memq (mapping-ref r v) regs) (format "~a: ~a=~a" instr v (mapping-ref r v))))
  r)
(define (check-across! . args) (void (apply check-across args)))
(define load-x "  mov q.x, qword ptr [q.p + 200]\n  or q.x, 1")
(define load-ax "  mov rax, qword ptr [q.p + 208]")
(define store-ax "  mov qword ptr [q.p + 208], rax")
;; mul, one-operand imul: rdx is written at 64, 32 and 16 bits (the 16-bit form keeps the rest of rdx)
(for ([instr '("mul q.x" "mul d.x" "mul w.x" "imul q.x" "imul d.x" "imul w.x"
               "mul qword ptr [q.p + 216]" "mul dword ptr [q.p + 216]" "imul word ptr [q.p + 216]")])
  (check-across! (string-append load-x "\n" load-ax) (string-append "  " instr) store-ax '(rax rdx)))
;;   (control) the 8-bit forms use ax only, which the table names as a fixed register
(check-across! (string-append load-x "\n" load-ax) "  mul b.x" store-ax '(rax))
;; div, idiv read rdx:rax: a value defined between the setup of rdx and the division may not
;; take rdx (nor rax), and the divisor is in neither
(for ([c '(("  xor edx, edx" "div q.x") ("  xor edx, edx" "div d.x") ("  xor dx, dx" "div w.x")
           ("  cqo" "idiv q.x") ("  cdq" "idiv d.x") ("  cwd" "idiv w.x"))])
  (define r (check-across (string-append load-x "\n" load-ax "\n" (car c)) (string-append "  " (cadr c)) store-ax '(rax rdx)))
  (check-false (memq (mapping-ref r 'x) '(rax rdx)) (cadr c)))
;; string instructions: rsi rdi, under rep also rcx; p arrives in rdi and has to leave it
(for ([c '(("  lea rsi, [q.p + 64]\n  lea rdi, [q.p + 128]" "movsb" (rsi rdi))
           ("  lea rsi, [q.p + 64]\n  lea rdi, [q.p + 128]\n  mov ecx, 4" "rep movsb" (rsi rdi rcx))
           ("  lea rdi, [q.p + 128]\n  mov ecx, 4\n  mov eax, 7" "rep stosb" (rdi rcx rax))
           ("  lea rsi, [q.p + 64]" "lodsb" (rsi)))])
  (define r (check-across (car c) (string-append "  " (cadr c)) "" (caddr c)))
  (check-false (memq (mapping-ref r 'p) (caddr c)) (cadr c))
  (check-true (regexp-match? (regexp (string-append "\n[ \t]*" (cadr c) "\n")) (emitted r)) (cadr c)))
;; cmpxchg compares with rax and may write it; jrcxz reads rcx; loop reads and writes it and is a jump
(check-across! load-ax "  cmpxchg qword ptr [q.p + 216], q.v0" "" '(rax))
(check-across! "  mov rcx, qword ptr [q.p + 208]" "  jrcxz done\n  add q.v0, 1\ndone:" "" '(rcx))
(check-across! "  mov ecx, 3" "again:\n  add q.v0, 1\n  loop again" "" '(rcx))
;;   (control) a shift count in cl is an explicit operand
(check-across! "  mov ecx, 3" "  shl q.v0, cl" "" '(rcx))
;; xlat reads rbx as the table base
(check-across! "  mov rbx, qword ptr [q.p + 208]\n  mov eax, 3" "  xlat" "  mov byte ptr [q.p + 216], al" '(rbx rax))
;; a callee-saved register written only implicitly is saved: cpuid writes rbx
(let ([text (emitted (alloc "
.function f export (
  in: q.p
)
  xor eax, eax
  xor ecx, ecx
  cpuid
  mov dword ptr [q.p], eax
  ret
.end"))])
  (check-true (regexp-match? #rx"push[ \t]+rbx" text) text))
;; an implicit register the specification cannot resolve is an error naming the lookup, never an
;; omission (xstore: the table gives OrAX/OrDX/OrCX and no operand to take the size from);
;; so is a memory operand without a size keyword where the size decides the registers
(check-exn #rx"xstore: implicit register Or[A-D]X: the operand size cannot be told"
           (lambda () (alloc "
.function f export (
  in: q.p
)
  xstore
  ret
.end")))
(displayln "alloc-tests: implicit register checks passed")

;; ---- a result that cannot stay in rax and is then spilled
;; r is live across the explicit use of rax, so it is copied into rax before ret; with fifteen
;; more values live it is the one to spill. The ret used to read r itself, a use no rewriting
;; reached: the spill loop never settled.
(define (out-pressure-kernel n)
  (define vs (for/list ([i n]) (format "v~a" i)))
  (string-append "
.function f export (
  in: q.p
  out: q.r
)
  mov q.r, qword ptr [q.p + 240]
"
   (apply string-append (for/list ([v vs] [i (in-naturals)]) (format "  mov q.~a, qword ptr [q.p + ~a]\n" v (* 8 i))))
   "  mov rax, qword ptr [q.p + 200]\n"
   (apply string-append (for/list ([v vs]) (format "  add q.~a, rax\n" v)))
   "  mov qword ptr [q.p + 200], rax\n"
   (apply string-append (for/list ([v vs] [i (in-naturals)]) (format "  mov qword ptr [q.p + ~a], q.~a\n" (* 8 i) v)))
   "  ret
.end"))
(let* ([r (alloc (out-pressure-kernel 15))]
       [text (emitted r)])
  (check-true (pair? (alloc-result-spills r)))
  ;; whatever was spilled, rax is loaded with the result last, right before the epilogue
  (check-true (regexp-match? #rx"mov rax, [^\n]*\n([ \t]*(add[ \t]+rsp|pop)[^\n]*\n)*[ \t]*ret" text) text))
;; the number of spill rounds follows from the function, it is not capped: 130 values live at once
(let* ([vs (for/list ([i 130]) (format "v~a" i))]
       [r (alloc (string-append "
.function f export (
  in: q.p
)
"
                  (apply string-append (for/list ([v vs] [i (in-naturals)]) (format "  mov q.~a, qword ptr [q.p + ~a]\n" v (* 8 i))))
                  (apply string-append (for/list ([v vs] [i (in-naturals)]) (format "  mov qword ptr [q.p + ~a], q.~a\n" (* 8 (+ i 1)) v)))
                  "  ret
.end"))])
  (check-true (>= (length (alloc-result-spills r)) 115)))
;; a coalesced class led by a spill temporary still offers its original member for spilling:
;; this function (from the random differential run) left a call-argument temporary without a
;; register and nothing to spill
(check-not-exn (lambda () (alloc "
.function f export (
  in: q.p
)
  mov q.v1, qword ptr [q.p + 8]
  mov q.v2, qword ptr [q.p + 16]
  mov rbx, qword ptr [q.p + 248]
  cmp rbx, q.v2
  cmovc q.v1, rbx
  mov bh, b.v1
  xor w.v1, w.v1
  xchg b.v2, b.v1
  mov dl, bh
  .call hg(q.v1, q.v3)
  mov q.v0, rax
  and w.v0, 5
  or q.v2, qword ptr [q.p + 176]
  cmp bl, b.v4
  adc b.v2, b.v2
  mov edx, dword ptr [q.p + 144]
  cmp bx, bx
  sbb w.v1, bx
  mov dword ptr [q.p + 200], d.v2
  cdq
  sub bl, 89
  imul d.v0, edx
  sub w.v0, bx
  or b.v0, b.v0
  mov d.v3, ebx
  mov q.v2, 52
  cmp w.v1, w.v0
  adc bx, w.v2
  or d.v1, 31
  mov ax, dx
  sub w.v2, word ptr [q.p + 136]
  cmp q.v3, q.v1
  adc q.v3, rax
  xor dl, byte ptr [q.p + 66]
  and rdx, qword ptr [q.p + 136]
  mov rbx, qword ptr [q.p + 104]
  movsx rbx, b.v2
  sub dx, w.v0
  .call hg(q.v1, q.v0)
  mov q.v1, rax
  add d.v1, d.v0
  cmp q.v0, q.v1
  setnc ah
  cmp eax, d.v1
  setz b.v4
  mov word ptr [q.p + 54], w.v2
  mov dword ptr [q.p + 8], d.v1
  mov qword ptr [q.p + 16], q.v2
  mov qword ptr [q.p + 32], q.v4
  mov dword ptr [q.p + 224], eax
  mov word ptr [q.p + 248], bx
  ret
.end")))
;; no register left for a value because of ah ch dh bh, not for lack of registers: the error
;; names the instruction and the constraint
(check-exn #rx"sub b.t, ah: t(~w[0-9]+)? is named next to ah, which excludes a REX prefix"
           (lambda () (alloc "
.function f export (
  in: q.p
)
  mov rax, qword ptr [q.p]
  mov rbx, qword ptr [q.p + 8]
  mov rcx, qword ptr [q.p + 16]
  mov rdx, qword ptr [q.p + 24]
  mov q.t, qword ptr [q.p + 32]
  sub b.t, ah
  mov qword ptr [q.p + 32], q.t
  mov qword ptr [q.p], rax
  mov qword ptr [q.p + 8], rbx
  mov qword ptr [q.p + 16], rcx
  mov qword ptr [q.p + 24], rdx
  ret
.end")))
(displayln "alloc-tests: spill selection checks passed")

;; ---- control flow the allocator cannot follow is refused
(for ([c '(("jmp rax" #rx"jmp rax: indirect jumps are not supported")
           ("jmp qword ptr [q.p]" #rx"indirect jumps are not supported")
           ("call rax" #rx"call rax: indirect calls are not supported")
           ("call qword ptr [q.p]" #rx"indirect calls are not supported")
           ("jmp elsewhere" #rx"elsewhere is not a label of the function")
           ("jnz elsewhere" #rx"elsewhere is not a label of the function")
           ("syscall" #rx"syscall: the registers this instruction passes and clobbers are not modelled")
           ("xbegin there" #rx"this branch instruction is not modelled"))])
  (check-exn (cadr c)
             (lambda () (alloc (format "
.function f export (
  in: q.p
)
  mov q.t, qword ptr [q.p]
  ~a
there:
  mov qword ptr [q.p], q.t
  ret
.end" (car c))))
             (car c)))
;;   (control) a direct jump: a value live at the target is live across the jump
(let ([r (alloc "
.function f export (
  in: q.p
)
  mov q.t, qword ptr [q.p]
  jmp over
  mov rax, qword ptr [q.p + 8]
  mov qword ptr [q.p + 8], rax
over:
  mov rcx, qword ptr [q.p + 16]
  mov qword ptr [q.p], q.t
  mov qword ptr [q.p + 16], rcx
  ret
.end")])
  (check-not-equal? (mapping-ref r 't) 'rcx))
(displayln "alloc-tests: control flow checks passed")

;; ---- a body that moves rsp
;; Spill slots are addressed from rsp, so between a push and its pop every slot is 8 further
;; away. The kernel keeps 16 values live (one more than there are registers) and touches each
;; of them before, inside and after the region `open` ... `close`.
(define (stack-kernel open close)
  (define vs (for/list ([i 16]) (format "v~a" i)))
  (define (each fmt) (apply string-append (for/list ([v vs] [i (in-naturals)]) (format fmt v (* 8 i)))))
  (string-append "
.function f export (
  in: q.p
)
"
   (apply string-append (for/list ([v vs] [i (in-naturals)]) (format "  mov q.~a, qword ptr [q.p + ~a]\n" v (* 8 i))))
   (apply string-append (for/list ([v vs]) (format "  add q.~a, 1\n" v)))
   open "\n"
   (apply string-append (for/list ([v vs]) (format "  add q.~a, 2\n" v)))
   close "\n"
   (apply string-append (for/list ([v vs] [i (in-naturals)]) (format "  mov qword ptr [q.p + ~a], q.~a\n" (* 8 i) v)))
   "  ret
.end"))
;; rsp offsets of the slot accesses on the given lines
(define (slot-offsets lines)
  (remove-duplicates
   (for*/list ([l lines] [m (in-value (regexp-match #rx"\\[rsp(?: \\+ ([0-9]+))?\\]" l))] #:when m)
     (if (cadr m) (string->number (cadr m)) 0))))
(define (check-stack-region open close first-rx last-rx depth)
  (define r (alloc (stack-kernel open close)))
  (define lines (regexp-split #rx"\n" (emitted r)))
  (define a (for/first ([l lines] [i (in-naturals)] #:when (regexp-match? first-rx l)) i))
  (define b (for/last ([l lines] [i (in-naturals)] #:when (regexp-match? last-rx l)) i))
  (check-true (pair? (alloc-result-spills r)) open)
  (check-true (and a b (< a b)) open)
  (when (and a b (< a b))
    (define outside (slot-offsets (append (take lines a) (drop lines (add1 b)))))
    (define inside (slot-offsets (take (drop lines (add1 a)) (- b a 1))))
    (check-true (pair? inside) open)
    ;; the same slots, seen from an rsp that is `depth` bytes lower
    (for ([o inside])
      (check-true (and (>= o depth) (memv (- o depth) outside) #t) (format "~a: [rsp + ~a] inside" open o)))))
(check-stack-region "  push rax" "  pop rax" #rx"^[ \t]*push rax" #rx"^[ \t]*pop rax" 8)
(check-stack-region "  push rax\n  push rcx" "  pop rcx\n  pop rax" #rx"^[ \t]*push rcx" #rx"^[ \t]*pop rcx" 16)
(check-stack-region "  sub rsp, 32" "  add rsp, 32" #rx"^[ \t]*sub rsp, (32|0x20)$" #rx"^[ \t]*add rsp, (32|0x20)$" 32)
(check-stack-region "  pushfq" "  popfq" #rx"^[ \t]*pushfq" #rx"^[ \t]*popfq" 8)
;; a spilled value that is itself pushed and popped: read from its slot before the push, written
;; back after the pop, both at depth 0 (every value is touched outside the region only)
(check-not-exn (lambda () (alloc (stack-kernel "  push q.v0\n  push q.v1" "  pop q.v1\n  pop q.v0"))))
;; what the allocator cannot follow is refused, naming the instruction
(for ([c '(("  push rax\n  ret" #rx"ret: rsp is 8 bytes below its value at entry")
           ("  cmp q.p, 0\n  jz skip\n  push rax\nskip:\n  pop rax" #rx"skip: rsp is [0-9]+ bytes below its value at entry on one path to here and [0-9]+ on another")
           ("again:\n  push rax\n  dec q.p\n  jnz again" #rx"rsp is 8 bytes below its value at entry")
           ("  mov rsp, rax" #rx"mov rsp, rax: changes rsp in a way the allocator does not follow")
           ("  and rsp, -64" #rx"and rsp, -64: changes rsp")
           ("  sub rsp, rax" #rx"sub rsp, rax: changes rsp")
           ("  xchg rsp, rax" #rx"xchg rsp, rax: changes rsp")
           ("  leave" #rx"leave: changes rsp")
           ("  push ax\n  pop ax" #rx"push ax: only 64-bit push and pop are supported")
           ("  pop rax" #rx"pop rax: moves rsp above its value at entry")
           ("  ret 8" #rx"ret 8: ret with an operand is not supported")
           ("  push rax\n  mov rcx, qword ptr [rsp]\n  pop rax" #rx"mov rcx, qword ptr \\[rsp\\]: names rsp while rsp is 8 bytes below")
           ("  push rax\n  .call g(q.p)\n  pop rax" #rx"rsp is 8 bytes below its value at entry at this call"))])
  (check-exn (cadr c)
             (lambda () (alloc (format "
.function f export (
  in: q.p
)
~a
  ret
.end" (car c))))
             (car c)))
;;   (control) at depth 0 the body may name rsp: the .frame area
(check-not-exn (lambda () (alloc "
.function f export (
  in: q.p
)
  .frame 16
  mov rax, qword ptr [q.p]
  mov qword ptr [rsp + 8], rax
  push rax
  pop rcx
  mov rax, qword ptr [rsp + 8]
  mov qword ptr [q.p], rax
  ret
.end")))
(displayln "alloc-tests: rsp displacement checks passed")

;; ---- the signature
;; the calling convention has two integer result registers; a third out: has no location
(check-exn #rx"more than 2 register results"
           (lambda () (alloc "
.function f export (
  in: q.p
  out: q.r, q.s, q.t
)
  mov q.r, qword ptr [q.p]
  mov q.s, qword ptr [q.p + 8]
  ret
.end")))
(for ([sig '("  inout: q.x\n  out: q.x" "  in: q.p, q.x\n  inout: q.x" "  in: q.p, q.x, q.x")])
  (check-exn #rx"x appears more than once in the signature"
             (lambda () (alloc (format "
.function f export (
~a
)
  add q.x, 1
  ret
.end" sig)))
             sig))
(displayln "alloc-tests: signature checks passed")

;; ---- instructions that change registers the table has no operand for
;; vzeroall clears every vector register: a value live across it is in none of them
(let ([r (alloc "
.function f export (
  in: q.p
)
  vmovdqu ymm.a, ymmword ptr [q.p]
  vzeroall
  vmovdqu ymmword ptr [q.p + 32], ymm.a
  ret
.end")])
  (check-equal? (map car (alloc-result-spills r)) '(a)))
;; vzeroupper clears the bits above 127: a 256-bit value does not survive in a register
(let ([r (alloc "
.function f export (
  in: q.p
)
  vmovdqu ymm.a, ymmword ptr [q.p]
  vzeroupper
  vmovdqu ymmword ptr [q.p + 32], ymm.a
  ret
.end")])
  (check-equal? (map car (alloc-result-spills r)) '(a)))
;;   (control) a function of 128-bit values loses nothing to vzeroupper
(let ([r (alloc "
.function f export (
  in: q.p
)
  vmovdqu xmm.a, xmmword ptr [q.p]
  vzeroupper
  vmovdqu xmmword ptr [q.p + 32], xmm.a
  ret
.end")])
  (check-equal? (alloc-result-spills r) '()))
;; state save/restore, x87 and system instructions are refused
(for ([i '("fxrstor [q.p]" "fxsave [q.p]" "xrstor [q.p]" "xsave [q.p]" "xsaveopt [q.p]" "fninit"
           "fld qword ptr [q.p]" "fldenv [q.p]" "hlt" "wrmsr" "xend")])
  (check-exn #rx"changes or depends on machine state the allocator does not model"
             (lambda () (alloc (format "
.function f export (
  in: q.p
)
  movdqu xmm.a, xmmword ptr [q.p]
  ~a
  movdqu xmmword ptr [q.p + 32], xmm.a
  ret
.end" i)))
             i))
;;   (control) instructions of those groups that touch no allocatable register beyond the table
(for ([i '("emms" "ldmxcsr dword ptr [q.p]" "rdtsc" "int3" "endbr64")])
  (check-not-exn (lambda () (alloc (format "
.function f export (
  in: q.p
)
  ~a
  ret
.end" i)))
                 i))
(displayln "alloc-tests: unlisted state checks passed")

;; ---- memory operands without a size keyword
;; where neither the mnemonic nor a register settles the size, the forms differ in what they
;; read and write (mul [p]: al or rax), so the operand is refused instead of taken as a byte
(for ([i '("mul [q.p]" "div [q.p]" "inc [q.p]" "neg [q.p]" "not [q.p]" "shl [q.p], 1" "shl [q.p], cl"
           "add [q.p], 1" "cmp [q.p], 1" "mov [q.p], 1" "bt [q.p], 3" "movzx eax, [q.p]" "movsx rax, [q.p]")])
  (check-exn #rx"the size of the memory operand is ambiguous"
             (lambda () (alloc (format "
.function f export (
  in: q.p
)
  mov rax, 1
  ~a
  ret
.end" i)))
             i))
;;   (control) a register operand, or 64-bit mode for push and pop, settles it
(for ([i '("add [q.p], rax" "mov [q.p], eax" "mov al, [q.p]" "lea rax, [q.p]" "push [q.p]\n  pop [q.p]" "movsxd rax, [q.p]")])
  (check-not-exn (lambda () (alloc (format "
.function f export (
  in: q.p
)
  mov rax, 1
  ~a
  ret
.end" i)))
                 i))
(displayln "alloc-tests: operand size checks passed")

;; ---- a call the body writes itself
;; `call NAME` says nothing about its arguments: whatever the body put into the argument
;; registers has to be there at the call (it used to count as a call without arguments, and
;; the registers were handed to the next value)
(let* ([ws (for/list ([i 13]) (format "w~a" i))]
       [r (alloc (string-append "
.function f export (
  in: q.p
)
"
                  (apply string-append (for/list ([w ws] [i (in-naturals)]) (format "  mov q.~a, qword ptr [q.p + ~a]\n" w (* 8 i))))
                  "  mov q.a, qword ptr [q.p + 200]
  mov rdi, q.a
  mov q.b, qword ptr [q.p + 208]
  mov rsi, q.b
  mov q.n, qword ptr [q.p + 216]
"
                  (apply string-append (for/list ([w ws]) (format "  add q.~a, q.n\n" w)))
                  (apply string-append (for/list ([w ws] [i (in-naturals)]) (format "  mov qword ptr [q.p + ~a], q.~a\n" (* 8 i) w)))
                  "  call hg
  mov qword ptr [q.p + 224], rax
  ret
.end"))]
       [text (emitted r)]
       ;; from the body's write of rsi (the load of b, or a copy right after it) up to the call
       [m (regexp-match #rx"\\+ 208\\]\n(?:[ \t]*mov rsi, [a-z0-9]+\n)?(.*?)\n[ \t]*call" text)])
  (check-not-false m text)
  (when m (check-false (regexp-match? #px"\\b(rdi|edi|di|dil|rsi|esi|si|sil)\\b" (cadr m)) (cadr m))))
;;   (control) .call NAME(args) still reads exactly its arguments, and rax is the result
(let ([r (alloc "
.function f export (
  in: q.p
)
  mov q.a, qword ptr [q.p]
  .call hg(q.a, q.p)
  mov q.t, rax
  mov qword ptr [q.p + 8], q.t
  ret
.end")])
  (check-true (regexp-match? #rx"call[ \t]+hg" (emitted r)) (emitted r)))
(displayln "alloc-tests: direct call checks passed")

;; ---- a result left in rax without out:
;; nothing declares it, so a write of rax anywhere in a function without out: keeps rax until
;; ret: no value defined later, and no spill temporary, may take it
(let* ([vs (for/list ([i 16]) (format "v~a" i))]
       [r (alloc (string-append "
.function f export (
  in: q.p
)
"
                  (apply string-append (for/list ([v vs] [i (in-naturals)]) (format "  mov q.~a, qword ptr [q.p + ~a]\n" v (* 8 i))))
                  "  mov rax, q.v0\n"
                  (apply string-append (for/list ([v vs]) (format "  add q.~a, 1\n" v)))
                  (apply string-append (for/list ([v vs] [i (in-naturals)]) (format "  mov qword ptr [q.p + ~a], q.~a\n" (* 8 i) v)))
                  "  ret
.end"))]
       [text (emitted r)]
       ;; the body's own write of rax is the first one after the last load
       [m (regexp-match #rx"\\+ 120\\]\n.*?\n[ \t]*mov rax, [^\n]*\n(.*)$" text)])
  (check-true (pair? (alloc-result-spills r)))
  (check-not-false m text)
  (when m (check-false (regexp-match? #px"\\b(rax|eax|ax|al|ah)\\b" (cadr m)) (cadr m))))
(displayln "alloc-tests: undeclared result checks passed")

;; ---- rsp-relative accesses of the body are the .frame area
(for ([c '((0 "mov qword ptr [rsp], rax" #rx"\\[rsp \\+ 0\\] \\(8 bytes\\) is outside the .frame area of 0 bytes")
           (16 "mov qword ptr [rsp + 12], rax" #rx"\\[rsp \\+ 12\\] \\(8 bytes\\) is outside the .frame area of 16 bytes")
           (16 "mov qword ptr [rsp + 16], rax" #rx"is outside the .frame area of 16 bytes")
           (16 "movdqu xmmword ptr [rsp + 8], xmm0" #rx"\\(16 bytes\\) is outside the .frame area")
           (16 "mov rax, qword ptr [rsp + rax*8]" #rx"must be \\[rsp \\+ constant\\] inside the .frame area")
           (16 "lea rax, [rsp + 24]" #rx"is outside the .frame area of 16 bytes")
           (0 "push rax\n  pop qword ptr [rsp]" #rx"pop qword ptr \\[rsp\\]: \\[rsp \\+ 0\\] \\(8 bytes\\) is outside the .frame area of 0 bytes"))])
  (check-exn (caddr c)
             (lambda () (alloc (format "
.function f export (
  in: q.p
)
  .frame ~a
  mov rax, qword ptr [q.p]
  pxor xmm0, xmm0
  ~a
  ret
.end" (car c) (cadr c))))
             (cadr c)))
;;   (control) inside the area, and its address up to the end
(for ([i '("mov qword ptr [rsp + 8], rax" "movdqu xmmword ptr [rsp], xmm0" "mov dword ptr [rsp + 12], eax"
           "lea rax, [rsp + 16]" "mov rax, rsp" ".call g(qword ptr [rsp], q.p)")])
  (check-not-exn (lambda () (alloc (format "
.function f export (
  in: q.p
)
  .frame 16
  mov rax, qword ptr [q.p]
  pxor xmm0, xmm0
  ~a
  ret
.end" i)))
                 i))
(displayln "alloc-tests: frame bounds checks passed")

;; ---- more instructions with effects the table has no operand for
;; vp2intersect writes a pair of mask registers, the 4FMAPS/4VNNIW instructions read a block of
;; four vector registers; the table names one register of each
(for ([i '("vp2intersectd k2, zmm1, zmm2" "v4fmaddps zmm1, zmm4, xmmword ptr [q.p]" "vp4dpwssd zmm1, zmm4, xmmword ptr [q.p]")])
  (check-exn #rx"changes or depends on machine state the allocator does not model"
             (lambda () (alloc (format "
.function f export (
  in: q.p
)
  .simd avx512
  vpxorq zmm1, zmm1, zmm1
  vpxorq zmm2, zmm2, zmm2
  vpxorq zmm4, zmm4, zmm4
  ~a
  ret
.end" i)))
             i))
;; monitor takes the address from rax, not eax as the table has it
(check-equal? (widen-address-reads 'monitor '((reg eax) (reg ecx) (reg edx))) '((reg rax) (reg ecx) (reg edx)))
(check-equal? (widen-address-reads 'mwait '((reg eax) (reg ecx))) '((reg eax) (reg ecx)))
(displayln "alloc-tests: table correction checks passed")

;; ---- the end of the body
;; control that reaches the end runs into whatever follows the function
(for ([c '(("  mov rax, qword ptr [q.p]" #rx"mov rax, qword ptr \\[q.p\\]: control runs past the end of the function")
           ("  cmp q.p, 0\n  jz out\n  ret\nout:" #rx"out: control runs past the end of the function")
           ("again:\n  dec q.p\n  jnz again" #rx"jnz again: control runs past the end of the function"))])
  (check-exn (cadr c)
             (lambda () (alloc (format "
.function f export (
  in: q.p
)
~a
.end" (car c))))
             (car c)))
;;   (control) a body may end in a jump back or in ud2; code no path reaches is not checked
(for ([b '("again:\n  dec q.p\n  jnz again\n  ret\ntail:\n  jmp again"
           "  cmp q.p, 0\n  jz bad\n  ret\nbad:\n  ud2"
           "  ret\n  mov rax, qword ptr [q.p]")])
  (check-not-exn (lambda () (alloc (format "
.function f export (
  in: q.p
)
~a
.end" b)))
                 b))
(displayln "alloc-tests: end of body checks passed")

;; ---- registers read before anything wrote them
;; a register that is neither an argument register nor callee-saved holds nothing the function can use
(for ([c '(("kmovq q.t, k1" k1) ("add q.p, r10" r10) ("mov q.t, rax" rax) ("movdqu xmmword ptr [q.p], xmm9" xmm9)
           ("cmp q.p, 0\n  jz skip\n  mov r11, 1\nskip:\n  add q.p, r11" r11))])
  (check-exn (regexp (format "reads ~a, which nothing has written on some path from the entry" (cadr c)))
             (lambda () (alloc (format "
.function f export (
  in: q.p
)
  ~a
  mov qword ptr [q.p], q.p
  ret
.end" (car c))))
             (car c)))
;;   (control) an argument register the signature does not name is an argument: it keeps its
;;   value until the read. push saves a register whatever it holds.
(let ([r (alloc "
.function f export (
  in: q.p
)
  mov q.a, qword ptr [q.p]
  mov q.b, qword ptr [q.p + 8]
  mov q.c, qword ptr [q.p + 16]
  add q.a, q.b
  mov q.t, rdx
  add q.t, rsi
  add q.a, q.c
  add q.a, q.t
  mov qword ptr [q.p], q.a
  ret
.end")])
  (for ([v '(a b c)]) (check-false (memq (mapping-ref r v) '(rdx rsi)) (symbol->string v))))
(check-not-exn (lambda () (alloc "
.function f export (
  in: q.p
)
  push rbx
  pop rbx
  mov ah, 1
  mov byte ptr [q.p], ah
  ret
.end")))
(displayln "alloc-tests: unwritten register checks passed")

;; ---- vector memory operands without a size keyword
;; the 128-, 256- and 512-bit sources are written the same way
(for ([i '("vcvtpd2ps xmm.a, [q.p]" "vcvttpd2dq xmm.a, [q.p]" "vcvtqq2ps xmm.a, [q.p]")])
  (check-exn #rx"the size of the memory operand is ambiguous: write xmmword ptr, ymmword ptr or zmmword ptr"
             (lambda () (alloc (format "
.function f export (
  in: q.p
)
  .simd avx512
  ~a
  vmovdqu xmmword ptr [q.p + 64], xmm.a
  ret
.end" i)))
             i))
;;   (control) a keyword, or a register that settles the length
(for ([i '("vcvtpd2ps xmm.a, xmmword ptr [q.p]" "vcvtpd2ps xmm.a, ymmword ptr [q.p]" "vpaddq xmm.a, xmm.a, [q.p]"
           "vcvtps2pd xmm.a, [q.p]" "vmovdqu xmm.a, [q.p]")])
  (check-not-exn (lambda () (alloc (format "
.function f export (
  in: q.p
)
  vpxor xmm.a, xmm.a, xmm.a
  ~a
  vmovdqu xmmword ptr [q.p + 64], xmm.a
  ret
.end" i)))
                 i))
(displayln "alloc-tests: vector operand size checks passed")

;; ---- slots under a moving rsp, continued
;; every slot access, taken back by the depth of rsp at its instruction, is one of the slots
;; used at depth 0 (the body lines between the prologue's sub rsp and the epilogue's add rsp)
(define (check-slot-depths r label)
  (define lines (regexp-split #rx"\n" (emitted r)))
  (define a (for/first ([l lines] [i (in-naturals)] #:when (regexp-match? #rx"^        sub     rsp, " l)) i))
  (define b (for/last ([l lines] [i (in-naturals)] #:when (regexp-match? #rx"^        add     rsp, " l)) i))
  (check-true (and a b (< a b)) label)
  (when (and a b (< a b))
    (define-values (flat deep)
      (for/fold ([flat '()] [deep '()] [d 0] #:result (values flat deep))
                ([l (take (drop lines (add1 a)) (- b a 1))])
        (define m (regexp-match #rx"\\[rsp(?: \\+ ([0-9]+))?\\]" l))
        (define o (and m (- (if (cadr m) (string->number (cadr m)) 0) d)))
        (define d* (cond [(regexp-match? #rx"^[ \t]*push" l) (+ d 8)]
                         [(regexp-match? #rx"^[ \t]*pop" l) (- d 8)]
                         [else d]))
        (values (if (and o (zero? d)) (cons o flat) flat) (if (and o (> d 0)) (cons o deep) deep) d*)))
    (check-true (pair? deep) label)
    (for ([o deep]) (check-true (and (memv o flat) #t) (format "~a: slot ~a" label o)))))
;;   values that are themselves pushed and popped while spilled
(check-slot-depths (alloc (stack-kernel "  push q.v0\n  push q.v1" "  pop q.v1\n  pop q.v0")) "push q.v0")
;;   a .call inside a region that keeps rsp aligned
(check-slot-depths (alloc (stack-kernel "  push rbx\n  push rbx\n  .call g(q.v0, q.v1)" "  pop rbx\n  pop rbx")) ".call")
;;   256-bit slots
(let* ([vs (for/list ([i 18]) (format "v~a" i))]
       [r (alloc (string-append "
.function f export (
  in: q.p
)
"
                  (apply string-append (for/list ([v vs] [i (in-naturals)]) (format "  vmovdqu ymm.~a, ymmword ptr [q.p + ~a]\n" v (* 32 i))))
                  (apply string-append (for/list ([v vs]) (format "  vpaddq ymm.~a, ymm.~a, ymm.v0\n" v v)))
                  "  push rbx\n"
                  (apply string-append (for/list ([v vs]) (format "  vpaddq ymm.~a, ymm.~a, ymm.v1\n" v v)))
                  "  pop rbx\n"
                  (apply string-append (for/list ([v vs] [i (in-naturals)]) (format "  vmovdqu ymmword ptr [q.p + ~a], ymm.~a\n" (* 32 i) v)))
                  "  ret
.end"))])
  (check-slot-depths r "ymm"))
;;   code no path reaches: allocated like the rest, its slots left at depth 0
(check-not-exn (lambda () (alloc (stack-kernel "  jmp over\n  push rbx" "  pop rbx\nover:"))))
(displayln "alloc-tests: rsp displacement checks (2) passed")

;; ---- diagnostics: records, levels, categories
(define (f1 body #:sig [sig "  in: q.p"] #:pre [pre ""])
  (format ".function f export (\n~a\n)\n~a  mov q.a, qword ptr [q.p]\n  ~a\n  mov qword ptr [q.p], q.a\n  ret\n.end" sig pre body))
(define (cats r) (map diagnostic-category (alloc-result-diagnostics r)))
;;   an error is an exception that carries its record; the message is the text it always was
(let ([e (with-handlers ([exn:fail:x86-alloc? values]) (alloc (f1 "add q.a, r10")))])
  (check-true (exn:fail:x86-alloc? e))
  (when (exn:fail:x86-alloc? e)
    (define d (exn:fail:x86-alloc-diagnostic e))
    (check-equal? (diagnostic-category d) 'undefined-register-read)
    (check-equal? (diagnostic-level d) 'error)
    (check-equal? (diagnostic-fn d) 'f)
    (check-equal? (diagnostic-line d) 5)
    (check-equal? (diagnostic-text d) "add q.a, r10")
    (check-equal? (exn-message e) (string-append "x86-regalloc: " (diagnostic-message d)))
    (check-regexp-match #rx"^x86-regalloc: line 5: add q.a, r10: reads r10, which nothing has written" (exn-message e))))
(for ([c '(("jmp rax" indirect-jump) ("mov rax, qword ptr [rsp]" frame-access) ("push q.a" rsp-unbalanced)
           ("bogus q.a" no-form) ("jmp nowhere" unknown-label))])
  (define e (with-handlers ([exn:fail? values]) (alloc (f1 (car c)))))
  (check-true (exn:fail:x86-alloc? e) (car c))
  (when (exn:fail:x86-alloc? e) (check-equal? (diagnostic-category (exn:fail:x86-alloc-diagnostic e)) (cadr c) (car c))))
;;   a clean function has no records
(check-equal? (cats (alloc (f1 "add q.a, 1"))) '())

;;   value-independent-idiom: the table has these as reads of a register; on a physical register
;;   nothing has written they are accepted, the register is not live from the entry, one record
(for ([c '(("sbb eax, eax" "cmp q.a, 1\n  ") ("sbb r10, r10" "cmp q.a, 1\n  ") ("pcmpeqd xmm9, xmm9" "") ("pcmpeqb xmm10, xmm10" "")
           ("vpcmpeqd ymm9, ymm9, ymm9" "") ("vpcmpeqb k1, zmm20, zmm20" "") ("vpternlogd zmm20, zmm20, zmm20, 255" "")
           ("vpternlogq zmm21, zmm22, zmm23, 0" "") ("kxnorw k1, k1, k1" "") ("kxorw k2, k1, k1" "") ("kandnq k2, k3, k3" "")
           ("pandn xmm9, xmm9" "") ("vpandn ymm9, ymm10, ymm10" "") ("psubd xmm9, xmm9" "") ("vpsubq zmm20, zmm21, zmm21" "")
           ("andnps xmm9, xmm9" "") ("vandnpd ymm9, ymm10, ymm10" "") ("pcmpgtd xmm9, xmm9" "") ("psubusb xmm9, xmm9" "")
           ("andn r10, r11, r11" "") ("vcmpps ymm9, ymm10, ymm11, 15" "") ("vcmppd ymm9, ymm10, ymm11, 11" "")
           ("and eax, 0" "") ("or r10, -1" ""))])
  (define r (with-handlers ([exn:fail? (lambda (e) (exn-message e))]) (alloc (f1 (string-append (cadr c) (car c)) #:pre "  .simd avx512\n"))))
  (check-true (alloc-result? r) (format "~a: ~a" (car c) r))
  (when (alloc-result? r)
    (check-equal? (cats r) '(value-independent-idiom) (car c))
    (define d (car (alloc-result-diagnostics r)))
    (check-equal? (diagnostic-level d) 'suspicious)
    (check-equal? (diagnostic-text d) (car c))
    (check-true (regexp-match? (regexp-quote (car (regexp-match #rx"^[^,]*" (car c)))) (emitted r)) (car c))))
;;   not on a virtual register, not on a register that has been written, not on xor/sub
(for ([b '("cmp q.a, 1\n  sbb d.t, d.t" "pcmpeqd xmm.t, xmm.t" "kxnorw k.m, k.m, k.m" "and d.t, 0"
           "mov eax, 1\n  cmp q.a, 1\n  sbb eax, eax" "pxor xmm9, xmm9\n  pcmpeqd xmm9, xmm9" "xor eax, eax" "sub r10, r10" "pxor xmm9, xmm9")])
  (define r (alloc (f1 b #:pre "  .simd avx512\n")))
  (check-false (memq 'value-independent-idiom (cats r)) b))
;;   what does depend on the old value stays an error: a merging mask, a NaN compare, a scalar compare
(for ([b '("vpsubd ymm9{k1}, ymm10, ymm10" "cmpps xmm9, xmm9, 0" "vcmpss xmm9, xmm10, xmm11, 15" "imul r10, r10, 0" "sbb r10, r11" "sbb al, ah" "sbb ah, al")])
  (check-exn #rx"which nothing has written on some path from the entry" (lambda () (alloc (f1 b #:pre "  .simd avx512\n  kxnorw k1, k1, k1\n  cmp q.p, 1\n"))) b))
;;   the idiom register is free until the idiom: a value may live in it before
(let ([r (alloc (f1 "mov q.b, q.a\n  add q.b, 2\n  mov qword ptr [q.p + 8], q.b\n  cmp q.a, 1\n  sbb eax, eax\n  mov dword ptr [q.p + 16], eax"))])
  (check-equal? (cats r) '(value-independent-idiom)))

;;   partial-write-wide-read
(for ([b '("mov al, 1\n  add rax, 1" "mov ax, 1\n  add q.a, rax" "mov r10b, 1\n  add q.a, r10" "mov b.t, 1\n  add q.a, q.t" "mov ah, 1\n  mov byte ptr [q.p + 9], al")])
  (check-equal? (cats (alloc (f1 b))) '(partial-write-wide-read) b))
(for ([b '("mov eax, 1\n  add rax, 1" "mov al, 1\n  mov byte ptr [q.p + 9], al" "mov ax, 1\n  add q.a, 2\n  mov word ptr [q.p + 9], ax"
           "xor eax, eax\n  mov al, 1\n  add q.a, rax" "mov b.t, 1\n  mov byte ptr [q.p + 9], b.t")])
  (check-equal? (cats (alloc (f1 b))) '() b))
;;   undeclared-argument-read; a declared argument is no record
(for ([b '("add q.a, rsi" "add q.a, r9" "movdqu xmmword ptr [q.p + 16], xmm3" "mov sil, 1\n  add q.a, rsi")])
  (check-equal? (cats (alloc (f1 b))) '(undeclared-argument-read) b))
(check-equal? (cats (alloc (f1 "add q.a, rsi" #:sig "  in: q.p, rsi"))) '())   ; rsi is where the second argument arrives: no move
;;   physical-argument-moved: a physical register in in: is the register the body wants the
;;   argument of that position in. Where the convention passes the argument somewhere else it
;;   is moved there at the entry, and the move is recorded: the same text used to mean "the
;;   value is in that register at the entry" and produced no instruction.
(let ([r (alloc ".function f export (\n  in: r10, q.x\n)\n  add r10, q.x\n  mov rax, r10\n  ret\n.end")])
  (check-equal? (cats r) '(physical-argument-moved))
  (check-regexp-match #rx"line 1: f: \\[physical-argument-moved\\] in: r10 is argument 1, which the calling convention sysv passes in rdi: it is moved to r10 at the entry"
                      (diagnostic->string (car (alloc-result-diagnostics r))))
  (check-regexp-match #rx"f:\n +mov r10, rdi\n +add r10, rsi\n +mov rax, r10\n +ret\n" (emitted r)))
(let ([r (alloc ".function f export (\n  in: rdi, rsi, rcx\n)\n  rep movsb\n  ret\n.end")])
  (check-equal? (cats r) '(physical-argument-moved))
  (check-regexp-match #rx"f:\n +mov rcx, rdx\n +rep movsb\n +ret\n" (emitted r)))
;;   two that change places: one record each, and the exchange goes through a third register
(let ([r (alloc ".function f export (\n  in: rsi, rdi\n  out: q.r\n)\n  mov q.r, rsi\n  sub q.r, rdi\n  ret\n.end")])
  (check-equal? (cats r) '(physical-argument-moved physical-argument-moved))
  (check-regexp-match #px"f:\n +mov ([a-z0-9]+), rsi\n +mov rsi, rdi\n +mov rdi, \\1\n +mov rax, rsi\n +sub rax, rdi\n +ret\n" (emitted r)))
(let ([r (alloc ".function f export (\n  in: q.a, xmm3\n  out: q.r\n)\n  movq q.r, xmm3\n  add q.r, q.a\n  ret\n.end")])
  (check-equal? (cats r) '(physical-argument-moved))
  (check-regexp-match #rx"f:\n +movdqa xmm3, xmm0\n +movq rax, xmm3\n" (emitted r)))
;;   in its own position: nothing is moved and nothing is recorded
(let ([r (alloc ".function f export (\n  in: rdi, rsi, rdx, xmm0\n  out: rax\n)\n  movq rax, xmm0\n  add rax, rdx\n  ret\n.end")])
  (check-equal? (cats r) '())
  (check-regexp-match #rx"f:\n +movq rax, xmm0\n +add rax, rdx\n +ret\n" (emitted r)))
(check-equal? (cats (alloc (f1 "add q.a, q.x" #:sig "  in: q.p, q.x"))) '())
;;   callee-saved-entry-read: accepted, recorded, and the register is still saved and restored
;;   when the body or the allocation writes it afterwards
(for ([b '("add q.a, rbx" "add q.a, r12" "mov q.t, rbp\n  add q.a, q.t" "bswap r15\n  add q.a, r15")])
  (check-equal? (cats (alloc (f1 b))) '(callee-saved-entry-read) b))
(let* ([r (alloc (f1 "add q.a, rbx\n  mov rbx, 5\n  add q.a, rbx"))] [t (emitted r)])
  (check-equal? (cats r) '(callee-saved-entry-read))
  (check-regexp-match #rx"push    rbx\n.*add [a-z0-9]+, rbx\n[ \t]*mov rbx, 0x5\n.*pop     rbx\n" t))
(check-equal? (cats (alloc (f1 "push rbx\n  mov rbx, 5\n  add q.a, rbx\n  pop rbx"))) '())
;;   under pressure the allocator may not reuse rbx before the entry value is read
(let* ([vs (for/list ([i 15]) (format "v~a" i))]
       [r (alloc (string-append ".function f export (\n  in: q.p\n)\n"
                                (apply string-append (for/list ([v vs] [i (in-naturals)]) (format "  mov q.~a, qword ptr [q.p + ~a]\n" v (* 8 i))))
                                "  add q.v0, rbx\n"
                                (apply string-append (for/list ([v vs] [i (in-naturals)]) (format "  mov qword ptr [q.p + ~a], q.~a\n" (* 8 i) v)))
                                "  ret\n.end"))]
       [t (emitted r)])
  (check-equal? (cats r) '(callee-saved-entry-read))
  (define before (car (regexp-match #rx"mov [a-z0-9]+, qword ptr \\[rdi\\]\n.*add [a-z0-9]+, rbx\n" t)))
  (check-false (regexp-match? #px"(mov|add|xor|lea) (rbx|ebx|bx|bl)," before) before))
;;   undeclared-result-write: a result register written by name and left there
(for ([b '("mov rdx, q.a" "lea rdx, [q.a + 1]" "movq xmm0, q.a" "pxor xmm1, xmm1\n  paddq xmm1, xmm1" "mov rdx, q.a\n  mul q.a")])
  (define r (alloc (f1 (string-append "mov rax, 3\n  " b) #:sig "  in: q.p")))
  (check-equal? (if (regexp-match? #rx"mul" b) '() '(undeclared-result-write)) (cats r) b))
;;   not when the value is read before ret, when a later write replaces it, or with out:
(for ([b '("mov rdx, q.a\n  mulx q.b, q.c, q.a\n  add q.a, q.b\n  xor edx, edx\n  add q.a, rdx" "mov rdx, q.a\n  add q.a, rdx\n  mov rax, 2\n  mul q.a")])
  (check-false (memq 'undeclared-result-write (cats (alloc (f1 b)))) b))
(check-equal? (cats (alloc ".function f export (\n  in: q.p\n  out: q.r, q.s\n)\n  mov q.r, 1\n  mov rdx, 2\n  mov q.s, rdx\n  ret\n.end")) '())
;;   the other records: undefined-virtual-read, direction-flag-set, unreachable-code, callee-saved-not-restored
(check-equal? (cats (alloc (f1 "add q.a, q.u"))) '(undefined-virtual-read))
(check-equal? (cats (alloc ".function f export (\n  in: q.p\n  out: q.r\n)\n  cmp q.p, 0\n  jz e\n  mov q.r, 1\ne:\n  ret\n.end")) '(undefined-virtual-read))
(check-equal? (cats (alloc (f1 "xor d.u, d.u\n  add q.a, q.u"))) '())
(check-equal? (cats (alloc (f1 "std"))) '(direction-flag-set))
(check-equal? (cats (alloc (f1 "std\n  cld"))) '())
(check-equal? (cats (alloc ".function f export (\n  in: q.p\n)\n  ret\n  mov q.p, 1\n  mov q.p, 2\nl:\n  ret\n.end")) '(unreachable-code))
(check-equal? (cats (alloc ".function f export (\n  in: q.p\n)\n  ud2\n  mov q.p, 1\n  ret\n.end")) '(unreachable-code))
(check-equal? (cats (alloc ".function f export (\n  in: q.p\n)\n  .save none\n  mov rbx, 1\n  mov qword ptr [q.p], rbx\n  ret\n.end")) '(callee-saved-not-restored))
(check-equal? (cats (alloc ".function f export (\n  in: q.p\n)\n  mov rbx, 1\n  mov qword ptr [q.p], rbx\n  ret\n.end")) '())

;;   the policy is the caller's: ignore, report or error per category; the allocator's result
;;   is the same whatever the policy says
(let* ([r (alloc (f1 "add q.a, rbx\n  add q.a, rsi"))]
       [ds (alloc-result-diagnostics r)]
       [act (lambda (p) (map (lambda (d) (diagnostic-action p d)) ds))])
  (check-equal? (cats r) '(callee-saved-entry-read undeclared-argument-read))
  (check-equal? (act (make-diagnostic-policy diag-table 'report '())) '(report report))
  (check-equal? (act (make-diagnostic-policy diag-table 'ignore '())) '(ignore ignore))
  (check-equal? (act (make-diagnostic-policy diag-table 'error '())) '(error error))
  (check-equal? (act (make-diagnostic-policy diag-table 'report '((callee-saved-entry-read . ignore) (undeclared-argument-read . error)))) '(ignore error))
  (check-equal? (act (make-diagnostic-policy diag-table 'error '((callee-saved-entry-read . report)))) '(report error))
  (check-regexp-match #rx"^line 5: f: \\[callee-saved-entry-read\\] add q.a, rbx: reads the value the caller left in rbx$" (diagnostic->string (car ds))))
(check-exn #rx"unknown suspicious category no-such" (lambda () (make-diagnostic-policy diag-table 'report '((no-such . ignore)))))
(check-exn #rx"unknown action loud for callee-saved-entry-read" (lambda () (make-diagnostic-policy diag-table 'report '((callee-saved-entry-read . loud)))))
(check-exn #rx"unknown action loud" (lambda () (make-diagnostic-policy diag-table 'loud '())))
;;   every category the allocator can note is in the table
(check-equal? (sort (map car diag-table) symbol<?)
              '(callee-saved-entry-read callee-saved-not-restored direction-flag-set hand-placed-call-arguments immediate-semantic-range isa-beyond-simd-level
                partial-write-wide-read physical-argument-moved sse-avx-mix
                undeclared-argument-read undeclared-result-write undefined-virtual-read unreachable-code value-independent-idiom))
;;   (an instruction set no .simd level declares is refused unless the command line says otherwise)
(check-equal? (for/list ([c diag-table] #:unless (eq? (cadr c) 'report)) (list (car c) (cadr c))) '((isa-beyond-simd-level error)))
(displayln "alloc-tests: diagnostics checks passed")

;; ---- the calling convention is data chosen by the caller
;;   results: integers in rax then rdx, vectors in xmm0 then xmm1, counted separately
(let* ([r (alloc ".function f export (\n  in: q.p\n  out: q.r, q.s\n)\n  mov q.r, qword ptr [q.p]\n  mov q.s, qword ptr [q.p + 8]\n  add q.r, q.s\n  ret\n.end")])
  (check-equal? (mapping-ref r 'r) 'rax)
  (check-equal? (mapping-ref r 's) 'rdx)
  (check-equal? (cats r) '()))
(let* ([r (alloc ".function f export (\n  in: q.p, xmm.v, q.n, xmm.w\n  out: xmm.a, q.r, xmm.b, d.s\n)\n  movdqa xmm.a, xmm.w\n  movdqa xmm.b, xmm.v\n  mov q.r, q.n\n  mov d.s, dword ptr [q.p]\n  ret\n.end")])
  (check-equal? (mapping-ref r 'p) 'rdi) (check-equal? (mapping-ref r 'n) 'rsi)
  (check-equal? (mapping-ref r 'r) 'rax) (check-equal? (mapping-ref r 's) 'rdx)
  ;; v arrives in xmm0, w in xmm1; a leaves in xmm0, b in xmm1: an exchange the copies must get right
  (define t (emitted r))
  (check-true (for/and ([reg '("xmm0" "xmm1")]) (regexp-match? (regexp reg) t)) t)
  (check-equal? (cats r) '()))
(check-exn #rx"f: more than 2 register results" (lambda () (alloc ".function f export (\n  in: q.p\n  out: q.a, q.b, q.c\n)\n  mov q.a, 1\n  mov q.b, 1\n  mov q.c, 1\n  ret\n.end")))
(check-exn #rx"f: more than 2 vector register results" (lambda () (alloc ".function f export (\n  in: q.p\n  out: xmm.a, xmm.b, xmm.c\n)\n  pxor xmm.a, xmm.a\n  pxor xmm.b, xmm.b\n  pxor xmm.c, xmm.c\n  ret\n.end")))
(check-exn #rx"f: more than 6 register arguments" (lambda () (alloc ".function f export (\n  in: q.a, q.b, q.c, q.d, q.e, q.f, q.g\n)\n  ret\n.end")))
(check-exn #rx"a vector result wider than xmm is not supported" (lambda () (alloc ".function f export (\n  in: q.p\n  out: ymm.a\n)\n  vpxor ymm.a, ymm.a, ymm.a\n  ret\n.end")))
(check-exn #rx"a mask register cannot be" (lambda () (alloc ".function f export (\n  in: q.p, k.m\n)\n  .simd avx512\n  kmovq qword ptr [q.p], k.m\n  ret\n.end")))
;;   (the lines between the load of rdx and ret: the load of rax and the epilogue)
(define (loaded-before-ret? text rx)
  (let loop ([ls (cdr (member "ret" (reverse (map string-trim (string-split text "\n")))))])
    (cond [(null? ls) #f]
          [(regexp-match? rx (car ls)) #t]
          [(regexp-match? #px"^(mov rax, |pop |add rsp, |add\\s+rsp, |vzeroupper)" (car ls)) (loop (cdr ls))]
          [else #f])))
;;   the second result when its register is taken at ret (mul leaves rdx:rax), and when it is
;;   spilled: it is in rdx at every ret, and the ret reads it there
(let* ([r (alloc ".function f export (\n  in: q.p\n  out: q.r, q.s\n)\n  mov q.s, qword ptr [q.p]\n  mov q.r, qword ptr [q.p + 8]\n  mov rax, q.r\n  mul q.s\n  mov qword ptr [q.p + 16], rdx\n  ret\n.end")]
       [t (emitted r)])
  (check-true (loaded-before-ret? t #px"^\\s*mov rdx, [a-z0-9]+$") t))
(let* ([r (alloc (string-append ".function f export (\n  in: q.p\n  out: q.r, q.s\n)\n  mov q.s, qword ptr [q.p + 200]\n  mov q.r, qword ptr [q.p + 208]\n"
                                (apply string-append (for/list ([i 14]) (format "  mov q.v~a, qword ptr [q.p + ~a]\n" i (* 8 i))))
                                "  mov rax, q.v0\n  mul q.v1\n  add q.v2, rdx\n  add q.v3, rax\n"
                                (apply string-append (for/list ([i (in-range 4 14 2)]) (format "  add q.v~a, q.v~a\n" i (add1 i))))
                                "  add q.v0, q.v1\n"
                                (apply string-append (for/list ([i '(0 2 3 4 6 8 10 12)]) (format "  mov qword ptr [q.p + ~a], q.v~a\n" (* 8 i) i)))
                                "  ret\n.end"))]
       [t (emitted r)])
  (check-not-false (memq 's (map (lambda (s) (if (pair? s) (car s) s)) (alloc-result-spills r))) (format "~a" (alloc-result-spills r)))
  (check-true (loaded-before-ret? t #px"^\\s*mov rdx, qword ptr \\[rsp( \\+ [0-9]+)?\\]$") t))
;;   inout: next to two results; narrow results
(let ([r (alloc ".function f export (\n  in: q.p\n  inout: q.x\n  out: q.r, b.s\n)\n  mov q.r, q.x\n  add q.x, 1\n  mov b.s, byte ptr [q.p]\n  ret\n.end")])
  (check-equal? (mapping-ref r 'x) 'rsi) (check-equal? (mapping-ref r 'r) 'rax) (check-equal? (mapping-ref r 's) 'rdx))
(check-exn #rx"inout register"
           (lambda () (alloc ".function f export (\n  in: q.p, q.a\n  inout: q.x\n  out: q.r, q.s\n)\n  mov q.r, q.x\n  mov q.s, q.a\n  ret\n.end")))
(displayln "alloc-tests: calling convention checks passed")

;; ---- memory operand widths (frame bounds) and gather index registers
(for ([c '((16 "movups [rsp], xmm0") (16 "movaps [rsp], xmm0") (16 "movapd xmm0, [rsp]") (16 "mulpd xmm0, [rsp]") (16 "addsd xmm0, [rsp + 8]")
           (16 "movss xmm0, [rsp + 12]") (16 "movlps [rsp + 8], xmm0") (32 "vmovaps [rsp], ymm0") (64 "vpaddq zmm0, zmm0, [rsp]")
           (64 "vpaddq ymm0, ymm0, [rsp + 32]") (64 "vpternlogq zmm0, zmm0, [rsp], 150") (64 "vpaddq zmm0, zmm0, [rsp + 56]{1to8}")
           (64 "vmovdqu64 [rsp], zmm0") (16 "push [rsp + 8]\n  pop rax") (16 "prefetcht0 [rsp + 15]") (16 "pinsrb xmm0, [rsp + 15], 1")
           (64 "vbroadcasti128 ymm0, [rsp + 48]") (16 "movnti [rsp + 8], rax"))])
  (check-not-exn (lambda () (alloc (format ".function f export (\n  in: q.p, xmm0\n)\n  .simd avx512\n  .frame ~a\n  mov rax, qword ptr [q.p]\n  ~a\n  ret\n.end" (car c) (cadr c)))) (cadr c)))
(for ([c '((16 "movups [rsp + 8], xmm0" 16) (16 "mulpd xmm0, [rsp + 1]" 16) (32 "vpaddq zmm0, zmm0, [rsp]" 64) (32 "vpaddq ymm0, ymm0, [rsp + 8]" 32)
           (32 "vpternlogq zmm0, zmm0, [rsp], 150" 64) (16 "push [rsp + 16]\n  pop rax" 8) (16 "prefetcht0 [rsp + 16]" 1) (16 "movss xmm0, [rsp + 13]" 4)
           (16 "vpaddq zmm0, zmm0, [rsp + 9]{1to8}" 8))])
  (check-exn (regexp (format "\\(~a bytes\\) is outside the .frame area of ~a bytes" (caddr c) (car c)))
             (lambda () (alloc (format ".function f export (\n  in: q.p, xmm0\n)\n  .simd avx512\n  .frame ~a\n  mov rax, qword ptr [q.p]\n  ~a\n  ret\n.end" (car c) (cadr c)))) (cadr c)))
;;   no size: still refused
(for ([i '("xsave [rsp]" "sgdt [rsp]")])
  (check-exn #rx"the size of the rsp-relative access cannot be told|no form"
             (lambda () (alloc (format ".function f export (\n  in: q.p\n)\n  .frame 1024\n  xor eax, eax\n  xor edx, edx\n  ~a\n  ret\n.end" i))) i))
;;   the index register of a gather picks the form (and with it the vector length)
(for ([c '(("vgatherqps xmm1, [rdi + ymm2*4], xmm3" "VL256") ("vgatherqps xmm1, [rdi + xmm2*4], xmm3" "VL128")
           ("vpgatherqd xmm1, [rdi + ymm2*4], xmm3" "VL256") ("vpgatherqd xmm1, [rdi + xmm2*4], xmm3" "VL128")
           ("vgatherdps xmm1, [rdi + xmm2*4], xmm3" "VL128") ("vgatherdps ymm1, [rdi + ymm2*4], ymm3" "VL256")
           ("vgatherdpd ymm1, [rdi + xmm2*8], ymm3" "VL256") ("vgatherdpd xmm1, [rdi + xmm2*8], xmm3" "VL128")
           ("vpgatherdd zmm1{k1}, [rdi + zmm2*4]" "VL512") ("vpgatherqd ymm1{k1}, [rdi + zmm2*4]" "VL512")
           ("vpgatherqd xmm1{k1}, [rdi + ymm2*4]" "VL256") ("vpgatherqd xmm1{k1}, [rdi + xmm2*4]" "VL128")
           ("vscatterqps [rdi + ymm2*4]{k1}, xmm1" "VL256") ("vscatterqps [rdi + xmm2*4]{k1}, xmm1" "VL128"))])
  (define x (findf instr? (fn-body (findf fn? (parse-string (format ".function f export (\n  in: q.p\n)\n  ~a\n  ret\n.end" (car c)) 'test)))))
  (define form (match-form (instr-mnemonic x) (instr-ops x)))
  (check-not-false form (car c))
  (when form (check-true (regexp-match? (regexp (cadr c)) (list-ref form 5)) (format "~a: ~a" (car c) (list-ref form 5))))
  (check-not-exn (lambda () (alloc (format ".function f export (\n  in: rdi, xmm1, xmm2, xmm3\n)\n  .simd avx512\n  kxnorw k1, k1, k1\n  ~a\n  ret\n.end" (car c)))) (car c)))
;;   (that signature names xmm1-xmm3 for the vector arguments the convention has in xmm0-xmm2:
;;   three moves at the entry, each recorded, the registers in the instruction as written)
(let ([r (alloc ".function f export (\n  in: rdi, xmm1, xmm2, xmm3\n)\n  .simd avx512\n  kxnorw k1, k1, k1\n  vpgatherqd xmm1{k1}, [rdi + ymm2*4]\n  vmovdqu64 xmmword ptr [rdi], xmm3\n  ret\n.end")])
  (check-equal? (filter (lambda (c) (eq? c 'physical-argument-moved)) (cats r)) '(physical-argument-moved physical-argument-moved physical-argument-moved))
  (check-regexp-match #rx"f:\n +vmovdqa64 xmm3, xmm2\n +vmovdqa64 xmm2, xmm1\n +vmovdqa64 xmm1, xmm0\n(?: +vmovdqa64 xmm2, xmm2\n)? +kxnorw k1, k1, k1\n +vpgatherqd xmm1{k1}, \\[rdi \\+ ymm2[*]4\\]\n" (emitted r)))
;;   a vector index where the form takes none, and the reverse
(check-false (match-form 'mov (list '(reg rax) '(mem (reg rdi) (reg xmm2) 4 0 #f #f ()))))
(check-false (match-form 'vgatherqps (list '(reg xmm1) '(mem (reg rdi) (reg rsi) 4 0 #f #f ()) '(reg xmm3))))
(displayln "alloc-tests: memory width and gather checks passed")

;; ---- what the caller reads after ret is at most an xmm view (out: and inout: alike)
(check-exn #rx"a vector result wider than xmm is not supported"
           (lambda () (alloc ".function f export (\n  in: q.p\n  inout: ymm.x\n)\n  vpaddq ymm.x, ymm.x, ymmword ptr [q.p]\n  ret\n.end")))
(check-exn #rx"a vector result wider than xmm is not supported"
           (lambda () (alloc ".function f export (\n  in: q.p\n  inout: zmm.x\n)\n  .simd avx512\n  vpaddq zmm.x, zmm.x, zmmword ptr [q.p]\n  ret\n.end")))
(check-exn #rx"a vector result wider than xmm is not supported"
           (lambda () (alloc ".function f export (\n  in: q.p\n  inout: ymm1\n)\n  vpaddq ymm1, ymm1, ymmword ptr [q.p]\n  ret\n.end")))
(let ([r (alloc ".function f export (\n  in: q.p\n  inout: xmm.x\n)\n  paddq xmm.x, xmmword ptr [q.p]\n  ret\n.end")])
  (check-equal? (mapping-ref r 'x) 'xmm0))
;;   an argument of any width is fine: nobody reads it after the return
(let ([r (alloc ".function f export (\n  in: q.p, ymm.v, zmm.w\n)\n  .simd avx512\n  vmovdqu ymmword ptr [q.p], ymm.v\n  vmovdqu64 zmmword ptr [q.p + 64], zmm.w\n  ret\n.end")])
  (check-equal? (mapping-ref r 'v) 'xmm0)
  (check-equal? (mapping-ref r 'w) 'xmm1))
(displayln "alloc-tests: caller-read width checks passed")

;; ---- operands an instruction needs in different registers
;;   a gather faults when two of destination, index and mask are one register; a copy between
;;   two of them must not put them into one
(define (gather-fn pre gather)
  (format ".function f export (\n  in: q.p\n)\n  .simd avx512\n  vmovdqu64 zmm.i, zmmword ptr [q.p]\n~a  ~a\n  vmovdqu64 zmmword ptr [q.p], zmm.a\n  ret\n.end"
          (apply string-append (for/list ([l pre]) (format "  ~a\n" l))) gather))
;;   the same with 256-bit values only (a ymm copy is then a copy of the whole value)
(define (gather-fn/avx2 pre gather)
  (format ".function f export (\n  in: q.p\n)\n  vmovdqu ymm.i, ymmword ptr [q.p]\n~a  ~a\n  vmovdqu ymmword ptr [q.p], ymm.a\n  ret\n.end"
          (apply string-append (for/list ([l pre]) (format "  ~a\n" l))) gather))
(for ([c '((("vmovdqa ymm.a, ymm.i" "vpcmpeqd ymm.m, ymm.m, ymm.m") "vpgatherdd ymm.a, [q.p + ymm.i*4], ymm.m" (a i m))
           (("vpcmpeqd ymm.m, ymm.m, ymm.m" "vmovdqa ymm.a, ymm.m") "vpgatherdd ymm.a, [q.p + ymm.i*4], ymm.m" (a i m))
           (("vmovdqa ymm.m, ymm.i" "vpxor ymm.a, ymm.a, ymm.a") "vpgatherdd ymm.a, [q.p + ymm.i*4], ymm.m" (a i m))
           (("vmovdqa64 zmm.a, zmm.i" "kxnorw k.m, k.m, k.m") "vpgatherdd zmm.a{k.m}, [q.p + zmm.i*4]" (a i))
           (("vmovdqa64 zmm.b, zmm.i" "vmovdqa64 zmm.c, zmm.i") "vfmulcph zmm.a, zmm.b, zmm.c" (a b))
           (("vmovdqa64 zmm.b, zmm.i" "vmovdqa64 zmm.c, zmm.i") "vfmulcph zmm.a, zmm.b, zmm.c" (a c)))])
  (define r (with-handlers ([exn:fail? exn-message])
              (alloc ((if (regexp-match? #rx"zmm" (cadr c)) gather-fn gather-fn/avx2) (car c) (cadr c)))))
  (check-true (alloc-result? r) (format "~a: ~a" (cadr c) r))
  (when (alloc-result? r)
    (define regs (for/list ([n (caddr c)]) (mapping-ref r n)))
    (check-false (check-duplicates regs) (format "~a after ~a: ~a ~a" (cadr c) (car c) (caddr c) regs))))
;;   written with one register: refused
(for ([g '("vpgatherdd ymm.a, [q.p + ymm.a*4], ymm.m" "vpgatherdd ymm.a, [q.p + ymm.i*4], ymm.a" "vpgatherdd ymm.a, [q.p + ymm.i*4], ymm.i"
           "vpgatherdd ymm1, [q.p + ymm1*4], ymm2" "vpgatherdd zmm.i{k.m}, [q.p + zmm.i*4]" "vgatherqps xmm3, [q.p + ymm3*4], xmm2"
           "vfmulcph zmm.a, zmm.a, zmm.b" "vfcmaddcph zmm.a, zmm.b, zmm.a")])
  (check-exn #rx"is named twice where the instruction needs different registers"
             (lambda () (alloc (gather-fn '("vpxor ymm.a, ymm.a, ymm.a" "vpcmpeqd ymm.m, ymm.m, ymm.m" "vpxor ymm1, ymm1, ymm1" "vpcmpeqd ymm2, ymm2, ymm2"
                                            "vpxor xmm3, xmm3, xmm3" "vpxorq zmm.b, zmm.b, zmm.b" "kxnorw k.m, k.m, k.m")
                                          g)))
             g))
;;   against a physical register as well
(for ([g '("vpgatherdd ymm0, [q.p + ymm.i*4], ymm.m" "vpgatherdd ymm.a, [q.p + ymm0*4], ymm.m" "vpgatherdd ymm.a, [q.p + ymm.i*4], ymm0")])
  (define r (alloc (gather-fn '("vmovdqa ymm0, ymm.i" "vmovdqa ymm.a, ymm0" "vmovdqa ymm.m, ymm0") g)))
  (define regs (for/list ([n '(a i m)] #:when (regexp-match? (format "ymm[.]~a[,\\]*]" n) g)) (mapping-ref r n)))
  (check-false (memq 'xmm0 regs) (format "~a: ~a" g regs))
  (check-false (check-duplicates regs) (format "~a: ~a" g regs)))
;;   a scatter has no such rule (its mask is still written)
(let ([r (alloc (gather-fn '("vmovdqa64 zmm.a, zmm.i" "kxnorw k.m, k.m, k.m") "vpscatterdd [q.p + zmm.i*4]{k.m}, zmm.i"))])
  (check-true (alloc-result? r)))
;;   {k0} is no write mask
(for ([i '("vpaddd zmm.a{k0}, zmm.i, zmm.i" "vpgatherdd zmm.a{k0}, [q.p + zmm.i*4]" "vmovdqu64 zmmword ptr [q.p]{k0}, zmm.i" "vpaddd zmm.a{k0}{z}, zmm.i, zmm.i")])
  (check-exn #rx"k0 cannot be a write mask" (lambda () (alloc (gather-fn '("vpxorq zmm.a, zmm.a, zmm.a" "kxnorw k0, k0, k0") i))) i))
(displayln "alloc-tests: distinct operand checks passed")

;; ---- a non-VEX write of an xmm register keeps bits 128 and up of the ymm/zmm register
;;   ymm9 holds a 256-bit value across the movdqa: nothing else may be put into it
(define (sse-in-avx write-xmm9)
  (string-append ".function f export (\n  in: q.p\n)\n"
                 (apply string-append (for/list ([i 15]) (format "  vmovdqu ymm.v~a, ymmword ptr [q.p + ~a]\n" i (* 32 i))))
                 "  vmovdqu ymm9, ymmword ptr [q.p + 480]\n  vmovdqu ymm.t, ymmword ptr [q.p + 512]\n  vpaddq ymm.t, ymm.t, ymm.t\n  vmovdqu ymmword ptr [q.p + 512], ymm.t\n"
                 "  " write-xmm9 "\n  vmovdqu ymmword ptr [q.p + 544], ymm9\n"
                 (apply string-append (for/list ([i 15]) (format "  vmovdqu ymmword ptr [q.p + ~a], ymm.v~a\n" (* 32 i) i)))
                 "  ret\n.end"))
;; the instructions before `stop` that write xmm9/ymm9
(define (writes-of-ymm9-before text stop)
  (define lines (drop-right (map string-trim (string-split (car (regexp-match (regexp (string-append "^.*?" (regexp-quote stop))) text)) "\n")) 1))
  (length (filter (lambda (l) (regexp-match? #px"^[a-z0-9]+ [xy]mm9," l)) lines)))
(let* ([r (alloc (sse-in-avx "movdqa xmm9, xmm.v0"))] [t (emitted r)])
  ;; one write (the load) before the movdqa: ymm.t did not go into ymm9
  (check-equal? (writes-of-ymm9-before t "movdqa xmm9,") 1 t)
  (check-not-false (memq 'sse-avx-mix (cats r))))
;;   the VEX form clears the upper bits: a new value, ymm9 is free before it (the load is dead)
(let* ([r (alloc (sse-in-avx "vmovdqa xmm9, xmm.v0"))])
  (check-equal? (cats r) '()))
;;   read wider than a non-VEX instruction wrote: recorded like mov al, 1 / add rax, 1
(for ([c '(("movdqa xmm9, xmm0\n  vmovdqu ymmword ptr [q.p], ymm9" partial-write-wide-read)
           ("movdqa xmm.t, xmm0\n  vmovdqu ymmword ptr [q.p], ymm.t" partial-write-wide-read)
           ("pxor xmm.t, xmm.t\n  vpaddq ymm.t, ymm.t, ymm.t\n  vmovdqu ymmword ptr [q.p], ymm.t" partial-write-wide-read)
           ("vmovdqa xmm9, xmm0\n  vmovdqu ymmword ptr [q.p], ymm9" #f)
           ("vpxor xmm.t, xmm.t, xmm.t\n  vmovdqu ymmword ptr [q.p], ymm.t" #f)
           ("vmovdqu ymm9, ymmword ptr [q.p]\n  movdqa xmm9, xmm0\n  vmovdqu ymmword ptr [q.p], ymm9" #f))])
  (define cs (cats (alloc (format ".function f export (\n  in: q.p, xmm0\n)\n  ~a\n  ret\n.end" (car c)))))
  (check-equal? (and (memq 'partial-write-wide-read cs) 'partial-write-wide-read) (cadr c) (car c)))
;;   a spilled 256-bit value written by a non-VEX instruction is loaded first (its upper bits stay)
(let* ([src (string-append ".function f export (\n  in: q.p\n)\n"
                           (apply string-append (for/list ([i 17]) (format "  vmovdqu ymm.v~a, ymmword ptr [q.p + ~a]\n" i (* 32 i))))
                           "  movdqa xmm.v16, xmm.v0\n"
                           (apply string-append (for/list ([i 17]) (format "  vmovdqu ymmword ptr [q.p + ~a], ymm.v~a\n" (* 32 i) i)))
                           "  ret\n.end")]
       [r (alloc src)])
  (check-true (pair? (alloc-result-spills r))))
;;   functions of xmm values only: nothing changes, no record
(check-equal? (cats (alloc ".function f export (\n  in: q.p\n)\n  movdqu xmm.a, xmmword ptr [q.p]\n  movdqa xmm.b, xmm.a\n  paddq xmm.b, xmm.a\n  movdqu xmmword ptr [q.p], xmm.b\n  ret\n.end")) '())
(check-equal? (cats (alloc ".function f export (\n  in: q.p\n)\n  vmovdqu ymm.a, ymmword ptr [q.p]\n  vpaddq ymm.a, ymm.a, ymm.a\n  vmovdqu ymmword ptr [q.p], ymm.a\n  ret\n.end")) '())
;;   movss x, x writes one element and keeps the rest of its destination: a read of it
(check-equal? (cats (alloc ".function f export (\n  in: q.p\n)\n  movups xmm.s, xmmword ptr [q.p]\n  movss xmm.a, xmm.s\n  movups xmmword ptr [q.p], xmm.a\n  ret\n.end"))
              '(undefined-virtual-read))
(check-equal? (cats (alloc ".function f export (\n  in: q.p\n)\n  movups xmm.s, xmmword ptr [q.p]\n  movss xmm.a, dword ptr [q.p]\n  movss xmm.a, xmm.s\n  movups xmmword ptr [q.p], xmm.a\n  ret\n.end"))
              '())
(displayln "alloc-tests: non-VEX vector write checks passed")

;; ---- bt/bts/btr/btc with a register bit offset reach beyond their operand
(for ([i '("bt qword ptr [rsp + 8], rcx" "bts dword ptr [rsp], ecx" "btr word ptr [rsp + 8], cx" "btc qword ptr [rsp + 8], q.p")])
  (check-exn #rx"the bit offset is a register, so the access is not confined to the operand"
             (lambda () (alloc (format ".function f export (\n  in: q.p, rcx\n)\n  .frame 16\n  ~a\n  ret\n.end" i))) i))
(for ([i '("bt qword ptr [rsp + 8], 3" "bts dword ptr [rsp + 12], 31" "bt qword ptr [q.p], rcx" "lea rax, [rsp + 8]\n  bts qword ptr [rax], rcx")])
  (check-not-exn (lambda () (alloc (format ".function f export (\n  in: q.p, rcx\n)\n  .frame 16\n  ~a\n  ret\n.end" i))) i))
;;   forms the table has under another class or with the operands the other way round
(for ([i '("pextrw [rsp + 62], xmm0, 1" "xchg cx, [rsp + 62]" "xchg [rsp + 62], cx" "test ecx, [rsp + 60]")])
  (check-not-exn (lambda () (alloc (format ".function f export (\n  in: q.p, rcx, xmm0\n)\n  .frame 64\n  ~a\n  ret\n.end" i))) i))
(for ([c '(("pextrw [rsp + 63], xmm0, 1" 2) ("xchg cx, [rsp + 63]" 2) ("test ecx, [rsp + 61]" 4))])
  (check-exn (regexp (format "\\(~a bytes\\) is outside the .frame area of 64 bytes" (cadr c)))
             (lambda () (alloc (format ".function f export (\n  in: q.p, rcx, xmm0\n)\n  .frame 64\n  ~a\n  ret\n.end" (car c)))) (car c)))
;;   prefetchw (the table generator takes it from a file of its own) counts as one byte, like prefetcht0
(check-not-exn (lambda () (alloc ".function f export (\n  in: q.p\n)\n  .frame 64\n  prefetchw [rsp + 63]\n  prefetchw [q.p]\n  ret\n.end")))
(check-exn #rx"\\(1 bytes\\) is outside the .frame area of 64 bytes"
           (lambda () (alloc ".function f export (\n  in: q.p\n)\n  .frame 64\n  prefetchw [rsp + 64]\n  ret\n.end")))
(check-true (with-handlers ([exn:fail? exn-message])
              (regexp-match? #rx"xchg [a-z0-9]+, qword ptr \\[rdi\\]"
                             (emitted (alloc ".function f export (\n  in: q.p, rcx\n)\n  mov q.a, 1\n  xchg q.a, qword ptr [q.p]\n  xchg rcx, qword ptr [q.p + 8]\n  mov qword ptr [q.p + 16], q.a\n  ret\n.end")))))
;;   (the signatures of this section name rcx for the second argument, which the convention
;;   has in rsi: a move at the entry, recorded; xmm0 is where the first vector argument is)
(let ([r (alloc ".function f export (\n  in: q.p, rcx, xmm0\n)\n  .frame 64\n  xchg cx, [rsp + 62]\n  ret\n.end")])
  (check-equal? (cats r) '(physical-argument-moved))
  (check-regexp-match #rx"f:\n +sub     rsp, 72\n +mov rcx, rsi\n +xchg cx, \\[rsp \\+ 62\\]\n" (emitted r)))
(let ([r (alloc ".function f export (\n  in: q.p, rcx\n)\n  bt qword ptr [q.p], rcx\n  ret\n.end")])
  (check-equal? (cats r) '(physical-argument-moved))
  (check-regexp-match #rx"f:\n +mov rcx, rsi\n +bt qword ptr \\[rdi\\], rcx\n" (emitted r)))
(displayln "alloc-tests: bit offset and operand order checks passed")

;; ---- what the calling convention says is read from its description, and a description the
;; back end cannot honour is refused when it is read
(define sysv-datum
  `(sysv (int-args rdi rsi rdx rcx r8 r9) (vec-args xmm0 xmm1) (int-rets rax rdx) (vec-rets xmm0 xmm1)
         (vec-values vector) (arg-slots separate) (stack-args #f) (shadow-space 0)
         (callee-saved rbx rbp r12 r13 r14 r15) (callee-saved-vector-bits #f) (unprobed-frame-limit #f)
         (caller-saved rax rcx rdx rsi rdi r8 r9 r10 r11
                       ,@(for/list ([i 32]) (string->symbol (format "xmm~a" i))) ,@(for/list ([i 8]) (string->symbol (format "k~a" i))))
         (stack-align 16) (variadic-count rax) (static-chain r10)))
(define (with-field d name . vals) (cons (car d) (for/list ([e (cdr d)]) (if (eq? (car e) name) (cons name vals) e))))
(check-true (abi? (datum->abi sysv-datum)))
(for ([c (list (list (append sysv-datum '((red-zone 128))) #rx"sysv: unknown field red-zone")
               (list (cons 'sysv (filter (lambda (e) (not (eq? (car e) 'static-chain))) (cdr sysv-datum))) #rx"sysv: missing field static-chain")
               (list (append sysv-datum '((stack-align 16))) #rx"sysv: field stack-align given twice")
               (list (with-field sysv-datum 'int-args 'rdi 'eax) #rx"int-args: eax is not a 64-bit general-purpose register")
               (list (with-field sysv-datum 'int-args 'rdi 'rsp) #rx"int-args: rsp is not")
               (list (with-field sysv-datum 'vec-args 'ymm0) #rx"vec-args: ymm0 is not xmmN")
               (list (with-field sysv-datum 'int-rets 'rax 'rax) #rx"int-rets: rax listed twice")
               (list (with-field sysv-datum 'callee-saved 'rbx 'k1) #rx"callee-saved: k1 is a mask register; saving mask registers is not supported")
               (list (with-field sysv-datum 'callee-saved 'rbx 'rax) #rx"rax is both callee-saved and caller-saved")
               (list (with-field sysv-datum 'stack-align 12) #rx"stack-align: expected a power of two")
               (list (with-field sysv-datum 'static-chain 'xmm0) #rx"static-chain: expected a 64-bit general-purpose register or #f")
               (list '(sysv int-args) #rx"expected \\(NAME \\(FIELD VALUE"))])
  (check-exn (cadr c) (lambda () (datum->abi (car c))) (format "~a" (cadr c))))
(define (alloc/abi src abi) (allocate-fn (findf fn? (parse-string src 'test)) abi))
;;   the stack alignment at a call
(let ([src ".function f export (\n  in: q.p\n)\n  sub rsp, 16\n  call g\n  add rsp, 16\n  ret\n.end"])
  (check-not-exn (lambda () (alloc/abi src (datum->abi sysv-datum))))
  (check-exn #rx"rsp is 16 bytes below its value at entry at this call; the stack is aligned only for a multiple of 32"
             (lambda () (alloc/abi src (datum->abi (with-field sysv-datum 'stack-align 32))))))
;;   how many arguments .call takes
(check-exn #rx"[.]call takes at most 6 register arguments"
           (lambda () (alloc ".function f export (\n  in: q.p\n)\n  .call g(q.p, q.p, q.p, q.p, q.p, q.p, q.p)\n  ret\n.end")))
(let ([src ".function f export (\n  in: q.p\n)\n  .call g(q.p, q.p, q.p)\n  ret\n.end"]
      [two (datum->abi (with-field sysv-datum 'int-args 'rdi 'rsi))])
  (check-not-exn (lambda () (alloc src)))
  (check-exn #rx"[.]call takes at most 2 register arguments" (lambda () (alloc/abi src two))))
;;   the registers a convention names for what the back end does not support
(check-exn #rx"reads r10, which nothing has written on some path from the entry and which is not an argument register$"
           (lambda () (alloc ".function f export (\n  in: q.p\n)\n  add q.p, r10\n  mov qword ptr [q.p], q.p\n  ret\n.end")))
(check-exn #rx"reads rax, which nothing has written on some path from the entry and which is not an argument register$"
           (lambda () (alloc ".function f export (\n  in: q.p\n)\n  add q.p, rax\n  mov qword ptr [q.p], q.p\n  ret\n.end")))
(check-exn #rx"unknown calling convention vectorcall \\(known: \\(sysv win64\\)\\)" (lambda () (x86-abi 'vectorcall)))
;;   the default actions are data as well
(check-exn #rx"defaults: category sse-avx-mix is missing" (lambda () (datum->diagnostic-table (filter (lambda (e) (not (eq? (car e) 'sse-avx-mix))) diag-table))))
(check-exn #rx"defaults: unknown category no-such" (lambda () (datum->diagnostic-table (cons '(no-such report "x") diag-table))))
(check-exn #rx"defaults: unknown action loud for unreachable-code" (lambda () (datum->diagnostic-table (cons '(unreachable-code loud "x") (filter (lambda (e) (not (eq? (car e) 'unreachable-code))) diag-table)))))
(check-exn #rx"defaults: category unreachable-code listed twice" (lambda () (datum->diagnostic-table (cons '(unreachable-code report "x") diag-table))))
(let* ([table (datum->diagnostic-table (for/list ([e diag-table]) (if (eq? (car e) 'unreachable-code) (list (car e) 'error (caddr e)) e)))]
       [d (car (alloc-result-diagnostics (alloc ".function f export (\n  in: q.p\n)\n  ret\n  mov q.p, 1\n  ret\n.end")))])
  (check-equal? (diagnostic-action (make-diagnostic-policy table #f '()) d) 'error)
  (check-equal? (diagnostic-action (make-diagnostic-policy table 'ignore '()) d) 'ignore)
  (check-equal? (diagnostic-action (make-diagnostic-policy table #f '((unreachable-code . report))) d) 'report)
  (check-equal? (diagnostic-action (make-diagnostic-policy diag-table #f '()) d) 'report))
(displayln "alloc-tests: convention and policy data checks passed")

;; ---- vzeroupper keeps bits 0-127 and writes the rest
;;   xmm0 is read after it: the value loaded before stays in ymm0, nothing else goes there
(let ([r (alloc ".function f export (\n  in: q.p\n)\n  vmovdqu ymm0, ymmword ptr [q.p]\n  vmovdqu ymm.t, ymmword ptr [q.p + 32]\n  vpaddq ymm.t, ymm.t, ymm.t\n  vmovdqu ymmword ptr [q.p + 32], ymm.t\n  vzeroupper\n  vmovdqu xmmword ptr [q.p + 64], xmm0\n  ret\n.end")])
  (check-not-equal? (mapping-ref r 't) 'xmm0)
  (check-equal? (cats r) '()))
;;   the same under pressure: fifteen other values live, the short-lived one is spilled around
(let* ([src (string-append ".function f export (\n  in: q.p\n)\n"
                           (apply string-append (for/list ([i 15]) (format "  vmovdqu ymm.v~a, ymmword ptr [q.p + ~a]\n" i (* 32 i))))
                           "  vmovdqu ymm9, ymmword ptr [q.p + 480]\n  vmovdqu ymm.t, ymmword ptr [q.p + 512]\n  vpaddq ymm.t, ymm.t, ymm.t\n  vmovdqu ymmword ptr [q.p + 512], ymm.t\n"
                           (apply string-append (for/list ([i 15]) (format "  vmovdqu ymmword ptr [q.p + ~a], ymm.v~a\n" (* 32 i) i)))
                           "  vzeroupper\n  vmovdqu xmmword ptr [q.p + 544], xmm9\n  ret\n.end")]
       [r (alloc src)])
  (check-equal? (writes-of-ymm9-before (emitted r) "vzeroupper") 1))
;;   what is read after it is the low half from before: unwritten there, unwritten here
(check-exn #rx"reads xmm9, which nothing has written"
           (lambda () (alloc ".function f export (\n  in: q.p\n)\n  vmovdqu ymm.a, ymmword ptr [q.p]\n  vmovdqu ymmword ptr [q.p], ymm.a\n  vzeroupper\n  vmovdqu xmmword ptr [q.p + 64], xmm9\n  ret\n.end")))
(check-exn #rx"reads xmm9, which nothing has written"
           (lambda () (alloc ".function f export (\n  in: q.p\n)\n  vmovdqu ymm.a, ymmword ptr [q.p]\n  vmovdqu ymmword ptr [q.p], ymm.a\n  vzeroupper\n  vmovdqu ymmword ptr [q.p + 64], ymm9\n  ret\n.end")))
;;   the upper half is zero afterwards, a defined value: nothing to record for a wide read
(check-equal? (cats (alloc ".function f export (\n  in: q.p\n)\n  movdqu xmm9, xmmword ptr [q.p]\n  vmovdqu ymm.a, ymmword ptr [q.p]\n  vmovdqu ymmword ptr [q.p], ymm.a\n  vzeroupper\n  vmovdqu ymmword ptr [q.p + 64], ymm9\n  ret\n.end"))
              '(sse-avx-mix))
(check-equal? (cats (alloc ".function f export (\n  in: q.p\n)\n  vmovdqu ymm9, ymmword ptr [q.p]\n  vzeroupper\n  vmovdqu ymmword ptr [q.p + 64], ymm9\n  ret\n.end")) '())
;;   a virtual register live across it is moved to the frame (all sixteen registers are written)
(let ([r (alloc ".function f export (\n  in: q.p\n)\n  vmovdqu ymm.a, ymmword ptr [q.p]\n  vzeroupper\n  vmovdqu ymmword ptr [q.p + 64], ymm.a\n  ret\n.end")])
  (check-equal? (map car (alloc-result-spills r)) '(a)))
;;   in a function of 128-bit values it changes nothing
(let ([r (alloc ".function f export (\n  in: q.p\n)\n  vmovdqu xmm.a, xmmword ptr [q.p]\n  vzeroupper\n  vmovdqu xmmword ptr [q.p + 64], xmm.a\n  ret\n.end")])
  (check-equal? (alloc-result-spills r) '()))
;;   vzeroall writes all of each register
(check-equal? (cats (alloc ".function f export (\n  in: q.p\n)\n  vzeroall\n  vmovdqu ymmword ptr [q.p + 64], ymm9\n  ret\n.end")) '())
(displayln "alloc-tests: vzeroupper checks passed")

;; ---- a convention that contradicts itself is refused when it is read
(for ([c (list (list (with-field sysv-datum 'caller-saved 'rax 'rcx 'rdx 'rsi 'rdi 'r8 'r9 'r10) #rx"r11 is neither callee-saved nor caller-saved")
               (list (cons 'sysv (for/list ([e (cdr sysv-datum)]) (if (eq? (car e) 'caller-saved) (remq 'xmm20 e) e))) #rx"xmm20 is neither callee-saved nor caller-saved")
               (list (cons 'sysv (for/list ([e (cdr sysv-datum)]) (if (eq? (car e) 'caller-saved) (remq 'k0 e) e))) #rx"k0 is neither callee-saved nor caller-saved")
               (list (cons 'sysv (for/list ([e (cdr sysv-datum)])
                                   (case (car e) [(caller-saved) (remq 'rdx e)] [(callee-saved) (append e '(rdx))] [else e])))
                     #rx"int-args: rdx has to be caller-saved")
               (list (cons 'sysv (for/list ([e (cdr sysv-datum)])
                                   (case (car e) [(caller-saved) (remq 'rax e)] [(callee-saved) (append e '(rax))] [(variadic-count) '(variadic-count #f)] [else e])))
                     #rx"int-rets: rax has to be caller-saved")
               (list (cons 'sysv (for/list ([e (cdr sysv-datum)])
                                   (case (car e) [(caller-saved) (remq 'r10 e)] [(callee-saved) (append e '(r10))] [else e])))
                     #rx"static-chain: r10 has to be caller-saved")
               (list (with-field sysv-datum 'int-rets 'rax 'rbx) #rx"int-rets: rbx has to be caller-saved")
               (list (with-field sysv-datum 'int-args 'rdi 'r12) #rx"int-args: r12 has to be caller-saved")
               (list (with-field sysv-datum 'variadic-count 'rbx) #rx"variadic-count: rbx has to be caller-saved")
               (list (with-field sysv-datum 'vec-args 'xmm0 'xmm16) #rx"vec-args: xmm16 needs an EVEX encoding")
               (list (with-field sysv-datum 'vec-rets 'xmm31) #rx"vec-rets: xmm31 needs an EVEX encoding")
               (list (with-field sysv-datum 'variadic-count 'rdi) #rx"variadic-count: rdi is an integer argument register as well")
               (list (with-field sysv-datum 'static-chain 'rsi) #rx"static-chain: rsi is an integer argument register as well")
               (list (with-field sysv-datum 'static-chain 'rax) #rx"variadic-count and static-chain are both rax")
               (list (with-field sysv-datum 'int-args 'rdi 'rsp) #rx"int-args: rsp is not")
               (list (with-field sysv-datum 'stack-align 4) #rx"stack-align: expected a power of two, at least 8")
               (list (with-field sysv-datum 'stack-align 24) #rx"stack-align: expected a power of two"))])
  (check-exn (cadr c) (lambda () (datum->abi (car c))) (format "~a" (cadr c))))
;;   an argument register may be a result register, and rbp may be either kind
(check-true (abi? (datum->abi (with-field sysv-datum 'int-rets 'rax 'rdi))))
(check-true (abi? (datum->abi (cons 'sysv (for/list ([e (cdr sysv-datum)])
                                           (case (car e) [(caller-saved) (append e '(rbp))] [(callee-saved) (remq 'rbp e)] [else e]))))))
(displayln "alloc-tests: convention consistency checks passed")

;; ---- messages and failures that are not a diagnosis
;;   the note on what the convention passes in rax/r10 only where the body never writes the register
(let ([msg (lambda (src) (with-handlers ([exn:fail:x86-alloc? (lambda (e) (define n (diagnostic-note (exn:fail:x86-alloc-diagnostic e)))
                                                                  (if n (string-append (exn-message e) " / " n) (exn-message e)))])
                         (alloc src) "accepted"))])
  (check-equal? (msg ".function f export (\n  in: q.p\n)\n  add q.p, rax\n  mov rax, 1\n  mov qword ptr [q.p], q.p\n  ret\n.end")
                "x86-regalloc: line 4: add q.p, rax: reads rax, which nothing has written on some path from the entry and which is not an argument register")
  (check-equal? (msg ".function f export (\n  in: q.p\n)\n  add q.p, r11\n  mov qword ptr [q.p], q.p\n  ret\n.end")
                "x86-regalloc: line 4: add q.p, r11: reads r11, which nothing has written on some path from the entry and which is not an argument register")
  (check-regexp-match #rx"not an argument register / if the value r10 has at the entry is meant: in this calling convention that is the static chain pointer, which is not supported$"
                      (msg ".function f export (\n  in: q.p\n)\n  add q.p, r10\n  mov qword ptr [q.p], q.p\n  ret\n.end"))
  (check-regexp-match #rx"not an argument register / if the value rax has at the entry is meant: in this calling convention that is the vector-argument count of a variadic function, which is not supported$"
                      (msg ".function f export (\n  in: q.p\n)\n  add q.p, rax\n  mov qword ptr [q.p], q.p\n  ret\n.end")))
;;   all seven mask registers hold values and an eighth is asked for: said so
(define (mask-pressure physical)
  (string-append ".function f export (\n  in: q.p\n)\n  .simd avx512\n"
                 (apply string-append (for/list ([i physical]) (format "  kxnorw k~a, k~a, k~a\n" (add1 i) (add1 i) (add1 i))))
                 "  vmovdqu64 zmm.a, zmmword ptr [q.p]\n  kxnorw k.m, k.m, k.m\n  kxnorw k.n, k.n, k.n\n  vpaddd zmm.b{k.m}{z}, zmm.a, zmm.a\n  vmovdqu64 zmmword ptr [q.p]{k.n}, zmm.b\n  kmovw d.g, k.m\n  kmovw d.h, k.n\n  add d.g, d.h\n"
                 (apply string-append (for/list ([i physical]) (format "  kmovw d.h, k~a\n  add d.g, d.h\n" (add1 i))))
                 "  mov dword ptr [q.p + 64], d.g\n  ret\n.end"))
(check-exn (lambda (e) (and (exn:fail:x86-alloc? e) (eq? (diagnostic-category (exn:fail:x86-alloc-diagnostic e)) 'out-of-registers)))
           (lambda () (alloc (mask-pressure 7))))
;;   with one register left the two virtual masks share it through the frame, also where a mask
;;   is named only as {k} on another operand
(let ([r (with-handlers ([exn:fail? exn-message]) (alloc (mask-pressure 6)))])
  (check-true (alloc-result? r) (format "~a" r))
  (when (alloc-result? r)
    (define t (emitted r))
    (check-equal? (sort (map car (alloc-result-spills r)) symbol<?) '(m n))
    (check-true (regexp-match? #rx"kmovw k7, word ptr \\[rsp" t) t)
    (check-false (regexp-match? #rx"k[.]" t))))
;;   labels: one place each; a macro used inside .for gets labels of its own in every copy
(check-exn #rx"label again is defined more than once"
           (lambda () (alloc ".function f export (\n  in: q.p\n)\nagain:\n  dec q.p\nagain:\n  jnz again\n  ret\n.end")))
(let ([r (alloc ".macro SKIP x\n  test \\x, \\x\n  jns over\\@\n  neg \\x\nover\\@:\n.endm\n.function f export (\n  in: q.p\n)\n  .for i, 0, 3\n  SKIP(q.p)\n  .endfor\n  SKIP(q.p)\n  mov rax, q.p\n  ret\n.end")])
  (check-equal? (length (remove-duplicates (for/list ([x (fn-body (alloc-result-fn r))] #:when (label? x)) (label-name x)))) 4))
(displayln "alloc-tests: message and failure checks passed")

;; ---- registers 16-31 only where the instruction has an EVEX form
(define (twenty-zmm op)
  (string-append ".function f export (\n  in: q.p\n)\n  .simd avx512\n"
                 (apply string-append (for/list ([i 20]) (format "  vmovdqu64 zmm.v~a, zmmword ptr [q.p + ~a]\n" i (* 64 i))))
                 (apply string-append (for/list ([i 19]) (format "  ~a\n" (regexp-replace* #rx"B" (regexp-replace* #rx"A" op (format "v~a" i)) (format "v~a" (add1 i))))))
                 (apply string-append (for/list ([i 20]) (format "  vmovdqu64 zmmword ptr [q.p + ~a], zmm.v~a\n" (* 64 i) i)))
                 "  ret\n.end"))
(define (high-register-lines text mn)
  (filter (lambda (l) (and (regexp-match? (regexp (format "^ *~a " mn)) l) (regexp-match? #px"[xyz]mm(1[6-9]|2[0-9]|3[01])\\b" l))) (string-split text "\n")))
(for ([op '("vpxor xmm.A, xmm.A, xmm.B" "movdqa xmm.A, xmm.B" "vmovdqu ymm.A, ymm.B" "vpshufb xmm.A, xmm.A, xmmword ptr [q.p + xmm.B*1]" "pxor xmm.A, xmm.B")])
  (define r (with-handlers ([exn:fail? exn-message]) (alloc (twenty-zmm op))))
  (cond [(alloc-result? r) (check-equal? (high-register-lines (emitted r) (car (string-split op))) '() op)]
        [else (check-regexp-match #rx"no form for vpshufb" r op)]))
;;   an instruction with an EVEX form still takes them
(let ([t (emitted (alloc (twenty-zmm "vpxorq xmm.A, xmm.A, xmm.B")))])
  (check-true (pair? (high-register-lines t "vpxorq")) t))
;;   written by name: refused
(for ([i '("vpxor xmm19, xmm19, xmm18" "movdqa xmm19, xmm.a" "vmovdqu ymm.a, ymm31" "pxor xmm.a, xmm16")])
  (check-exn #rx"has no EVEX form, so it cannot name registers 16-31"
             (lambda () (alloc (format ".function f export (\n  in: q.p\n)\n  .simd avx512\n  vmovdqu64 zmm.a, zmmword ptr [q.p]\n  vmovdqu64 zmm18, zmm.a\n  vmovdqu64 zmm19, zmm.a\n  vmovdqu64 zmm31, zmm.a\n  vmovdqu64 zmm16, zmm.a\n  ~a\n  vmovdqu64 zmmword ptr [q.p], zmm.a\n  ret\n.end" i)))
             i))
;;   movsd and cmpsd with xmm operands are the SSE2 instructions
(let ([r (with-handlers ([exn:fail? exn-message])
           (alloc ".function f export (\n  in: q.p\n)\n  movupd xmm.a, xmmword ptr [q.p]\n  movupd xmm.b, xmmword ptr [q.p + 16]\n  movsd xmm.a, xmm.b\n  cmpsd xmm.b, xmm.a, 1\n  movsd qword ptr [q.p + 32], xmm.b\n  movsd xmm.c, qword ptr [q.p]\n  addsd xmm.a, xmm.c\n  movupd xmmword ptr [q.p], xmm.a\n  ret\n.end"))])
  (check-true (alloc-result? r) (format "~a" r))
  (when (alloc-result? r)
    (check-equal? (cats r) '())
    (check-true (regexp-match? #rx"movsd xmm[0-9]+, xmm[0-9]+\n" (emitted r)))))
;;   movsd x, x keeps the upper element of its destination: a read of it
(check-equal? (with-handlers ([exn:fail? exn-message])
                (cats (alloc ".function f export (\n  in: q.p\n)\n  movupd xmm.s, xmmword ptr [q.p]\n  movsd xmm.a, xmm.s\n  movupd xmmword ptr [q.p], xmm.a\n  ret\n.end")))
              '(undefined-virtual-read))
(displayln "alloc-tests: EVEX register and scalar move checks passed")

;; ---- a memory operand part that does not fit an address is an error, not dropped
(for ([c '(("mov q.a, qword ptr [q.p + q.a*8 + q.p]" #rx"too many registers in an address")
           ("mov q.a, qword ptr [q.p + q.p + q.p]" #rx"too many registers in an address")
           ("mov q.a, qword ptr [q.p - table]" #rx"a symbol cannot be subtracted"))])
  (check-exn (cadr c) (lambda () (alloc (format ".function f export (\n  in: q.p\n)\n  mov q.a, 1\n  ~a\n  mov qword ptr [q.p], q.a\n  ret\n.end" (car c)))) (car c)))
(for ([i '("mov q.a, qword ptr [q.p + q.a*8 - 16]" "mov q.a, qword ptr [q.p + q.a + 8]" "mov q.a, qword ptr [q.p - 8 - 8]")])
  (check-not-exn (lambda () (alloc (format ".function f export (\n  in: q.p\n)\n  mov q.a, 1\n  ~a\n  mov qword ptr [q.p], q.a\n  ret\n.end" i))) i))
;;   {z} only next to a write mask
(for ([i '("add q.a, q.p{z}" "mov q.a, qword ptr [q.p]{z}" "vpaddd zmm.v{z}, zmm.v, zmm.v")])
  (check-exn #rx"[{]z[}] without a write mask"
             (lambda () (alloc (format ".function f export (\n  in: q.p\n)\n  .simd avx512\n  mov q.a, 1\n  vpxorq zmm.v, zmm.v, zmm.v\n  ~a\n  mov qword ptr [q.p], q.a\n  vmovdqu64 zmmword ptr [q.p], zmm.v\n  ret\n.end" i)))
             i))
(displayln "alloc-tests: operand syntax checks passed")

;; ---- the operand syntax is a closed grammar: what it does not derive is refused by the parser
(define (one i)
  (format ".function f export (\n  in: q.p\n)\n  .simd avx512\n  mov q.a, 1\n  vpxorq zmm.v, zmm.v, zmm.v\n  kxnorw k.m, k.m, k.m\n  kxnorw k.n, k.n, k.n\n  ~a\n  mov qword ptr [q.p], q.a\n  vmovdqu64 zmmword ptr [q.p], zmm.v\n  kmovw d.a, k.m\n  kmovw d.a, k.n\n  mov dword ptr [q.p], d.a\n  ret\n.end" i))
;;   -> the emitted text, or the message of the refusal
(define (verdict src) (with-handlers ([exn:fail? exn-message]) (emitted (alloc src))))
(define (check-refused cases)
  (for ([c cases])
    (define v (verdict (one (car c))))
    (check-true (and (regexp-match? #rx"^x86-(parse|regalloc): line 9: " v) (regexp-match? (cadr c) v)) (format "~a => ~a" (car c) v))))
(define (check-accepted cases)
  (for ([c cases])
    (define v (verdict (one (car c))))
    (check-true (and (not (regexp-match? #rx"^x86-" v)) (regexp-match? (cadr c) v)) (format "~a => ~a" (car c) v))))
(check-refused
 '(("mov q.a, qword ptr [q.p + ]" #rx"expected a register, a number or a symbol in an address, found \"]\"")
   ("mov q.a, qword ptr [+ q.p]" #rx"expected a register, a number or a symbol in an address, found \"[+]\"")
   ("mov q.a, qword ptr [q.p + + 8]" #rx"expected a register, a number or a symbol in an address")
   ("mov q.a, qword ptr []" #rx"expected a register, a number or a symbol in an address")
   ("mov q.a, qword ptr [q.p" #rx"expected [+], - or ] in an address, found the end of the operands")
   ("mov q.a, qword ptr [q.p]]" #rx"expected a comma or the end of the operands")
   ("mov q.a, qword ptr [q.p + q.a*8 + q.p]" #rx"too many registers in an address")
   ("mov q.a, qword ptr [q.p*2 + q.p*2]" #rx"too many registers in an address")
   ("mov q.a, qword ptr [q.p - q.a]" #rx"a register cannot be subtracted")
   ("mov q.a, qword ptr [q.p + q.a*3]" #rx"the scale of an index register is 1, 2, 4 or 8")
   ("mov q.a, qword ptr [q.p + q.a*08]" #rx"the scale of an index register")
   ("mov q.a, qword ptr [q.p + 8*q.a]" #rx"expected [+], - or ] in an address")
   ("mov q.a, qword ptr [d.p]" #rx"an address register is a 64-bit general-purpose register")
   ("mov q.a, qword ptr [q.p + d.a*4]" #rx"an address register is a 64-bit general-purpose register")
   ("mov q.a, qword ptr [eax]" #rx"an address register is a 64-bit general-purpose register")
   ("mov q.a, qword ptr [q.p + k.m]" #rx"an address register is a 64-bit general-purpose register")
   ("mov q.a, qword ptr [q.p + rsp*2]" #rx"rsp cannot be an index register")
   ("mov q.a, qword ptr [q.p + rsp]" #rx"rsp cannot be an index register")
   ("mov q.a, qword ptr [rip + q.p]" #rx"rip cannot be combined with an index register")
   ("mov q.a, qword ptr [q.p + rip*2]" #rx"rip cannot be an index register")
   ;; displacements are 32 signed bits; the terms are added up first
   ("mov q.a, qword ptr [q.p + 0x100000000]" #rx"the displacement 4294967296 does not fit in 32 signed bits")
   ("mov q.a, qword ptr [q.p - 0x80000001]" #rx"does not fit in 32 signed bits")
   ("mov q.a, qword ptr [q.p + 0x7fffffff + 1]" #rx"does not fit in 32 signed bits")
   ;; a symbol is a constant block of the file, addressed from rip
   ("mov q.a, qword ptr [q.p + table]" #rx"a symbol is addressed relative to rip")
   ("mov q.a, qword ptr [table]" #rx"a symbol is addressed relative to rip")
   ("mov q.a, qword ptr [rsp + __spill]" #rx"a symbol is addressed relative to rip")
   ("mov q.a, qword ptr [rip + table + other]" #rx"more than one symbol")
   ("mov q.a, qword ptr [rip - table]" #rx"a symbol cannot be subtracted")
   ("mov q.a, qword ptr [rip + nosuch]" #rx"nosuch is not a constant block or a function of this file, nor a label of this function")
   ;; numbers: decimal without a leading zero, 0x hexadecimal, nothing else
   ("mov q.a, 12h" #rx"\"12h\" is not a number")
   ("mov q.a, 08" #rx"\"08\" is not a number")
   ("mov q.a, 010" #rx"\"010\" is not a number")
   ("mov q.a, 0x" #rx"\"0x\" is not a number")
   ("mov q.a, 1e3" #rx"\"1e3\" is not a number")
   ("mov q.a, 0b101" #rx"\"0b101\" is not a number")
   ("mov q.a, 1_000" #rx"\"1_000\" is not a number")
   ("mov q.a, 0x10000000000000000" #rx"does not fit in 64 bits")
   ("mov q.a, 5 + 3" #rx"expected a comma or the end of the operands, found \"[+]\"")
   ("mov q.a, -q.p" #rx"expected a number after -")
   ("mov q.a, (5)" #rx"unexpected character \"[(]\"")
   ("mov q.a, $5" #rx"unexpected character \"[$]\"")
   ("mov q.a, 'a'" #rx"unexpected character")
   ;; every token belongs to an operand
   ("mov q.a,, q.p" #rx"expected an operand, found \",\"")
   ("mov q.a, q.p," #rx"an operand is missing after the last comma")
   ("mov q.a q.p" #rx"expected a comma or the end of the operands, found \"q.p\"")
   ("mov q.a, qword ptr [q.p] 5" #rx"expected a comma or the end of the operands, found \"5\"")
   ("mov q.a, byte ptr q.p" #rx"expected \\[ after byte ptr")
   ("mov q.a, qword [q.p]" #rx"expected ptr after qword")
   ("mov q.a, offset q.p" #rx"\"offset\" is not an operand of this assembler")
   ("mov q.a.b, 1" #rx"bad virtual register \"q.a.b\"")
   ("mov x.a, 1" #rx"no form for")
   ("mov q.a, cs" #rx"\"cs\" is not an operand of this assembler")
   ("mov q.a, qword ptr [q.p + - q.a]" #rx"expected a register, a number or a symbol")
   ("mov q.a, qword ptr [q.p + --8]" #rx"expected a register, a number or a symbol")
   ;; decorators
   ("vpaddd zmm.v{k8}, zmm.v, zmm.v" #rx"unknown decorator starting with \"k8\"")
   ("vpaddd zmm.v{k.m}{k.n}, zmm.v, zmm.v" #rx"a decorator is given twice")
   ("vpaddd zmm.v{k.m, zmm.v, zmm.v" #rx"expected }")
   ("vpaddd zmm.v{}, zmm.v, zmm.v" #rx"unknown decorator")
   ("vpaddd zmm.v{q.a}, zmm.v, zmm.v" #rx"a write mask is a k register")
   ("vpaddd zmm.v{1to16}, zmm.v, zmm.v" #rx"[{]1toN[}] belongs to a memory operand")
   ("vpaddd zmm.v, zmm.v, dword ptr [q.p]{1to3}" #rx"bad broadcast [{]1to3[}]")
   ("vpaddd zmm.v, zmm.v, dword ptr [q.p]{1to016}" #rx"bad broadcast")
   ("vaddpd zmm.v{rn-sae}, zmm.v, zmm.v" #rx"written as an operand of their own")
   ("vaddpd zmm.v, zmm.v, {rn-sae}, zmm.v" #rx"follows the last vector register operand")
   ("vaddpd {rn-sae}, zmm.v, zmm.v" #rx"follows the last vector register operand")
   ;; the one place the assemblers take it: before a general-purpose source, not after it
   ("vcvtsi2sd xmm.v, xmm.v, q.a, {rn-sae}" #rx"follows the last vector register operand")
   ("vcvtusi2ss xmm.v, xmm.v, d.a, {rz-sae}" #rx"follows the last vector register operand")
   ("vcvtsi2sd xmm.v, xmm.v, {rn-sae}, dword ptr [q.p]" #rx"no form for|does not take")
   ("vaddpd zmm.v, zmm.v, zmm.v, {rx-sae}" #rx"unknown rounding decorator [{]rx-sae[}]")
   ("vaddpd zmm.v, zmm.v, zmm.v, {rn-sae}, {rn-sae}" #rx"more than one rounding decorator")))
(check-accepted
 '(("mov q.a, qword ptr [q.p + q.a*8 - 16]" #rx"mov r[a-z0-9]+, qword ptr \\[rdi [+] r[a-z0-9]+[*]8 - 16\\]\n")
   ("mov q.a, qword ptr [q.p + q.a + 8]" #rx"\\[rdi [+] r[a-z0-9]+ [+] 8\\]\n")
   ("mov q.a, qword ptr [ q.p+8 -  8 - 8 ]" #rx"qword ptr \\[rdi - 8\\]\n")
   ("mov q.a, qword ptr [q.p + -8]" #rx"qword ptr \\[rdi - 8\\]\n")
   ("mov q.a, qword ptr [q.p - -8]" #rx"qword ptr \\[rdi [+] 8\\]\n")
   ("mov q.a, qword ptr [q.p + ${0 - 16}]" #rx"qword ptr \\[rdi - 16\\]\n")
   ("MOV RAX, QWORD PTR [RDI + 0X1f]" #rx"mov rax, qword ptr \\[rdi [+] 31\\]\n")
   ("mov q.a, qword ptr [q.p + 0x7fffffff]" #rx"\\[rdi [+] 2147483647\\]")
   ("mov q.a, qword ptr [q.p - 0x80000000]" #rx"\\[rdi - 2147483648\\]")
   ("mov q.a, qword ptr [q.a*8]" #rx"qword ptr \\[r[a-z0-9]+[*]8\\]\n")
   ("mov q.a, - 0x10" #rx"mov r[a-z0-9]+, -0x10\n")
   ("mov q.a, 0" #rx"mov r[a-z0-9]+, 0x0\n")
   ("vpaddd zmm.v {k.m} {z}, zmm.v, zmm.v" #rx"vpaddd zmm[0-9]+[{]k[1-7][}][{]z[}], zmm")))
;;   a constant block of the file is addressed by name from rip
(let ([src (lambda (i) (format ".rodata tbl align=16\n  .quad 1, 2\n.end\n.function f export (\n  in: q.p\n)\n  ~a\n  mov qword ptr [q.p], q.a\n  ret\n.end" i))])
  (check-regexp-match #rx"mov rax, qword ptr \\[rip [+] tbl [+] 8\\]\n" (verdict (src "mov q.a, qword ptr [rip + tbl + 8]")))
  (check-regexp-match #rx"lea rax, \\[rip [+] tbl\\]\n" (verdict (src "lea q.a, [rip + tbl]")))
  (check-regexp-match #rx"a symbol is addressed relative to rip" (verdict (src "mov q.a, qword ptr [q.p + tbl]")))
  (check-regexp-match #rx"does not fit in 32 signed bits" (verdict (src "mov q.a, qword ptr [rip + tbl + 0x80000000]"))))
;;   the lines of a constant block, and the names the file defines
(define (parse-verdict src) (with-handlers ([exn:fail? exn-message]) (parse-string src 'test) "parsed"))
(for ([c '((".rodata t\n  .long 08\n.end" #rx"\"08\" is not a number")
           (".rodata t\n  .byte 256\n.end" #rx"256 does not fit in the 8 bits of .byte")
           (".rodata t\n  .byte -129\n.end" #rx"does not fit")
           (".rodata t\n  .long 1,,2\n.end" #rx"is not a number")
           (".rodata t\n  .long 1 2\n.end" #rx"is not a number")
           (".rodata t\n  .ascii \"x\"\n.end" #rx"a constant block holds")
           (".rodata t\n  .quad sym\n.end" #rx"is not a number")
           (".rodata t align=24\n  .quad 1\n.end" #rx"the alignment of a constant block is a power of two")
           (".rodata xmm0\n  .quad 1\n.end" #rx"constant block xmm0: the assembler or the C preprocessor reads this name as a register, a keyword or a macro")
           (".function rax export (\n)\n  ret\n.end" #rx"function rax: the assembler or the C preprocessor reads this name")
           (".function f export (\n)\nptr:\n  ret\n.end" #rx"label ptr: the assembler or the C preprocessor reads this name")
           (".function f export (\n)\n  .call cs()\n  ret\n.end" #rx"call target cs: the assembler or the C preprocessor reads this name")
           ;; alignments the assemblers refuse
           (".rodata t align=4294967296\n  .quad 1\n.end" #rx"a power of two, at most 2\\^31")
           (".function f export (\n)\n  .p2align 32\n  ret\n.end" #rx".p2align 32: the exponent is at most 31")
           (".function f export (\n)\n  .p2align 40\n  ret\n.end" #rx"the exponent is at most 31")
           (".function f export (\n)\n  .align 4294967296\n  ret\n.end" #rx"a power of two, at most 2\\^31")
           (".function f export (\n)\n  .align 0\n  ret\n.end" #rx"a power of two")
           (".rodata t align=2147483648\n  .quad 1\n.end\n.function f export (\n)\n  .p2align 31\n  .align 2147483648\n  ret\n.end" #rx"^parsed$")
           ;; a function name is an identifier without a dot
           (".function f.cold export (\n)\n  ret\n.end" #rx"cannot parse")
           (".function f export (\n)\n  .call g(,)\n  ret\n.end" #rx"expected an operand")
           (".function f export (\n)\n  .p2align 04\n  ret\n.end" #rx"not a number")
           (".function f export (\n)\n  .frame 010\n  ret\n.end" #rx"not a number")
           (".function f export (\n  in: q.a{z}\n)\n  ret\n.end" #rx"unknown decorator|a signature names registers")
           (".function f export (\n  in: 5\n)\n  ret\n.end" #rx"a signature names registers")
           (".function f export (\n)\n  ret\n.end\n.function f export (\n)\n  ret\n.end" #rx"f is defined more than once")
           (".rodata t\n  .quad -1, 0xffffffffffffffff, 0X10\n  .byte 255, -128\n.end\n.function f export (\n)\n  .p2align 4\n  ret\n.end" #rx"^parsed$"))])
  (check-regexp-match (cadr c) (parse-verdict (car c)) (car c)))
(displayln "alloc-tests: operand grammar checks passed")

;; ---- an immediate fits the field of a form the operands match (x86/util/operand-check.rkt)
(check-refused
 '(("mov b.a, 300" #rx"the immediate 300 does not fit: this instruction takes 8 bits")
   ("mov al, 300" #rx"the immediate 300 does not fit")
   ("mov b.a, -129" #rx"does not fit")
   ("add q.a, 0x100000000" #rx"the immediate 4294967296 does not fit: this instruction takes .*32 bits sign-extended to 64")
   ("add q.a, 0x80000000" #rx"does not fit")
   ("add q.a, -0x80000001" #rx"does not fit")
   ("add d.a, 0x100000000" #rx"does not fit")
   ("add w.a, 0x10000" #rx"does not fit")
   ("shl q.a, 256" #rx"the immediate 256 does not fit: this instruction takes .*8 bits")
   ("shl q.a, -129" #rx"does not fit")
   ("rorx q.a, q.p, 256" #rx"does not fit")
   ("mov qword ptr [q.p], 0x80000000" #rx"does not fit")
   ("mov dword ptr [q.p], 0x100000000" #rx"does not fit")
   ("imul q.a, q.a, 0x80000000" #rx"does not fit")
   ("test q.a, 0xffffffff" #rx"does not fit")
   ("mov d.a, 0x1ffffffff" #rx"does not fit")
   ("vpshufd zmm.v, zmm.v, 256" #rx"does not fit")
   ("vpternlogd zmm.v, zmm.v, zmm.v, 0x100" #rx"does not fit")))
(check-accepted
 '(("mov q.a, 0xffffffffffffffff" #rx"mov r[a-z0-9]+, 0xffffffffffffffff\n")
   ("mov q.a, -0x8000000000000000" #rx"-0x8000000000000000\n")
   ("mov q.a, 0x100000000" #rx"0x100000000\n")
   ("add q.a, -1" #rx"add r[a-z0-9]+, -0x1\n")
   ("add q.a, 0xffffffffffffffff" #rx"0xffffffffffffffff\n")
   ("add q.a, 0x7fffffff" #rx"0x7fffffff\n")
   ("add q.a, -0x80000000" #rx"-0x80000000\n")
   ("add d.a, 0xffffffff" #rx"0xffffffff\n")
   ("add w.a, 0xffff" #rx"0xffff\n")
   ("and b.a, 255" #rx"0xff\n")
   ("mov b.a, -128" #rx"-0x80\n")
   ("mov d.a, 0xffffffff" #rx"0xffffffff\n")
   ("mov qword ptr [q.p], -1" #rx"qword ptr \\[rdi\\], -0x1\n")
   ("mov qword ptr [q.p], 0x7fffffff" #rx"0x7fffffff\n")
   ("shl q.a, 63" #rx"0x3f\n")
   ("shl q.a, 1" #rx"shl r[a-z0-9]+, 0x1\n")
   ("shl q.a, 255" #rx"0xff\n")
   ("rorx q.a, q.p, 63" #rx"rorx r[a-z0-9]+, rdi, 0x3f\n")
   ("vpshufd zmm.v, zmm.v, 255" #rx"0xff\n")
   ("vpshufd zmm.v, zmm.v, -1" #rx"-0x1\n")))
(displayln "alloc-tests: immediate range checks passed")

;; ---- decorators and size keywords agree with the instruction form
(check-accepted
 '(("vaddpd zmm.v, zmm.v, zmm.v, {rn-sae}" #rx"vaddpd zmm[0-9]+, zmm[0-9]+, zmm[0-9]+, [{]rn-sae[}]\n")
   ("vaddpd zmm.v{k.m}{z}, zmm.v, zmm.v, {RZ-SAE}" #rx"vaddpd zmm[0-9]+[{]k[1-7][}][{]z[}], zmm[0-9]+, zmm[0-9]+, [{]rz-sae[}]\n")
   ("vcmppd k.n, zmm.v, zmm.v, {sae}, 8" #rx"vcmppd k[1-7], zmm[0-9]+, zmm[0-9]+, [{]sae[}], 0x8\n")
   ("vcvtsd2si q.a, xmm.v, {ru-sae}" #rx"vcvtsd2si r[a-z0-9]+, xmm[0-9]+, [{]ru-sae[}]\n")
   ("vpaddq zmm.v, zmm.v, qword ptr [q.p]{1to8}" #rx"qword ptr \\[rdi\\][{]1to8[}]\n")
   ("vpaddq zmm.v, zmm.v, [q.p]{1to8}" #rx", \\[rdi\\][{]1to8[}]\n")
   ("vpaddd ymm.v, ymm.v, [q.p]{1to8}" #rx"[{]1to8[}]\n")
   ("vpaddd zmm.v{k.m}, zmm.v, [q.p]{1to16}" #rx"[{]1to16[}]\n")
   ("vcvtpd2ps xmm.v, [q.p]{1to2}" #rx"[{]1to2[}]\n")
   ("vcvtpd2ps xmm.v, [q.p]{1to4}" #rx"[{]1to4[}]\n")
   ("vcvtpd2ps xmm.v, ymmword ptr [q.p]" #rx"ymmword ptr")
   ("vcvtpd2ps xmm.v, xmmword ptr [q.p]" #rx"xmmword ptr")))
(check-refused
 '(("vaddpd zmm.v, zmm.v, zmm.v, {sae}" #rx"vaddpd does not take [{]sae[}] [(]it takes [{]rn-sae[}]")
   ("vcmppd k.n, zmm.v, zmm.v, {rn-sae}, 8" #rx"vcmppd does not take a rounding mode [(]it takes [{]sae[}][)]")
   ("vpaddd zmm.v, zmm.v, zmm.v, {rn-sae}" #rx"vpaddd does not take [{]sae[}] or a rounding mode")
   ("vaddpd ymm.v, ymm.v, ymm.v, {rn-sae}" #rx"vaddpd does not take")
   ("vpaddq zmm.v, zmm.v, qword ptr [q.p]{1to16}" #rx"vpaddq does not take this [{]1toN[}] broadcast [(]with these operands: [{]1to8[}][)]")
   ("vpaddq zmm.v, zmm.v, dword ptr [q.p]{1to8}" #rx"dword ptr: the memory operand of this instruction is 8 bytes per broadcast element")
   ("vpaddb zmm.v, zmm.v, [q.p]{1to32}" #rx"vpaddb does not take a [{]1toN[}] broadcast")
   ("vcvtpd2ps xmm.v, [q.p]{1to8}" #rx"with these operands: [{]1to2[}] or [{]1to4[}]")
   ("mov q.a, qword ptr [q.p]{1to8}" #rx"mov does not take a [{]1toN[}] broadcast")
   ("vpaddd zmm.v, zmm.v{k.m}, zmm.v" #rx"vpaddd does not take a write mask [(]it goes on the first operand")
   ("vpcmpeqd k.n{k.m}{z}, zmm.v, zmm.v" #rx"vpcmpeqd does not take [{]z[}]")
   ("add q.a{k.m}, q.p" #rx"no form for|does not take a write mask")
   ("vmovdqu ymm.v, xmmword ptr [q.p]" #rx"xmmword ptr: the memory operand of this instruction is 32 bytes")
   ("vpaddd zmm.v, zmm.v, ymmword ptr [q.p]" #rx"ymmword ptr: the memory operand of this instruction is 64 bytes")
   ("mov q.a, qword ptr [xmm.v]" #rx"no form for")
   ("mov q.a, qword ptr [q.p + xmm.v*4]" #rx"no form for")
   ("vpgatherdd zmm.v{k.m}, [q.p + q.a*4]" #rx"no form for")))
;;   the general-purpose operands of an instruction have the widths one operand size gives them
(check-refused
 '(("add q.a, d.a" #rx"the general-purpose operands do not have the widths one operand size gives them")
   ("mov q.a, d.a" #rx"do not have the widths")
   ("mov rax, edx" #rx"do not have the widths")
   ("imul q.a, d.a, 5" #rx"do not have the widths")
   ("add q.a, dword ptr [q.p]" #rx"do not have the widths")
   ("cmovz d.a, q.p" #rx"do not have the widths")
   ("movsxd q.a, q.p" #rx"do not have the widths")
   ;; encodings the assembler does not spell
   ("movzx w.a, w.a" #rx"do not have the widths")
   ("movsx w.a, word ptr [q.p]" #rx"do not have the widths")
   ("movsxd d.a, d.a" #rx"do not have the widths")
   ("mov ymmword ptr [q.p], d.a" #rx"no form for|do not have the widths|memory operand")
   ;; bswap of a 16-bit register: the assembler refuses it and the result is undefined
   ("bswap w.a" #rx"bswap is not written with operands of these widths")
   ("bswap ax" #rx"bswap is not written with operands of these widths")
   ("bswap r9w" #rx"bswap is not written with operands of these widths")
   ("crc32 q.a, d.a" #rx"do not have the widths")
   ("crc32 q.a, dword ptr [q.p]" #rx"do not have the widths")
   ("mov b.a, 0x100" #rx"this instruction takes 8 bits$")))
(check-accepted
 '(("movsxd q.a, d.a" #rx"movsxd r[a-z0-9]+, e[a-z]+\n")
   ("movzx q.a, b.a" #rx"movzx r[a-z0-9]+, [a-z]+l\n")
   ("movzx w.a, b.a" #rx"movzx [a-z]+, [a-z]+l\n")
   ("bswap d.a" #rx"bswap e[a-z]+\n")
   ("bswap q.a" #rx"bswap r[a-z0-9]+\n")
   ("movsxd q.a, dword ptr [q.p]" #rx"movsxd r[a-z0-9]+, dword ptr")
   ("movzx d.a, word ptr [q.p]" #rx"movzx e[a-z]+, word ptr")
   ("crc32 q.a, b.a" #rx"crc32 r[a-z0-9]+, [a-z]+l\n")
   ("crc32 d.a, w.a" #rx"crc32 e[a-z]+, [a-z]+\n")
   ("crc32 d.a, word ptr [q.p]" #rx"crc32 e[a-z]+, word ptr \\[rdi\\]\n")
   ("crc32 q.a, qword ptr [q.p]" #rx"crc32 r[a-z0-9]+, qword ptr")
   ("add d.a, dword ptr [q.p]" #rx"add e[a-z]+, dword ptr")))
;;   a mask named only as a decorator is a register of the function (read before it is written here)
(check-equal? (cats (alloc (one "vpbroadcastd zmm.v{k.never}, dword ptr [q.p + 8]"))) '(undefined-virtual-read))
(displayln "alloc-tests: decorator and size keyword checks passed")

;; ---- an instruction set that no .simd level declares is a suspicious record (default: error)
;;   vaddbf16 is AVX10.2's bf16 set (AVX10_2_BF16_512), which is a different instruction set from
;;   AVX512-BF16 (AVX512_BF16_*, the vdpbf16ps group below): no Zen 5 and no listed extension has
;;   it, so it stays the example of a set outside the whitelist even now that AVX512-BF16 is in it.
(let ([r (alloc (one "vaddbf16 zmm.v, zmm.v, zmm.v"))])
  (check-equal? (cats r) '(isa-beyond-simd-level))
  (check-regexp-match #rx"belongs to the instruction set AVX10_2_BF16_512, which no .simd level has and which is not a listed extension" (diagnostic-message (car (alloc-result-diagnostics r))))
  (check-equal? (diagnostic-action (make-diagnostic-policy diag-table #f '()) (car (alloc-result-diagnostics r))) 'error)
  (check-equal? (diagnostic-action (make-diagnostic-policy diag-table #f '((isa-beyond-simd-level . report))) (car (alloc-result-diagnostics r))) 'report))
(check-equal? (cats (alloc (one "vaddpd zmm.v, zmm.v, zmm.v"))) '())
(check-equal? (cats (alloc (one "vpaddb zmm.v, zmm.v, zmm.v"))) '())
;;   the sets are a list of what is admitted (config/x86-isa-levels.rktd), not of what is refused:
;;   AVX-512 sets outside F/BW/CD/DQ and their run-time-tested extensions are noted as well
(for ([i '("vpdpbusd zmm.v, zmm.v, zmm.v"            ; AVX512_VNNI
           "vpdpbssd zmm.v, zmm.v, zmm.v"            ; AVX512_VNNI_INT8
           "vpdpwsud zmm.v, zmm.v, zmm.v"            ; AVX512_VNNI_INT16
           "vmpsadbw zmm.v, zmm.v, zmm.v, 0"         ; AVX512_MEDIAX
           "vminmaxpd zmm.v, zmm.v, zmm.v, 1"        ; AVX512_MINMAX
           "vsm4key4 zmm.v, zmm.v, zmm.v"            ; SM4_512
           "vdpphps zmm.v, zmm.v, zmm.v"             ; AVX512_VNNI_FP16
           "vgf2p8mulb zmm.v, zmm.v, zmm.v"          ; AVX512_GFNI
           "vpermb zmm.v, zmm.v, zmm.v"              ; AVX512_VBMI
           "vaddph zmm.v, zmm.v, zmm.v"              ; AVX512_FP16
           "rdrand q.a")])
  (check-equal? (cats (alloc (one i))) '(isa-beyond-simd-level) i))
;;   the levels and the extensions the kernels' callers test for: nothing is noted
(for ([i '("vaesenc zmm.v, zmm.v, zmm.v" "vpclmulqdq zmm.v, zmm.v, zmm.v, 0x11" "vpmadd52luq zmm.v, zmm.v, zmm.v"
           "shlx q.a, q.a, q.p" "adcx q.a, q.p" "andn q.a, q.a, q.p" "popcnt q.a, q.p" "lzcnt q.a, q.p" "movbe q.a, qword ptr [q.p]"
           "vpternlogq zmm.v, zmm.v, zmm.v, 0x96" "kaddq k.m, k.m, k.n" "vpconflictd zmm.v, zmm.v"
           ;; AVX512-BF16 (AVX512_BF16_128/256/512): the whole set is these three instruction
           ;; classes, at all three vector lengths, with the write mask and the broadcast the
           ;; table's forms carry. Listed as an extension for callers outside rktcrypto.
           "vdpbf16ps zmm.v, zmm.v, zmm.v" "vdpbf16ps zmm.v{k.m}{z}, zmm.v, zmm.v"
           "vdpbf16ps zmm.v, zmm.v, [q.p]{1to16}" "vdpbf16ps zmm.v{k.m}{z}, zmm.v, [q.p]{1to16}"
           "vdpbf16ps ymm.v, ymm.v, [q.p]{1to8}" "vdpbf16ps xmm.v, xmm.v, [q.p]{1to4}"
           "vcvtneps2bf16 ymm.w, zmm.v" "vcvtne2ps2bf16 zmm.w, zmm.v, zmm.v")])
  (check-equal? (cats (alloc (one i))) '() i))
;;   the broadcast of vdpbf16ps follows the element count of the form it matched, as it did
;;   before the set was whitelisted (the whitelist decides nothing about operand shapes)
(check-refused
 '(("vdpbf16ps zmm.v, zmm.v, [q.p]{1to8}" #rx"vdpbf16ps does not take this [{]1toN[}] broadcast [(]with these operands: [{]1to16[}][)]")
   ("vdpbf16ps zmm.v, zmm.v, qword ptr [q.p]{1to16}" #rx"qword ptr: the memory operand of this instruction is 4 bytes per broadcast element")))
;;   the data file is checked when it is read
(check-exn #rx"level avx2 is missing" (lambda () (datum->isa-classes '((level sse I86) (level avx512 AVX512F_512)))))
(check-exn #rx"I86 is listed twice" (lambda () (datum->isa-classes '((level sse I86) (level avx2 I86) (level avx512 AVX512F_512)))))
(check-exn #rx"unknown level avx" (lambda () (datum->isa-classes '((level avx AVX)))))
(check-equal? (hash-ref (datum->isa-classes '((level sse I86) (level avx2 AVX) (level avx512 AVX512F_512) (extension SHA))) 'SHA) 'extension)
;;   every set the file names is one the table has (a misspelt name would admit nothing)
(let* ([read-all (lambda (f) (call-with-input-file f (lambda (p) (let loop () (let ([d (read p)]) (if (eof-object? d) '() (cons d (loop))))))))]
       [listed (for*/list ([e (read-all (build-path x86-config-dir "x86-isa-levels.rktd"))] [n (if (eq? (car e) 'level) (cddr e) (cdr e))]) n)]
       [table (call-with-input-file (build-path x86-config-dir 'up "x86" "data" "xed-x86.rktd") read)]
       [sets (for*/list ([e table] [f (hash-ref (cdr e) 'forms)]) (car f))])
  (check-equal? (filter (lambda (n) (not (memq n sets))) listed) '()))
(displayln "alloc-tests: instruction set checks passed")

;; ---- an immediate the field holds but the instruction has no meaning for is a suspicious record
(for ([i '("shl q.a, 64" "shl q.a, -1" "sar d.a, 32" "rol b.a, 8" "shld q.a, q.p, 64" "rorx q.a, q.p, 64"
           "bt q.a, 64" "bts dword ptr [q.p], 32"
           ;; 8- and 16-bit operands: the count is masked to 5 bits, so these are defined, and odd
           "shl b.a, 8" "shr w.a, 31" "sar w.a, 16" "rol w.a, 20" "ror b.a, 9"
           ;; rcl/rcr rotate the operand and CF: 9 and 17 bits
           "rcl b.a, 9" "rcr w.a, 17" "rcl d.a, 32" "rcr q.a, 64"
           ;; shld/shrd: a count above the operand size is undefined
           "shld w.a, w.a, 17" "shrd w.a, w.a, 31" "shld d.a, d.a, 32"
           "vpextrd d.a, xmm.v, 4" "vpinsrb xmm.v, xmm.v, d.a, 16" "vpextrq q.a, xmm.v, 2"
           "vcmpps k.n, zmm.v, zmm.v, 32" "vpcmpud k.n, zmm.v, zmm.v, 8"
           "vpclmulqdq zmm.v, zmm.v, zmm.v, 2" "vextracti32x4 xmm.v, ymm.v, 2" "vextracti64x4 ymm.v, zmm.v, 2")])
  (check-equal? (cats (alloc (one i))) '(immediate-semantic-range) i))
(for ([i '("shl q.a, 63" "shl q.a, 0" "sar d.a, 31" "rol b.a, 7" "shld q.a, q.p, 63" "bt q.a, 63" "bts dword ptr [q.p], 31"
           "shl b.a, 7" "sar w.a, 15"
           ;; a count equal to the width is a rotation of its own for rcl/rcr on 8 and 16 bits
           "rcl b.a, 8" "rcr w.a, 16" "rcl d.a, 31" "rcr q.a, 63"
           ;; and defined for a 16-bit shld/shrd (the destination becomes the source)
           "shld w.a, w.a, 16" "shrd w.a, w.a, 16" "shld d.a, d.a, 31"
           "vpextrd d.a, xmm.v, 3" "vpinsrb xmm.v, xmm.v, d.a, 15" "vcmpps k.n, zmm.v, zmm.v, 31" "vpcmpud k.n, zmm.v, zmm.v, 7"
           "vpclmulqdq zmm.v, zmm.v, zmm.v, 0x11" "vextracti32x4 xmm.v, zmm.v, 3" "vextracti32x4 xmm.v, ymm.v, 1"
           ;; every bit of these means something
           "vpshufd zmm.v, zmm.v, 255" "vpternlogq zmm.v, zmm.v, zmm.v, 255" "vpsllq zmm.v, zmm.v, 64")])
  (check-equal? (cats (alloc (one i))) '() i))
;;   the record says what the processor does with the value
(for ([c '(("shl q.a, 64" #rx"uses the low 6 bits of the count 64, which is 0; the instruction shifts by 0$")
           ("shl b.a, 8" #rx"^a count of 8 shifts all 8 bits of the operand out: the result does not depend on the operand")
           ("rol w.a, 20" #rx"^a count of 20 rotates the 16-bit operand by 20 mod 16 = 4 ")
           ("rcl b.a, 9" #rx"^a count of 9 rotates the 9 bits of the operand and CF by 9 mod 9 = 0$")
           ("rcr w.a, 17" #rx"rotates the 17 bits of the operand and CF by 17 mod 17 = 0$")
           ("shld w.a, w.a, 17" #rx"^a count of 17 is greater than the 16 bits of the operand: the result and the flags are undefined$")
           ("shld d.a, d.a, 32" #rx"uses the low 5 bits of the count 32, which is 0; the instruction shifts by 0$")
           ("bt d.a, 32" #rx"the processor uses the offset mod 32, which is bit 0$")
           ("vpextrd d.a, xmm.v, 4" #rx"^the immediate 4 is outside 0 to 3, the values the instruction defines for it$"))])
  (check-regexp-match (cadr c) (diagnostic-message (car (alloc-result-diagnostics (alloc (one (car c)))))) (car c)))
(let ([r (alloc (one "shl q.a, 64"))])
  (check-regexp-match #rx"shl rax, 0x40\n" (emitted r))
  (check-equal? (diagnostic-action (make-diagnostic-policy diag-table #f '()) (car (alloc-result-diagnostics r))) 'report))
(displayln "alloc-tests: immediate meaning checks passed")

;; ---- names the assemblers or the preprocessor would read as something else (config/x86-assembler-names.rktd)
(for ([n '("riz" "eiz" "RIZ" "db0" "db15" "ssp" "fpsr" "fpcr" "mxcsr" "dirflag" "tmmcfg" "r31d" "k7" "zmm31" "st"
           "offset" "mmword" "flat" "near" "linux" "unix" "__spill" "__x86_64__" "_Static")])
  (check-regexp-match #rx"reads this name as a register, a keyword or a macro" (parse-verdict (format ".rodata ~a\n  .quad 1\n.end" n)) n)
  (check-regexp-match #rx"reads this name as a register, a keyword or a macro" (parse-verdict (format ".function ~a export (\n)\n  ret\n.end" n)) n)
  (check-regexp-match #rx"reads this name as a register, a keyword or a macro" (parse-verdict (format ".function f export (\n)\n  .call ~a()\n  ret\n.end" n)) n))
(for ([n '("riz_tbl" "_f" "probe" "k8" "db16" "zmm32" "spill" "_spill" "rktcrypto_sha256_blocks_x86")])
  (check-equal? (parse-verdict (format ".rodata ~a\n  .quad 1\n.end" n)) "parsed" n))
;;   the table is checked when it is read
(check-exn #rx"is not a lower-case identifier" (lambda () (datum->assembler-names '((g "src" (registers RAX))))))
(check-exn #rx"bad group" (lambda () (datum->assembler-names '((g (registers rax))))))
(check-exn #rx"the table is empty" (lambda () (datum->assembler-names '())))
;;   the allocator's spill slots are marked by a value no source text produces: a symbol of
;;   any name in an address is printed as that name
(check-equal? (operand->text '(mem (reg rip) #f 1 8 __spill qword ())) "qword ptr [rip + __spill + 8]")
(check-false (spill-area? '__spill))
(displayln "alloc-tests: reserved name checks passed")

;; ---- addresses: a displacement alone, and the names an address may hold
(check-accepted
 '(("mov q.a, qword ptr [0]" #rx"mov rax, qword ptr \\[0\\]\n")
   ("mov q.a, qword ptr [16]" #rx"mov rax, qword ptr \\[16\\]\n")
   ("mov q.a, qword ptr [-8]" #rx"mov rax, qword ptr \\[-8\\]\n")
   ("vpaddd zmm.v, zmm.v, dword ptr [q.p]{1TO16}" #rx"dword ptr \\[rdi\\][{]1to16[}]\n")
   ("vpaddd zmm.v{K.M}{Z}, zmm.v, zmm.v" #rx"zmm[0-9]+[{]k[1-7][}][{]z[}]")
   ("vaddpd zmm.v, zmm.v, zmm.v, {RN-SAE}" #rx", [{]rn-sae[}]\n")
   ("vcvtsi2sd xmm.v, xmm.v, {rn-sae}, q.a" #rx"vcvtsi2sd xmm[0-9]+, xmm[0-9]+, [{]rn-sae[}], rax\n")
   ("vcvtusi2ss xmm.v, xmm.v, {rz-sae}, d.a" #rx", [{]rz-sae[}], eax\n")
   ("vcvtsd2si q.a, xmm.v, {ru-sae}" #rx"vcvtsd2si rax, xmm[0-9]+, [{]ru-sae[}]\n")))
(let ([src (lambda (body) (format ".rodata tbl align=16\n  .quad 1, 2\n.end\n.function g export (\n)\n  ret\n.end\n.function f export (\n  in: q.p\n)\n~a  mov qword ptr [q.p], q.a\n  ret\n.end" body))]
      [last-fn (lambda (src) (with-handlers ([exn:fail? exn-message])
                               (emitted (allocate-fn (last (filter fn? (parse-string src 'test))) (x86-abi 'sysv)))))])
  ;; a label of the function prints as the function's local label, a function as its name
  (check-regexp-match #rx"lea rax, \\[rip [+] [.]Lf_L1\\]\n" (last-fn (src "  lea q.a, [rip + L1]\nL1:\n")))
  (check-regexp-match #rx"lea rax, \\[rip [+] [.]Lf_L1 [+] 4\\]\n" (last-fn (src "L1:\n  lea q.a, [rip + L1 + 4]\n")))
  (check-regexp-match #rx"lea rax, \\[rip [+] g\\]\n" (last-fn (src "  lea q.a, [rip + g]\n")))
  (check-regexp-match #rx"lea rax, \\[rip [+] f\\]\n" (last-fn (src "  lea q.a, [rip + f]\n")))
  ;; a name the file does not define, a label of another function, a label that hides a block
  (check-regexp-match #rx"L2 is not a constant block or a function of this file, nor a label of this function" (last-fn (src "  lea q.a, [rip + L2]\nL1:\n")))
  (check-regexp-match #rx"memcpy is not a constant block or a function" (last-fn (src "  lea q.a, [rip + memcpy]\n")))
  (check-regexp-match #rx"the label tbl has the name of a function or constant block" (last-fn (src "  lea q.a, [rip + tbl]\ntbl:\n"))))
(displayln "alloc-tests: address name checks passed")

;; ---- a call goes to a function, and the names the emitter prints are one name each
(for ([c '((".function f export (\n)\n  .call L1()\nL1:\n  ret\n.end" #rx"line 3: .call L1\\(\\): L1 is a label, not a function")
           (".function f export (\n)\n  call L1\nL1:\n  ret\n.end" #rx"line 3: call L1: L1 is a label, not a function")
           (".function g export (\n)\nL1:\n  ret\n.end\n.function f export (\n)\n  .call L1()\n  ret\n.end" #rx"L1 is a label, not a function")
           (".rodata tbl\n  .quad 1\n.end\n.function f export (\n)\n  .call tbl()\n  ret\n.end" #rx"tbl is a constant block, not a function")
           ;; label b_c of _a and label c of _a_b would both be .L_a_b_c
           (".function _a export (\n)\nb_c:\n  ret\n.end\n.function _a_b export (\n)\nc:\n  ret\n.end"
            #rx"line 8: label c of _a_b and label b_c of _a \\(line 3\\) are both printed as .L_a_b_c")
           (".function f export (\n)\n  ret\n.end\n.rodata f\n  .quad 1\n.end" #rx"f is defined more than once")
           ;; a function named like the printed name of a label cannot be written: .L is not a name
           (".function .L_a_b export (\n)\n  ret\n.end" #rx"x86-parse")
           ;; a function of the file and a name the file does not define are called as before
           (".function g export (\n)\n  ret\n.end\n.function f export (\n)\n  .call g()\n  .call memcpy()\n  ret\n.end" #rx"^parsed$")
           (".function _a export (\n)\nb:\n  ret\n.end\n.function _a_b export (\n)\nb:\n  ret\n.end" #rx"^parsed$"))])
  (check-regexp-match (cadr c) (parse-verdict (car c)) (car c)))
(displayln "alloc-tests: call target and printed name checks passed")

;; ---- a spilled mask is moved with kmovw where the function has no AVX512BW instruction
;;   (mask-pressure 6 above: kmovw). With an AVX512BW instruction in the function: kmovq.
(let ([t (verdict (regexp-replace #rx"  vpaddd zmm.b" (mask-pressure 6) "  vpaddb zmm.a, zmm.a, zmm.a\n  vpaddd zmm.b"))])
  (check-true (regexp-match? #rx"kmovq k7, qword ptr \\[rsp" t) t)
  (check-false (regexp-match? #rx"kmovw k7, word ptr" t)))
;;   a mask some instruction may have written more than 16 bits of, and no AVX512BW in sight
(let ([t (verdict (regexp-replace #rx"  kxnorw k.m, k.m, k.m\n" (mask-pressure 6) "  vpshufbitqmb k.m, zmm.a, zmm.a\n"))])
  (check-regexp-match #rx"the mask m has to be kept in memory, and how many of its bits are in use cannot be told" t))
(displayln "alloc-tests: mask spill checks passed")

;; ---- the driver: an input file that does not exist is an error of the command line
;; (the test starts the driver as a program; it does not require it)
(define-runtime-path rktasm-root "../..")
(define x86-driver (build-path rktasm-root "driver" (string-append "x86-as" ".rkt")))
(let* ([err (open-output-string)]
       [ok (parameterize ([current-error-port err] [current-output-port (open-output-nowhere)])
             (system* (let ([p (find-system-path 'exec-file)]) (if (absolute-path? p) p (find-executable-path p))) (path->string x86-driver) "/nonexistent/rktasm-no-such-file.asm"))])
  (check-false ok)
  (check-regexp-match #rx"^/nonexistent/rktasm-no-such-file.asm: error: cannot read the input file" (get-output-string err))
  (check-false (regexp-match? #rx"internal error" (get-output-string err))))
;;   an input that is a directory, an output that cannot be written
(define (run-driver . args)
  (define err (open-output-string))
  (define ok (parameterize ([current-error-port err] [current-output-port (open-output-nowhere)])
               (apply system* (let ([p (find-system-path 'exec-file)]) (if (absolute-path? p) p (find-executable-path p))) (path->string x86-driver) args)))
  (cons ok (get-output-string err)))
(let ([r (run-driver (path->string rktasm-root))])
  (check-false (car r))
  (check-regexp-match #rx": error: cannot read the input file: it is a directory\n$" (cdr r))
  (check-false (regexp-match? #rx"internal error|no such file" (cdr r))))
(let* ([src (make-temporary-file "rktasm-x86-test-~a.asm")]
       [_ (call-with-output-file src #:exists 'truncate (lambda (o) (display ".function f export (\n)\n  ret\n.end\n" o)))]
       [r (run-driver "-o" "/nonexistent/rktasm-no-such-dir/out.S" (path->string src))]
       [r2 (run-driver "-o" (path->string rktasm-root) (path->string src))])
  (delete-file src)
  (check-false (car r))
  (check-regexp-match #rx": error: cannot write the output file /nonexistent/rktasm-no-such-dir/out.S: [^\n]*\n$" (cdr r))
  (check-false (regexp-match? #rx"internal error" (cdr r)))
  (check-false (car r2))
  (check-regexp-match #rx": error: cannot write the output file [^\n]*: it is a directory\n$" (cdr r2)))
;;   a generated table that is not there: neither an internal error nor a diagnosis of the input,
;;   but a word about the checkout that names the command which writes it. The data directory is
;;   moved with ASMP_X86_DATA (driver/wiring-x86.rkt), so no file of the tree is touched.
(let* ([src (make-temporary-file "rktasm-x86-test-~a.asm")]
       [_ (call-with-output-file src #:exists 'truncate (lambda (o) (display ".function f export (\n  in: q.a\n)\n  mov rax, q.a\n  ret\n.end\n" o)))]
       [empty (make-temporary-directory)]
       [r (parameterize ([current-environment-variables
                          (environment-variables-copy (current-environment-variables))])
            (putenv "ASMP_X86_DATA" (path->string empty))
            (run-driver "-o" "/dev/null" (path->string src)))]
       ;; the same input with the data directory where it belongs
       [r-ok (run-driver "-o" "/dev/null" (path->string src))])
  (delete-file src)
  (delete-directory empty)
  (check-false (car r))
  (check-regexp-match #rx"^rktasm/x86: the generated instruction table [^\n]*xed-x86[.]rktd is missing\n  write it with:  XED_OUT=[^\n]* sh x86/data/prepare-xed[.]sh regen\n" (cdr r))
  ;; the command has to write the file the message says is not there: the data directory was
  ;; moved, so the command carries XED_OUT of that directory and not the tree's x86/data
  (check-regexp-match (regexp (string-append "XED_OUT=" (regexp-quote (path->string empty)) " sh")) (cdr r))
  (check-false (regexp-match? #rx"internal error|a defect of rktasm" (cdr r)))
  (check-false (regexp-match? (regexp (regexp-quote (path->string src))) (cdr r)))   ; not about the input
  (check-true (car r-ok) (cdr r-ok)))
;;   a directory where the table belongs (a failed copy, an interrupted unpack): said as it is,
;;   not as "missing" - the driver tells the two apart for its input file as well
(let* ([src (make-temporary-file "rktasm-x86-test-~a.asm")]
       [_ (call-with-output-file src #:exists 'truncate (lambda (o) (display ".function f export (\n  in: q.a\n)\n  mov rax, q.a\n  ret\n.end\n" o)))]
       [dir (make-temporary-directory)]
       [_2 (make-directory (build-path dir "xed-x86.rktd"))]
       [r (parameterize ([current-environment-variables
                          (environment-variables-copy (current-environment-variables))])
            (putenv "ASMP_X86_DATA" (path->string dir))
            (run-driver "-o" "/dev/null" (path->string src)))])
  (delete-file src)
  (delete-directory (build-path dir "xed-x86.rktd"))
  (delete-directory dir)
  (check-false (car r))
  (check-regexp-match #rx"^rktasm/x86: the generated instruction table [^\n]*xed-x86[.]rktd is a directory, not a file\n" (cdr r))
  (check-false (regexp-match? #rx"is missing|internal error" (cdr r))))
;;   configuration data that is not there (the caller pointed ASMP_X86_CONFIG somewhere else):
;;   also about the environment, so it is not reported as an input file that cannot be read.
;;   Both the data the driver reads itself (x86-abi.rktd) and the data a component reads on first
;;   use (config/x86-assembler-names.rktd, read inside the parser) go through the same wording.
(let* ([src (make-temporary-file "rktasm-x86-test-~a.asm")]
       [_ (call-with-output-file src #:exists 'truncate (lambda (o) (display ".function f export (\n  in: q.a\n)\n  mov rax, q.a\n  ret\n.end\n" o)))]
       [empty (make-temporary-directory)]
       [cfg (make-temporary-directory)]       ; everything but the assembler-name table
       [_2 (for ([f '("x86-abi.rktd" "x86-object-formats.rktd" "x86-diagnostics.rktd" "x86-isa-levels.rktd")])
             (copy-file (build-path x86-config-dir f) (build-path cfg f)))]
       [with-config (lambda (dir)
                      (parameterize ([current-environment-variables
                                      (environment-variables-copy (current-environment-variables))])
                        (putenv "ASMP_X86_CONFIG" (path->string dir))
                        (run-driver "-o" "/dev/null" (path->string src))))]
       [r-none (with-config empty)]
       [r-names (with-config cfg)])
  (delete-file src)
  (delete-directory empty)
  (for ([f (directory-list cfg)]) (delete-file (build-path cfg f)))
  (delete-directory cfg)
  (check-false (car r-none))
  (check-regexp-match #rx"^rktasm/x86: the calling-convention table [^\n]*x86-abi[.]rktd is missing\n  [(]it is configuration data of rktasm" (cdr r-none))
  (check-false (regexp-match? #rx"cannot read the input file|internal error" (cdr r-none)))
  (check-false (car r-names))
  (check-regexp-match #rx"^rktasm/x86: the assembler-name table [^\n]*x86-assembler-names[.]rktd is missing\n  [(]it is configuration data of rktasm" (cdr r-names))
  (check-false (regexp-match? #rx"cannot read the input file|internal error" (cdr r-names))))
;;   the messages themselves (x86/util/data-file.rkt): the path as the tree spells it, the
;;   command that writes *that* file, and what was found there
(check-regexp-match #rx"^the generated decoder table x86/data/xed-decode[.]rktd is missing\n  write it with:  sh x86/data/prepare-xed[.]sh regen\n"
                    (x86-data-missing-message "decoder table" "x86/driver/../data/xed-decode.rktd"))
(check-regexp-match #rx"^the generated decoder table /tmp/d/xed-decode[.]rktd is a directory, not a file\n  write it with:  XED_OUT=/tmp/d sh x86/data/prepare-xed[.]sh regen\n"
                    (x86-data-missing-message "decoder table" "/tmp/d/xed-decode.rktd" #:found 'directory))
(check-regexp-match #rx"^the assembler-name table config/x86-assembler-names[.]rktd is missing\n  [(]it is configuration data"
                    (x86-config-missing-message "assembler-name table" "config/x86-assembler-names.rktd"))
;;   the disassembler says the same thing about the decoder table and exits 2; it loads the table
;;   up front (x86-decode-load!) instead of decoding a byte to find out
(define x86-disasm-driver (build-path rktasm-root "driver" "x86-disasm.rkt"))
(define (run-disasm . args)
  (define err (open-output-string))
  (define out (open-output-string))
  (define ok (parameterize ([current-error-port err] [current-output-port out])
               (apply system* (let ([p (find-system-path 'exec-file)]) (if (absolute-path? p) p (find-executable-path p))) (path->string x86-disasm-driver) args)))
  (list ok (get-output-string out) (get-output-string err)))
(let* ([empty (make-temporary-directory)]
       [r (parameterize ([current-environment-variables
                          (environment-variables-copy (current-environment-variables))])
            (putenv "ASMP_X86_DATA" (path->string empty))
            (run-disasm "--hex" "90"))]
       [r-ok (run-disasm "--hex" "48 01 d8")])
  (delete-directory empty)
  (check-false (car r))
  (check-regexp-match #rx"^rktasm/x86: the generated decoder table [^\n]*xed-decode[.]rktd is missing\n" (caddr r))
  (check-false (regexp-match? #rx"could not be loaded|internal error|arity mismatch" (caddr r)))
  (check-equal? (cadr r) "")                       ; nothing decoded before the table was asked for
  (check-true (car r-ok) (caddr r-ok))
  (check-regexp-match #rx"add\trax, rbx" (cadr r-ok)))
(displayln "alloc-tests: driver checks passed")

;; ---- a second calling convention (win64) and a second object format (coff): what differs is
;; read from the two descriptions, and each pair of them can be emitted
(define (emitted/variant src abi-name format-name)
  (with-handlers ([exn:fail? exn-message])
    (define r (allocate-fn (last (filter fn? (parse-string src 'test))) (x86-abi abi-name)))
    (define o (open-output-string))
    (emit-module (list (alloc-result-fn r)) o #:abi (x86-abi abi-name) #:format (x86-format format-name))
    (get-output-string o)))
(define (fn-src sig . body) (format ".function f export (\n  ~a\n)\n  ~a\n.end" sig (string-join body "\n  ")))
(define (w64 sig . body) (emitted/variant (apply fn-src sig body) 'win64 'elf))
(define (sysv sig . body) (emitted/variant (apply fn-src sig body) 'sysv 'elf))
(define win64-datum
  `(win64 (int-args rcx rdx r8 r9) (vec-args xmm0 xmm1 xmm2 xmm3) (int-rets rax) (vec-rets xmm0)
          (vec-values scalar) (arg-slots shared) (stack-args #t) (shadow-space 32)
          (callee-saved rbx rbp rdi rsi r12 r13 r14 r15 ,@(for/list ([i (in-range 6 16)]) (string->symbol (format "xmm~a" i))))
          (callee-saved-vector-bits 128)
          (caller-saved rax rcx rdx r8 r9 r10 r11 ,@(for/list ([i 6]) (string->symbol (format "xmm~a" i)))
                        ,@(for/list ([i (in-range 16 32)]) (string->symbol (format "xmm~a" i))) ,@(for/list ([i 8]) (string->symbol (format "k~a" i))))
          (stack-align 16) (unprobed-frame-limit 4096) (variadic-count #f) (static-chain #f)))
;;   win64's vector registers carry float and double values only (vec-values scalar): a
;;   signature has no way to declare one, and a vector value is passed by reference there, so
;;   a vector register in in:, out: or inout: is refused, virtual or physical
(for ([sig '("in: q.p, ymm0" "in: xmm.a, q.b, ymm.c" "in: q.p, xmm.v" "in: xmm0")])
  (check-regexp-match #rx"x86-regalloc: f: a vector register cannot be an argument in the calling convention win64: its vector registers carry float and double values only"
                      (w64 sig "ret") sig))
(check-regexp-match #rx"a vector register cannot be a result in the calling convention win64" (w64 "in: q.p\n  out: xmm.r" "movdqu xmm.r, xmmword ptr [q.p]" "ret"))
(check-regexp-match #rx"a vector register cannot be an argument in the calling convention win64" (w64 "in: q.p\n  inout: xmm.x" "paddd xmm.x, xmm.x" "ret"))
(check-false (regexp-match? #rx"^x86-" (sysv "in: q.p, ymm0" ".simd avx2" "vmovdqu ymmword ptr [q.p], ymm0" "ret")))
;;   argument slots (separate or shared) and what the vector registers carry are two fields:
;;   a convention with shared slots and vector values has the i-th argument in the i-th
;;   register of its class
(define shared-vector-abi
  (datum->abi (cons 'shared-vector (for/list ([e (cdr (with-field win64-datum 'vec-values 'vector))]) e))))
(define (shared-vector sig . body)
  (with-handlers ([exn:fail? exn-message])
    (define r (allocate-fn (findf fn? (parse-string (apply fn-src sig body) 'test)) shared-vector-abi))
    (define o (open-output-string))
    (emit-module (list (alloc-result-fn r)) o #:abi shared-vector-abi #:format (x86-format 'elf))
    (get-output-string o)))
(check-regexp-match #rx"f:\n +movq rax, xmm1\n +add rax, r8\n +mov qword ptr \\[rcx\\], rax\n"
                    (shared-vector "in: q.a, xmm.v, q.b" "movq q.t, xmm.v" "add q.t, q.b" "mov qword ptr [q.a], q.t" "ret"))
(check-regexp-match #rx"f:\n +movq rax, xmm0\n +add rax, rsi\n +mov qword ptr \\[rdi\\], rax\n"
                    (sysv "in: q.a, xmm.v, q.b" "movq q.t, xmm.v" "add q.t, q.b" "mov qword ptr [q.a], q.t" "ret"))
(check-regexp-match #rx"paddd xmm3, xmm2\n"   ; the third and fourth slots, after two integer arguments
                    (shared-vector "in: q.a, q.b, xmm.v, xmm.w" "paddd xmm.w, xmm.v" "movdqu xmmword ptr [q.a], xmm.w" "mov qword ptr [q.b], q.a" "ret"))
(check-regexp-match #rx"a vector argument on the stack is not supported in the calling convention shared-vector"
                    (shared-vector "in: q.a, q.b, q.c, q.d, xmm.v" "ret"))
;;   a call the body writes itself has its arguments in registers the body loaded by hand:
;;   they are the argument registers of one convention, and under another the callee reads
;;   other registers. The text cannot say which convention it was written for: recorded under
;;   every convention; .call, which places them, is not
(for ([a '(sysv win64)] [regs '("rdi rsi rdx rcx r8 r9" "rcx rdx r8 r9")])
  (define r (allocate-fn (findf fn? (parse-string (fn-src "in: q.a, q.b" "mov rdi, q.b" "call g" "ret") 'test)) (x86-abi a)))
  (check-equal? (cats r) '(hand-placed-call-arguments))
  (check-regexp-match (regexp (format "line 5: f: \\[hand-placed-call-arguments\\] call g: the arguments of this call are in the registers the body loaded by hand; a function of the calling convention ~a takes its arguments in ~a " a regs))
                      (diagnostic->string (car (alloc-result-diagnostics r))))
  (check-equal? (cats (allocate-fn (findf fn? (parse-string (fn-src "in: q.a, q.b" ".call g(q.b)" "ret") 'test)) (x86-abi a))) '()))
(check-regexp-match #rx"mov rdi, rdx\n +call    g@PLT\n" (w64 "in: q.a, q.b" "mov rdi, q.b" "call g" "ret"))   ; emitted as written
;;   from the fifth on the arguments are on the stack, above the return address and the 32
;;   bytes of shadow space; the offset follows what the prologue pushes and allocates
(let ([leaf (w64 "in: q.a, q.b, q.c, q.d, q.e, q.f" "add q.a, q.e" "add q.a, q.f" "mov qword ptr [q.b], q.a" "ret")]
      [pushed (w64 "in: q.a, q.b, q.c, q.d, q.e, q.f" "add q.a, q.e" "add q.a, q.f" "mov rbx, q.a" "mov qword ptr [q.b], rbx" "ret")]
      [framed (w64 "in: q.a, q.b, q.c, q.d, q.e, q.f" ".frame 24" "add q.a, q.e" "add q.a, q.f" "mov qword ptr [rsp + 16], q.a" "mov rbx, qword ptr [rsp + 16]" "mov qword ptr [q.b], rbx" "ret")])
  (let ([pushes (length (regexp-match* #rx"push " leaf))])
    (check-regexp-match (regexp (format "qword ptr \\[rsp \\+ ~a\\]\n +mov [a-z0-9]+, qword ptr \\[rsp \\+ ~a\\]\n" (+ 40 (* 8 pushes)) (+ 48 (* 8 pushes)))) leaf))
  ;; with nothing pushed they are at 40 and 48: the return address and the shadow space
  (check-regexp-match #rx"f:\n +mov rax, qword ptr \\[rsp \\+ 40\\]\n +mov rcx, qword ptr \\[rsp \\+ 48\\]\n +add rax, rcx\n +ret\n"
                      (w64 "in: q.a, q.b, q.c, q.d, rax, q.f" "add rax, q.f" "ret"))
  ;; every push moves them by 8
  (let ([pushes (length (regexp-match* #rx"push " pushed))])
    (check-true (>= pushes 1))
    (check-regexp-match (regexp (format "qword ptr \\[rsp \\+ ~a\\]\n +mov [a-z0-9]+, qword ptr \\[rsp \\+ ~a\\]\n" (+ 40 (* 8 pushes)) (+ 48 (* 8 pushes)))) pushed))
  ;; and the frame by its size
  (let ([pushes (length (regexp-match* #rx"push " framed))]
        [frame (string->number (cadr (regexp-match #rx"sub     rsp, ([0-9]+)" framed)))])
    (check-regexp-match (regexp (format "qword ptr \\[rsp \\+ ~a\\]\n +mov [a-z0-9]+, qword ptr \\[rsp \\+ ~a\\]\n" (+ 40 frame (* 8 pushes)) (+ 48 frame (* 8 pushes)))) framed)
    (check-equal? (remainder (+ 8 frame (* 8 pushes)) 16) 0)))
;;   where the description has no stack arguments the seventh is refused, as before
(check-regexp-match #rx"more than 6 register arguments is not supported in the calling convention sysv"
                    (sysv "in: q.a, q.b, q.c, q.d, q.e, q.f, q.g" "ret"))
(check-regexp-match #rx"an inout: argument on the stack is not supported"
                    (w64 "in: q.a, q.b, q.c, q.d\n  inout: q.e" "add q.e, q.a" "ret"))
;;   a physical register in in: is where the body expects the argument: where the convention
;;   passes it elsewhere it is moved there, after the arguments that were in its way
(check-regexp-match #px"f:\n +mov ([a-z0-9]+), rdx\n +mov rdx, r8\n +mulx [a-z0-9]+, [a-z0-9]+, qword ptr \\[\\1\\]\n"
                    (w64 "in: q.p, q.q, rdx" "mulx q.a, q.b, qword ptr [q.q]" "mov qword ptr [q.p], q.a" "ret"))
(check-regexp-match #rx"f:\n +mulx [a-z0-9]+, [a-z0-9]+, qword ptr \\[rsi\\]\n"   ; sysv has it in rdx already
                    (sysv "in: q.p, q.q, rdx" "mulx q.a, q.b, qword ptr [q.q]" "mov qword ptr [q.p], q.a" "ret"))
(check-regexp-match #rx"f:\n +mov rdx, qword ptr \\[rsp \\+ 40\\]\n +mulx"
                    (w64 "in: q.a, q.b, q.c, q.d, rdx" "mulx q.a, q.b, q.c" "mov qword ptr [q.d], q.a" "ret"))
;;   two that change places go through a copy
(let ([t (w64 "in: rdx, rcx" "sub rdx, rcx" "mov rax, rdx" "ret")])
  (check-false (regexp-match? #rx"^x86-" t) t)
  (check-regexp-match #rx"sub rdx, rcx" t)
  ;; rdx ends up with the first argument (it came in rcx), rcx with the second
  (check-regexp-match #px"f:\n +mov ([a-z0-9]+), rdx\n +mov rdx, rcx\n +mov rcx, \\1\n +sub rdx, rcx\n" t))
;;   a result or an inout in a register the convention does not use for it is refused
(check-regexp-match #rx"out: rdx: the calling convention sysv has this result in rax" (sysv "in: q.p\n  out: rdx" "mov rdx, q.p" "ret"))
(check-regexp-match #rx"inout: rdx: the calling convention win64 has this argument in rcx" (w64 "inout: rdx" "add rdx, 1" "ret"))
;;   one integer result register: a second out: has no place
(check-regexp-match #rx"more than 1 register results" (w64 "in: q.p\n  out: q.r, q.s" "mov q.r, q.p" "mov q.s, q.p" "ret"))
(check-false (regexp-match? #rx"^x86-" (sysv "in: q.p\n  out: q.r, q.s" "mov q.r, q.p" "mov q.s, q.p" "ret")))
;;   rdi and rsi are callee-saved, and so are xmm6-xmm15 (their low 128 bits): saved in the
;;   frame at a multiple of 16 from an rsp that is a multiple of 16, with an aligned move
(check-regexp-match #rx"f:\n +push    rdi\n +push    rsi\n.*pop     rsi\n +pop     rdi\n +ret\n"
                    (w64 "in: q.p" "mov rdi, q.p" "mov rsi, rdi" "mov qword ptr [q.p], rsi" "ret"))
(check-false (regexp-match? #rx"push" (sysv "in: q.p" "mov rax, q.p" "mov rcx, rax" "mov qword ptr [q.p], rcx" "ret")))
(check-regexp-match #rx"f:\n +sub     rsp, 24\n +movaps  xmmword ptr \\[rsp \\+ 0\\], xmm6\n +pxor xmm6, xmm6\n.*\n +movaps  xmm6, xmmword ptr \\[rsp \\+ 0\\]\n +add     rsp, 24\n +ret\n"
                    (w64 "in: q.p" "pxor xmm6, xmm6" "movdqu xmmword ptr [q.p], xmm6" "ret"))
(check-false (regexp-match? #rx"movaps|sub     rsp" (sysv "in: q.p" "pxor xmm6, xmm6" "movdqu xmmword ptr [q.p], xmm6" "ret")))
(check-false (regexp-match? #rx"movaps|sub     rsp" (w64 "in: q.p" "pxor xmm5, xmm5" "movdqu xmmword ptr [q.p], xmm5" "ret")))
;;   a wider view of the register is the same register; VEX code is saved with a VEX move,
;;   after the vzeroupper (which keeps the low halves)
(check-regexp-match #rx"sub     rsp, 40\n +vmovaps xmmword ptr \\[rsp \\+ 0\\], xmm7\n +vmovaps xmmword ptr \\[rsp \\+ 16\\], xmm15\n.*vzeroupper\n +vmovaps xmm7, xmmword ptr \\[rsp \\+ 0\\]\n +vmovaps xmm15, xmmword ptr \\[rsp \\+ 16\\]\n +add     rsp, 40\n"
                    (w64 "in: q.p" "vpxor ymm7, ymm7, ymm7" "vpxor ymm15, ymm15, ymm15" "vmovdqu ymmword ptr [q.p], ymm7" "vmovdqu ymmword ptr [q.p + 32], ymm15" "ret"))
;;   xmm16-xmm31 and the mask registers are a call's to change: nothing to save
(check-false (regexp-match? #rx"vmovaps|sub     rsp" (w64 "in: q.p" ".simd avx512" "vpxorq zmm20, zmm20, zmm20" "vmovdqu64 zmmword ptr [q.p], zmm20" "ret")))
;;   .save none saves none of them, and says so
(let ([r (allocate-fn (findf fn? (parse-string (fn-src "in: q.p" ".save none" "pxor xmm6, xmm6" "movdqu xmmword ptr [q.p], xmm6" "ret") 'test)) (x86-abi 'win64))])
  (check-equal? (cats r) '(callee-saved-not-restored)))
;;   the saves come above the .frame area and the spill slots
(check-regexp-match #rx"sub     rsp, 56\n +movaps  xmmword ptr \\[rsp \\+ 32\\], xmm6\n +movdqu xmmword ptr \\[rsp \\+ 8\\], xmm6\n"
                    (w64 "in: q.p" ".frame 24" "movdqu xmmword ptr [rsp + 8], xmm6" "pxor xmm6, xmm6" "movdqu xmmword ptr [q.p], xmm6" "ret"))
;;   a function that calls keeps the callee's shadow space at the bottom of its frame: the
;;   .frame area starts above it
(let ([t (w64 "in: q.p" ".frame 16" "mov qword ptr [rsp + 8], q.p" ".call g(q.p)" "mov q.p, qword ptr [rsp + 8]" "mov qword ptr [q.p], q.p" "ret")]
      [u (sysv "in: q.p" ".frame 16" "mov qword ptr [rsp + 8], q.p" ".call g(q.p)" "mov q.p, qword ptr [rsp + 8]" "mov qword ptr [q.p], q.p" "ret")])
  (check-regexp-match #rx"sub     rsp, 56\n +mov qword ptr \\[rsp \\+ 40\\], rcx\n +call    g@PLT\n +mov rcx, qword ptr \\[rsp \\+ 40\\]\n" t)
  (check-regexp-match #rx"sub     rsp, 24\n +mov qword ptr \\[rsp \\+ 8\\], rdi\n +call    g@PLT\n +mov [a-z0-9]+, qword ptr \\[rsp \\+ 8\\]\n" u))
;;   no frame of its own: the shadow space alone, and rsp aligned at the call
(check-regexp-match #rx"f:\n +sub     rsp, 40\n +call    g@PLT\n +add     rsp, 40\n +ret\n" (w64 "in: q.p" ".call g(q.p)" "ret"))
(check-regexp-match #rx"f:\n +sub     rsp, 8\n +call    g@PLT\n +add     rsp, 8\n +ret\n" (sysv "in: q.p" ".call g(q.p)" "ret"))
;;   a body that moves rsp with lea keeps the amount it wrote (the ELF variant: the unwind
;;   data of coff refuses a body that moves rsp)
(check-regexp-match #rx"sub rsp, 0x18\n +lea rsp, \\[rsp \\+ 24\\]\n +call    g@PLT\n"
                    (w64 "in: q.p" "sub rsp, 24" "lea rsp, [rsp + 24]" ".call g(q.p)" "ret"))
;;   a call below the entry depth has no shadow space under it (what the body pushed is there)
(check-regexp-match #rx"call g: rsp is 16 bytes below its value at entry at this call, and the 32 bytes of shadow space"
                    (w64 "in: q.p" "push q.p" "push q.p" "call g" "pop q.p" "pop q.p" "ret"))
(check-false (regexp-match? #rx"^x86-" (sysv "in: q.p" "push q.p" "push q.p" "call g" "pop q.p" "pop q.p" "ret")))
;;   a leaf keeps its .frame area at rsp
(check-regexp-match #rx"mov qword ptr \\[rsp \\+ 8\\], rcx\n" (w64 "in: q.p" ".frame 16" "mov qword ptr [rsp + 8], q.p" "mov qword ptr [q.p], q.p" "ret"))
;;   rsp as a value is then not the address of the area; lea is
(check-regexp-match #rx"mov q.t, rsp: rsp is not the address of the .frame area in a function that calls \\(the 32 bytes of shadow space"
                    (w64 "in: q.p" ".frame 16" "mov q.t, rsp" ".call g(q.t)" "ret"))
(check-regexp-match #rx"lea rcx, \\[rsp \\+ 32\\]\n +call    g@PLT\n" (w64 "in: q.p" ".frame 16" "lea q.t, [rsp]" ".call g(q.t)" "ret"))
(check-false (regexp-match? #rx"^x86-" (sysv "in: q.p" ".frame 16" "mov q.t, rsp" ".call g(q.t)" "ret")))
;;   the allocator's spill slots move with it (twenty values live across the call)
(let* ([body (append (for/list ([i 20]) (format "mov q.v~a, qword ptr [q.p + ~a]" i (* 8 i)))
                     (list "mov q.s, q.p" ".call g(q.p)")
                     (for/list ([i 20]) (format "mov qword ptr [q.s + ~a], q.v~a" (* 8 i) i))
                     (list "ret"))]
       [t (apply w64 "in: q.p" body)])
  (check-false (regexp-match? #rx"^x86-" t) t)
  ;; no slot inside the 32 bytes that belong to g
  (check-true (pair? (regexp-match* #rx"\\[rsp \\+ ([0-9]+)\\]" t)))
  (check-true (for/and ([m (regexp-match* #rx"\\[rsp \\+ ([0-9]+)\\]" t #:match-select cadr)]) (>= (string->number m) 32)) t))
;;   .call takes the convention's four register arguments
(check-regexp-match #rx"[.]call takes at most 4 register arguments" (w64 "in: q.p" ".call g(q.p, q.p, q.p, q.p, q.p)" "ret"))
(check-regexp-match #rx"mov r9, [a-z0-9]+\n +call    g@PLT\n|mov r9, " (w64 "in: q.p" ".call g(q.p, q.p, q.p, q.p)" "ret"))
;;   a call keeps the low 128 bits of xmm6-xmm15 only: a wider value does not stay in a
;;   register across it, a 128-bit one in a function of 128-bit values does
(let ([wide (allocate-fn (findf fn? (parse-string (fn-src "in: q.p" "mov q.s, q.p" "vmovdqu ymm.a, ymmword ptr [q.p]" ".call g(q.p)" "vmovdqu ymmword ptr [q.s], ymm.a" "ret") 'test)) (x86-abi 'win64))]
      [narrow (allocate-fn (findf fn? (parse-string (fn-src "in: q.p" "mov q.s, q.p" "movdqu xmm.a, xmmword ptr [q.p]" ".call g(q.p)" "movdqu xmmword ptr [q.s], xmm.a" "ret") 'test)) (x86-abi 'win64))]
      [narrow-sysv (allocate-fn (findf fn? (parse-string (fn-src "in: q.p" "mov q.s, q.p" "movdqu xmm.a, xmmword ptr [q.p]" ".call g(q.p)" "movdqu xmmword ptr [q.s], xmm.a" "ret") 'test)) (x86-abi 'sysv))])
  (check-equal? (map car (alloc-result-spills wide)) '(a))
  (check-equal? (alloc-result-spills narrow) '())
  (check-not-false (memq (mapping-ref narrow 'a) '(xmm6 xmm7 xmm8 xmm9 xmm10 xmm11 xmm12 xmm13 xmm14 xmm15)))
  (check-equal? (map car (alloc-result-spills narrow-sysv)) '(a)))
;;   a frame of a page or more needs a stack probe there
(check-regexp-match #rx"the prologue moves rsp by [0-9]+ bytes, and the calling convention win64 needs a stack probe from 4096 bytes on"
                    (w64 "in: q.p" ".frame 4096" "mov qword ptr [rsp + 4088], q.p" "ret"))
(check-false (regexp-match? #rx"^x86-" (w64 "in: q.p" ".frame 4000" "mov qword ptr [rsp + 3992], q.p" "ret")))
(check-false (regexp-match? #rx"^x86-" (sysv "in: q.p" ".frame 4096" "mov qword ptr [rsp + 4088], q.p" "ret")))
;;   reading a register the convention has no argument in is what it was: rdi is callee-saved here
(let ([r (allocate-fn (findf fn? (parse-string (fn-src "in: q.p" "mov qword ptr [q.p], rdi" "ret") 'test)) (x86-abi 'win64))])
  (check-equal? (cats r) '(callee-saved-entry-read)))
;;   the object format: coff has its own symbol and section directives, no @PLT, no .size, and
;;   describes the prologue for the unwinder
(define (coff sig . body) (emitted/variant (apply fn-src sig body) 'win64 'coff))
(let ([t (coff "in: q.p" ".frame 16" "mov rbx, q.p" "pxor xmm6, xmm6" "mov qword ptr [rsp + 8], rbx" ".call g(q.p)" "ret")])
  (check-regexp-match #rx"#if defined\\(__x86_64__\\) && defined\\(_WIN32\\)\n" t)
  (check-regexp-match #px" +[.]def    f\n +[.]scl    2\n +[.]type   32\n +[.]endef\n +[.]globl  f\n +[.]p2align 5\nf:\n +[.]seh_proc f\n +push    rbx\n +[.]seh_pushreg rbx\n +sub     rsp, ([0-9]+)\n +[.]seh_stackalloc \\1\n +movaps  xmmword ptr \\[rsp \\+ 48\\], xmm6\n +[.]seh_savexmm xmm6, 48\n +[.]seh_endprologue\n" t)
  (check-regexp-match #rx"call    g\n" t)
  (check-regexp-match #rx"ret\n +[.]seh_endproc\n\n#endif" t)
  (check-false (regexp-match? #rx"@PLT|[.]size|@function|GNU-stack" t)))
;;   a function that pushes nothing and allocates nothing is a leaf: no unwind data
(check-false (regexp-match? #rx"seh_" (coff "in: q.p" "mov qword ptr [q.p], q.p" "ret")))
;;   not exported: a static symbol
(check-regexp-match #rx"[.]def    f\n +[.]scl    3\n +[.]type   32\n +[.]endef\n +[.]p2align 5\nf:\n"
                    (emitted/variant ".function f (\n  in: q.p\n)\n  ret\n.end" 'win64 'coff))
;;   constants go to .rdata
(let ([o (open-output-string)])
  (emit-module (parse-string ".rodata t align=64\n  .quad 1\n.end" 'test) o #:abi (x86-abi 'win64) #:format (x86-format 'coff))
  (check-regexp-match #rx" +[.]section [.]rdata,\"dr\"\n +[.]p2align 6\nt:\n" (get-output-string o)))
;;   the unwind data describes one frame: a body that moves rsp is refused in that format, not in the other
(check-regexp-match #rx"x86-emit: f: line 4: push rax: the body moves rsp, and the unwind information of the object format coff describes one frame"
                    (coff "in: q.p" "push rax" "pop rax" "ret"))
(check-false (regexp-match? #rx"^x86-" (w64 "in: q.p" "push rax" "pop rax" "ret")))
;;   what the emitter refuses is a diagnosis of the input, raised like the allocator's with a
;;   record of its own
(for ([c (list (list 'win64 'coff 'unwind-frame (fn-src "in: q.p" "push rax" "pop rax" "ret"))
               (list 'win64 'elf 'frame-limit (fn-src "in: q.p" ".frame 4096" "mov qword ptr [rsp + 4088], q.p" "ret")))])
  (define r (allocate-fn (findf fn? (parse-string (cadddr c) 'test)) (x86-abi (car c))))
  (define e (with-handlers ([exn:fail? values])
              (emit-module (list (alloc-result-fn r)) (open-output-string) #:abi (x86-abi (car c)) #:format (x86-format (cadr c)))))
  (check-true (exn:fail:x86-alloc? e) (format "~a" (caddr c)))
  (when (exn:fail:x86-alloc? e)
    (check-equal? (diagnostic-category (exn:fail:x86-alloc-diagnostic e)) (caddr c))
    (check-equal? (diagnostic-level (exn:fail:x86-alloc-diagnostic e)) 'error)
    (check-equal? (diagnostic-fn (exn:fail:x86-alloc-diagnostic e)) 'f)))
;;   the convention and the format are independent: sysv in coff is emitted as well
(check-regexp-match #rx"[.]seh_proc f\n +push    rbx\n +[.]seh_pushreg rbx\n +[.]seh_endprologue\n +mov rbx, rdi\n"
                    (emitted/variant (fn-src "in: q.p" "mov rbx, q.p" "mov qword ptr [q.p], rbx" "ret") 'sysv 'coff))
;;   several variants in one output: #if, #elif, one #endif; two under one condition are refused
(let* ([src (fn-src "in: q.p" "mov qword ptr [q.p], q.p" "ret")]
       [variant (lambda (a f) (list (list (alloc-result-fn (allocate-fn (findf fn? (parse-string src 'test)) (x86-abi a)))) (x86-abi a) (x86-format f)))]
       [o (open-output-string)])
  (emit-variants (list (variant 'sysv 'elf) (variant 'win64 'coff)) o)
  (check-regexp-match #rx"^/[*][^\n]*[*]/\n#if defined\\(__x86_64__\\) && defined\\(__ELF__\\)\n.*mov qword ptr \\[rdi\\], rdi\n.*GNU-stack[^\n]*\n#elif defined\\(__x86_64__\\) && defined\\(_WIN32\\)\n.*mov qword ptr \\[rcx\\], rcx\n.*\n#endif /[*] \\(defined\\(__x86_64__\\) && defined\\(__ELF__\\)\\) \\|\\| \\(defined\\(__x86_64__\\) && defined\\(_WIN32\\)\\) [*]/\n$"
                      (get-output-string o))
  (check-exn #rx"two variants are under the condition defined\\(__x86_64__\\) && defined\\(__ELF__\\)"
             (lambda () (emit-variants (list (variant 'sysv 'elf) (variant 'win64 'elf)) (open-output-string)))))
(check-exn #rx"unknown object format macho \\(known: \\(elf coff\\)\\)" (lambda () (x86-format 'macho)))
;;   a description of a convention or a format that cannot be honoured is refused when it is read
(check-true (abi? (datum->abi win64-datum)))
(check-equal? (datum->abi win64-datum) (x86-abi 'win64))
(for ([c (list (list (with-field win64-datum 'vec-args 'xmm0 'xmm1) #rx"arg-slots: shared, and there are 4 integer and 2 vector argument registers")
               (list (with-field win64-datum 'arg-slots 'positional) #rx"arg-slots: expected separate or shared")
               (list (with-field win64-datum 'stack-args 'yes) #rx"stack-args: expected #t or #f")
               (list (with-field win64-datum 'vec-values 'by-reference) #rx"vec-values: expected vector or scalar")
               (list (cons 'win64 (filter (lambda (e) (not (eq? (car e) 'vec-values))) (cdr win64-datum))) #rx"win64: missing field vec-values")
               (list (with-field win64-datum 'shadow-space 12) #rx"shadow-space: expected a multiple of 8")
               (list (with-field win64-datum 'callee-saved-vector-bits #f) #rx"callee-saved-vector-bits: xmm6 is callee-saved, and the emitter saves 128 bits of a vector register, not none")
               (list (with-field win64-datum 'callee-saved-vector-bits 256) #rx"the emitter saves 128 bits of a vector register, not 256")
               (list (with-field sysv-datum 'callee-saved-vector-bits 128) #rx"callee-saved-vector-bits: 128 given, and no vector register is callee-saved")
               (list (with-field win64-datum 'unprobed-frame-limit 0) #rx"unprobed-frame-limit: expected a number of bytes or #f")
               (list (cons 'win64 (for/list ([e (cdr win64-datum)])
                                    (case (car e) [(caller-saved) (remq 'xmm16 e)] [(callee-saved) (append e '(xmm16))] [else e])))
                     #rx"callee-saved: xmm16 needs an EVEX encoding; only xmm0-xmm15 can be callee-saved")
               (list (cons 'win64 (for/list ([e (cdr win64-datum)])
                                    (case (car e) [(caller-saved) (remq 'k1 e)] [(callee-saved) (append e '(k1))] [else e])))
                     #rx"callee-saved: k1 is a mask register")
               (list (cons 'win64 (for/list ([e (cdr win64-datum)]) (if (eq? (car e) 'callee-saved) (remq 'xmm9 e) e))) #rx"xmm9 is neither callee-saved nor caller-saved")
               (list (cons 'win64 (filter (lambda (e) (not (eq? (car e) 'shadow-space))) (cdr win64-datum))) #rx"win64: missing field shadow-space"))])
  (check-exn (cadr c) (lambda () (datum->abi (car c))) (format "~a" (cadr c))))
(define coff-datum
  '(coff (guard "defined(_WIN32)") (export-symbol ".globl {name}") (local-symbol) (function-end) (rodata-section ".section .rdata,\"dr\"")
         (call-suffix "") (trailer) (unwind seh) (assembler-target "x86_64-pc-windows-gnu")))
(check-true (object-format? (datum->object-format coff-datum)))
(for ([c (list (list (append coff-datum '((section-align 64))) #rx"coff: unknown field section-align")
               (list (cons 'coff (filter (lambda (e) (not (eq? (car e) 'unwind))) (cdr coff-datum))) #rx"coff: missing field unwind")
               (list (with-field coff-datum 'unwind 'dwarf) #rx"unwind: expected none or seh")
               (list (with-field coff-datum 'assembler-target "x86_64 -Wl,x") #rx"assembler-target: expected a target triple")
               (list (with-field coff-datum 'guard "1 */ x") #rx"guard: [*]/ would end the comment")
               (list (with-field coff-datum 'guard) #rx"guard: expected a preprocessor condition")
               (list (with-field coff-datum 'export-symbol ".globl {name}\n.evil") #rx"export-symbol: expected strings without a line break")
               (list (with-field coff-datum 'rodata-section) #rx"rodata-section: expected one directive")
               (list '(coff guard) #rx"expected \\(NAME \\(FIELD VALUE"))])
  (check-exn (cadr c) (lambda () (datum->object-format (car c))) (format "~a" (cadr c))))
;;   the driver: --format and --also pick from the two data files
(let ([src (make-temporary-file "rktasm-x86-variants-~a.asm")] [out (make-temporary-file "rktasm-x86-variants-~a.S")])
  (call-with-output-file src #:exists 'truncate
    (lambda (o) (display ".function f export (\n  in: q.p\n)\n  mov rdi, q.p\n  mov qword ptr [q.p], rdi\n  ret\n.end\n" o)))
  (let ([r (run-driver "--also" "win64:coff" "-o" (path->string out) (path->string src))])
    (check-true (car r) (cdr r))
    (define t (call-with-input-file out port->string))
    (check-regexp-match #rx"#if defined\\(__x86_64__\\) && defined\\(__ELF__\\)\n.*#elif defined\\(__x86_64__\\) && defined\\(_WIN32\\)\n.*[.]seh_pushreg rdi\n" t)
    ;; a record about one variant says which
    (check-regexp-match #rx"^\\[sysv\\] [^\n]*suspicious: [^\n]*undeclared-argument-read|^$" (cdr r)))
  (let ([r (run-driver "--abi" "win64" "--format" "elf" "-o" (path->string out) (path->string src))])
    (check-true (car r) (cdr r))
    (define t (call-with-input-file out port->string))
    (check-regexp-match #rx"#if defined\\(__x86_64__\\) && defined\\(__ELF__\\)\n.*push    rdi\n.*[.]size   f, [.]-f\n" t)
    (check-false (regexp-match? #rx"seh_|#elif" t)))
  (check-regexp-match #rx"unknown object format pe" (cdr (run-driver "--format" "pe" (path->string src))))
  (check-regexp-match #rx"unknown calling convention ms" (cdr (run-driver "--also" "ms:coff" (path->string src))))
  (check-regexp-match #rx"--also: expected ABI:FORMAT, got win64" (cdr (run-driver "--also" "win64" (path->string src))))
  ;; a refusal of the emitter is printed as an error of the input, not as a defect of the program
  (let ([r (run-driver "--also" "win64:elf" (path->string src))])
    (check-false (car r))
    (check-regexp-match #rx": error: x86-emit: two variants are under the condition" (cdr r))
    (check-false (regexp-match? #rx"internal error" (cdr r))))
  (let ([src2 (make-temporary-file "rktasm-x86-refusal-~a.asm")])
    (call-with-output-file src2 #:exists 'truncate
      (lambda (o) (display ".function f export (\n  in: q.p\n)\n  push rax\n  pop rax\n  ret\n.end\n.function g export (\n  in: q.p\n)\n  .frame 4096\n  mov qword ptr [rsp + 8], q.p\n  ret\n.end\n" o)))
    (let ([r (run-driver "--abi" "win64" "--format" "coff" (path->string src2))])
      (check-false (car r))
      (check-regexp-match #rx": error: x86-emit: f: line 4: push rax: the body moves rsp, and the unwind information of the object format coff" (cdr r))
      (check-false (regexp-match? #rx"internal error" (cdr r))))
    ;; the action for a category in the variants of one convention only
    (call-with-output-file src2 #:exists 'truncate
      (lambda (o) (display ".function f export (\n  in: q.a, q.b, rdx\n  out: rax\n)\n  mulx rax, q.t, q.a\n  ret\n.end\n" o)))
    (let ([r (run-driver "--also" "win64:coff" "--suspicious-default" "error" "-o" (path->string out) (path->string src2))])
      (check-false (car r))
      (check-regexp-match #rx"^\\[win64\\] [^\n]*: error: line 1: f: \\[physical-argument-moved\\] in: rdx is argument 3, which the calling convention win64 passes in r8: it is moved to rdx at the entry[^\n]*\n1 error\\(s\\)\n$" (cdr r)))
    (let ([r (run-driver "--also" "win64:coff" "--suspicious-default" "error" "--suspicious-in" "win64:physical-argument-moved=report" "-o" (path->string out) (path->string src2))])
      (check-true (car r) (cdr r))
      (check-regexp-match #rx"^\\[win64\\] [^\n]*: suspicious: line 1: f: \\[physical-argument-moved\\][^\n]*\n$" (cdr r))
      (check-regexp-match #rx"#elif defined\\(__x86_64__\\) && defined\\(_WIN32\\)\n.*f:\n +mov rdx, r8\n +mulx rax, [a-z0-9]+, rcx\n" (call-with-input-file out port->string)))
    (check-regexp-match #rx"--suspicious-in win64:physical-argument-moved=report: no variant of the output has the calling convention win64"
                        (cdr (run-driver "--suspicious-in" "win64:physical-argument-moved=report" (path->string src2))))
    (check-regexp-match #rx"--suspicious-in: expected ABI:CATEGORY=ACTION" (cdr (run-driver "--suspicious-in" "physical-argument-moved=report" (path->string src2))))
    ;; --roundtrip: every variant, with the prologue and the epilogue of its convention (the
    ;; saves of xmm6 and rbx here); a variant this machine cannot assemble is "NOT CHECKED" with a
    ;; non-zero exit status (4 when another variant was checked, 5 when none was), never OK
    (call-with-output-file src2 #:exists 'truncate
      (lambda (o) (display ".function f export (\n  in: q.p\n)\n  pxor xmm6, xmm6\n  movdqu xmmword ptr [q.p], xmm6\n  mov rbx, q.p\n  xchg rbx, q.p\n  mov qword ptr [q.p], rbx\n  ret\n.end\n" o)))
    ;; Count the verdict lines, not every line of the output: a variant that was not checked is
    ;; followed by one indented line per candidate program that was looked at, a run in which no
    ;; variant at all was checked adds a summary line, and a program that warns while succeeding
    ;; adds a note. On a machine with neither toolchain installed all three appear, and this case
    ;; has to pass there - that machine is what the gcc path exists for.
    (let* ([r (run-driver "--also" "win64:coff" "--roundtrip" "-o" (path->string out) (path->string src2))]
           [verdicts (lambda (which) (filter (lambda (l) (regexp-match? (regexp (format "^roundtrip: \\[~a\\] (OK|MISMATCH|NOT CHECKED)" which)) l))
                                             (string-split (cdr r) "\n")))]
           [lines (append (verdicts "sysv/elf") (verdicts "win64/coff"))])
      (check-equal? (list (length (verdicts "sysv/elf")) (length (verdicts "win64/coff"))) '(1 1) (cdr r))
      (check-false (regexp-match? #rx"MISMATCH|rejected" (cdr r)) (cdr r))
      (for ([l lines] [which '("sysv/elf" "win64/coff")])
        ;; the OK line names the two programs that were used (config/x86-toolchains.rktd), so that
        ;; a log says which assembler's reading of the emitted syntax was checked
        (check-regexp-match (regexp (format "^roundtrip: \\[~a\\] (OK \\([0-9]+ instructions assembled by [^\n]+ and read back by [^\n]+\\)|NOT CHECKED: .*)$" which)) l))
      (check-equal? (car r) (not (regexp-match? #rx"NOT CHECKED" (cdr r))) (cdr r))
      ;; where both were checked: the win64 variant has the three instructions that save and
      ;; the three that restore, and they were compared, not left out
      (when (car r)
        (check-equal? (map (lambda (l) (string->number (cadr (regexp-match #rx"OK \\(([0-9]+) " l)))) lines) '(7 11))))   ; xchg counts as padding on both sides
    (let* ([r (run-driver "--abi" "win64" "--format" "elf" "--roundtrip" "-o" (path->string out) (path->string src2))]
           ;; one variant, so no [abi/format] prefix; the same three kinds of extra line can follow
           [verdicts (filter (lambda (l) (regexp-match? #rx"^roundtrip: (OK|MISMATCH|NOT CHECKED)" l)) (string-split (cdr r) "\n"))])
      (check-equal? (length verdicts) 1 (cdr r))
      (check-regexp-match #rx"^roundtrip: (OK \\(11 instructions assembled by [^\n]+ and read back by [^\n]+\\)|NOT CHECKED: .*)$" (car verdicts))
      ;; a variant that could not be checked never leaves the exit status 0
      (check-equal? (car r) (not (regexp-match? #rx"NOT CHECKED" (cdr r))) (cdr r)))
    (delete-file src2))
  (delete-file src) (delete-file out))
(displayln "alloc-tests: win64 and coff checks passed")

(unless (zero? failures)
  (eprintf "alloc-tests: ~a check(s) FAILED\n" failures)
  (exit 1))

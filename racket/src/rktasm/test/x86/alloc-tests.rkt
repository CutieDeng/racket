#lang racket/base
(require "../../driver/wiring-x86.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)
;; Host-side checks for the x86 module (no x86 hardware needed):
;;   racket test/x86/alloc-tests.rkt
;; Parser + spec matching + register allocation on small kernels, asserting the
;; properties the SHA-256 bring-up relies on.
(require racket/list racket/match racket/string rackunit "../../x86/util/parse.rkt" "../../x86/component/spec.rkt" "../../x86/util/regalloc.rkt" "../../x86/util/emit.rkt")

;; The instruction table x86/data/xed-x86.rktd is generated from a checkout of
;; Intel XED by driver/x86-xed-convert.rkt and is not in the tree (.gitignore).
;; Without it nothing here can run: say so and stop, as a skip.
(let ([spec (build-path (let-values ([(base name dir?) (split-path (resolved-module-path-name
                                                                     (variable-reference->resolved-module-path
                                                                      (#%variable-reference))))])
                          base)
                        'up 'up "x86" "data" "xed-x86.rktd")])
  (unless (file-exists? spec)
    (printf "SKIP (未运行): alloc-tests: ~a 不存在 (由 Intel XED 检出生成, 不入库)\n"
            (simplify-path spec))
    (when (getenv "ASMP_REQUIRE_NATIVE")
      (eprintf "ASMP_REQUIRE_NATIVE 已设, 但 alloc-tests 跑不了\n")
      (exit 1))
    (exit 0)))

;; rackunit reports failures and continues; count them so the run exits non-zero
(define failures 0)
(current-check-handler (let ([h (current-check-handler)]) (lambda (e) (set! failures (add1 failures)) (h e))))

(define (alloc src)
  (define items (parse-string src 'test))
  (define f (findf fn? items))
  (allocate-fn f))
(define (mapping-ref r name) (cdr (assq name (alloc-result-mapping r))))
(define (emitted r)
  (define o (open-output-string))
  (emit-module (list (alloc-result-fn r)) o)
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
.function sp export (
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
.function cl export (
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
;;   and x are live together) and needs a spill when it is live there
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
           (rax () "xor ax, ax") (rcx (rax) "mov cx, w.u") (rdx (rcx) "cwd")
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
;;   (control) the same view twice is the idiom: rax is free before xor al, al
(let ([r (alloc "
.function f export (
  in: q.p
)
  mov q.t, qword ptr [q.p + 8]
  add q.t, 1
  mov qword ptr [q.p + 8], q.t
  xor ah, ah
  xor al, al
  mov word ptr [q.p + 16], ax
  ret
.end")])
  (check-true (regexp-match? #rx"xor ah, ah\n[ \t]*xor al, al" (emitted r))))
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

(unless (zero? failures)
  (eprintf "alloc-tests: ~a check(s) FAILED\n" failures)
  (exit 1))

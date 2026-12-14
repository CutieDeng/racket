#lang racket/base
;; What the register allocator and the emitter need to know about a calling convention. The
;; structure and the check of a description; the conventions themselves are data
;; (config/x86-abi.rktd, read by x86/component/abi.rkt), and the caller (the driver) chooses
;; one and passes it in.
;;
;; Register names are allocation bases: 64-bit GPR names, xmmN for a vector register of any
;; width, kN.
(require racket/list racket/string "spec.rkt")
(provide (struct-out abi) abi-raw-result-registers abi-direct-call-reads abi-register-kind datum->abi
         abi-callee-saved-gprs abi-callee-saved-vectors abi-signature-locations abi-call-defines)

(struct abi
  (name
   int-args          ; integer argument registers, in argument order
   vec-args          ; vector argument registers, in argument order
   int-rets          ; integer result registers, in result order
   vec-rets          ; vector result registers, in result order
   vec-values        ; 'vector: a vector argument or result of any width is in its register;
                     ; 'scalar: those registers carry float and double values only
   arg-slots         ; 'separate or 'shared: whether an argument's position counts per class or over all
   stack-args?       ; whether integer arguments past the registers are read from the stack
   shadow-space      ; bytes above the return address that belong to the callee
   callee-saved      ; registers a function must return unchanged; the general-purpose ones in the order the prologue pushes them
   callee-saved-vector-bits  ; low bits of a callee-saved vector register that are kept (128), or #f
   caller-saved      ; registers a call may change (what a call instruction defines)
   stack-align       ; bytes rsp is a multiple of at a call instruction
   unprobed-frame-limit      ; bytes the prologue may move rsp by without a stack probe, or #f
   variadic-count    ; register that carries the vector-argument count of a variadic call, or #f
   static-chain)     ; register that carries a static chain pointer, or #f
  #:transparent)

;; the result register a function without a declared result is still assumed to use when its
;; body writes it (x86/util/regalloc.rkt, exit-reads): the first integer result register
(define (abi-raw-result-registers a)
  (if (pair? (abi-int-rets a)) (list (car (abi-int-rets a))) '()))

;; what a call written without an argument list may read: every argument register and the
;; variadic count
(define (abi-direct-call-reads a)
  (append (abi-int-args a)
          (if (abi-variadic-count a) (list (abi-variadic-count a)) '())
          (abi-vec-args a)))

;; the callee-saved registers by how the emitter saves them: push/pop, a slot of the frame
(define (abi-callee-saved-gprs a) (filter (lambda (r) (eq? (car (reg-name-info r)) 'gpr)) (abi-callee-saved a)))
(define (abi-callee-saved-vectors a) (filter (lambda (r) (eq? (car (reg-name-info r)) 'xmm)) (abi-callee-saved a)))

;; what a call instruction changes. A callee-saved vector register comes back with its low
;; callee-saved-vector-bits only: in a function that holds wider values (wide-values?: it uses
;; ymm or zmm registers) a call counts as changing those registers whole. Coarser than the
;; convention (a value of 128 bits in such a function would survive), never wrong.
(define (abi-call-defines a wide-values?)
  (if wide-values?
      (append (abi-caller-saved a) (abi-callee-saved-vectors a))
      (abi-caller-saved a)))

;; Where the arguments of a signature are at function entry. classes: 'gpr or 'vec per
;; argument, in order. -> a list parallel to it of
;;   REG                 in that register
;;   (stack OFFSET)      8 bytes at OFFSET bytes above the return address
;;   (unsupported WHY)   the convention has a place for it that this description does not cover
(define (abi-signature-locations a classes)
  (define ints (abi-int-args a)) (define vecs (abi-vec-args a))
  (define shared? (eq? (abi-arg-slots a) 'shared))
  (let loop ([cs classes] [i 0] [ni 0] [nv 0] [nstack 0])
    (cond
      [(null? cs) '()]
      [else
       (define c (car cs))
       (define regs (if (eq? c 'gpr) ints vecs))
       (define at (if shared? i (if (eq? c 'gpr) ni nv)))
       (cond
         [(< at (length regs))
          (cons (list-ref regs at)
                (loop (cdr cs) (add1 i) (if (eq? c 'gpr) (add1 ni) ni) (if (eq? c 'gpr) nv (add1 nv)) nstack))]
         [(not (abi-stack-args? a))
          (cons (list 'unsupported (format "more than ~a ~a arguments" (length regs) (if (eq? c 'gpr) "register" "vector register")))
                (loop (cdr cs) (add1 i) ni nv nstack))]
         [(eq? c 'vec)
          (cons (list 'unsupported "a vector argument on the stack")
                (loop (cdr cs) (add1 i) ni nv (add1 nstack)))]
         [else
          (cons (list 'stack (+ (abi-shadow-space a) (* 8 nstack)))
                (loop (cdr cs) (add1 i) ni nv (add1 nstack)))])])))

;; what a physical register holds at function entry:
;;   'argument      an argument (whether or not the signature names it)
;;   'callee-saved  a value of the caller that has to be there again at return
;;   'undefined     nothing the function can rely on
(define (abi-register-kind a r)
  (cond [(or (memq r (abi-int-args a)) (memq r (abi-vec-args a))) 'argument]
        [(memq r (abi-callee-saved a)) 'callee-saved]
        [else 'undefined]))

;; One convention as read from the data file, (NAME (FIELD VALUE ...) ...), -> abi.
;; Everything the allocator and the emitter cannot honour is an error here, not something
;; they find out later or ignore: an unknown or missing field, a name that is not an
;; allocation base, a callee-saved register the emitter cannot save (a mask register; a vector
;; register of which the convention keeps another number of bits than the emitter stores).
;; every register a convention has to place: what the allocator can put a value in, and k0
(define abi-all-registers
  (append '(rax rcx rdx rbx rbp rsi rdi r8 r9 r10 r11 r12 r13 r14 r15)
          (for/list ([i 32]) (string->symbol (format "xmm~a" i)))
          (for/list ([i 8]) (string->symbol (format "k~a" i)))))
(define abi-fields '(int-args vec-args int-rets vec-rets vec-values arg-slots stack-args shadow-space callee-saved callee-saved-vector-bits
                     caller-saved stack-align unprobed-frame-limit variadic-count static-chain))
;; what the emitter stores of a callee-saved vector register (movaps/vmovaps of the xmm view)
(define emitter-saved-vector-bits 128)
(define (datum->abi d)
  (define (bad fmt . args)
    (error 'x86-abi "~a: ~a" (if (and (pair? d) (symbol? (car d))) (car d) "calling convention") (apply format fmt args)))
  (unless (and (list? d) (pair? d) (symbol? (car d))
               (andmap (lambda (e) (and (list? e) (pair? e) (symbol? (car e)))) (cdr d)))
    (bad "expected (NAME (FIELD VALUE ...) ...)"))
  (define fields (cdr d))
  (for ([e fields] #:unless (memq (car e) abi-fields)) (bad "unknown field ~a" (car e)))
  (let ([dup (check-duplicates (map car fields))]) (when dup (bad "field ~a given twice" dup)))
  (for ([n abi-fields] #:unless (assq n fields)) (bad "missing field ~a" n))
  (define (kind r)
    (define i (and (symbol? r) (reg-name-info r)))
    (cond [(not i) #f]
          [(and (eq? (car i) 'gpr) (= (cadr i) 64) (not (eq? r 'rsp))) 'gpr]
          [(eq? (car i) 'xmm) 'vec]
          [(eq? (car i) 'k) 'k]
          [else #f]))
  (define (regs n kinds)
    (define l (cdr (assq n fields)))
    (for ([r l] #:unless (memq (kind r) kinds))
      (bad "~a: ~a is not ~a" n r
           (string-join (for/list ([k kinds]) (case k [(gpr) "a 64-bit general-purpose register"] [(vec) "xmmN"] [(k) "kN"])) " or ")))
    (let ([dup (check-duplicates l)]) (when dup (bad "~a: ~a listed twice" n dup)))
    l)
  (define (one n ok? what)
    (define l (cdr (assq n fields)))
    (unless (and (= 1 (length l)) (ok? (car l))) (bad "~a: expected ~a" n what))
    (car l))
  (define callee (regs 'callee-saved '(gpr vec k)))
  ;; the emitter saves general-purpose registers with push and pop and xmm registers in the
  ;; frame; it has no way to save a mask register
  (for ([r callee] #:when (eq? (kind r) 'k))
    (bad "callee-saved: ~a is a mask register; saving mask registers is not supported" r))
  (define vector-bits (one 'callee-saved-vector-bits (lambda (v) (or (not v) (exact-positive-integer? v))) "a number of bits or #f"))
  (let ([vecs (filter (lambda (r) (eq? (kind r) 'vec)) callee)])
    (cond
      [(and (pair? vecs) (not (eqv? vector-bits emitter-saved-vector-bits)))
       (bad "callee-saved-vector-bits: ~a is callee-saved, and the emitter saves ~a bits of a vector register, not ~a" (car vecs) emitter-saved-vector-bits (or vector-bits "none"))]
      [(and (null? vecs) vector-bits)
       (bad "callee-saved-vector-bits: ~a given, and no vector register is callee-saved (write #f)" vector-bits)]))
  ;; a callee-saved register above xmm15 would be saved in functions that cannot name it
  (for ([r callee] #:when (and (eq? (kind r) 'vec) (>= (caddr (reg-name-info r)) 16)))
    (bad "callee-saved: ~a needs an EVEX encoding; only xmm0-xmm15 can be callee-saved" r))
  (define caller (regs 'caller-saved '(gpr vec k)))
  (for ([r callee] #:when (memq r caller)) (bad "~a is both callee-saved and caller-saved" r))
  ;; the allocator puts a value that lives across a call into any register a call does not
  ;; define, and the emitter saves exactly the callee-saved ones: a register in neither list
  ;; would hold such a value unsaved. No default for what is left out.
  (for ([r abi-all-registers] #:unless (or (memq r callee) (memq r caller)))
    (bad "~a is neither callee-saved nor caller-saved (every general-purpose register but rsp, xmm0-xmm31 and k0-k7 has to be in one of the two)" r))
  (define align (one 'stack-align (lambda (v) (and (exact-positive-integer? v) (zero? (remainder v 8)) (= v (bitwise-and v (- v))))) "a power of two, at least 8"))
  (define vec-values (one 'vec-values (lambda (v) (memq v '(vector scalar))) "vector or scalar"))
  (define slots (one 'arg-slots (lambda (v) (memq v '(separate shared))) "separate or shared"))
  (define stack-args? (one 'stack-args boolean? "#t or #f"))
  (define shadow (one 'shadow-space (lambda (v) (and (exact-nonnegative-integer? v) (zero? (remainder v 8)))) "a multiple of 8"))
  (define probe-limit (one 'unprobed-frame-limit (lambda (v) (or (not v) (exact-positive-integer? v))) "a number of bytes or #f"))
  (define (reg-or-false n) (one n (lambda (v) (or (not v) (eq? (kind v) 'gpr))) "a 64-bit general-purpose register or #f"))
  (define int-args (regs 'int-args '(gpr))) (define vec-args (regs 'vec-args '(vec)))
  (define int-rets (regs 'int-rets '(gpr))) (define vec-rets (regs 'vec-rets '(vec)))
  (define variadic (reg-or-false 'variadic-count)) (define chain (reg-or-false 'static-chain))
  ;; A register the convention gives a role at a call or a return is written by the function
  ;; (a result) or by its callees (their arguments, their results) without being restored: the
  ;; epilogue's pop of a callee-saved result register would undo the result, and a value kept
  ;; in a callee-saved argument register across a call would be overwritten by the argument.
  (for ([role '(int-args vec-args int-rets vec-rets variadic-count static-chain)]
        [rs (list int-args vec-args int-rets vec-rets (if variadic (list variadic) '()) (if chain (list chain) '()))])
    (for ([r rs] #:unless (memq r caller))
      (bad "~a: ~a has to be caller-saved" role r)))
  ;; an argument or a result is in its register in every function, also one without .simd
  ;; avx512, where xmm16-xmm31 cannot be named
  (for ([role '(vec-args vec-rets)] [rs (list vec-args vec-rets)])
    (for ([r rs] #:when (>= (caddr (reg-name-info r)) 16))
      (bad "~a: ~a needs an EVEX encoding; only xmm0-xmm15 can carry an argument or a result" role r)))
  ;; a call without an argument list reads the argument registers and these two: each a
  ;; register of its own
  (for ([role '(variadic-count static-chain)] [r (list variadic chain)])
    (when (and r (memq r int-args)) (bad "~a: ~a is an integer argument register as well" role r)))
  (when (and variadic (eq? variadic chain)) (bad "variadic-count and static-chain are both ~a" variadic))
  ;; with shared slots a position is a position in both lists
  (when (and (eq? slots 'shared) (not (= (length int-args) (length vec-args))))
    (bad "arg-slots: shared, and there are ~a integer and ~a vector argument registers (one of each per slot)" (length int-args) (length vec-args)))
  (abi (car d) int-args vec-args int-rets vec-rets vec-values slots stack-args? shadow callee vector-bits caller align probe-limit variadic chain))

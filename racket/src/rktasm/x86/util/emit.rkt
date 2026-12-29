#lang racket/base
;; GAS Intel-syntax writer for the x86-64 module. Produces a self-guarded .S: the output of
;; each variant (a calling convention and an object-file format) sits under the preprocessor
;; condition of its format (#if ... #elif ... #endif), so the file is inert on other targets,
;; the same convention as the AArch64 kernels' platform guards.
;;
;; What depends on the calling convention comes from the abi (x86/util/abi.rkt): which
;; registers the prologue saves and how, the shadow space, where the arguments on the stack
;; are. What depends on the container comes from the object format
;; (x86/util/object-format.rkt): symbol and section directives, the call suffix, whether the
;; prologue is described for the unwinder. The two are independent.
;;
;; The frame of a function, from rsp upwards after the prologue:
;;   shadow space for the callees   abi shadow-space bytes, only in a function that calls
;;   the .frame area                the body's [rsp + constant]
;;   the allocator's spill slots    from the next multiple of 64 after the .frame area
;;   saved vector registers         16 bytes each, at a multiple of 16 from rsp
;;   padding                        so that rsp is a multiple of abi stack-align
;;   pushed general-purpose registers, the return address, the caller's shadow space and
;;   the arguments on the stack
(require racket/string racket/list racket/match "parse.rkt" "spec.rkt" "abi.rkt" "object-format.rkt" "diag.rkt")
(provide emit-module emit-variants operand->text instr->text current-instruction-listener)

;; function whose body is being emitted: local labels print as .L<fn>_<label>
(define current-fn (make-parameter #f))
;; byte offset of the allocator's spill slots from rsp (above the .frame area)
(define current-spill-base (make-parameter 0))
;; byte offset of the .frame area from rsp (the shadow space of the callees lies below it)
(define current-frame-base (make-parameter 0))
;; #f, or a procedure called with the mnemonic of every instruction as it is written, the
;; prologue's and the epilogue's included, in the order of the output (the driver's round
;; trip compares the sequence with what an assembler made of the text)
(define current-instruction-listener (make-parameter #f))
(define (wrote! mnemonic) (let ([l (current-instruction-listener)]) (when l (l mnemonic))))
;; byte offset from rsp of the byte above the return address (arguments on the stack), or #f
;; outside a function
(define current-incoming-base (make-parameter #f))
(define (label->text n) (if (current-fn) (local-label-name (current-fn) n) (symbol->string n)))
;; labels of that function: a symbol of an address that is one of them prints as the label
(define current-labels (make-parameter '()))


(define (decor->text d)
  (match d
    [(list 'z) "{z}"]
    [(list 'bcst n) (format "{1to~a}" n)]
    [(list 'mask r) (format "{~a}" (reg->text r))]
    ;; {sae} / {rn-sae}: printed as an operand of its own after the register it belongs to
    [(list 'round mode) (format ", {~a}" mode)]))
(define (decors->text ds)
  (define-values (round others) (partition (lambda (d) (eq? (car d) 'round)) ds))
  (apply string-append (map decor->text (append others round))))
(define (reg->text r)
  (match r
    [(list 'reg n) (symbol->string n)]
    [(list 'reg n decor) (string-append (symbol->string n) (decors->text decor))]
    [(list 'vreg cls name view) (error 'x86-emit "unallocated virtual register ~a.~a" view name)]
    [(list 'vreg cls name view decor) (error 'x86-emit "unallocated virtual register ~a.~a" view name)]
    [_ (error 'x86-emit "bad register ~s" r)]))

(define (operand->text u)
  (match u
    [(list 'imm n) (if (< n 0) (format "-0x~a" (number->string (- n) 16)) (format "0x~a" (number->string n 16)))]
    [(list 'label n) (label->text n)]
    [(list 'mem base index scale disp0 sym0 size decor)
     ;; spill slots: [rsp + spill area + off] -> [rsp + (base + off)]
     (define-values (disp sym)
       (cond [(spill-area? sym0) (values (+ disp0 (current-spill-base)) #f)]
             [(incoming-area? sym0)
              (unless (current-incoming-base) (error 'x86-emit "an argument on the stack outside a function"))
              (values (+ disp0 (current-incoming-base)) #f)]
             ;; the body's own [rsp + constant]: the .frame area (the allocator refused
             ;; anything else that names rsp at depth 0, and every use of rsp as a value in a
             ;; function whose area does not start at rsp)
             [(and (not sym0) (not index) (equal? base '(reg rsp)) (not (zero? (current-frame-base))))
              (values (+ disp0 (current-frame-base)) #f)]
             [else (values disp0 sym0)]))
     (define parts
       (append (if base (list (reg->text base)) '())
               (if index (list (if (= scale 1) (reg->text index) (format "~a*~a" (reg->text index) scale))) '())
               (if sym (list (if (memq sym (current-labels)) (label->text sym) (symbol->string sym))) '())
               ;; an address of nothing but a displacement prints it, zero too ([0])
               (if (and (zero? disp) (or base index sym)) '() (list (if (< disp 0) (format "-~a" (- disp)) (number->string disp))))))
     (define inner (string-join parts " + "))
     (string-append (if size (format "~a ptr " size) "")
                    "[" (regexp-replace* #rx"\\+ -" inner "- ") "]"
                    (decors->text decor))]
    [(cons 'reg _) (reg->text u)]
    [(cons 'vreg _) (reg->text u)]
    [_ (error 'x86-emit "bad operand ~s" u)]))

(define (instr->text i)
  ;; rep_movsb (a repeat prefix with its string instruction, x86/util/parse.rkt) -> "rep movsb"
  (define mn (regexp-replace #rx"^(rep|repe|repne)_" (symbol->string (instr-mnemonic i)) "\\1 "))
  ;; lea rsp, [rsp + c] moves rsp by c: its address is an amount, not a place in the .frame
  ;; area, and is printed as written
  (define adjusts-rsp? (and (eq? (instr-mnemonic i) 'lea) (pair? (instr-ops i)) (equal? (car (instr-ops i)) '(reg rsp))))
  (if (null? (instr-ops i))
      mn
      (string-append mn " " (string-join (parameterize ([current-frame-base (if adjusts-rsp? 0 (current-frame-base))])
                                                   (map operand->text (instr-ops i)))
                                                 ", "))))

(define (fn-used-regs f)
  (define s (make-hasheq))
  (for ([x (fn-body f)] #:when (instr? x))
    ;; registers an instruction writes without naming them (cpuid's rbx)
    (unless (or (eq? (instr-mnemonic x) '.directive)
                (and (pair? (instr-ops x)) (eq? (car (car (instr-ops x))) 'label)))
      (define form (match-form (instr-mnemonic x) (instr-ops x)))
      (when form
        (define-values (u d fr fw kept) (instr-use-def* form (instr-ops x)))
        (for ([o d]) (match o [(list 'reg n) (hash-set! s n #t)] [_ (void)]))))
    (let walk ([ops (instr-ops x)])
      (for ([u ops])
        (match u
          [(list 'reg n) (hash-set! s n #t)]
          [(list 'reg n _) (hash-set! s n #t)]
          [(list 'mem base index _ _ _ _ _) (walk (filter values (list base index)))]
          [_ (void)]))))
  s)

(define (gpr-base n)
  ;; map any view name to its 64-bit register name (bh is part of rbx, which must be saved)
  (gpr-base-name n))

(define (vector-base n)
  ;; xmm6, ymm6 and zmm6 are one register: its low 128 bits are what a convention may keep
  (define i (reg-name-info n))
  (and i (memq (car i) '(xmm ymm zmm)) (string->symbol (format "xmm~a" (caddr i)))))

(define (emit-function f out abi fmt)
  (define name (symbol->string (fn-name f)))
  ;; what the convention or the format cannot take of this function: a diagnosis of the input
  (define (refuse category line text fmt-string . args)
    (raise-emit-error category (fn-name f) line text "~a: ~a" name (apply format fmt-string args)))
  (define used (fn-used-regs f))
  (define save? (not (eq? (fn-save f) 'none)))
  ;; saved with push/pop: the convention's callee-saved general-purpose registers
  (define saves
    (if save?
        (filter (lambda (r) (for/or ([(n _) used]) (eq? (gpr-base n) r))) (abi-callee-saved-gprs abi))
        '()))
  ;; saved in the frame: its callee-saved vector registers (the low 128 bits, which is what
  ;; the convention keeps: datum->abi refuses a description that asks for anything else)
  (define vector-saves
    (if save?
        (filter (lambda (r) (for/or ([(n _) used]) (eq? (vector-base n) r))) (abi-callee-saved-vectors abi))
        '()))
  (define uses-wide? (for/or ([(n _) used]) (memq (reg-name->class n) '(ymm zmm))))
  (define vex? (for/or ([x (fn-body f)]) (and (instr? x) (regexp-match? #rx"^v" (symbol->string (instr-mnemonic x))))))
  (define seh? (eq? (object-format-unwind fmt) 'seh))
  (fprintf out "\n")
  (for ([l (object-format-lines (if (fn-export? f) (object-format-export-symbol fmt) (object-format-local-symbol fmt)) name)])
    (fprintf out "        ~a\n" l))
  (fprintf out "        .p2align 5\n~a:\n" name)
  ;; prologue: callee-saved pushes, then the frame; the frame size is rounded so that rsp is
  ;; aligned as the calling convention asks in the body (return address + pushes + frame)
  (define user-frame (let ([v (fn-frame f)]) (if (number? v) v 0)))   ; the struct's #:auto fields share one auto-value
  (define spill-bytes (let ([v (fn-spill f)]) (if (number? v) v 0)))
  (define has-call? (for/or ([x (fn-body f)]) (and (instr? x) (eq? (instr-mnemonic x) 'call))))
  (define frame-base (if has-call? (abi-shadow-space abi) 0))
  (define spill-base (if (> spill-bytes 0) (+ frame-base (* 64 (quotient (+ user-frame 63) 64))) 0))
  (define body-bytes (if (> spill-bytes 0) (+ spill-base spill-bytes) (+ frame-base user-frame)))
  (define vector-base-offset (* 16 (quotient (+ body-bytes 15) 16)))
  (define frame
    (let ([n (if (pair? vector-saves) (+ vector-base-offset (* 16 (length vector-saves))) body-bytes)])
      (if (and (zero? n) (not has-call?)) 0
          (let* ([a (abi-stack-align abi)]
                 [na (* a (quotient (+ n a -1) a))]
                 [above (* 8 (add1 (length saves)))])   ; return address + pushes
            (+ na (modulo (- above) a))))))
  (let ([limit (abi-unprobed-frame-limit abi)] [moved (+ frame (* 8 (length saves)))])
    (when (and limit (>= moved limit))
      (refuse 'frame-limit (fn-line f) #f "the prologue moves rsp by ~a bytes, and the calling convention ~a needs a stack probe from ~a bytes on, which is not supported" moved (abi-name abi) limit)))
  ;; rsp is a multiple of stack-align after the prologue (the frame was rounded for it) and
  ;; the slots are at multiples of 16 from it: aligned moves when that makes 16
  (define vector-move
    (let ([aligned? (zero? (remainder (abi-stack-align abi) 16))])
      (cond [(and vex? aligned?) "vmovaps"] [vex? "vmovups"] [aligned? "movaps "] [else "movups "])))
  (define (vector-slot i) (format "xmmword ptr [rsp + ~a]" (+ vector-base-offset (* 16 i))))
  ;; the unwinder takes rsp at any instruction of the body for rsp after the prologue
  (when seh?
    (for ([x (fn-body f)] #:when (instr? x))
      (when (or (memq (instr-mnemonic x) '(push pop pushfq popfq))
                (and (pair? (instr-ops x)) (equal? (car (instr-ops x)) '(reg rsp))))
        (refuse 'unwind-frame (instr-line x) (instr-text x) "line ~a: ~a: the body moves rsp, and the unwind information of the object format ~a describes one frame for the whole body" (instr-line x) (instr-text x) (object-format-name fmt)))))
  (define unwind? (and seh? (or (pair? saves) (> frame 0))))
  (when unwind? (fprintf out "        .seh_proc ~a\n" name))
  (for ([r saves])
    (wrote! 'push)
    (fprintf out "        push    ~a\n" r)
    (when unwind? (fprintf out "        .seh_pushreg ~a\n" r)))
  (when (> frame 0)
    (wrote! 'sub)
    (fprintf out "        sub     rsp, ~a\n" frame)
    (when unwind? (fprintf out "        .seh_stackalloc ~a\n" frame)))
  (for ([r vector-saves] [i (in-naturals)])
    (wrote! (string->symbol (string-trim vector-move)))
    (fprintf out "        ~a ~a, ~a\n" vector-move (vector-slot i) r)
    (when unwind? (fprintf out "        .seh_savexmm ~a, ~a\n" r (+ vector-base-offset (* 16 i)))))
  (when unwind? (fprintf out "        .seh_endprologue\n"))
  (parameterize ([current-fn name] [current-spill-base spill-base] [current-frame-base frame-base]
                 [current-incoming-base (+ frame (* 8 (length saves)) 8)]
                 [current-labels (for/list ([x (fn-body f)] #:when (label? x)) (label-name x))])
  (for ([x (fn-body f)])
    (cond
      [(label? x) (fprintf out "~a:\n" (label->text (label-name x)))]
      [(eq? (instr-mnemonic x) '.directive) (fprintf out "        ~a\n" (instr-text x))]
      [(and (eq? (instr-mnemonic x) 'call) (pair? (instr-ops x)) (eq? (car (car (instr-ops x))) 'label))
       (wrote! 'call)
       (fprintf out "        call    ~a~a\n" (cadr (car (instr-ops x))) (object-format-call-suffix fmt))]
      [(eq? (instr-mnemonic x) 'ret)
       (when uses-wide? (wrote! 'vzeroupper) (fprintf out "        vzeroupper\n"))
       (for ([r vector-saves] [i (in-naturals)])
         (wrote! (string->symbol (string-trim vector-move)))
         (fprintf out "        ~a ~a, ~a\n" vector-move r (vector-slot i)))
       (when (> frame 0) (wrote! 'add) (fprintf out "        add     rsp, ~a\n" frame))
       (for ([r (reverse saves)]) (wrote! 'pop) (fprintf out "        pop     ~a\n" r))
       (wrote! 'ret)
       (fprintf out "        ret\n")]
      [else (wrote! (instr-mnemonic x)) (fprintf out "        ~a\n" (instr->text x))])))
  (when unwind? (fprintf out "        .seh_endproc\n"))
  (for ([l (object-format-lines (object-format-function-end fmt) name)])
    (fprintf out "        ~a\n" l)))

(define (emit-rodata r out fmt)
  (fprintf out "\n        ~a\n        .p2align ~a\n~a:\n" (object-format-rodata-section fmt) (integer-length (sub1 (rodata-align r))) (rodata-name r))
  (for ([l (rodata-lines r)]) (fprintf out "        ~a\n" l))
  (fprintf out "        .text\n"))

;; variants: (list (list items abi format) ...), each the same module allocated for one
;; calling convention and written in one object format; the first is under #if, the others
;; under #elif. Two variants under one condition would make the second unreachable.
(define (emit-variants variants out #:provenance [prov ""])
  (when (null? variants) (error 'x86-emit "nothing to emit"))
  (define guards (for/list ([v variants]) (object-format-guard (caddr v))))
  (let ([dup (check-duplicates guards)])
    (when dup (raise-emit-error 'variant-guard #f #f #f "two variants are under the condition ~a: the second would never be assembled" dup)))
  (fprintf out "/* Generated by rktasm/x86 from the kernel DSL; do not edit. ~a */\n" prov)
  (for ([v variants] [guard guards] [i (in-naturals)])
    (define items (car v)) (define abi (cadr v)) (define fmt (caddr v))
    (fprintf out "~a ~a\n        .intel_syntax noprefix\n        .text\n" (if (zero? i) "#if" "#elif") guard)
    (for ([x items])
      (cond [(fn? x) (emit-function x out abi fmt)]
            [(rodata? x) (emit-rodata x out fmt)]))
    (fprintf out "\n")
    (for ([l (object-format-trailer fmt)]) (fprintf out "        ~a\n" l)))
  (fprintf out "#endif /* ~a */\n"
           (if (null? (cdr guards)) (car guards) (string-join (for/list ([g guards]) (format "(~a)" g)) " || "))))

(define (emit-module items out #:abi abi #:format fmt #:provenance [prov ""])
  (emit-variants (list (list items abi fmt)) out #:provenance prov))

#lang racket/base
;; Register allocation for the x86-64 kernel DSL: virtual registers
;; (q./d./w./b.name, xmm./ymm./zmm.name, k.name) -> physical registers.
;;
;; Instruction-level liveness over the function's control flow (labels and
;; jumps), an interference graph that includes the physical registers the body
;; names explicitly or implicitly (so a vreg never lands on xmm0 while xmm0
;; carries sha256rnds2's implicit operand), copy coalescing (Briggs / George),
;; Chaitin-Briggs simplify-select with spilling: when select finds no colour, the
;; longest-lived, least-used value at the pressure point goes to a frame slot (loads
;; before each use into a short-lived temporary, stores after each definition) and
;; the allocation is redone; the emitter sizes the frame for the spill area.
;;
;; Precoloring: `in:` vregs take the SysV argument registers by position
;; (rdi rsi rdx rcx r8 r9), `out:` the first takes rax, `inout:` like `in:`
;; continuing the argument positions. A vreg keeps one physical register for
;; the whole function (no live-range splitting).
;;
;; Deterministic by construction: node order is first appearance in the body,
;; never hash iteration order, so regeneration is byte-stable.
(require racket/list racket/match racket/string "parse.rkt" "spec.rkt" "abi.rkt" "diag.rkt" "operand-check.rkt")
(provide allocate-fn (struct-out alloc-result) (struct-out diagnostic) (struct-out exn:fail:x86-alloc))
(require racket/function racket/promise racket/vector)

;; mapping: (listof (cons name phys-base)); diagnostics: the suspicious records (x86/util/diag.rkt)
(struct alloc-result (fn mapping [spills #:auto] [diagnostics #:auto]) #:transparent #:mutable)
(struct spill-request (name cls) #:transparent)   ; raised by the colouring when a value must go to memory
(struct precolor-request (name kind phys) #:transparent)   ; an argument/result that cannot stay in its ABI register

;; ---------------------------------------------------------------- pools
;; The order is the allocation preference, a policy of this allocator and not part of a calling
;; convention: registers every convention here lets a function change first, then the ones it
;; has to save. With a convention whose callee-saved set differs the order still gives correct
;; code (the emitter saves what the convention says), only not the fewest saves. The order is
;; what makes regenerated output byte-stable; it is not to be changed for another reason.
(define gpr-pool '(rax rcx rdx rsi rdi r8 r9 r10 r11 rbx r12 r13 r14 r15 rbp))
(define vec-pool (for/list ([i 16]) (string->symbol (format "xmm~a" i))))
(define vec-pool-avx512 (for/list ([i 32]) (string->symbol (format "xmm~a" i))))   ; xmm16-31 only under pressure
(define k-pool '(k1 k2 k3 k4 k5 k6 k7))
;; the calling convention of the function being allocated and of the functions it calls
;; (x86/util/abi.rkt); allocate-fn sets it from its argument, nothing here picks one
(define current-abi (make-parameter #f))
;; where that convention puts the function's signature (signature-locations): (in-locs . out-locs)
(define current-signature (make-parameter '(() . ())))
(define current-vec-pool (make-parameter vec-pool))
;; does the function hold values wider than 128 bits (a ymm or zmm view anywhere)?
(define current-fn-wide? (make-parameter #t))
;; ABI result registers the body writes although the signature declares no out: (see exit-reads).
;; Only the first integer result register (abi-raw-result-registers): the others are scratch in
;; kernels that use them as implicit operands, and counting them as results would hold them to
;; every ret there.
(define current-raw-results (make-parameter '()))
(define vzero-registers (for/list ([i 16]) (string->symbol (format "xmm~a" i))))
(define (pool-of cls) (case cls [(gpr) gpr-pool] [(vec) (current-vec-pool)] [(k) k-pool]))

;; ---------------------------------------------------------------- keys
;; A node is a symbol: physical base name (rax, xmm3, k2) or 'v:<name> for a vreg.
(define (vreg-key name) (string->symbol (format "v:~a" name)))
(define (vreg-key? k) (regexp-match? #rx"^v:" (symbol->string k)))
(define (vreg-key-name k) (string->symbol (substring (symbol->string k) 2)))
(define (phys-base n)
  ;; any view name -> allocation base: gpr64 name, xmmN, kN; #f for rsp/rip/other
  (define i (reg-name-info n))
  (and i
       (case (car i)
         [(gpr) (let ([b (gpr-base-name n)]) (and (not (eq? b 'rsp)) b))]
         [(xmm ymm zmm) (string->symbol (format "xmm~a" (caddr i)))]
         [(k) n]
         [else #f])))
(define (vreg-class cls) (case cls [(gpr) 'gpr] [(xmm ymm zmm) 'vec] [(k) 'k]))
(define (operand-key u)
  (match u
    [(list* 'reg n _) (phys-base n)]
    [(list* 'vreg cls name _) (vreg-key name)]
    [_ #f]))

;; ah ch dh bh and the registers that cannot share an instruction with them
(define (high-byte-operand? u) (match u [(list* 'reg n _) (high-byte-reg? n)] [_ #f]))
(define rex-gprs '(r8 r9 r10 r11 r12 r13 r14 r15))
(define rex-byte-gprs '(rsi rdi rbp))   ; sil dil bpl
;; does naming register n force a REX prefix? direct?: as an operand (not inside an address)
(define (needs-rex? n direct?)
  (define i (reg-name-info n))
  (and i (not (high-byte-reg? n))
       (case (car i)
         [(gpr) (or (>= (caddr i) 8)
                    (and direct? (or (= (cadr i) 64) (and (memq n '(spl bpl sil dil)) #t))))]
         [(xmm ymm zmm) (>= (caddr i) 8)]
         [else #f])))

;; registers read through a memory operand's address
(define (mem-regs u)
  (match u
    [(list 'mem base index _ _ _ _ _) (filter values (map operand-key (filter values (list base index))))]
    [_ '()]))

;; ---------------------------------------------------------------- per-instruction use/def
(define jumps '(jmp jo jno jb jc jnae jae jnb jnc je jz jne jnz jbe jna ja jnbe js jns jp jpe jnp jpo jl jnge jge jnl jle jng jg jnle jrcxz jecxz loop loope loopne))   ; a call falls through
;; control leaves the function body in ways the table does not describe (which registers carry
;; arguments and results, what the kernel or monitor clobbers): refused
(define unmodelled-transfers '(syscall sysenter sysret sysexit int into vmcall vmmcall iret iretd iretq))
(define copy-mnemonics '(mov movdqa movdqu movaps movups movapd movupd vmovdqa vmovdqu vmovdqa32 vmovdqa64 vmovdqu32 vmovdqu64 vmovaps vmovups vmovapd vmovupd kmovb kmovw kmovd kmovq))

;; width in bits of a register operand's view; a virtual k view counts as the whole register
(define (view-width view) (case view [(q) 64] [(d) 32] [(w) 16] [(b) 8] [(xmm) 128] [(ymm) 256] [(zmm) 512] [(k) 64]))
(define (operand-width o)
  (match o
    [(list* 'reg n _) (cadr (reg-name-info n))]
    [(list* 'vreg cls _ view _) (view-width view)]))
;; a register operand with EVEX decorations (a write mask, zeroing)
(define (decorated? o)
  (match o
    [(list 'vreg _ _ _ decor) (pair? decor)]
    [(list 'reg _ decor) (pair? decor)]
    [_ #f]))
;; bits a register-to-register copy transfers: the operand width, except that the kmov forms
;; take theirs from the mnemonic (every k operand is written the same way)
(define (copy-width mn ops)
  (case mn [(kmovb) 8] [(kmovw) 16] [(kmovd) 32] [(kmovq) 64] [else (operand-width (car ops))]))

;; which bits of its register an operand stands for: 8 or 16 (the low bits, through a b/w view),
;; 'high (ah ch dh bh: bits 8-15), 64 (a 32-bit or wider GPR view - a 32-bit write clears bits
;; 32-63, so it replaces the whole register - and every vector or mask register)
(define (operand-bits o)
  (match o
    [(list* 'reg n _) (cond [(high-byte-reg? n) 'high]
                            [(narrow-gpr-operand? o) (cadr (reg-name-info n))]
                            [else 64])]
    [(list* 'vreg _ _ view _) (case view [(b) 8] [(w) 16] [else 64])]))
;; how far up a read of the operand reaches
(define (read-bits o) (let ([b (operand-bits o)]) (if (eq? b 'high) 16 b)))
;; how far up the caller reads a result: its declared view; a vector result is an xmm view
;; (signature-locations)
(define (result-bits o)
  (match o
    [(list* 'vreg cls _) #:when (memq cls '(xmm ymm zmm)) 128]
    [(list* 'reg n _) #:when (memq (car (reg-name-info n)) '(xmm ymm zmm)) 128]
    [_ (read-bits o)]))

;; the part of a register several narrow operands of one instruction write together
;; (xchg al, ah writes bits 0-15)
(define (bits-union a b)
  (define (mask x) (case x [(8) #xFF] [(16) #xFFFF] [(high) #xFF00]))
  (case (bitwise-ior (mask a) (mask b)) [(#xFF) 8] [(#xFF00) 'high] [else 16]))

;; instructions whose operand values were checked against their form: the analyses look at an
;; instruction many times, the answer depends on the instruction alone. One table for each
;; allocation (allocate-fn makes it): util modules keep no state of their own.
(define current-checked-instructions (make-parameter #f))

;; -> (values uses defs copy? reads narrow)
;; uses/defs: lists of node keys (deduplicated, in operand order).
;; copy? only says the instruction has the shape of a copy; whether it may be coalesced and
;; deleted also depends on how wide the two registers are used elsewhere (allocate-fn).
;; reads: (key . bits) for every key of uses, how far up the instruction reads it.
;; (narrow also holds (key . 128) for a non-VEX write of a vector register and (key . upper) for
;; vzeroupper, which writes bits 128 and up and keeps the rest)
;; narrow: (key . bits) for the keys of defs that the instruction writes only through 16- or
;; 8-bit views, whatever the operand's action (mov w.a, …; add b.a, 1; cmovc w.a, …; xchg al, ah):
;; the other bits of the register keep their old value. When the instruction does not read the
;; register by itself (a pure write) the key is not in uses here; body-uses/defs adds it where
;; the kept bits are read afterwards.
(define (instr-uses/defs x)
  (define mn (instr-mnemonic x))
  (define ops (instr-ops x))
  (define (refuse category fmt . args)
    (raise-alloc-error category (instr-line x) (instr-text x) "line ~a: ~a: ~a" (instr-line x) (instr-text x) (apply format fmt args)))
  (define (label-op? o) (and (pair? o) (eq? (car o) 'label)))
  (cond
    [(eq? mn '.directive) (values '() '() #f '() '())]
    ;; {k0} in a write-mask position encodes "no mask": the instruction would run unmasked
    ;; (and an EVEX gather or scatter faults)
    [(for/or ([o ops]) (for/or ([d (operand-decors o)]) (and (eq? (car d) 'mask) (equal? (operand-key (cadr d)) 'k0))))
     (refuse 'mask-k0 "k0 cannot be a write mask ({k0} encodes no masking)")]
    ;; {z} belongs to a write mask; alone it means nothing, and the assembler drops it silently
    [(for/or ([o ops]) (let ([ds (operand-decors o)]) (and (assq 'z ds) (not (assq 'mask ds)))))
     (refuse 'mask-zeroing "{z} without a write mask")]
    [(memq mn unmodelled-transfers)
     (refuse 'unmodelled-transfer "the registers this instruction passes and clobbers are not modelled")]
    ;; a jump whose target is not a label of the function (jmp rax, jmp qword ptr [t + i*8]) may
    ;; continue at any label or leave the function; neither liveness nor the webs can follow it
    [(and (memq mn jumps) (not (and (= 1 (length ops)) (label-op? (car ops)))))
     (refuse 'indirect-jump "indirect jumps are not supported (the target must be a label of the function)")]
    ;; an indirect call: which registers carry its arguments is unknown, and the emitter aligns
    ;; the stack only for .call
    [(and (eq? mn 'call) (not (and (pair? ops) (label-op? (car ops)))))
     (refuse 'indirect-call "indirect calls are not supported; use .call NAME(args)")]
    ;; .call: the argument registers were loaded by the moves inserted before it; the call reads
    ;; them and clobbers every caller-saved register (the result arrives in rax)
    [(and (eq? mn 'call) (pair? ops) (eq? (car (car ops)) 'label))
     ;; (.call NAME(a, b) arrives here as `call NAME` with the text "call 2"; a call the body
     ;; writes itself says nothing about its arguments, so every argument register counts as read
     ;; and whatever the body put there stays put until the call)
     (define m (regexp-match #rx"^call ([0-9]+)$" (instr-text x)))
     ;; the registers the body loaded before a call of its own are those of the convention the
     ;; source was written for; nothing in the source says which, and the callee reads the
     ;; ones of the convention in use
     (unless m
       (note-suspicious! 'hand-placed-call-arguments (instr-line x) (instr-text x)
                         "the arguments of this call are in the registers the body loaded by hand; a function of the calling convention ~a takes its arguments in ~a (.call NAME(a, b) places them for the convention in use)"
                         (abi-name (current-abi)) (string-join (map symbol->string (abi-int-args (current-abi))) " ")))
     (define reads (if m (take (abi-int-args (current-abi)) (string->number (cadr m))) (abi-direct-call-reads (current-abi))))
     (values reads (abi-call-defines (current-abi) (current-fn-wide?)) #f (for/list ([r reads]) (cons r 64)) '())]
    [(unmodelled-state-instruction? mn (spec-category mn))
     (refuse 'unmodelled-state "this instruction changes or depends on machine state the allocator does not model")]
    ;; vzeroall clears xmm/ymm/zmm 0-15 whole. vzeroupper clears their bits 128 and up and keeps
    ;; bits 0-127: in a function whose values are all 128 bits wide nothing changes; otherwise it
    ;; writes the upper part of each of the sixteen (narrow tag 'upper: the opposite of a 128-bit
    ;; write that keeps the upper part) - what is read of a register afterwards is its low half
    ;; from before, so the value stays live across it.
    [(eq? mn 'vzeroall) (values '() vzero-registers #f '() '())]
    [(eq? mn 'vzeroupper)
     (if (current-fn-wide?)
         (values '() vzero-registers #f '() (for/list ([r vzero-registers]) (cons r 'upper)))
         (values '() '() #f '() '()))]
    [else
     ;; jumps to a label go through the table too: jrcxz reads rcx, loop reads and writes it
     (define f (or (match-form mn ops)
                   ;; the operands fit a form and its decorators do not: say which
                   (let ([why (operand-width-problem mn ops)]) (and why (refuse 'operand-width "~a" why)))
                   (let ([why (decorator-problem mn ops)]) (and why (refuse 'decorator "~a" why)))
                   (let ([why (memory-size-problem mn ops)]) (and why (refuse 'memory-size "~a" why)))
                   (raise-alloc-error 'no-form (instr-line x) (instr-text x) "line ~a: no form for ~a" (instr-line x) (instr-text x))))
     ;; xmm16-31 (and their ymm/zmm views) exist only in EVEX encodings
     (when (and (operands-need-evex? ops) (not (form-evex? f)))
       (refuse 'no-evex-form "~a has no EVEX form, so it cannot name registers 16-31 (if there is an AVX-512 mnemonic for it, write that: vpxorq for vpxor, vmovdqu64 for vmovdqu)" mn))
     (for ([p (distinct-operand-pairs mn ops f)] #:when (and (car p) (eq? (car p) (cdr p))))
       (refuse 'operand-conflict "~a is named twice where the instruction needs different registers (it faults otherwise)"
               (if (vreg-key? (car p)) (vreg-key-name (car p)) (car p))))
     ;; a memory operand without a size keyword, where neither the mnemonic nor a register
     ;; operand settles the size: the forms differ in what they read and write (mul [p] is
     ;; al*byte or rax*qword), so the choice is not left to whichever form matches first
     (for ([o ops] [i (in-naturals)])
       (when (and (pair? o) (eq? (car o) 'mem) (not (list-ref o 6)) (form-memory-width f ops i))
         (define widths
           (remove-duplicates
            (for*/list ([g (spec-forms mn)]
                        #:when (form-64-bit-mode? g)
                        [shapes (in-value (form-shapes g))]
                        #:when (and (= (length shapes) (length ops)) (andmap operand-matches? shapes ops))
                        [w (in-value (form-memory-width g ops i))]
                        #:when w)
              w)))
         (when (or (> (length widths) 1)
                   (and (memq 'unknown widths) (not (memq mn '(push pop)))))   ; 64-bit in 64-bit mode
           (refuse 'ambiguous-memory-size "the size of the memory operand is ambiguous: write byte ptr, word ptr, dword ptr or qword ptr")))
       ;; the same for vector lengths: vcvtpd2ps xmm, [p] is the 128-bit or the 256-bit source
       (when (and (pair? o) (eq? (car o) 'mem) (not (list-ref o 6))
                  (not (for/or ([d (list-ref o 7)]) (eq? (car d) 'bcst))))
         (define lengths
           (remove-duplicates
            (for*/list ([g (spec-forms mn)]
                        #:when (form-64-bit-mode? g)
                        [shapes (in-value (form-shapes g))]
                        #:when (and (= (length shapes) (length ops)) (andmap operand-matches? shapes ops)
                                    (eq? (operand-shape-kind (list-ref shapes i)) 'mem))
                        [vl (in-value (form-vector-length g))]
                        #:when vl)
              vl)))
         (when (> (length lengths) 1)
           (refuse 'ambiguous-memory-size "the size of the memory operand is ambiguous: write xmmword ptr, ymmword ptr or zmmword ptr (or a {1toN} broadcast)"))))
     ;; every value the emitter prints is one the form can hold (x86/util/operand-check.rkt)
     (let ([checked (current-checked-instructions)])
       (unless (and checked (hash-ref checked x #f))
         (let ([why (immediate-problem mn ops)]) (when why (refuse 'immediate-range "~a" why)))
         (when checked (hash-set! checked x #t))))
     ;; an immediate the field holds but the instruction has no meaning for
     (let ([odd (immediate-meaning-problem mn ops)])
       (when odd (note-suspicious! 'immediate-semantic-range (instr-line x) (instr-text x) "~a" odd)))
     ;; an encoding no .simd level declares: correct where the CPU has it
     (when (form-beyond-simd-levels? f)
       (note-suspicious! 'isa-beyond-simd-level (instr-line x) (instr-text x)
                         "this form belongs to the instruction set ~a, which no .simd level has and which is not a listed extension (config/x86-isa-levels.rktd): nothing says the CPU has it" (form-isa-set f)))
     ;; a branch the control-flow graph does not know (xbegin's abort path, ...)
     (when (and (not (memq mn jumps))
                (for/or ([op (form-operands f)]) (regexp-match? #rx"^RELBR" (symbol->string (car op)))))
       (refuse 'unmodelled-branch "this branch instruction is not modelled"))
     ;; kp: the narrow pure writes, found again below among d. An implicit register the table
     ;; names in a way the specification does not resolve is an error, never an omission.
     (define-values (u0 d fr fw kp)
       (with-handlers ([exn:fail? (lambda (e) (refuse 'implicit-register "~a" (regexp-replace #rx"^x86-spec: " (exn-message e) "")))])
         (instr-use-def* f ops)))
     (define u (widen-address-reads mn u0))
     (define (keys l) (remove-duplicates (filter values (append (map operand-key l) (append-map mem-regs l)))))
     ;; zeroing idioms (xor r, r / sub r, r / pxor x, x ...) define their register without reading it
     (define zeroing?
       (and (memq mn '(xor sub pxor xorps xorpd vpxor vpxord vpxorq vxorps vxorpd))
            (= 2 (length ops)) (operand-key (car ops))
            (equal? (operand-key (car ops)) (operand-key (cadr ops)))
            ;; the same part of the register: xor al, ah reads rax
            (equal? (operand-bits (car ops)) (operand-bits (cadr ops)))
            (not (and (pair? (car ops)) (eq? (car (car ops)) 'mem)))))
     (define zeroing3?   ; vpxorq d, s, s and friends
       (and (memq mn '(vpxor vpxord vpxorq vxorps vxorpd))
            (= 3 (length ops)) (operand-key (cadr ops))
            (equal? (operand-key (cadr ops)) (operand-key (caddr ops)))))
     ;; a memory operand that is "defined" only writes memory: its address registers are uses
     (define uses0 (remove-duplicates (append (keys u) (append-map mem-regs d))))
     (define uses (cond [zeroing? (remove (operand-key (car ops)) uses0)]
                        [zeroing3? (remove (operand-key (cadr ops)) uses0)]
                        [(member (cons (instr-line x) mn) (current-idiom-sites))
                         (let ([vi (filter (lambda (k) (not (vreg-key? k))) (value-independent-keys x))])
                           (filter (lambda (k) (not (memq k vi))) uses0))]
                        [else uses0]))
     (define defs (remove-duplicates (filter values (map operand-key (filter (lambda (o) (not (and (pair? o) (eq? (car o) 'mem)))) d)))))
     (define copy? (and (memq mn copy-mnemonics) (= 2 (length ops))
                        (operand-key (car ops)) (operand-key (cadr ops))
                        (not (eq? (operand-key (car ops)) (operand-key (cadr ops))))
                        ;; same width on both sides (no zero/sign-extending copies)
                        (= (operand-width (car ops)) (operand-width (cadr ops)))
                        ;; a masked move ({k}, {k}{z}) writes only some elements or zeroes the
                        ;; rest: with source and destination in one register it changes the source
                        (not (decorated? (car ops))) (not (decorated? (cadr ops)))))
     ;; a vector register is read as far as the widest view of it in the instruction, an
     ;; address register whole (a vector index by its view)
     (define index-widths
       (for*/list ([o ops] #:when (and (pair? o) (eq? (car o) 'mem))
                   [r (list (list-ref o 1) (list-ref o 2))] #:when (and r (vector-operand? r)))
         (cons (operand-key r) (operand-width r))))
     (define reads
       (for/list ([k uses])
         (cons k (for/fold ([w 0] #:result (cond [(not (zero? w)) w]
                                                 [(assq k index-widths) => cdr]
                                                 [else 64]))
                           ([o u] #:when (eq? (operand-key o) k))
                   (max w (if (vector-operand? o) (operand-width o) (read-bits o)))))))
     ;; a key is written narrowly when every register operand that defines it is a 16- or 8-bit view
     (define narrow
       (for*/list ([k defs]
                   [os (in-value (filter (lambda (o) (eq? (operand-key o) k)) d))]
                   #:when (andmap narrow-gpr-operand? os))
         (cons k (for/fold ([b (operand-bits (car os))]) ([o (cdr os)]) (bits-union b (operand-bits o))))))
     ;; a write of an xmm register by an instruction without a VEX or EVEX prefix leaves bits 128
     ;; and up of the ymm/zmm register as they were: narrow in the same sense, 128 bits. Only
     ;; in a function that holds wider values; elsewhere nobody reads those bits.
     (define narrow-vec
       (if (and (current-fn-wide?) (eq? (form-encoding f) 'legacy))
           (for/list ([k defs] #:when (for/or ([o d]) (and (eq? (operand-key o) k) (vector-operand? o))))
             (cons k 128))
           '()))
     (values uses defs copy? reads (append narrow narrow-vec))]))

;; a vector register operand (physical or virtual, any width)
(define (vector-operand? o)
  (match o
    [(list* 'reg n _) (let ([i (reg-name-info n)]) (and i (memq (car i) '(xmm ymm zmm)) #t))]
    [(list* 'vreg cls _) (and (memq cls '(xmm ymm zmm)) #t)]
    [_ #f]))
;; Register operands an instruction needs in different registers, as pairs of keys; it faults
;; (#UD) when a pair is one register, and the assembler does not say so.
;;   VEX gathers    destination, index and mask (all vector registers), pairwise
;;   EVEX gathers   destination and index (the mask is a k register)
;;   AVX512-FP16 complex multiplies (vf[c]mulc{ph,sh}, vf[c]maddc{ph,sh})   destination and each source
;; Scatters have no such rule. A pair written with one register is refused (instr-uses/defs);
;; the allocator keeps the two apart with an interference edge (allocate-fn*), which a copy
;; between them does not remove.
(define (distinct-operand-pairs mn ops f)
  (define (key o) (and (pair? o) (memq (car o) '(reg vreg)) (operand-key o)))
  (cond
    [(and (form-vsib f) (pair? ops) (key (car ops)))
     (define index (for/or ([o ops]) (match o [(list 'mem _ index _ _ _ _ _) (and index (operand-key index))] [_ #f])))
     (define mask (and (= 3 (length ops)) (key (caddr ops))))
     (define ks (filter values (list (key (car ops)) index mask)))
     (for/list ([c (combinations ks 2)]) (cons (car c) (cadr c)))]
    [(memq mn '(vfmulcph vfcmulcph vfmaddcph vfcmaddcph vfmulcsh vfcmulcsh vfmaddcsh vfcmaddcsh))
     (for/list ([o (if (pair? ops) (cdr ops) '())] #:when (key o)) (cons (key (car ops)) (key o)))]
    [else '()]))
;; the same for an instruction of a body; '() for what has no form (refused elsewhere)
(define (instr-distinct-pairs x)
  (define mn (instr-mnemonic x))
  (cond [(or (eq? mn '.directive) (memq mn '(call ret)) (memq mn jumps)) '()]
        [else (define f (match-form mn (instr-ops x)))
              (if f (distinct-operand-pairs mn (instr-ops x) f) '())]))

;; ---------------------------------------------------------------- control flow
;; -> (index -> successor indices) over a body vector of instructions and labels
;; Jumps are direct jumps to labels of the function (instr-uses/defs refuses the others). An
;; instruction that never continues (ud2, hlt) still gets the next index as successor: more
;; successors only make more values live.
(define (body-succs body)
  (define n (vector-length body))
  (define label-index (for/hasheq ([x (in-vector body)] [i (in-naturals)] #:when (label? x)) (values (label-name x) i)))
  (lambda (i)
    (define x (vector-ref body i))
    (cond
      [(label? x) (if (< (add1 i) n) (list (add1 i)) '())]
      [(eq? (instr-mnemonic x) 'ret) '()]
      [(and (memq (instr-mnemonic x) jumps) (= 1 (length (instr-ops x))) (eq? (car (car (instr-ops x))) 'label))
       (define t (hash-ref label-index (cadr (car (instr-ops x)))
                           (lambda () (raise-alloc-error 'unknown-label (instr-line x) (instr-text x) "line ~a: ~a: ~a is not a label of the function"
                                             (instr-line x) (instr-text x) (cadr (car (instr-ops x)))))))
       (if (eq? (instr-mnemonic x) 'jmp) (list t) (append (if (< (add1 i) n) (list (add1 i)) '()) (list t)))]
      [else (if (< (add1 i) n) (list (add1 i)) '())])))

;; ---------------------------------------------------------------- narrow writes
;; Use/def sets of a whole body: -> (values uses defs copies narrow), one entry per body index.
;;
;; A write through a 16- or 8-bit GPR view (mov w.a, w.b; setc b.a; mov ax, 1; mov ah, cl) leaves
;; the other bits of the register as they were, where a 32-bit write clears bits 32-63. Whether
;; that makes the write a use of the register's old value depends on what reads it afterwards:
;;   mov q.a, [p]; mov w.a, w.b; mov [p], q.a    the store reads bits the 16-bit mov kept, so the
;;                                               first mov's value is live across it (one web, one
;;                                               register, interferes with everything in between);
;;   setc b.t; mov byte ptr [p], b.t             nothing above bit 7 is read: a plain definition,
;;                                               an earlier value of t is dead and may be another web.
;; So this is a backward analysis, per register, of how far up it is read later (0, 8, 16 or 64
;; bits). Only an instruction that writes the register through a 32-bit or wider view ends the
;; demand for its upper bits. One that writes b bits (a pure write, or one that also reads those
;; bits: add b.a, 1; xor w.a, w.t; cmovc w.a, w.t) ends the demand when at most b bits are read
;; afterwards and lets it through otherwise - and then counts as a use even if it reads nothing.
;; A write to ah ch dh bh never ends the demand: it replaces bits 8-15 only, so it is a use
;; whenever any part of the register is read later.
;; No definition has to reach such a use; a register whose kept bits were never written is live
;; from the function entry, as for any other read of an undefined register.
;; exit-reads: (key . bits) the caller reads at every ret (the results).
(define (body-uses/defs body exit-reads)
  (define n (vector-length body))
  (define uses (make-vector n '())) (define defs (make-vector n '())) (define copies (make-vector n #f))
  (define reads (make-vector n '())) (define narrow (make-vector n '()))
  (for ([i n])
    (define x (vector-ref body i))
    (when (instr? x)
      (define-values (u d c r k) (instr-uses/defs x))
      (vector-set! uses i u) (vector-set! defs i d) (vector-set! copies i c)
      (vector-set! reads i (if (eq? (instr-mnemonic x) 'ret) (append r exit-reads) r))
      (vector-set! narrow i k)))
  ;; only registers that have a narrow write somewhere need the analysis
  (define tracked (remove-duplicates (for*/list ([l (in-vector narrow)] [p (in-list l)]) (car p))))
  (when (pair? tracked)
    (define succs (body-succs body))
    (define demand-in (make-vector n (hasheq)))   ; key -> bits read at or after this point (absent = 0)
    (define (demand-out i)
      (for*/fold ([h (hasheq)]) ([s (succs i)] [(k w) (in-hash (vector-ref demand-in s))])
        (hash-set h k (max w (hash-ref h k 0)))))
    ;; does a demand of w bits reach past the write? ('upper keeps bits 0-127: any demand does)
    (define (passes? b w) (if (memq b '(high upper)) (> w 0) (> w b)))
    (let loop ()
      (define changed #f)
      (for ([i (in-range (sub1 n) -1 -1)])
        (define out (demand-out i))
        (define through
          (for/fold ([h out]) ([d (vector-ref defs i)] #:when (hash-ref h d #f))
            (define p (assq d (vector-ref narrow i)))
            (cond [(not (and p (passes? (cdr p) (hash-ref h d)))) (hash-remove h d)]
                  [(eq? (cdr p) 'upper) (hash-set h d (min 128 (hash-ref h d)))]   ; the upper part is new
                  [else h])))
        (define in
          (for/fold ([h through]) ([r (vector-ref reads i)] #:when (memq (car r) tracked))
            (hash-set h (car r) (max (cdr r) (hash-ref h (car r) 0)))))
        (unless (equal? in (vector-ref demand-in i)) (set! changed #t) (vector-set! demand-in i in)))
      (when changed (loop)))
    (for ([i n])
      (define k (vector-ref narrow i))
      (when (pair? k)
        (define out (demand-out i))
        (vector-set! uses i
                     (remove-duplicates
                      (append (vector-ref uses i)
                              (for/list ([p k] #:when (passes? (cdr p) (hash-ref out (car p) 0))) (car p))))))))
  (values uses defs copies narrow))
;; what the caller reads at a ret: each result through the view the signature declares. A result
;; that could not stay in its result register (moved: allocate-fn copies it there before every
;; ret) is read there as that register; the virtual register itself is last read by that copy,
;; so it can be spilled like any other value.
(define (exit-reads outs inouts [moved '()])
  (append
   (for/list ([o outs] [loc (cdr (current-signature))] #:when (operand-key o))
     (cons (match o
             [(list* 'vreg _ name _) (if (memq name moved) loc (operand-key o))]
             [_ (operand-key o)])
           (result-bits o)))
   (for/list ([o inouts] #:when (operand-key o)) (cons (operand-key o) (result-bits o)))
   ;; A function without out: may still hand a result to its caller in a register it writes
   ;; itself (mov rax, q.v ... ret). Nothing says whether such a write is a result or scratch,
   ;; so the ABI result registers the body writes count as read at ret: the value stays put,
   ;; at the price of the register when it was scratch.
   (if (null? outs) (for/list ([k (current-raw-results)]) (cons k 64)) '())))
;; distinct virtual register names of a body
(define (body-vreg-names body)
  (define seen (make-hasheq))
  (for ([x body] #:when (instr? x))
    (let walk ([ops (instr-ops x)])
      (for ([u ops])
        (match u
          [(list* 'vreg _ name _ rest)
           (hash-set! seen name #t)
           (for ([d (if (pair? rest) (car rest) '())]) (match d [(list 'mask r) (walk (list r))] [_ (void)]))]
          [(list 'reg _ decor) (for ([d decor]) (match d [(list 'mask r) (walk (list r))] [_ (void)]))]
          [(list 'mem base index _ _ _ _ decor)
           (walk (filter values (list base index)))
           (for ([d decor]) (match d [(list 'mask r) (walk (list r))] [_ (void)]))]
          [_ (void)]))))
  (hash-keys seen))

;; ---------------------------------------------------------------- liveness
;; .call NAME(a, b, ...): materialise the arguments in the SysV registers right before the call
;; (a register argument is moved, a memory operand's address is taken with lea); the call
;; instruction itself keeps only the label so the emitter prints `call NAME@PLT`.
(define (expand-calls body)
  (append*
   (for/list ([x body])
     (cond
       ;; .call NAME(args) only; a `call NAME` the body writes itself stays as written
       [(and (instr? x) (eq? (instr-mnemonic x) 'call) (pair? (instr-ops x)) (eq? (car (car (instr-ops x))) 'label)
             (regexp-match? #rx"^[.]call" (instr-text x)))
        (define args (cdr (instr-ops x)))
        (when (> (length args) (length (abi-int-args (current-abi))))
          (raise-alloc-error 'call-arguments (instr-line x) (instr-text x) "line ~a: ~a: .call takes at most ~a register arguments"
                             (instr-line x) (instr-text x) (length (abi-int-args (current-abi)))))
        (define tmps (for/list ([a args] [i (in-naturals)]) (list 'vreg 'gpr (string->symbol (format "~~ca~a_~a" (instr-line x) i)) 'q)))
        (append
         ;; every argument into a temporary first, so an argument that reads an ABI register
         ;; (an incoming parameter) is not clobbered by an earlier move
         (for/list ([a args] [t tmps])
           (if (and (pair? a) (eq? (car a) 'mem))
               (instr 'lea (list t (list 'mem (list-ref a 1) (list-ref a 2) (list-ref a 3) (list-ref a 4) (list-ref a 5) #f '())) "call argument" (instr-line x))
               (instr 'mov (list t a) "call argument" (instr-line x))))
         (for/list ([t tmps] [r (abi-int-args (current-abi))])
           (instr 'mov (list (list 'reg r) t) "call argument" (instr-line x)))
         (list (instr 'call (list (car (instr-ops x))) (format "call ~a" (length args)) (instr-line x))))]
       [else (list x)]))))

;; ---------------------------------------------------------------- value-independent instructions
;; Instructions the table records as reading a register although their result does not depend on
;; the value read: both sources the same register (sbb r, r is -CF; pcmpeqd x, x is all ones;
;; kxorw k, s, s and psubd x, x are zero; pandn x, x is zero), or an immediate that fixes the
;; result (vpternlogd with 0 or 255, vcmpps with an always-true or always-false predicate,
;; and r, 0, or r, -1). xor, sub, pxor and the other zeroing idioms are handled in
;; instr-uses/defs. Not listed: anything with a write mask (a merging mask reads the destination),
;; the scalar vcmpss/vcmpsd (the upper elements come from the first source), cmpps/cmppd with
;; predicate 0 (a NaN is not equal to itself), shifts by the operand width, imul r, s, 0.
;; -> keys of the registers whose value does not matter
(define same-register-idioms
  '(sbb pcmpeqb pcmpeqw pcmpeqd pcmpeqq pcmpgtb pcmpgtw pcmpgtd pcmpgtq
    psubb psubw psubd psubq psubsb psubsw psubusb psubusw pandn andnps andnpd))
(define same-sources-idioms
  '(vpcmpeqb vpcmpeqw vpcmpeqd vpcmpeqq vpcmpgtb vpcmpgtw vpcmpgtd vpcmpgtq
    vpsubb vpsubw vpsubd vpsubq vpsubsb vpsubsw vpsubusb vpsubusw
    vpandn vpandnd vpandnq vandnps vandnpd
    kxnorb kxnorw kxnord kxnorq kxorb kxorw kxord kxorq kandnb kandnw kandnd kandnq andn))
(define (value-independent-keys x)
  (define mn (instr-mnemonic x))
  (define ops (instr-ops x))
  (define (reg-op? o) (and (pair? o) (memq (car o) '(reg vreg)) #t))
  (define (masked-op? o)
    (match o
      [(list 'mem _ _ _ _ _ _ decor) (and (assq 'mask decor) #t)]
      [_ (and (reg-op? o) (decorated? o))]))
  (define (imm-of o) (match o [(list 'imm v) v] [_ #f]))
  (define (keys os) (remove-duplicates (filter values (map operand-key (filter reg-op? os)))))
  (cond
    [(ormap masked-op? ops) '()]
    [(and (memq mn same-register-idioms) (= 2 (length ops)) (andmap reg-op? ops)
          (operand-key (car ops)) (equal? (car ops) (cadr ops)))
     (keys (list (car ops)))]
    [(and (memq mn same-sources-idioms) (= 3 (length ops)) (andmap reg-op? ops)
          (operand-key (cadr ops)) (equal? (cadr ops) (caddr ops)))
     (keys (list (cadr ops)))]
    [(and (memq mn '(vpternlogd vpternlogq)) (= 4 (length ops)) (memv (imm-of (cadddr ops)) '(0 255)))
     (keys (take ops 3))]
    [(and (memq mn '(vcmpps vcmppd)) (= 4 (length ops)) (memv (imm-of (cadddr ops)) '(#x0B #x0F #x1B #x1F)))
     (keys (list (cadr ops) (caddr ops)))]
    [(and (memq mn '(and or)) (= 2 (length ops)) (reg-op? (car ops))
          (eqv? (imm-of (cadr ops)) (if (eq? mn 'and) 0 -1)))
     (keys (list (car ops)))]
    [else '()]))
;; (line . mnemonic) of the instructions where such a register is a physical register nothing
;; has written (analyse-body): there, and only there, instr-uses/defs leaves the read out, so
;; the register is not live from the function entry. Elsewhere the read stays as the table has
;; it, which costs nothing but a longer live range.
(define current-idiom-sites (make-parameter '()))

;; ---------------------------------------------------------------- what a body reads that nothing wrote
;; A forward data-flow over the body: for every register (physical or virtual), which of its
;; parts may still hold what they held at the function entry - bits 0-7, bits 8-15, the rest,
;; and whether some path has not written the register at all. A read then is one of
;;   - of a register no path has left unwritten, or only of parts that were written: fine;
;;   - of a register some path has not written at all (the entry value). What that is depends
;;     on the calling convention: an argument (suspicious when the signature does not name it),
;;     a callee-saved register (the caller's value: legal, and suspicious), any other physical
;;     register (nothing: an error), a virtual register (nothing either, in whatever register
;;     it gets: suspicious);
;;   - of more than the 8 or 16 bits that were written (mov al, 1; add rax, 1): suspicious.
;; ret and a call read registers on the caller's or the callee's behalf and push saves
;; whatever a register holds: none of them counts as a read here, except that ret reads the
;; virtual registers the signature declares as results.
;; The same pass records code no path reaches, a direction flag left set at a call or ret, and
;; for a function without out: a result register it writes by name and leaves unread.
;; -> the idiom sites (see current-idiom-sites); raises on an error, notes the suspicious
(define (analyse-body body f)
  (define n (vector-length body))
  (define abi (current-abi))
  (define succs (body-succs body))
  ;; (128: the low half or quarter of a vector register, read or written by a non-VEX write)
  ;; (upper: what vzeroupper writes; 14 = those parts, and the mark that the rest is untouched)
  (define (chunks bits) (case bits [(8) 1] [(16) 3] [(high) 2] [(128) 1] [(upper) 14] [else 7]))
  (define (real? x) (and (instr? x) (not (eq? (instr-mnemonic x) '.directive))))
  (define uses (make-vector n '()))     ; keys, as instr-uses/defs has them
  (define reads (make-vector n '()))    ; (key . parts) of the reads that count here
  (define defs (make-vector n '()))     ; (key . parts), parts 7 for a write of the whole register
  (define idioms (make-vector n '()))
  (define result-keys   ; virtual registers a ret reads
    (for/list ([o (fn-outs f)] #:when (match o [(list* 'vreg _) #t] [_ #f]))
      (cons (operand-key o) (chunks (result-bits o)))))
  (for ([x (in-vector body)] [i (in-naturals)] #:when (real? x))
    (define mn (instr-mnemonic x))
    (define-values (u d c r nw) (instr-uses/defs x))
    (define vi (value-independent-keys x))
    (vector-set! uses i u)
    (vector-set! idioms i vi)
    (vector-set! defs i (for/list ([k d]) (cons k (cond [(assq k nw) => (lambda (p) (chunks (cdr p)))] [else 7]))))
    (vector-set! reads i
                 (cond
                   [(memq mn '(call push)) '()]
                   [(eq? mn 'ret) result-keys]
                   [else
                    (for/list ([p r] #:unless (memq (car p) vi))
                      (define direct (filter (lambda (o) (and (pair? o) (memq (car o) '(reg vreg)) (eq? (operand-key o) (car p))))
                                             (instr-ops x)))
                      (cons (car p)
                            (if (and (eqv? (cdr p) 16) (pair? direct) (andmap high-byte-operand? direct))
                                2
                                (chunks (cdr p)))))])))
  ;; state: key -> parts that may be unwritten (1 2 4) + 8 when some path wrote nothing at all
  (define declared (filter values (map operand-key (append (fn-ins f) (fn-inouts f)))))
  (define entry
    (for*/fold ([h (hasheq)]) ([l (list reads defs (vector-map (lambda (ks) (map list ks)) idioms))]
                               [ps (in-vector l)] [p ps]
                               #:unless (memq (car p) declared))
      (hash-set h (car p) 15)))
  (define state (make-vector n #f))
  (define (transfer i h)
    (for/fold ([h h]) ([p (vector-ref defs i)])
      ;; a write of some parts ends "nothing written at all" (8), except vzeroupper's (parts 14):
      ;; the low half is then still exactly what it was at the entry
      (define old (hash-ref h (car p) 0))
      (define left (if (= (cdr p) 14)
                       (bitwise-and old (bitwise-not 6))
                       (bitwise-and old 7 (bitwise-not (cdr p)))))
      (if (zero? left) (hash-remove h (car p)) (hash-set h (car p) left))))
  (let loop ([work (list (cons 0 entry))])
    (unless (null? work)
      (define i (car (car work))) (define h (cdr (car work)))
      (define old (vector-ref state i))
      (define new (if old (for/fold ([m old]) ([(k v) (in-hash h)]) (hash-set m k (bitwise-ior v (hash-ref m k 0)))) h))
      (cond
        [(and old (equal? old new)) (loop (cdr work))]
        [else
         (vector-set! state i new)
         (define out (transfer i new))
         (loop (append (for/list ([j (succs i)]) (cons j out)) (cdr work)))])))
  ;; the reads, in body order; one record per register and category
  (define seen '())
  (define (once? category k) (and (not (member (cons category k) seen)) (set! seen (cons (cons category k) seen)) #t))
  (define (name k) (if (vreg-key? k) (vreg-key-name k) k))
  (define sites '())
  (for ([x (in-vector body)] [i (in-naturals)] #:when (and (real? x) (vector-ref state i)))
    (define h (vector-ref state i))
    (define line (instr-line x)) (define text (instr-text x))
    (let ([ks (for/list ([k (vector-ref idioms i)]
                         #:when (and (not (vreg-key? k)) (not (zero? (bitwise-and 8 (hash-ref h k 0))))))
                k)])
      (when (pair? ks)
        (set! sites (cons (cons line (instr-mnemonic x)) sites))
        (note-suspicious! 'value-independent-idiom line text
                          "the result does not depend on ~a, which nothing has written; if the register is only being set, write a move or one of the zeroing idioms"
                          (string-join (map symbol->string ks) ", "))))
    (for ([p (vector-ref reads i)])
      (define k (car p))
      (define st (hash-ref h k 0))
      (define whole? (not (zero? (bitwise-and st 8))))
      (define partial? (and (not whole?) (not (zero? (bitwise-and st (cdr p))))))
      (define kind (cond [(vreg-key? k) 'virtual] [else (abi-register-kind abi k)]))
      (when (or whole? partial?)
        (case kind
          [(virtual)
           (cond
             [(eq? (instr-mnemonic x) 'ret)
              (when (once? 'undefined-virtual-read k)
                (note-suspicious! 'undefined-virtual-read line text "the result ~a is not written on some path to this ret" (name k)))]
             [whole?
              (when (once? 'undefined-virtual-read k)
                (note-suspicious! 'undefined-virtual-read line text "reads ~a, which nothing has written on some path from the entry" (name k)))]
             [else
              (when (once? 'partial-write-wide-read k)
                (note-suspicious! 'partial-write-wide-read line text "reads more of ~a than was written to it (the low 8 or 16 bits, or the low 128 bits of a vector register by an instruction without a VEX prefix); the other bits are undefined" (name k)))])]
          [(argument)
           (when (once? 'undeclared-argument-read k)
             (note-suspicious! 'undeclared-argument-read line text "reads ~a~a, an argument register the signature does not name" k
                               (if whole? "" " (the bits the body has not written)")))]
          [(callee-saved)
           (when (once? 'callee-saved-entry-read k)
             (note-suspicious! 'callee-saved-entry-read line text "reads the value the caller left in ~a~a" k
                               (if whole? "" " (the bits the body has not written)")))]
          [else
           (cond
             [whole?
              ;; The message is the same for every register. What the convention passes in
              ;; this one goes along as a note, and only when the body writes the register
              ;; nowhere: the read can then only be meant for what the caller put there.
              (raise-alloc-error/note
               (cond [(for/or ([ds (in-vector defs)]) (assq k ds)) #f]
                     [(eq? k (abi-static-chain abi))
                      (format "if the value ~a has at the entry is meant: in this calling convention that is the static chain pointer, which is not supported" k)]
                     [(eq? k (abi-variadic-count abi))
                      (format "if the value ~a has at the entry is meant: in this calling convention that is the vector-argument count of a variadic function, which is not supported" k)]
                     [else #f])
               'undefined-register-read line text
               "line ~a: ~a: reads ~a, which nothing has written on some path from the entry and which is not an argument register"
               line text k)]
             [(once? 'partial-write-wide-read k)
              (note-suspicious! 'partial-write-wide-read line text "reads more of ~a than was written to it (the low 8 or 16 bits, or the low 128 bits of a vector register by an instruction without a VEX prefix); the other bits are undefined" k)])]))))
  ;; non-VEX vector instructions in a function that also holds ymm/zmm values: every switch
  ;; between the two costs a state transition on many processors, and each non-VEX write keeps
  ;; the upper bits of its register alive
  (when (for/or ([x (in-vector body)]) (and (real? x) (for/or ([o (instr-ops x)]) (and (vector-operand? o) (> (operand-width o) 128)))))
    (define first-legacy
      (for/first ([x (in-vector body)]
                  #:when (and (real? x) (not (memq (instr-mnemonic x) '(call ret))) (not (memq (instr-mnemonic x) jumps))
                              (ormap vector-operand? (instr-ops x))
                              (let ([form (match-form (instr-mnemonic x) (instr-ops x))])
                                (and form (eq? (form-encoding form) 'legacy)))))
        x))
    (when first-legacy
      (note-suspicious! 'sse-avx-mix (instr-line first-legacy) (instr-text first-legacy)
                        "an instruction without a VEX prefix in a function that uses ymm or zmm registers; write the VEX form (v...)")))
  ;; code no path reaches (ud2 and its relatives do not continue)
  (let ()
    (define reached (make-vector n #f))
    (let loop ([work (list 0)])
      (unless (null? work)
        (define i (car work))
        (cond
          [(vector-ref reached i) (loop (cdr work))]
          [else
           (vector-set! reached i #t)
           (define x (vector-ref body i))
           (loop (append (if (and (instr? x) (memq (instr-mnemonic x) '(ud2 ud0 ud1 udb))) '() (succs i)) (cdr work)))])))
    (for/fold ([in-run? #f]) ([x (in-vector body)] [i (in-naturals)])
      (cond
        [(vector-ref reached i) #f]
        [(and (real? x) (not in-run?))
         (note-suspicious! 'unreachable-code (instr-line x) (instr-text x) "no path from the function entry reaches this instruction")
         #t]
        [else in-run?])))
  ;; the direction flag: the calling convention has it clear at every call and return
  (when (for/or ([x (in-vector body)]) (and (instr? x) (eq? (instr-mnemonic x) 'std)))
    (define df (make-vector n #f))   ; #f unreached, 'clear, 'set (set on some path)
    (let loop ([work (list (cons 0 'clear))])
      (unless (null? work)
        (define i (car (car work))) (define v (cdr (car work)))
        (define old (vector-ref df i))
        (cond
          [(or (eq? old 'set) (eq? old v)) (loop (cdr work))]
          [else
           (vector-set! df i v)
           (define x (vector-ref body i))
           (define out (cond [(not (instr? x)) v]
                             [(eq? (instr-mnemonic x) 'std) 'set]
                             [(memq (instr-mnemonic x) '(cld popfq)) 'clear]
                             [else v]))
           (loop (append (for/list ([j (succs i)]) (cons j out)) (cdr work)))])))
    (for ([x (in-vector body)] [i (in-naturals)]
          #:when (and (instr? x) (memq (instr-mnemonic x) '(call ret)) (eq? (vector-ref df i) 'set)))
      (note-suspicious! 'direction-flag-set (instr-line x) (instr-text x) "the direction flag may still be set here (std without cld on some path)")))
  ;; a function without out: that writes another result register by name and leaves the value
  ;; there: perhaps a result the signature should declare
  (when (null? (fn-outs f))
    (for ([reg (append (abi-int-rets abi) (abi-vec-rets abi))]
          #:unless (memq reg (abi-raw-result-registers abi)))
      (define (names-as-destination? x)
        (define form (match-form (instr-mnemonic x) (instr-ops x)))
        (and form
             (for/or ([op (form-explicit-operands form)] [o (instr-ops x)])
               (and (memq (list-ref op 2) '(w cw rw crw rcw))
                    (pair? o) (eq? (car o) 'reg) (eq? (operand-key o) reg)))))
      (define writers
        (for/list ([x (in-vector body)] [i (in-naturals)]
                   #:when (and (real? x) (not (memq (instr-mnemonic x) '(call ret)))
                               (not (memq (instr-mnemonic x) jumps))
                               (assq reg (vector-ref defs i))
                               (names-as-destination? x)))
          i))
      (when (pair? writers)
        ;; unread-in[i]: the value reg holds on entry to i reaches some ret without being read
        (define unread (make-vector n #f))
        (define (out-of i) (for/or ([j (succs i)]) (vector-ref unread j)))
        (let loop ()
          (define changed #f)
          (for ([i (in-range (sub1 n) -1 -1)])
            (define x (vector-ref body i))
            (define v (cond [(not (instr? x)) (out-of i)]
                            [(eq? (instr-mnemonic x) 'ret) #t]
                            [(memq reg (vector-ref uses i)) #f]
                            [(assq reg (vector-ref defs i)) #f]
                            [else (out-of i)]))
            (unless (eq? (and v #t) (vector-ref unread i)) (set! changed #t) (vector-set! unread i (and v #t))))
          (when changed (loop)))
        (for ([i writers] #:when (out-of i))
          (define x (vector-ref body i))
          (note-suspicious! 'undeclared-result-write (instr-line x) (instr-text x)
                            "writes ~a, which is still there unread at a ret; if it is a result, declare it with out:" reg)))))
  (remove-duplicates sites))

;; ---------------------------------------------------------------- the signature
;; Where the calling convention puts the registers of a signature: arguments (in: then inout:)
;; by abi-signature-locations (a register, or (stack OFFSET)), results (out:) each in the next
;; result register of their class. -> (in-locs . out-locs), parallel to (append ins inouts) and
;; outs.
(define (signature-locations f)
  (define abi (current-abi))
  (define (cls r)
    (match r
      [(list* 'vreg c _) (vreg-class c)]
      [(list* 'reg n _) (case (car (reg-name-info n)) [(gpr) 'gpr] [(xmm ymm zmm) 'vec] [else 'k])]))
  (define (class-of r what)
    (define c (cls r))
    (unless (memq c '(gpr vec))
      (raise-alloc-error 'signature #f #f "~a: a mask register cannot be ~a" (fn-name f) what))
    ;; a signature declares integer and vector values; where the convention's vector registers
    ;; carry scalar floating-point values only, a vector value has no register to be in
    (when (and (eq? c 'vec) (eq? (abi-vec-values abi) 'scalar))
      (raise-alloc-error 'signature #f #f "~a: a vector register cannot be ~a in the calling convention ~a: its vector registers carry float and double values only, and a vector value is passed by reference (declare the pointer, a general-purpose register)"
                         (fn-name f) (case what [(argument) "an argument"] [(result) "a result"] [else what]) (abi-name abi)))
    c)
  (define (assign regs ints vecs what)
    (let loop ([regs regs] [ints ints] [vecs vecs])
      (cond
        [(null? regs) '()]
        [else
         (define c (class-of (car regs) what))
         (define from (case c [(gpr) ints] [(vec) vecs]))
         (when (null? from)
           (raise-alloc-error 'signature #f #f "~a: more than ~a ~a ~a" (fn-name f)
                  (length (case c [(gpr) (abi-int-rets abi)] [else (abi-vec-rets abi)]))
                  (if (eq? c 'gpr) "register" "vector register")
                  "results"))
         (cons (car from)
               (if (eq? c 'gpr) (loop (cdr regs) (cdr ints) vecs) (loop (cdr regs) ints (cdr vecs))))])))
  ;; What the caller reads after the return - every out: and every inout: - is checked here
  ;; and nowhere else: a value wider than xmm would not survive the vzeroupper the emitter
  ;; puts before ret. An in: of any width is fine, nobody reads it afterwards.
  (for ([o (append (fn-outs f) (fn-inouts f))])
    (define wide?
      (match o
        [(list* 'vreg c _ view _) (and (or (memq c '(ymm zmm)) (memq view '(ymm zmm))) #t)]
        [(list* 'reg n _) (and (memq (car (reg-name-info n)) '(ymm zmm)) #t)]))
    (when wide?
      (raise-alloc-error 'signature #f #f "~a: a vector result wider than xmm is not supported (out: and inout: take xmm views only)" (fn-name f))))
  (define in-locs
    (abi-signature-locations abi (for/list ([r (append (fn-ins f) (fn-inouts f))]) (class-of r 'argument))))
  (for ([l in-locs])
    (match l
      [(list 'unsupported why) (raise-alloc-error 'signature #f #f "~a: ~a is not supported in the calling convention ~a" (fn-name f) why (abi-name abi))]
      [_ (void)]))
  (cons in-locs
        (assign (fn-outs f) (abi-int-rets abi) (abi-vec-rets abi) 'result)))

;; The signature as the allocation proper takes it: every in: and inout: a register that holds
;; its value at the entry. What the convention does differently is written out as moves at the
;; top of the body:
;;   - an argument on the stack: loaded from [rsp + incoming area + OFFSET] (8 bytes; a
;;     virtual register is then a value like any other, defined by the load);
;;   - a physical register named in in: where the convention passes that argument somewhere
;;     else: the argument is a fresh virtual register (precoloured to the convention's
;;     register, or loaded from the stack) and the named register is loaded from it. The
;;     arguments that sit in registers the moves write are copied out first by the usual
;;     means (they stay live across the write: precolor-request).
;; A physical register in inout: or out: has to be the register of the convention: the value
;; is read there by the caller, and nothing says where the body means to leave it.
;; -> (values f* (in-locs . out-locs)); in-locs parallel to (append ins* inouts) of f*.
(define (lower-signature f)
  (define sig (signature-locations f))
  (define ins (fn-ins f)) (define inouts (fn-inouts f))
  (define line (fn-line f))
  (define (phys-base* o) (match o [(list* 'reg n _) (operand-key o)] [_ #f]))
  (for ([o (append (fn-outs f) inouts)] [loc (append (cdr sig) (list-tail (car sig) (length ins)))] [what (append (map (lambda (_) "out:") (fn-outs f)) (map (lambda (_) "inout:") inouts))])
    (match o
      [(list* 'reg n _)
       (unless (eq? (phys-base* o) loc)
         (raise-alloc-error 'signature #f #f "~a: ~a ~a: the calling convention ~a has this ~a in ~a; name that register or a virtual one"
                            (fn-name f) what n (abi-name (current-abi)) (if (equal? what "out:") "result" "argument")
                            (match loc [(list 'stack _) "memory"] [_ loc])))]
      [_
       (when (pair? loc)
         (raise-alloc-error 'signature #f #f "~a: an inout: argument on the stack is not supported (the calling convention ~a passes it in memory)" (fn-name f) (abi-name (current-abi))))]))
  (define vex? (for/or ([x (fn-body f)]) (and (instr? x) (regexp-match? #rx"^v" (symbol->string (instr-mnemonic x))))))
  ;; The move is correct for the convention in use. It is recorded because the same text read
  ;; the other way - the argument is in the named register when the function is entered, as a
  ;; caller that does not follow the convention would have it - needs no move, and which of
  ;; the two the source means is not written in it.
  (define (moved! n i loc)
    (note-suspicious! 'physical-argument-moved line #f
                      "in: ~a is argument ~a, which the calling convention ~a passes ~a: it is moved to ~a at the entry (name a virtual register to let the argument stay where it arrives)"
                      n (add1 i) (abi-name (current-abi))
                      (match loc [(list 'stack off) (format "on the stack (~a bytes above the return address)" off)] [_ (format "in ~a" loc)])
                      n))
  (define-values (ins* in-locs* loads moves)
    (for/fold ([ins* '()] [locs* '()] [loads '()] [moves '()] #:result (values (reverse ins*) (reverse locs*) (reverse loads) (reverse moves)))
              ([o ins] [loc (car sig)] [i (in-naturals)])
      (define (stack-load dst off)
        (instr 'mov (list dst (list 'mem (list 'reg 'rsp) #f 1 off incoming-area 'qword '())) "argument load" line))
      (match o
        [(list* 'reg n _)
         #:when (not (eq? (phys-base* o) loc))
         (define info (reg-name-info n))
         (define tmp-name (string->symbol (format "~~in~a" i)))
         (cond
           [(eq? (car info) 'gpr)
            (define tmp (list 'vreg 'gpr tmp-name 'q))
            (define mv (instr 'mov (list (list 'reg (phys-base* o)) tmp) "argument move" line))
            (moved! n i loc)
            (if (pair? loc)
                (values ins* locs* (cons (stack-load tmp (cadr loc)) loads) (cons mv moves))
                (values (cons tmp ins*) (cons loc locs*) loads (cons mv moves)))]
           [else
            ;; a vector argument is passed as an xmm value; the named register is loaded whole
            ;; at the width it is named with
            (define view (car info))
            (define tmp (list 'vreg view tmp-name view))
            (define mn (cond [(eq? (fn-simd f) 'avx512) 'vmovdqa64] [(or vex? (not (eq? view 'xmm))) 'vmovdqa] [else 'movdqa]))
            (moved! n i loc)
            (values (cons tmp ins*) (cons loc locs*) loads (cons (instr mn (list (list 'reg n) tmp) "argument move" line) moves))])]
        [(list* 'vreg _)
         #:when (pair? loc)
         (match o
           [(list* 'vreg 'gpr name _)
            (values ins* locs* (cons (stack-load (list 'vreg 'gpr name 'q) (cadr loc)) loads) moves)])]
        [_ (values (cons o ins*) (cons loc locs*) loads moves)])))
  (cond
    [(and (null? loads) (null? moves)) (values f sig)]
    [else
     (define g (fn (fn-name f) (fn-export? f) ins* (fn-outs f) inouts (append loads moves (fn-body f)) (fn-save f) (fn-line f)))
     (set-fn-simd! g (fn-simd f))
     (set-fn-frame! g (fn-frame f))
     (values g (cons (append in-locs* (list-tail (car sig) (length ins))) (cdr sig)))]))

(define (allocate-fn f0 abi)
  (define-values (r notes)
    (call-with-diagnostics
     (fn-name f0)
     (lambda ()
       (parameterize ([current-abi abi] [current-checked-instructions (make-hasheq)])
         (define-values (f* signature) (lower-signature f0))
         (parameterize ([current-signature signature])
           (define f f*)
           ;; anything but a diagnosis is a defect of the allocator: say so, and where
           (define r
             (with-handlers ([(lambda (e) (and (exn:fail? e) (not (exn:fail:x86-alloc? e))))
                              (lambda (e)
                                (raise-alloc-error 'internal (fn-line f) #f
                                                   "~a (line ~a): internal error (a defect of the allocator, not a diagnosis of the input): ~a"
                                                   (fn-name f) (fn-line f) (exn-message e)))])
               (allocate-fn/abi f)))
           ;; .save none: the emitter saves nothing, whatever the body or the allocation writes
           (when (eq? (fn-save f) 'none)
             (define seen '())
             (for ([x (fn-body (alloc-result-fn r))] #:when (and (instr? x) (not (eq? (instr-mnemonic x) '.directive))))
               (define-values (u d c rd nw) (instr-uses/defs x))
               (for ([k d] #:when (and (memq k (abi-callee-saved abi)) (not (memq k seen))))
                 (set! seen (cons k seen))
                 (note-suspicious! 'callee-saved-not-restored (instr-line x) (instr-text x)
                                   "writes ~a, a callee-saved register, and .save none keeps the emitter from restoring it" k))))
           r)))))
  (set-alloc-result-diagnostics! r notes)
  r)
(define (allocate-fn/abi f)
  ;; a label is one place
  (let ([dup (check-duplicates (for/list ([x (fn-body f)] #:when (label? x)) (label-name x)))])
    (when dup (raise-alloc-error 'duplicate-label #f #f "~a: label ~a is defined more than once" (fn-name f) dup)))
  ;; a name is one value in one place
  (let ([dup (check-duplicates (filter values (map operand-key (append (fn-ins f) (fn-outs f) (fn-inouts f)))))])
    (when dup
      (raise-alloc-error 'signature #f #f "~a: ~a appears more than once in the signature" (fn-name f)
             (if (vreg-key? dup) (vreg-key-name dup) dup))))
  (define wide?
    (or (eq? (fn-simd f) 'avx512)
        (for/or ([x (fn-body f)] #:when (instr? x))
          (let walk ([ops (instr-ops x)])
            (for/or ([u ops])
              (match u
                [(list* 'vreg cls _ view _) (and (or (memq cls '(ymm zmm)) (memq view '(ymm zmm))) #t)]
                [(list* 'reg r _) (and (memq (reg-name->class r) '(ymm zmm)) #t)]
                [(list 'mem base index _ _ _ _ _) (walk (filter values (list base index)))]
                [_ #f]))))))
  (parameterize ([current-vec-pool (if (eq? (fn-simd f) 'avx512) vec-pool-avx512 vec-pool)]
                 [current-fn-wide? wide?])
    (define user-frame (let ([v (fn-frame f)]) (if (number? v) v 0)))
    (define expanded (expand-calls (fn-body f)))
    (rsp-depths (list->vector expanded) user-frame (fn-name f))   ; refuse what cannot be followed before allocating
    (define raw-results
      (if (pair? (fn-outs f)) '()
          (filter (lambda (k)
                    (for/or ([x expanded] #:when (and (instr? x) (not (eq? (instr-mnemonic x) '.directive))))
                      (define-values (u d c r nw) (instr-uses/defs x))
                      (memq k d)))
                  (abi-raw-result-registers (current-abi)))))
    (parameterize ([current-raw-results raw-results]
                   [current-idiom-sites (analyse-body (list->vector expanded) f)])
    ;; spill loop: each round that fails to colour names one value to move to the frame
    (define body0 (vector->list (rename-webs (list->vector expanded) (fn-ins f) (fn-outs f) (fn-inouts f))))
    ;; Every round takes one value out of play for good: a spill replaces all mentions of one
    ;; virtual register by short-lived temporaries (which are never spilled), a signature
    ;; register is copied out of its ABI register at most once. So the rounds are bounded by
    ;; the number of values the function starts with; passing the bound is a defect of the
    ;; allocator, not a property of the input.
    (define max-rounds (+ (length (body-vreg-names body0))
                          (length (append (fn-ins f) (fn-outs f) (fn-inouts f)))))
    (let loop ([body body0]
               [spilled '()] [bytes 0] [rounds 0] [moved '()])
      (define g (fn (fn-name f) (fn-export? f) (fn-ins f) (fn-outs f) (fn-inouts f) body (fn-save f) (fn-line f)))
      (set-fn-simd! g (fn-simd f))   ; #:auto fields are not constructor arguments
      (set-fn-frame! g (fn-frame f))
      (define r (with-handlers ([spill-request? values] [precolor-request? values]) (allocate-fn* g moved)))
      (cond
        [(alloc-result? r)
         (when (pair? spilled)
           (set-fn-body! (alloc-result-fn r) (rebase-spill-slots (fn-body (alloc-result-fn r)) user-frame (fn-name f))))
         (set-fn-spill! (alloc-result-fn r) bytes)
         (set-alloc-result-spills! r (reverse spilled))
         r]
        [(> rounds max-rounds)
         (raise-alloc-error 'internal #f #f "~a: internal error: allocation did not settle after ~a rounds (~a values)" (fn-name f) rounds max-rounds)]
        [(precolor-request? r)
         ;; the parameter (or result) lives across a redefinition of its ABI register (a .call, an
         ;; explicit use): copy it out at entry (or into the register before every ret) instead
         (define name (precolor-request-name r)) (define phys (precolor-request-phys r))
         ;; the copy: a whole GPR, or a vector register at the view the signature gives it
         (define sig-view
           (for/or ([o (append (fn-ins f) (fn-outs f) (fn-inouts f))])
             (match o [(list* 'vreg _ nm view _) (and (eq? nm name) view)] [_ #f])))
         (define vec? (and (memq sig-view '(xmm ymm zmm)) #t))
         (define vreg-op (if vec? (list 'vreg sig-view name sig-view) (list 'vreg 'gpr name 'q)))
         (define phys-op
           (list 'reg (if vec? (string->symbol (format "~a~a" sig-view (caddr (reg-name-info phys)))) phys)))
         (define copy-mn
           (cond [(not vec?) 'mov]
                 [(eq? (fn-simd f) 'avx512) 'vmovdqa64]
                 [(or (not (eq? sig-view 'xmm))
                      (for/or ([x body]) (and (instr? x) (regexp-match? #rx"^v" (symbol->string (instr-mnemonic x))))))
                  'vmovdqa]
                 [else 'movdqa]))
         (define body*
           (case (precolor-request-kind r)
             [(in) (cons (instr copy-mn (list vreg-op phys-op) "parameter copy" (fn-line f)) body)]
             [else (append*
                    (for/list ([x body])
                      (if (and (instr? x) (eq? (instr-mnemonic x) 'ret))
                          (list (instr copy-mn (list phys-op vreg-op) "result copy" (instr-line x)) x)
                          (list x))))]))
         (loop body* spilled bytes (add1 rounds) (cons name moved))]
        [else
         ;; vector width: the widest view the body gives the value (zmm under .simd avx512 regardless,
         ;; so the slot layout stays 64-byte); VEX moves once any v-prefixed instruction is present
         (define (view-width v) (case v [(xmm) 16] [(ymm) 32] [(zmm) 64] [else 0]))
         (define width
           (if (eq? (fn-simd f) 'avx512) 64
               (max 16 (for*/fold ([w 0]) ([x body] #:when (instr? x) [o (instr-ops x)])
                         (match o [(list* 'vreg _ nm v _) (if (eq? nm (spill-request-name r)) (max w (view-width v)) w)] [_ w])))))
         (define vex? (for/or ([x body]) (and (instr? x) (regexp-match? #rx"^v" (symbol->string (instr-mnemonic x))))))
         (define size (case (spill-request-cls r) [(gpr) 8] [(k) 8] [else width]))
         (define off (* size (quotient (+ bytes size -1) size)))   ; align the slot to its size
         (loop (spill-vreg body (spill-request-name r) (spill-request-cls r) off
                           (exit-reads (fn-outs f) (fn-inouts f) moved) width vex?
                           (and (eq? (spill-request-cls r) 'k) (mask-spill-move body (spill-request-name r) (fn-name f))))
               (cons (cons (spill-request-name r) off) spilled) (+ off size) (add1 rounds) moved)])))))

;; ---------------------------------------------------------------- spill rewriting
;; Every instruction that mentions `name` gets a fresh temporary for it: a load from the slot
;; before (when it reads), a store after (when it writes). Loads and stores are plain moves,
;; which leave the flags alone, so adc/adox chains survive. A 16- or 8-bit write is preceded by a
;; load whether or not the bits it keeps are read later: the store after it writes the whole
;; temporary back, and without the load that store would read bits of the temporary nothing
;; defined (correct when they are not needed, but the temporary would count as live from the
;; function entry in the next round).
;; How a spilled mask value is moved to and from its slot. kmovq moves all 64 bits and exists
;; only with AVX512BW; kmovw is AVX512F and moves 16, clearing the rest. A function that uses
;; an AVX512BW form runs only where kmovq exists. In one that does not, kmovw is right when
;; every instruction that writes the value leaves bits 16 and up clear (form-writes-short-mask?);
;; when that cannot be told the value is not spilled with either.
(define (mask-spill-move body name fname)
  (define key (vreg-key name))
  (define sites
    (for/list ([x body]
               #:when (and (instr? x) (not (eq? (instr-mnemonic x) '.directive))
                           (not (and (eq? (instr-mnemonic x) 'call) (pair? (instr-ops x)) (eq? (car (car (instr-ops x))) 'label)))))
      (cons x (match-form (instr-mnemonic x) (instr-ops x)))))
  (cond
    [(for/or ([s sites]) (and (cdr s) (form-needs-avx512bw? (cdr s)))) 'kmovq]
    [(for/first ([s sites]
                 #:when (let-values ([(u d c r nw) (instr-uses/defs (car s))]) (memq key d))
                 #:unless (and (cdr s) (form-writes-short-mask? (cdr s))))
       (car s))
     => (lambda (x)
          (raise-alloc-error 'mask-spill (instr-line x) (instr-text x)
                             "line ~a: ~a: ~a: the mask ~a has to be kept in memory, and how many of its bits are in use cannot be told: the function uses no AVX512BW instruction (kmovq is one) and this instruction may write more than the 16 bits kmovw moves"
                             (instr-line x) fname (instr-text x) name))]
    [else 'kmovw]))
(define (spill-vreg body name cls off exit-reads [width 64] [vex? #t] [mask-move 'kmovq])
  (define mask-size (if (eq? mask-move 'kmovw) 'word 'qword))
  (define key (vreg-key name))
  (define counter 0)
  (define (mentions? u)
    (match u
      [(list 'vreg _ n _ decor) (or (eq? n name) (ormap mentions? (map cadr (filter (lambda (d) (eq? (car d) 'mask)) decor))))]
      [(list* 'vreg _ n _) (eq? n name)]
      [(list 'mem base index _ _ _ _ decor) (or (and base (mentions? base)) (and index (mentions? index)) (ormap mentions? (map cadr (filter (lambda (d) (eq? (car d) 'mask)) decor))))]
      [(list 'reg _ decor) (ormap mentions? (map cadr (filter (lambda (d) (eq? (car d) 'mask)) decor)))]
      [_ #f]))
  (define (rename u tmp)
    (match u
      [(list 'vreg c n v) (if (eq? n name) (list 'vreg c tmp v) u)]
      [(list 'vreg c n v d) (list 'vreg c (if (eq? n name) tmp n) v (map (lambda (x) (rename-decor x tmp)) d))]
      [(list 'reg n d) (list 'reg n (map (lambda (x) (rename-decor x tmp)) d))]
      [(list 'mem base index scale disp sym size decor)
       (list 'mem (and base (rename base tmp)) (and index (rename index tmp)) scale disp sym size (map (lambda (x) (rename-decor x tmp)) decor))]
      [_ u]))
  (define (rename-decor d tmp) (match d [(list 'mask r) (list 'mask (rename r tmp))] [_ d]))
  (define slot (lambda (size) (list 'mem (list 'reg 'rsp) #f 1 off spill-area size '())))
  ;; a vector value is moved at the widest view the function gives it: 16 bytes with movdqu (vmovdqu
  ;; once the function is VEX/EVEX code), 32 with vmovdqu ymm, 64 with vmovdqu64 zmm
  (define-values (vmn vview vsize)
    (case width
      [(16) (values (if vex? 'vmovdqu 'movdqu) 'xmm 'xmmword)]
      [(32) (values 'vmovdqu 'ymm 'ymmword)]
      [else (values 'vmovdqu64 'zmm 'zmmword)]))
  (define (load-instr tmp line)
    (case cls
      [(gpr) (instr 'mov (list (list 'vreg 'gpr tmp 'q) (slot 'qword)) "spill load" line)]
      [(k) (instr mask-move (list (list 'vreg 'k tmp 'k) (slot mask-size)) "spill load" line)]
      [else (instr vmn (list (list 'vreg vview tmp vview) (slot vsize)) "spill load" line)]))
  (define (store-instr tmp line)
    (case cls
      [(gpr) (instr 'mov (list (slot 'qword) (list 'vreg 'gpr tmp 'q)) "spill store" line)]
      [(k) (instr mask-move (list (slot mask-size) (list 'vreg 'k tmp 'k)) "spill store" line)]
      [else (instr vmn (list (slot vsize) (list 'vreg vview tmp vview)) "spill store" line)]))
  (define-values (uses-at defs-at copies-at narrow-at) (body-uses/defs (list->vector body) exit-reads))
  (append*
   (for/list ([x body] [i (in-naturals)])
     (cond
       [(and (instr? x) (not (eq? (instr-mnemonic x) '.directive)) (ormap mentions? (instr-ops x)))
        (define uses (vector-ref uses-at i)) (define defs (vector-ref defs-at i))
        (set! counter (add1 counter))
        (define tmp (string->symbol (format "~a~~sp~a" name counter)))
        (define y (instr (instr-mnemonic x) (map (lambda (u) (rename u tmp)) (instr-ops x)) (instr-text x) (instr-line x)))
        (append (if (or (memq key uses) (assq key (vector-ref narrow-at i))) (list (load-instr tmp (instr-line x))) '())
                (list y)
                (if (memq key defs) (list (store-instr tmp (instr-line x))) '()))]
       [else (list x)]))))
;; ---------------------------------------------------------------- rsp displacement
;; Spill slots are addressed from rsp. A body that moves rsp itself (push, pop, sub/add rsp)
;; shifts every slot by the same amount, so each instruction needs to know how far rsp is below
;; the value the prologue left: a forward data-flow over the control-flow graph, entry at 0.
;;   push / pop of a 64-bit operand, pushfq / popfq     +8 / -8
;;   sub / add rsp, constant; lea rsp, [rsp + constant]
;;   call                                               0 net; the depth must be a multiple of
;;                                                      16, the emitter aligned rsp for depth 0
;; Everything else that writes rsp, or pushes or pops in a way not listed (enter, leave, 16-bit
;; push, mov rsp, ...), is an error, and so are: paths that meet with different depths (a loop
;; whose body does not restore rsp is one), a ret with a depth other than 0, rsp above its
;; entry value, and a body operand that names rsp while the depth is not 0 - whether [rsp + 8]
;; then means the pushed data or the .frame slot it named before the push is not defined.
;; -> vector: depth in bytes at the entry of each body element, #f where unreachable
(define (rsp-depths body [frame 0] [name 'function])
  (define n (vector-length body))
  (when (zero? n) (raise-alloc-error 'falls-off-end #f #f "~a: the body is empty: control falls into whatever follows" name))
  (define succs (body-succs body))
  (define depth (make-vector n #f))
  (define (refuse x category fmt . args)
    (raise-alloc-error category (instr-line x) (instr-text x) "line ~a: ~a: ~a" (instr-line x) (instr-text x) (apply format fmt args)))
  (define (rsp-name? r) (eq? (gpr-base-name r) 'rsp))
  (define (rsp? u) (match u [(list* 'reg r _) (eq? r 'rsp)] [_ #f]))
  (define (user-rsp? u)   ; names rsp, other than as the base of an allocator slot
    (match u
      [(list* 'reg r _) (rsp-name? r)]
      [(list 'mem base index _ _ sym _ _)
       (and (not (frame-area? sym)) (or (and base (user-rsp? base)) (and index (user-rsp? index))))]
      [_ #f]))
  (define (qword-operand? u)
    (match u
      [(list* 'reg r _) (let ([i (reg-name-info r)]) (and i (eq? (car i) 'gpr) (eqv? (cadr i) 64)))]
      [(list* 'vreg 'gpr _ view _) (eq? view 'q)]
      [(list 'imm _) #t]
      [(list 'mem _ _ _ _ _ size _) (and (memq size '(#f qword)) #t)]
      [_ #f]))
  (define (writes-stack? mn ops)
    (define f (match-form mn ops))   ; no form: reported by the allocation proper
    (and f
         (with-handlers ([exn:fail? (lambda (e) #f)])
           (define-values (u d fr fw kp) (instr-use-def* f ops))
           (or (for/or ([o d]) (match o [(list* 'reg r _) (rsp-name? r)] [_ #f]))
               (for/or ([o (append u d)]) (match o [(list* 'reg r _) (and (memq r '(stackpush stackpop)) #t)] [_ #f]))))))
  ;; At depth 0, [rsp + constant] is the .frame area and nothing else: the allocator's own
  ;; slots lie right above it, the saved registers and the caller's frame above those. An
  ;; access has to fit into the N bytes of .frame N; one whose extent is unknown (an index
  ;; register, a symbolic displacement, a size that cannot be told) is refused. Taking the
  ;; address (lea, a memory argument of .call, mov r, rsp) is allowed up to the end of the area;
  ;; what is then done through the pointer is not checked.
  (define (frame-access! x)
    (define ops (instr-ops x))
    (define form (delay (match-form (instr-mnemonic x) ops)))
    (for ([u ops] [i (in-naturals)])
      (match u
        [(list 'mem base index _ disp sym _ _)
         #:when (and (not (frame-area? sym)) (or (and base (user-rsp? base)) (and index (user-rsp? index))))
         (unless (and (rsp? base) (not index) (not sym) (exact-integer? disp))
           (refuse x 'frame-access "an rsp-relative access must be [rsp + constant] inside the .frame area"))
         (define address-only? (memq (instr-mnemonic x) '(lea)))
         (unless (force form)
           (raise-alloc-error 'no-form (instr-line x) (instr-text x) "line ~a: no form for ~a" (instr-line x) (instr-text x)))
         ;; bt/bts/btr/btc with a register bit offset address memory at any distance from the operand
         (when (and (memq (instr-mnemonic x) '(bt bts btr btc)) (= 2 (length ops))
                    (pair? (cadr ops)) (memq (car (cadr ops)) '(reg vreg)))
           (refuse x 'frame-access "the bit offset is a register, so the access is not confined to the operand; take the address with lea first (what is done through the pointer is not checked)"))
         (define bytes (if address-only? 0 (memory-operand-bytes (instr-mnemonic x) (force form) ops i)))
         (unless bytes
           (refuse x 'frame-access "the size of the rsp-relative access cannot be told: write a size keyword"))
         (unless (and (>= disp 0) (<= (+ disp bytes) frame))
           (refuse x 'frame-access "[rsp + ~a] (~a bytes) is outside the .frame area of ~a bytes" disp bytes frame))]
        [_ (void)])))
  ;; Where the convention has the callee's shadow space, a function that calls keeps it at the
  ;; bottom of its frame and the emitter moves the .frame area up by as much: every
  ;; [rsp + constant] is printed with the larger displacement, and rsp itself is then not the
  ;; address of the .frame area.
  (define frame-moved?
    (and (> (abi-shadow-space (current-abi)) 0)
         (for/or ([x (in-vector body)]) (and (instr? x) (eq? (instr-mnemonic x) 'call)))))
  (define (no-user-rsp! x d)
    (cond
      [(and frame-moved? (not (memq (instr-mnemonic x) '(push pop call ret)))
            (for/or ([u (instr-ops x)] [i (in-naturals)])
              (match u [(list* 'reg r _) (and (rsp-name? r) (not (and (= i 0) (memq (instr-mnemonic x) '(sub add lea)))))] [_ #f])))
       (refuse x 'frame-access "rsp is not the address of the .frame area in a function that calls (the ~a bytes of shadow space of the calling convention lie below the area); take the address with lea r, [rsp]" (abi-shadow-space (current-abi)))]
      [(zero? d) (frame-access! x)]
      [(ormap user-rsp? (instr-ops x))
       (refuse x 'rsp-at-depth "names rsp while rsp is ~a bytes below its value at entry; which stack location that means is not defined" d)]))
  ;; depth after x, entered at depth d
  (define (step x d)
    (define mn (instr-mnemonic x))
    (define ops (instr-ops x))
    (define (not-followed) (refuse x 'rsp-change "changes rsp in a way the allocator does not follow"))
    (define (moved d*)
      (when (< d* 0) (refuse x 'rsp-change "moves rsp above its value at entry"))
      d*)
    (cond
      [(eq? mn '.directive) d]
      [(memq mn '(push pop))
       (unless (and (= 1 (length ops)) (qword-operand? (car ops)))
         (refuse x 'rsp-change "only 64-bit push and pop are supported"))
       (when (and (eq? mn 'pop) (rsp? (car ops))) (not-followed))
       (when (eq? (car (car ops)) 'mem) (no-user-rsp! x (if (eq? mn 'push) d (- d 8))))
       (moved (if (eq? mn 'push) (+ d 8) (- d 8)))]
      [(eq? mn 'pushfq) (+ d 8)]
      [(eq? mn 'popfq) (moved (- d 8))]
      [(and (memq mn '(sub add)) (= 2 (length ops)) (rsp? (car ops)))
       (match (cadr ops)
         [(list 'imm (? exact-integer? k)) (moved (if (eq? mn 'sub) (+ d k) (- d k)))]
         [_ (not-followed)])]
      [(and (eq? mn 'lea) (= 2 (length ops)) (rsp? (car ops)))
       (match (cadr ops)
         [(list 'mem (list* 'reg 'rsp _) #f _ (? exact-integer? k) #f _ _) (moved (- d k))]
         [_ (not-followed)])]
      [(eq? mn 'call)
       (no-user-rsp! x d)
       (unless (zero? (remainder d (abi-stack-align (current-abi))))
         (refuse x 'call-alignment "rsp is ~a bytes below its value at entry at this call; the stack is aligned only for a multiple of ~a" d (abi-stack-align (current-abi))))
       ;; the callee's shadow space is the bottom of this function's frame, which is at rsp
       ;; only at depth 0: below that the callee would write over what the body pushed
       (unless (or (zero? d) (zero? (abi-shadow-space (current-abi))))
         (refuse x 'rsp-at-depth "rsp is ~a bytes below its value at entry at this call, and the ~a bytes of shadow space the calling convention gives the callee are reserved at the entry depth only" d (abi-shadow-space (current-abi))))
       d]
      [(eq? mn 'ret)
       ;; ret N would also pop the caller's stack arguments; the emitter writes a plain ret
       (unless (null? ops) (refuse x 'ret-operand "ret with an operand is not supported"))
       (unless (zero? d) (refuse x 'rsp-unbalanced "rsp is ~a bytes below its value at entry" d))
       d]
      [else
       (when (and (not (memq mn jumps)) (writes-stack? mn ops)) (not-followed))
       (no-user-rsp! x d)
       d]))
  (let loop ([work (if (zero? n) '() (list (cons 0 0)))])
    (unless (null? work)
      (define i (car (car work))) (define d (cdr (car work)))
      (define x (vector-ref body i))
      (define seen (vector-ref depth i))
      (cond
        [seen
         (unless (= seen d)
           (if (instr? x)
               (refuse x 'rsp-unbalanced "rsp is ~a bytes below its value at entry on one path to here and ~a on another" seen d)
               (raise-alloc-error 'rsp-unbalanced (label-line x) (symbol->string (label-name x)) "line ~a: ~a: rsp is ~a bytes below its value at entry on one path to here and ~a on another"
                      (label-line x) (label-name x) seen d)))
         (loop (cdr work))]
        [else
         (vector-set! depth i d)
         ;; the end of the body is reached: control would run into whatever follows the function
         (when (and (= (add1 i) n)
                    (not (and (instr? x) (memq (instr-mnemonic x) '(ret jmp ud2 ud0 ud1 udb)))))
           (if (instr? x)
               (refuse x 'falls-off-end "control runs past the end of the function (no ret, jmp or ud2 at the end of this path)")
               (raise-alloc-error 'falls-off-end (label-line x) (symbol->string (label-name x)) "line ~a: ~a: control runs past the end of the function" (label-line x) (label-name x))))
         (define d* (if (instr? x) (step x d) d))
         (loop (append (for/list ([j (succs i)]) (cons j d*)) (cdr work)))])))
  depth)
;; the allocator's slots follow rsp: [rsp + spill area + off] at depth d is off + d from rsp
(define (rebase-spill-slots body frame name)
  (define depth (rsp-depths (list->vector body) frame name))
  (for/list ([x body] [d (in-vector depth)])
    (cond
      [(and (instr? x) d (not (zero? d)))
       (instr (instr-mnemonic x)
              (for/list ([u (instr-ops x)])
                (match u
                  [(list 'mem base index scale disp (? frame-area? area) size decor)
                   (list 'mem base index scale (+ disp d) area size decor)]
                  [_ u]))
              (instr-text x) (instr-line x))]
      [else x])))

;; ---------------------------------------------------------------- def-use webs
;; A virtual register name reused for unrelated values (a scratch name in two phases of a loop
;; body) would otherwise be one allocation node interfering with the union of both phases' live
;; sets. Reaching definitions split each name into its def-use webs: definitions joined through a
;; shared use, and a read-modify-write instruction joining its own definition with the ones its
;; read sees (a 16- or 8-bit write whose kept bits are read later is one, see body-uses/defs).
;; Every web but the first (the one holding the entry definition of a parameter, or a
;; result's web that reaches ret) gets a fresh name `name~wK`, and the webs are allocated
;; independently. Runs once, before the spill rounds.
(define (rename-webs body ins outs inouts)
  (define n (vector-length body))
  (define succs (body-succs body))
  (define-values (all-uses all-defs all-copies all-narrow) (body-uses/defs body (exit-reads outs inouts)))
  (define uses (for/vector #:length n ([u (in-vector all-uses)]) (filter vreg-key? u)))
  (define defs (for/vector #:length n ([d (in-vector all-defs)]) (filter vreg-key? d)))
  (define in-keys (remove-duplicates (filter values (map operand-key (append ins inouts)))))
  (define out-keys (remove-duplicates (filter values (map operand-key (append outs inouts)))))
  ;; reaching definitions per key as a bit set of definition sites: bit 0 = the entry, bit s+1 = instruction s
  (define (site-bit s) (arithmetic-shift 1 (add1 s)))
  (define (sites-of mask) (for/list ([b (in-range (integer-length mask))] #:when (bitwise-bit-set? mask b)) (sub1 b)))
  (define entry (for/hasheq ([k in-keys]) (values k (site-bit -1))))
  (define (transfer i in) (for/fold ([h in]) ([d (vector-ref defs i)]) (hash-set h d (site-bit i))))
  (define preds (make-vector n '()))
  (for ([i n]) (for ([s (succs i)]) (vector-set! preds s (cons i (vector-ref preds s)))))
  (define rd-in (make-vector n (hasheq)))
  (let loop ()
    (define changed #f)
    (for ([i n])
      (define in
        (for/fold ([h (if (= i 0) entry (hasheq))]) ([p (vector-ref preds i)])
          (for/fold ([h h]) ([(k m) (in-hash (transfer p (vector-ref rd-in p)))])
            (hash-set h k (bitwise-ior m (hash-ref h k 0))))))
      (unless (equal? in (vector-ref rd-in i)) (set! changed #t) (vector-set! rd-in i in)))
    (when changed (loop)))
  (define (reaching i k) (sites-of (hash-ref (vector-ref rd-in i) k 0)))
  ;; union-find over (key . site)
  (define parent (make-hash))
  (define (find x) (define p (hash-ref parent x x)) (if (equal? p x) x (let ([r (find p)]) (hash-set! parent x r) r)))
  (define (union! a b) (define ra (find a)) (define rb (find b)) (unless (equal? ra rb) (hash-set! parent ra rb)))
  (define (join! k sites) (for ([s (cdr sites)]) (union! (cons k (car sites)) (cons k s))))
  (for ([i n])
    (define x (vector-ref body i))
    (define d (vector-ref defs i))
    (for ([k (vector-ref uses i)])
      (define sites (reaching i k))
      (when (pair? sites)
        (join! k sites)
        (when (memq k d) (union! (cons k i) (cons k (car sites)))))) ; read-modify-write: one web
    (when (and (instr? x) (eq? (instr-mnemonic x) 'ret))
      ;; results: everything that reaches any ret is one web (it ends in the ABI register either
      ;; way); an in/out parameter's entry web joins it
      (for ([k out-keys])
        (define sites (reaching i k))
        (when (pair? sites)
          (join! k sites)
          (union! (cons k 'ret) (cons k (car sites)))
          (when (memq k in-keys) (union! (cons k -1) (cons k (car sites))))))))
  ;; naming: the parameter's entry web and the result's ret web keep the plain name, so does the
  ;; first web met of any other name; later webs get name~wK
  (define web-name (make-hash))
  (define counter (make-hasheq))
  (define (name-of k site)
    (define root (find (cons k site)))
    (hash-ref! web-name root
               (lambda ()
                 (define c (hash-ref counter k 0))
                 (hash-set! counter k (add1 c))
                 (if (= c 0) (vreg-key-name k) (string->symbol (format "~a~~w~a" (vreg-key-name k) c))))))
  (for ([k in-keys]) (name-of k -1))
  (for ([k out-keys]) (unless (memq k in-keys) (name-of k 'ret)))
  ;; mask decorators ({k.m}) read their register: rename them as uses wherever they appear
  (define (rename-decors d i) (for/list ([x d]) (match x [(list 'mask r) (list 'mask (rename r i 'use))] [_ x])))
  (define (rename o i mode)   ; mode: 'def = this instruction's definition, 'use = the reaching web
    (match o
      [(list 'vreg cls name view decor)
       (define k (vreg-key name))
       (define site (if (eq? mode 'def) i (let ([s (reaching i k)]) (and (pair? s) (car s)))))
       (list 'vreg cls (if site (name-of k site) name) view (rename-decors decor i))]
      [(list 'vreg cls name view)
       (define k (vreg-key name))
       (define site (if (eq? mode 'def) i (let ([s (reaching i k)]) (and (pair? s) (car s)))))
       (if site (list 'vreg cls (name-of k site) view) o)]
      [(list 'reg n decor) (list 'reg n (rename-decors decor i))]
      [(list 'mem base index a b c d decor)
       (list 'mem (and base (rename base i 'use)) (and index (rename index i 'use)) a b c d (rename-decors decor i))]
      [_ o]))
  (for/vector ([x (in-vector body)] [i (in-naturals)])
    (if (and (instr? x) (not (eq? (instr-mnemonic x) '.directive)))
        (let ([d (vector-ref defs i)])
          (instr (instr-mnemonic x)
                 (for/list ([o (instr-ops x)])
                   (match o
                     [(list* 'vreg cls name rest) (rename o i (if (memq (vreg-key name) d) 'def 'use))]
                     [_ (rename o i 'use)]))
                 (instr-text x) (instr-line x)))
        x)))

(define (allocate-fn* f [moved '()])
  (define body (list->vector (fn-body f)))
  (define n (vector-length body))
  ;; vreg classes + first-appearance order; view consistency
  (define vclass (make-hasheq))
  (define order '())
  ;; widest view each vreg is used through anywhere in the function (operands and signature)
  (define vwidth (make-hasheq))
  (define pvwidth (make-hasheq))   ; the same for physical vector registers, by base name
  (define (note-vreg! cls name line [view #f])
    (define c (vreg-class cls))
    (define k (vreg-key name))
    (when view (hash-set! vwidth k (max (hash-ref vwidth k 0) (view-width view))))
    (define prev (hash-ref vclass k #f))
    (when (and prev (not (eq? prev c)))
      (raise-alloc-error 'register-class line #f "line ~a: virtual register ~a used as both ~a and ~a" line name prev c))
    (unless prev (hash-set! vclass k c) (set! order (cons k order))))
  (for ([x (in-vector body)] #:when (instr? x))
    (let walk ([ops (instr-ops x)])
      (for ([u ops])
        (match u
          [(list* 'vreg cls name view _) (note-vreg! cls name (instr-line x) view)]
          [(list* 'reg n _)
           (define i (reg-name-info n))
           (when (and i (memq (car i) '(xmm ymm zmm)))
             (define b (phys-base n))
             (hash-set! pvwidth b (max (hash-ref pvwidth b 128) (cadr i))))]
          [(list 'mem base index _ _ _ _ _) (walk (filter values (list base index)))]
          [_ (void)])
        ;; a mask register named only as a {k} decorator is a register of the function too
        (walk (for/list ([d (operand-decors u)] #:when (eq? (car d) 'mask)) (cadr d))))))
  (for ([r (append (fn-ins f) (fn-outs f) (fn-inouts f))])
    (match r [(list* 'vreg cls name view _) (note-vreg! cls name (fn-line f) view)] [_ (void)]))
  (set! order (reverse order))
  ;; A copy narrower than a register it touches is not the identity when both sides share one
  ;; physical register: mov eax, eax clears bits 32-63, kmovb k1, k1 clears bits 8-63, the VEX
  ;; vmovdqa xmm0, xmm0 clears bits 128 and up, and after a 16- or 8-bit mov the destination
  ;; keeps its own upper bits, not the source's. Such a copy was coalesced and deleted
  ;; (mov q.b, [p]; mov d.a, d.b; lea r, [t + q.a*4] came out as an lea on the unmasked value).
  ;; Keeping the copy is this test's part; that the destination of a 16- or 8-bit mov still
  ;; holds its old upper bits afterwards (so its earlier value is live across the mov and is the
  ;; same web) is modelled by body-uses/defs, which makes the narrow write a use.
  ;; It counts as a coalescable copy only when it is at least as wide as both registers are
  ;; ever used: a vreg by its widest view in this function; a physical GPR or mask register by
  ;; its whole width (implicit operands such as mulx's rdx, argument registers of a call and
  ;; the caller read it without a view appearing here); a physical vector register by its
  ;; widest view in this function and at least xmm (implicit vector operands are xmm).
  (define (node-width o)
    (match o
      [(list* 'vreg cls name _) (hash-ref vwidth (vreg-key name))]
      [(list* 'reg n _) (case (car (reg-name-info n))
                          [(xmm ymm zmm) (hash-ref pvwidth (phys-base n) 128)]
                          [else 64])]))
  (define (whole-copy? x)
    (define ops (instr-ops x))
    (define w (copy-width (instr-mnemonic x) ops))
    (and (>= w (node-width (car ops))) (>= w (node-width (cadr ops)))))
  ;; precoloring from the signature
  (define precolor (make-hasheq))
  (define (precolor! r phys)
    (match r
      [(list* 'vreg cls name _)
       (define k (vreg-key name))
       (unless (eq? (hash-ref vclass k) (if (memq phys gpr-pool) 'gpr 'vec))   ; signature-locations assigns by class
         (raise-alloc-error 'signature #f #f "signature register ~a cannot take ~a" name phys))
       (hash-set! precolor k phys)]
      [_ (void)]))
  (define (moved? r) (match r [(list* 'vreg _ name _) (memq name moved)] [_ #f]))
  (for ([r (append (fn-ins f) (fn-inouts f))] [p (car (current-signature))]) (unless (moved? r) (precolor! r p)))   ; lower-signature left registers only
  (for ([r (fn-outs f)] [p (cdr (current-signature))]) (unless (moved? r) (precolor! r p)))
  ;; control flow
  (define succs (body-succs body))
  (define exits (exit-reads (fn-outs f) (fn-inouts f) moved))
  (define-values (uses defs copies narrow) (body-uses/defs body exits))
  (for ([i n])
    (define x (vector-ref body i))
    (when (instr? x)
      (vector-set! copies i (and (vector-ref copies i) (whole-copy? x)))
      ;; function exit: outputs are live
      (when (eq? (instr-mnemonic x) 'ret)
        (vector-set! uses i (remove-duplicates (append (vector-ref uses i) (map car exits)))))))
  (define live-in (make-vector n '())) (define live-out (make-vector n '()))
  (define (set-union a b) (remove-duplicates (append a b)))
  (let loop ()
    (define changed #f)
    (for ([i (in-range (sub1 n) -1 -1)])
      (define out (for/fold ([acc '()]) ([s (succs i)]) (set-union acc (vector-ref live-in s))))
      (define in (set-union (vector-ref uses i) (filter (lambda (k) (not (memq k (vector-ref defs i)))) out)))
      (unless (and (= (length out) (length (vector-ref live-out i))) (= (length in) (length (vector-ref live-in i))))
        (set! changed #t))
      (vector-set! live-out i out) (vector-set! live-in i in))
    (when changed (loop)))
  ;; arguments live at entry must be precolored (physical in: regs are physical anyway)
  ;; interference graph
  (define adj (make-hasheq))   ; node -> list of neighbours (no duplicates)
  (define (add-edge! a b)
    (unless (eq? a b)
      (unless (memq b (hash-ref adj a '())) (hash-set! adj a (cons b (hash-ref adj a '()))))
      (unless (memq a (hash-ref adj b '())) (hash-set! adj b (cons a (hash-ref adj b '()))))))
  (define (node-class k) (if (vreg-key? k) (hash-ref vclass k) (cond [(memq k gpr-pool) 'gpr] [(memq k k-pool) 'k] [(eq? k 'k0) 'k] [else 'vec])))
  (define (same-class? a b) (eq? (node-class a) (node-class b)))
  (for ([i n])
    (define x (vector-ref body i))
    (when (instr? x)
      (define src (and (vector-ref copies i) (operand-key (cadr (instr-ops x)))))
      (for ([d (vector-ref defs i)])
        (for ([l (append (vector-ref live-out i) (vector-ref defs i))]
              #:when (and (not (eq? l d)) (same-class? l d) (not (eq? l src))))
          (add-edge! d l)))))
  ;; operands an instruction needs in different registers
  (for ([x (in-vector body)] #:when (instr? x))
    (for ([p (instr-distinct-pairs x)]) (add-edge! (car p) (cdr p))))
  ;; ah ch dh bh have no encoding in an instruction that carries a REX prefix, and r8-r15 in any
  ;; position, or sil dil bpl as a byte operand, need one: a virtual register named next to a
  ;; high-byte register must not get those (64-bit operands are refused after the rewrite)
  (define rex-limited (make-hasheq))   ; vreg key -> (instr . byte operand?), the first that limits it
  (for ([x (in-vector body)] #:when (and (instr? x) (ormap high-byte-operand? (instr-ops x))))
    (let walk ([ops (instr-ops x)] [direct? #t])
      (for ([u ops])
        (match u
          [(list* 'vreg 'gpr name view _)
           (define byte? (and direct? (eq? view 'b)))
           (when (or byte? (not (hash-ref rex-limited (vreg-key name) #f)))
             (hash-set! rex-limited (vreg-key name) (cons x byte?)))
           (for ([p (if byte? (append rex-gprs rex-byte-gprs) rex-gprs)])
             (add-edge! (vreg-key name) p))]
          [(list 'mem base index _ _ _ _ _) (walk (filter values (list base index)) #f)]
          [_ (void)]))))
  ;; xmm16-31 need an EVEX encoding: a virtual register named in an instruction that has none
  ;; for its operands (a non-VEX instruction, or a VEX one without an AVX-512 form under the
  ;; same mnemonic: vpxor, vmovdqu, vaesenc xmm) stays in 0-15. Whether there is one is asked
  ;; of the table with register 31 in place of every virtual vector register.
  (define evex-limited (make-hasheq))   ; vreg key -> the first instruction that limits it
  (when (eq? (current-vec-pool) vec-pool-avx512)
    (define high (filter (lambda (r) (not (memq r vec-pool))) vec-pool-avx512))
    (define (vec-vreg? u) (match u [(list* 'vreg cls _) (and (memq cls '(xmm ymm zmm)) #t)] [_ #f]))
    (define (probe u)
      (match u
        [(list* 'vreg cls name view more) #:when (memq cls '(xmm ymm zmm)) (list* 'reg (string->symbol (format "~a31" view)) more)]
        [(list 'mem base index scale disp sym size decor) (list 'mem base (and index (probe index)) scale disp sym size decor)]
        [_ u]))
    (for ([x (in-vector body)] #:when (and (instr? x) (not (eq? (instr-mnemonic x) '.directive))
                                           (not (memq (instr-mnemonic x) '(call ret))) (not (memq (instr-mnemonic x) jumps))))
      (define vregs
        (for*/list ([o (instr-ops x)]
                    [u (match o [(list 'mem _ index _ _ _ _ _) (if index (list index) '())] [_ (list o)])]
                    #:when (vec-vreg? u))
          (vreg-key (caddr u))))
      (when (pair? vregs)
        (define form (match-form (instr-mnemonic x) (map probe (instr-ops x))))
        (unless (and form (form-evex? form))
          (for ([k vregs])
            (unless (hash-ref evex-limited k #f) (hash-set! evex-limited k x))
            (for ([p high]) (add-edge! k p)))))))
  ;; precolored vregs interfere like their physical register: merge them with it below
  ;; nodes to colour, in first-appearance order
  (define pressure-note
    (lambda (k)
      (define cls (hash-ref vclass k))
      (define worst (for/fold ([best #f]) ([i n])
        (define c (length (filter (lambda (l) (eq? (node-class l) cls)) (vector-ref live-out i))))
        (if (or (not best) (> c (cdr best))) (cons i c) best)))
      (format "~a ~a registers live after line ~a (pool ~a): ~a" (cdr worst) cls
              (let ([x (vector-ref body (car worst))]) (if (instr? x) (instr-line x) (label-line x)))
              (length (pool-of cls))
              (for/list ([l (vector-ref live-out (car worst))] #:when (eq? (node-class l) cls))
                (if (vreg-key? l) (vreg-key-name l) l)))))
  ;; ---- coalescing (union-find over vreg nodes; a vreg may be merged into a physical register)
  (define alias (make-hasheq))
  (define (find k) (let ([a (hash-ref alias k #f)]) (if a (find a) k)))
  (define (neighbours k) (remove-duplicates (map find (hash-ref adj k '()))))
  (define (degree k) (length (filter (lambda (m) (not (eq? m k))) (neighbours k))))
  (define (K k) (length (pool-of (node-class k))))
  (define (fixed? k) (or (not (vreg-key? k)) (hash-ref precolor k #f)))
  (define (fixed-color k) (if (vreg-key? k) (hash-ref precolor k #f) k))
  (define (merge! a b) ; b into a
    (hash-set! alias b a)
    (hash-set! adj a (remove-duplicates (append (hash-ref adj a '()) (hash-ref adj b '())))))
  ;; precolored vregs become their physical register
  (for ([k order] #:when (hash-ref precolor k #f))
    (define p (hash-ref precolor k))
    (when (memq p (neighbours k))
      ;; an in/out parameter would need the copy at entry and the copy back before every ret;
      ;; only one of the two exists, so the caller would get the register unchanged: refuse
      (when (for/or ([o (fn-inouts f)]) (match o [(list* 'vreg _ nm _) (eq? nm (vreg-key-name k))] [_ #f]))
        (raise-alloc-error 'signature #f #f "~a: inout register ~a cannot stay in ~a: the body redefines ~a while ~a is live, or names ~a next to ah ch dh bh; use a separate in: and out: register and copy"
               (fn-name f) (vreg-key-name k) p p (vreg-key-name k) (vreg-key-name k)))
      (raise (precolor-request (vreg-key-name k) (if (for/or ([o (fn-outs f)])   ; by name: out: d.r is a result too
                                                                (match o [(list* 'vreg _ nm _) (eq? nm (vreg-key-name k))] [_ #f]))
                                                              'out 'in) p)))
    (merge! p k))
  (define (significant? k) (>= (degree k) (K k)))
  (define (try-coalesce!)
    (for ([i n])
      (when (vector-ref copies i)
        (define x (vector-ref body i))
        (define a (find (operand-key (car (instr-ops x)))))
        (define b (find (operand-key (cadr (instr-ops x)))))
        (when (and (not (eq? a b)) (same-class? a b) (not (memq b (neighbours a)))
                   (or (vreg-key? a) (vreg-key? b)))
          (define-values (keep drop) (if (vreg-key? b) (values a b) (values b a)))
          (define ok?
            (if (fixed? keep)
                ;; George: every neighbour t of drop is either already a neighbour of keep or insignificant
                (for/and ([t (neighbours drop)] #:unless (eq? t keep))
                  (or (memq t (neighbours keep)) (not (significant? t))))
                ;; Briggs: the merged node has fewer than K significant neighbours
                (< (length (filter significant? (remove-duplicates (append (neighbours keep) (neighbours drop)))))
                   (K keep))))
          (when ok? (merge! keep drop))))))
  (try-coalesce!)
  ;; ---- simplify / select over the remaining vreg representatives
  (define nodes (remove-duplicates (map find (filter (lambda (k) (not (fixed? (find k)))) order))))
  (define removed (make-hasheq))
  (define (live-degree k) (length (filter (lambda (m) (not (hash-ref removed m #f))) (neighbours k))))
  (define stack
    (let loop ([acc '()])
      (define left (filter (lambda (k) (not (hash-ref removed k #f))) nodes))
      (cond
        [(null? left) acc]
        [else
         (define pick (or (for/first ([k left] #:when (< (live-degree k) (K k))) k)
                          ;; optimistic: push the highest-degree node and hope select finds a colour
                          (argmax live-degree left)))
         (hash-set! removed pick #t)
         (loop (cons pick acc))])))
  (define color (make-hasheq))
  (define (color-of k) (or (fixed-color k) (hash-ref color k #f)))
  (for ([k stack])
    (define taken (filter values (map color-of (neighbours k))))
    (define c (for/first ([p (pool-of (node-class k))] #:unless (memq p taken)) p))
    (unless c
      ;; pick the value to spill: among the coalesced classes of k and its neighbours (not
      ;; fixed), the one live across the most instructions per mention. A class stands with a
      ;; member that is not already a spill temporary - its representative when that is one,
      ;; else its first such member (a class led by a temporary can still hold an original
      ;; value coalesced into it); a class of temporaries only has nothing to give.
      (define (spill-temp? m) (regexp-match? #rx"~sp[0-9]+$" (symbol->string m)))
      (define (class-candidate m)
        (and (vreg-key? m) (not (fixed? m))
             (if (spill-temp? m)
                 (for/first ([x order] #:when (and (eq? (find x) m) (not (spill-temp? x)))) x)
                 m)))
      (define cands (filter values (map class-candidate (cons k (neighbours k)))))
      (define (live-count m) (for/sum ([i n]) (if (memq m (vector-ref live-out i)) 1 0)))
      (define (mentions m) (for/sum ([i n]) (if (or (memq m (vector-ref uses i)) (memq m (vector-ref defs i))) 1 0)))
      (define victim
        (and (pair? cands)
             (argmax (lambda (m) (/ (add1 (live-count m)) (add1 (mentions m)))) cands)))
      (unless victim
        ;; not a shortage of registers when k may only take the few that need no REX prefix
        (define limit (for/or ([x order] #:when (eq? (find x) k)) (hash-ref rex-limited x #f)))
        (when limit
          (define allowed (filter (lambda (p) (not (memq p (if (cdr limit) (append rex-gprs rex-byte-gprs) rex-gprs)))) gpr-pool))
          (raise-alloc-error 'rex-conflict (instr-line (car limit)) (instr-text (car limit)) "line ~a: ~a: ~a is named next to ~a, which excludes a REX prefix, so it can only be in ~a, and all of these hold other values there (taken: ~a)"
                 (instr-line (car limit)) (instr-text (car limit))
                 (regexp-replace #rx"~sp[0-9]+$" (symbol->string (vreg-key-name k)) "")
                 (cadr (findf high-byte-operand? (instr-ops (car limit))))
                 (string-join (map symbol->string allowed) " ")
                 (string-join (map symbol->string (filter (lambda (p) (memq p taken)) allowed)) " ")))
        (define evex-limit (for/or ([x order] #:when (eq? (find x) k)) (hash-ref evex-limited x #f)))
        (when evex-limit
          (raise-alloc-error 'no-evex-form (instr-line evex-limit) (instr-text evex-limit)
                             "line ~a: ~a: ~a has no EVEX form, so ~a can only be in xmm0-xmm15, and all of these hold other values here"
                             (instr-line evex-limit) (instr-text evex-limit) (instr-mnemonic evex-limit)
                             (regexp-replace #rx"~sp[0-9]+$" (symbol->string (vreg-key-name k)) "")))
        (raise-alloc-error 'out-of-registers #f #f "~a: out of ~a registers for ~a and nothing left to spill: ~a" (fn-name f) (node-class k) (vreg-key-name k) (pressure-note k)))
      (raise (spill-request (vreg-key-name victim) (node-class victim))))
    (hash-set! color k c))
  ;; ---- rewrite
  (define mapping (for/list ([k order]) (cons (vreg-key-name k) (color-of (find k)))))
  (define (phys-view base view)
    (define i (reg-name-info base))
    (case view
      [(q) base]
      [(d) (list-ref '(eax ecx edx ebx esp ebp esi edi r8d r9d r10d r11d r12d r13d r14d r15d) (caddr i))]
      [(w) (list-ref '(ax cx dx bx sp bp si di r8w r9w r10w r11w r12w r13w r14w r15w) (caddr i))]
      [(b) (list-ref '(al cl dl bl spl bpl sil dil r8b r9b r10b r11b r12b r13b r14b r15b) (caddr i))]
      [(xmm) base]
      [(ymm) (string->symbol (format "ymm~a" (caddr i)))]
      [(zmm) (string->symbol (format "zmm~a" (caddr i)))]
      [(k) base]))
  (define (rw-decor d) (match d [(list 'mask r) (list 'mask (rw r))] [_ d]))
  (define (rw u)
    (match u
      [(list 'vreg cls name view) (list 'reg (phys-view (color-of (find (vreg-key name))) view))]
      [(list 'vreg cls name view decor) (list 'reg (phys-view (color-of (find (vreg-key name))) view) (map rw-decor decor))]
      [(list 'reg n decor) (list 'reg n (map rw-decor decor))]
      [(list 'mem base index scale disp sym size decor) (list 'mem (and base (rw base)) (and index (rw index)) scale disp sym size (map rw-decor decor))]
      [_ u]))
  ;; an instruction naming ah ch dh bh cannot carry a REX prefix: refuse it here rather than hand
  ;; the assembler an operand combination that has no encoding
  (define (check-high-byte! y)
    (define ops (instr-ops y))
    (define high (findf high-byte-operand? ops))
    (when high
      (define (refuse! n)
        (raise-alloc-error 'rex-conflict (instr-line y) (instr-text y) "line ~a: ~a: ~a cannot be encoded together with ~a (ah ch dh bh exclude a REX prefix)"
               (instr-line y) (instr-text y) n (cadr high)))
      (for ([u ops])
        (match u
          [(list* 'reg n _) (when (needs-rex? n #t) (refuse! n))]
          [(list 'mem base index _ _ _ _ _)
           (for ([r (list base index)] #:when r) (when (needs-rex? (cadr r) #f) (refuse! (cadr r))))]
          [_ (void)]))))
  ;; coalesced copies (same physical register on both sides) disappear
  (define new-body
    (for/list ([x (in-vector body)] [i (in-naturals)]
               #:unless (and (instr? x) (vector-ref copies i)
                             (equal? (rw (car (instr-ops x))) (rw (cadr (instr-ops x))))))
      (cond
        [(instr? x)
         (define y (instr (instr-mnemonic x) (map rw (instr-ops x)) (instr-text x) (instr-line x)))
         (check-high-byte! y)
         y]
        [else x])))
  (define out (fn (fn-name f) (fn-export? f) (map rw (fn-ins f)) (map rw (fn-outs f)) (map rw (fn-inouts f)) new-body (fn-save f) (fn-line f)))
  (set-fn-simd! out (fn-simd f))
  (set-fn-frame! out (fn-frame f))
  (set-fn-spill! out (fn-spill f))
  (alloc-result out mapping))

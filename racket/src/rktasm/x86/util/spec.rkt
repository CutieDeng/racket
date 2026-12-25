#lang racket/base

;; 由 x86/component/spec.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出

(require racket/list
         racket/string
         racket/match)

(provide iclass-aliases
         canonical-mnemonic
         form-isa-set
         form-flags
         form-operands
         gpr64-names
         reg-name-info
         gpr-base-name
         high-byte-reg?
         narrow-gpr-operand?
         reg-name->class
         (struct-out operand-shape)
         classify-lookup
         form-accepts-mask?
         form-requires-mask?
         form-encoding
         form-vsib
         extra-iclasses
         swapped-forms
         form-shapes
         operand-matches?
         form-evex?
         operands-need-evex?
         form-rank
         masked?
         operand-decors
         instr-use-def
         instr-use-def*
         form-operand-size
         form-memory-width
         form-explicit-operands
         form-vector-length
         form-memory-accesses
         memory-action-reads?
         memory-action-writes?
         hand-modelled-state-instruction?
         form-attributes
         form-effects-beyond-model
         control-transfer-categories
         categories-within-model
         attributes-beyond-model
         beyond-model-mnemonics
         unkeyed-reads-within-model
         no-effect-mnemonics
         memory-operand-bytes
         widen-address-reads
         form-64-bit-mode?
         unmodelled-state-instruction?
         assembler-reserved-name?
         user-gpr-width
         assembler-operand-widths
         datum->assembler-names
         datum->isa-classes
         form-admits-decorators?
         form-admits-memory-sizes?
         form-admits-operand-widths?
         form-broadcast-count
         form-rounding
         form-zeroing?
         form-beyond-simd-levels?
         form-needs-avx512bw?
         form-writes-short-mask?)

;; Intel-syntax mnemonics whose XED class name differs
(define iclass-aliases '((ret . RET_NEAR) (call . CALL_NEAR) (retf . RET_FAR)))
;; mnemonics whose forms the table spreads over a second instruction class
;; (pextrw m16, xmm, imm is PEXTRW_SSE4; the 0xC5 EVEX encoding of vpextrw is VPEXTRW_C5)
;; (movsd and cmpsd are string instructions and, with xmm operands, SSE2 ones: MOVSD_XMM, CMPSD_XMM;
;; the operands tell them apart)
(define extra-iclasses '((pextrw PEXTRW_SSE4) (vpextrw VPEXTRW_C5) (movsd MOVSD_XMM) (cmpsd CMPSD_XMM)))
;; xchg and test take their register and memory operand in either order (one encoding); the
;; table lists memory first only. -> the forms with the two operands exchanged, to be offered
;; next to the listed ones
(define (swapped-forms mnemonic forms)
  (if (memq mnemonic '(xchg test))
      (for/list ([f forms]
                 #:when (let ([ops (list-ref f 4)])
                          (and (>= (length ops) 2)
                               (regexp-match? #rx"^MEM" (symbol->string (car (car ops))))
                               (regexp-match? #rx"^REG" (symbol->string (car (cadr ops))))
                               (not (list-ref (cadr ops) 5)))))
        (define ops (list-ref f 4))
        (list (list-ref f 0) (list-ref f 1) (list-ref f 2) (list-ref f 3)
              (list* (cadr ops) (car ops) (cddr ops)) (list-ref f 5)))
      '()))
;; how a form is encoded: 'legacy (no VEX/EVEX/XOP prefix), 'vex, 'evex, 'xop. A legacy write of
;; an xmm register leaves bits 128 and up of the ymm/zmm register as they were; the others
;; clear them.
(define (form-encoding f)
  (define p (list-ref f 5))
  (cond [(regexp-match? #rx"^VV1" p) 'vex]
        [(regexp-match? #rx"^EVV" p) 'evex]
        [(regexp-match? #rx"^XOPV" p) 'xop]
        [else 'legacy]))
;; condition-code spellings: XED names each condition once (B NB Z NZ BE NBE L NL LE NLE O NO P NP S NS)
(define cc-aliases '(("c" . "b") ("nae" . "b") ("nc" . "nb") ("ae" . "nb") ("e" . "z") ("ne" . "nz")
                     ("na" . "be") ("a" . "nbe") ("nge" . "l") ("ge" . "nl") ("ng" . "le") ("g" . "nle")
                     ("pe" . "p") ("po" . "np")))
(define (canonical-mnemonic mnemonic)
  (define s (symbol->string mnemonic))
  (cond
    [(regexp-match #rx"^(cmov|set|j)([a-z]+)$" s)
     => (lambda (m) (define cc (caddr m))
          (define canon (cond [(assoc cc cc-aliases) => cdr] [else cc]))
          (string->symbol (string-append (cadr m) canon)))]
    [else mnemonic]))
;; form = (isa-set extension flags attrs operands pattern)
(define (form-isa-set f) (list-ref f 0))
(define (form-flags f) (list-ref f 2))
(define (form-operands f) (list-ref f 4))

;; ---------------------------------------------------------------- registers
;; name -> (class width number)   class: gpr xmm ymm zmm k seg rip
(define gpr64-names '(rax rcx rdx rbx rsp rbp rsi rdi r8 r9 r10 r11 r12 r13 r14 r15))
(define gpr32-names '(eax ecx edx ebx esp ebp esi edi r8d r9d r10d r11d r12d r13d r14d r15d))
(define gpr16-names '(ax cx dx bx sp bp si di r8w r9w r10w r11w r12w r13w r14w r15w))
(define gpr8-names  '(al cl dl bl spl bpl sil dil r8b r9b r10b r11b r12b r13b r14b r15b))
(define gpr8h-names '(ah ch dh bh))
(define reg-table
  (for/hasheq ([entry
                (in-list
                 (append
                  (for*/list ([(names w) (in-parallel (list gpr64-names gpr32-names gpr16-names gpr8-names)
                                                      '(64 32 16 8))]
                              [(n i) (in-indexed names)])
                    (cons n (list 'gpr w i)))
                  (for/list ([(n i) (in-indexed gpr8h-names)]) (cons n (list 'gpr 8 (+ 4 i))))
                  (for*/list ([i (in-range 32)]
                              [c (in-list '((xmm 128) (ymm 256) (zmm 512)))])
                    (cons (string->symbol (format "~a~a" (car c) i)) (list (car c) (cadr c) i)))
                  (for/list ([i (in-range 8)]) (cons (string->symbol (format "k~a" i)) (list 'k 64 i)))
                  (list (cons 'rip (list 'rip 64 0)))))])
    (values (car entry) (cdr entry))))
(define (reg-name-info n) (hash-ref reg-table n #f))
(define (reg-name->class n) (let ([i (reg-name-info n)]) (and i (car i))))
;; ah ch dh bh: the number in reg-table is the encoding number (4-7, the slots spl bpl sil dil
;; take under a REX prefix), not the register they are part of
(define (high-byte-reg? n) (and (memq n gpr8h-names) #t))
;; any GPR view name -> the 64-bit register it is part of (ah -> rax, not rsp); #f for other names
(define (gpr-base-name n)
  (define i (reg-name-info n))
  (and i (eq? (car i) 'gpr)
       (list-ref gpr64-names (if (high-byte-reg? n) (- (caddr i) 4) (caddr i)))))
;; a GPR operand seen through a 16- or 8-bit view. Writing such a view leaves the other bits of
;; the register as they were (a 32-bit write clears bits 32-63 instead), so the instruction's
;; result depends on the register's old value.
(define (narrow-gpr-operand? u)
  (match u
    [(list* 'reg n _) (let ([i (reg-name-info n)]) (and i (eq? (car i) 'gpr) (memv (cadr i) '(8 16)) #t))]
    [(list* 'vreg 'gpr _ view _) (and (memq view '(w b)) #t)]
    [_ #f]))

;; ---------------------------------------------------------------- operand shapes
;; What a form's explicit operand accepts: kind reg/mem/imm/rel, class, width
(struct operand-shape (kind class width fixed) #:transparent)
;; lookup names from XED: GPR64_R, GPRv_B, XMM_N3, ZMM_R, MASK_R, VGPR32_N, GPR8_R, GPRy_B, GPRz_R,
;; XED_REG_XMM0 (fixed), XED_REG_RDX ...
(define (classify-lookup lk width)
  (define s (and lk (symbol->string lk)))
  (cond
    [(not s) (operand-shape 'reg 'any #f #f)]
    [(regexp-match #rx"^XED_REG_(.+)$" s)
     => (lambda (m) (define n (string->symbol (string-downcase (cadr m))))
          (define i (reg-name-info n))
          (operand-shape 'reg (if i (car i) 'other) (and i (cadr i)) n))]
    [(regexp-match #rx"^V?GPR(64|32|16|8)" s) => (lambda (m) (operand-shape 'reg 'gpr (string->number (cadr m)) #f))]
    [(regexp-match #rx"^V?GPR(v|y|z|a)" s) (operand-shape 'reg 'gpr 'v #f)]
    [(regexp-match #rx"^XMM" s) (operand-shape 'reg 'xmm 128 #f)]
    [(regexp-match #rx"^YMM" s) (operand-shape 'reg 'ymm 256 #f)]
    [(regexp-match #rx"^ZMM" s) (operand-shape 'reg 'zmm 512 #f)]
    [(regexp-match #rx"^MASK" s) (operand-shape 'reg 'k 64 #f)]
    [(regexp-match #rx"^MMX" s) (operand-shape 'reg 'mmx 64 #f)]
    [(regexp-match #rx"^(SEG|CR|DR|X87|BND|TMM)" s) (operand-shape 'reg 'other #f #f)]
    [else (operand-shape 'reg 'other #f #f)]))
(define (width-code->bits w)
  (case w
    [(b) 8] [(w) 16] [(d) 32] [(q) 64] [(dq) 128] [(qq) 256]
    [(v vv y z) 'v]
    [else (cond [(and w (regexp-match #rx"^z" (symbol->string w))) 512]
                [(and w (regexp-match #rx"^(mskw|dq)" (symbol->string w))) 128]
                [else #f])]))
;; syntactic operands of a form: implicit (SUPP) operands, the EVEX writemask (MASK1, written as a
;; {k}{z} decorator in Intel syntax) and pseudo operands (EMX_BROADCAST_*) are not operands
(define (form-explicit-operands f)
  (for/list ([op (form-operands f)]
             #:unless (or (list-ref op 5)
                          (memq (list-ref op 1) '(MASK1 MASKNOT0))
                          (not (regexp-match? #rx"^(REG|MEM|IMM|RELBR|AGEN|PTR)" (symbol->string (car op))))))
    op))
(define (form-accepts-mask? f)
  (for/or ([op (form-operands f)]) (and (memq (list-ref op 1) '(MASK1 MASKNOT0)) #t)))
;; ---------------------------------------------------------------- memory accesses of a form
;; Which operands of a form touch memory, and how, as (index . action): index is the position of
;; the explicit operand (the position of the operand as written), #f for a suppressed one. action
;; is the table's (r w rw cr cw crw rcw).
;; Two things the operands as written do not show, so a client that decides "does this touch
;; memory?" from the shape of the operand text gets both wrong:
;;   - AGEN (the address lea computes, the operand of the bnd instructions) is written like a
;;     memory operand and touches no memory;
;;   - a suppressed memory operand - the stack slot of push, pop, call, ret, enter and leave,
;;     the destination of stos and the source of lods - is an access with no address written
;;     down, so nothing can be compared against it.
(define (memory-role? role) (regexp-match? #rx"^MEM" (symbol->string role)))
(define (form-memory-accesses f)
  (append
   (for/list ([op (form-explicit-operands f)] [i (in-naturals)] #:when (memory-role? (car op)))
     (cons i (list-ref op 2)))
   (for/list ([op (form-operands f)]
              #:when (and (list-ref op 5) (memory-role? (car op))))
     (cons #f (list-ref op 2)))))
(define (memory-action-reads? a) (and (memq a '(r cr rw crw rcw)) #t))
(define (memory-action-writes? a) (and (memq a '(w cw rw crw rcw)) #t))
;; the EVEX gathers and scatters: the mask is not optional (k0 is no mask and faults), and the
;; instruction clears it as it goes, so it is written as well as read
(define (form-requires-mask? f)
  (for/or ([op (form-operands f)]) (eq? (list-ref op 1) 'MASKNOT0)))
;; class of the vector index register a gather/scatter form takes in its memory operand
;; (xmm ymm zmm), #f for every other form
(define (form-vsib f)
  (cond [(regexp-match #rx"VMODRM_(XMM|YMM|ZMM)" (list-ref f 5))
         => (lambda (m) (string->symbol (string-downcase (cadr m))))]
        [else #f]))
;; explicit operand shapes of a form, in syntax order; a memory shape's class is its form-vsib
(define (form-shapes f)
  (for/list ([op (form-explicit-operands f)])
    (match-define (list role lookup action width xtype implicit?) op)
    (define rs (symbol->string role))
    (cond
      [(regexp-match #rx"^MEM" rs) (operand-shape 'mem (form-vsib f) (width-code->bits width) #f)]
      [(regexp-match #rx"^IMM" rs) (operand-shape 'imm #f (width-code->bits width) #f)]
      [(regexp-match #rx"^RELBR" rs) (operand-shape 'rel #f #f #f)]
      [(regexp-match #rx"^(REG|BASE|INDEX)" rs) (classify-lookup lookup width)]
      [(regexp-match #rx"^(AGEN|PTR)" rs) (operand-shape 'mem #f #f #f)]
      [else (operand-shape 'other #f #f #f)])))

;; user operand (from the parser): (reg name) | (vreg class name) | (mem size ...) | (imm n) | (label name)
(define (operand-matches? shape u)
  (match* ((operand-shape-kind shape) u)
    [('reg (list* 'reg n _))
     (define i (reg-name-info n))
     (and i
          (if (operand-shape-fixed shape)
              (eq? n (operand-shape-fixed shape))
              (let ([cls (operand-shape-class shape)] [w (operand-shape-width shape)])
                (and (or (eq? cls 'any) (eq? cls (car i)))
                     (or (not w) (equal? w (cadr i))
                         ;; `v` gpr operand sizes: 16/32/64
                         (and (eq? w 'v) (memv (cadr i) '(16 32 64)) #t))))))]
    [('reg (list* 'vreg cls _ view _))
     (define c (operand-shape-class shape))
     (define w (operand-shape-width shape))
     (define vw (case view [(q) 64] [(d) 32] [(w) 16] [(b) 8] [(xmm) 128] [(ymm) 256] [(zmm) 512] [(k) 64]))
     (and (not (operand-shape-fixed shape))
          (or (eq? c 'any) (eq? c cls))
          (or (not w) (equal? w vw) (and (eq? w 'v) (memv vw '(16 32 64)))))]
    ;; a memory operand with a size keyword selects the form of that size: mul qword ptr [p]
    ;; is not the byte form (their implicit registers differ). Only the exact sizes are
    ;; compared; other width codes of the table (vectors, x87, unsized) accept any keyword.
    [('mem (list 'mem _ index _ _ _ size _))
     (define w (operand-shape-width shape))
     (define uw (case size [(byte) 8] [(word) 16] [(dword) 32] [(qword) 64] [else #f]))
     ;; the index register: a vector register of the form's class for a gather/scatter form
     ;; (the forms of one mnemonic differ in it and in nothing else the operands show:
     ;; vgatherqps xmm, [b + xmm*4], xmm and vgatherqps xmm, [b + ymm*4], xmm), never one otherwise
     (define index-class
       (match index
         [(list* 'reg n _) (let ([i (reg-name-info n)]) (and i (memq (car i) '(xmm ymm zmm)) (car i)))]
         [(list* 'vreg _ _ view _) (and (memq view '(xmm ymm zmm)) view)]
         [_ #f]))
     (cond [(not (eq? index-class (operand-shape-class shape))) #f]
           [(or (not uw) (not w)) #t]
           [(eq? w 'v) (and (memv uw '(16 32 64)) #t)]
           [(memv w '(8 16 32 64)) (= w uw)]
           [else #t])]
    [('imm (list 'imm _)) #t]
    [('rel (list 'label _)) #t]
    [(_ _) #f]))

(define (form-evex? f) (regexp-match? #rx"AVX512|AVX10" (symbol->string (form-isa-set f))))
;; vector registers 16-31 and mask registers exist only in EVEX encodings
(define (operands-need-evex? u-ops)
  (for/or ([u u-ops])
    (match u
      [(list* 'reg n _) (let ([i (reg-name-info n)]) (and i (or (eq? (car i) 'k) (and (memq (car i) '(xmm ymm zmm)) (>= (caddr i) 16)))))]
      [(list 'mem base index _ _ _ _ _) (operands-need-evex? (filter values (list base index)))]
      [_ #f])))
;; Prefer legacy/VEX forms over EVEX/APX unless the operands need them.
(define (form-rank f u-ops)
  (define isa (symbol->string (form-isa-set f)))
  (define needs-evex?
    (for/or ([u u-ops])
      (match u
        [(list 'reg n) (let ([i (reg-name-info n)]) (and i (or (eq? (car i) 'zmm) (eq? (car i) 'k) (and (memq (car i) '(xmm ymm)) (>= (caddr i) 16)))))]
        [(list* 'vreg cls _) (memq cls '(zmm k))]
        [_ #f])))
  (+ (if (regexp-match? #rx"APX" isa) 100 0)
     (if (and (not needs-evex?) (regexp-match? #rx"AVX512|AVX10" isa)) 10 0)
     (if (and needs-evex? (not (regexp-match? #rx"AVX512|AVX10" isa))) 10 0)))

;; Returns the best matching form for mnemonic + user operands, or #f.
(define (operand-decors u)
  (match u
    [(list 'reg _ d) d] [(list 'vreg _ _ _ d) d] [(list 'mem _ _ _ _ _ _ d) d] [_ '()]))
(define (masked? u) (for/or ([d (operand-decors u)]) (eq? (car d) 'mask)))

;; ---------------------------------------------------------------- implicit operands
;; The table lists the registers an instruction touches without naming them (SUPP operands) by
;; lookup name. Every such operand is resolved here or refused: an implicit register that is
;; left out is a register the allocator believes free.
;;   XED_REG_<name>      that register (a GPR view, xmmN, kN), or machine state that no pool
;;                       holds (flags, rip, the stack pseudo-registers, segment/control/x87/MSR
;;                       state): kept under its name, which the allocator maps to no node
;;   OrAX OrCX OrDX OrBX the register at the effective operand size (ax/eax/rax ...), which is
;;                       the width of the instruction's explicit operand of variable size
;;                       (mul cx -> dx:ax, mul ecx -> edx:eax, mul rcx -> rdx:rax)
;;   OrSP OrBP           rsp rbp: stack operations are 64-bit in 64-bit mode
;;   ArAX ... ArDI       the register at the address size, 64 bits here (the DSL has no
;;                       address-size prefix): rsi rdi of the string instructions, rcx of
;;                       rep/loop, rbx of xlat
;;   rIP                 not a register of any pool
;; Flags are not registers of the allocator either; form-flags reports them separately.
(define state-registers   ; XED_REG_ names of machine state outside the allocator's pools
  '(eflags flags rflags eip ip stackpush stackpop cs ds es fs gs ss fsbase gsbase
    ia32_kernel_gs_base gdtr idtr ldtr tr msrs mxcsr cr0 xcr0 tsc tscaux ssp uif
    x87control x87pop x87pop2 x87push x87status x87tag st0 st1))
(define sized-gprs
  '((AX ax eax rax) (CX cx ecx rcx) (DX dx edx rdx) (BX bx ebx rbx)
    (SI si esi rsi) (DI di edi rdi) (BP bp ebp rbp) (SP sp esp rsp)))
;; effective operand size of a form applied to user operands: the width of the explicit
;; register or memory operand whose size the table leaves variable; #f when there is none or
;; it is a memory operand without a size keyword
(define (form-operand-size form u-ops)
  (for/or ([sh (form-shapes form)] [u u-ops])
    (and (memq (operand-shape-kind sh) '(reg mem)) (eq? (operand-shape-width sh) 'v)
         (match u
           [(list* 'reg n _) (let ([i (reg-name-info n)]) (and i (cadr i)))]
           [(list* 'vreg 'gpr _ view _) (case view [(q) 64] [(d) 32] [(w) 16] [else #f])]
           [(list 'mem _ _ _ _ _ size _) (case size [(word) 16] [(dword) 32] [(qword) 64] [else #f])]
           [_ #f]))))
;; width in bits of the i-th explicit operand of a form, a general-purpose memory operand,
;; when applied to user operands: 8 16 32 64; 'unknown when the table leaves it to the operand
;; size and no register operand or size keyword gives one; #f for other widths (vectors, x87,
;; address-only operands)
(define (form-memory-width form u-ops i)
  (define op (list-ref (form-explicit-operands form) i))
  (define size (form-operand-size form u-ops))
  (and (regexp-match? #rx"^MEM" (symbol->string (car op)))
       (case (list-ref op 3)
         [(b) 8] [(w) 16] [(d) 32] [(q) 64]
         [(v) (or size 'unknown)]
         [(z) (case size [(16) 16] [(32 64) 32] [else 'unknown])]
         [(y) (case size [(64) 64] [(16 32) 32] [else 'unknown])]
         [else #f])))
;; -> (reg name) for an implicit register operand, #f for an implicit operand that is not a
;; register (memory, segment, scale, rIP); raises for a lookup name it does not know
(define (implicit-register op form u-ops)
  (define role (symbol->string (car op)))
  (define lk (list-ref op 1))
  (define s (if lk (symbol->string lk) ""))
  (define (sized nm w) (list 'reg (list-ref (cdr (assq (string->symbol nm) sized-gprs)) (case w [(16) 0] [(32) 1] [(64) 2]))))
  (cond
    [(regexp-match? #rx"^(MEM|SEG|SCALE)" role) #f]
    [(not (regexp-match? #rx"^(REG|BASE|INDEX)" role))
     (error 'x86-spec "implicit operand ~a ~a is not modelled" (car op) lk)]
    [(regexp-match #rx"^XED_REG_(.+)$" s)
     => (lambda (m)
          (define n (string->symbol (string-downcase (cadr m))))
          (unless (or (reg-name-info n) (memq n state-registers))
            (error 'x86-spec "implicit register ~a is not modelled" lk))
          (list 'reg n))]
    [(regexp-match #rx"^Or(SP|BP)$" s) => (lambda (m) (sized (cadr m) 64))]
    [(regexp-match #rx"^Or(AX|CX|DX|BX)$" s)
     => (lambda (m)
          (define w (form-operand-size form u-ops))
          (unless (memv w '(16 32 64))
            (error 'x86-spec "implicit register ~a: the operand size cannot be told from the operands" lk))
          (sized (cadr m) w))]
    [(regexp-match #rx"^Ar(AX|CX|DX|BX|SI|DI|BP|SP)$" s) => (lambda (m) (sized (cadr m) 64))]
    [(equal? s "rIP") #f]
    [else (error 'x86-spec "implicit register lookup ~a is not modelled" lk)]))

;; ---------------------------------------------------------------- state the table does not describe
;; The table lists the operands of an instruction. Instructions that save, restore or reset
;; machine state as a whole (xrstor, fxrstor, fninit, the x87 stack, system and virtualisation
;; instructions, ...) change registers the table has no operand for, so nothing in it tells
;; the allocator that a value held in a register does not survive them. These are refused by
;; XED category, with the few members whose effect on the allocatable registers is known to be
;; complete in the table (or empty) let through. vzeroall and vzeroupper are modelled by the
;; allocator; emms only changes MMX/x87 state, which is not allocatable.
(define refused-categories
  '(AMX_TILE AVX512_4FMAPS AVX512_4VNNIW AVX512_VP2INTERSECT CET FCMOV FRED HRESET INTERRUPT LEGACY
    LKGS MPX MSRLIST PBNDKB PCONFIG SEGOP SGX SYSCALL
    SYSRET SYSTEM TSX_LDTRK UINTR VTX X87_ALU XSAVE XSAVEOPT))
(define accepted-in-refused-categories '(endbr64 endbr32 int3 rdtsc rdtscp xgetbv))
(define refused-mnemonics '(fxsave fxsave64 fxrstor fxrstor64 femms xend xabort))
(define (unmodelled-state-instruction? mnemonic category)
  (and (or (memq mnemonic refused-mnemonics)
           (and (memq category refused-categories)
                (not (memq mnemonic accepted-in-refused-categories))))
       #t))
;; Instructions that change allocatable registers the table gives no operand for, and that
;; x86/util/regalloc.rkt therefore models by hand: vzeroall clears xmm/ymm/zmm 0-15 whole,
;; vzeroupper their bits 128 and up. (The scheduler does not use this list: it refuses both of
;; them from the table, through the xmm_state_w attribute and through their empty operand list -
;; see form-effects-beyond-model below.)
(define hand-modelled-state-mnemonics '(vzeroall vzeroupper))
(define (hand-modelled-state-instruction? mnemonic)
  (and (memq mnemonic hand-modelled-state-mnemonics) #t))

;; ---------------------------------------------------------------- effects beyond a dependence model
;; A client that reorders instructions can name what one touches in three ways and has no fourth:
;; a register with an allocation key (x86/util/regkey.rkt), one of the flags the FLAGS row of the
;; table names, and a memory access. Anything else an instruction does has no name in that model,
;; so no dependence edge can carry it and the instruction must not be moved at all.
;;
;; form-effects-beyond-model answers, from the table, which of a form's effects are of that
;; fourth kind. It is default-deny four times over:
;;   - the XED category has to be one of the categories classified below as "the operand list and
;;     the FLAGS row describe the whole effect"; a category nobody has classified, which is what
;;     a later XED version's new instructions arrive in, is not;
;;   - within such a category, a form passes only when every effect its entry lists falls into
;;     one of the three kinds above;
;;   - every flag the form writes has to be one of orderable-flags below, which is the allow-list
;;     of the flags some form within the model tests. A flag nothing within the model tests has a
;;     field here but no reader, so no edge can be built from a write of it and the write moves
;;     freely; cli/sti (if) and cld/std (df) are the instructions this layer refuses, and their
;;     mnemonics are written down nowhere either;
;;   - a question the table cannot answer - no form for these operands, an operand role nothing
;;     reads, a lookup name instr-use-def refuses - is an effect beyond the model, not a pass.
;; So mfence/lfence/sfence, push, pop, call, ret, the string instructions, xchg with memory, the
;; APX atomics, xrstor, ldmxcsr, stmxcsr, rdtsc, port I/O, Key Locker, cli/sti/cld/std and
;; vzeroupper all come out of it without being named anywhere. The three short lists below are
;; the exceptions, each entry with its reason.
;;
;; Facts taken from the table: the XED category of the instruction class; the attribute list of
;; the form; the role, the read/write action and the suppressed flag of every operand; the lookup
;; name of a suppressed register operand (resolved by implicit-register); the FLAGS row (both
;; through instr-use-def); which operands touch memory (form-memory-accesses).
;; Hand-written here: which 11 of the table's 104 attribute names mean "state with no operand",
;; "atomic", "ring 0" or "an address with no byte range to compare"; which flags of the FLAGS row
;; are orderable (orderable-flags, itself read off the table by scanning for <flag>-tst);
;; which 55 of its 97 categories are within the model; refused-categories
;; above; and the three exception lists. Which registers have an allocation key is not a fact of
;; the table either - it is the allocator's, and the caller passes the test in as key?, since
;; x86/util/regkey.rkt requires this file and not the other way round.

;; attribute of a form -> the effect it names that the model has no field for
(define attributes-beyond-model
  '((xmm_state_r      . "reads vector registers the table gives no operand for")
    (xmm_state_w      . "writes vector registers the table gives no operand for")
    (xmm_state_cw     . "reads and writes vector registers the table gives no operand for")
    (x87_mmx_state_r  . "reads x87/MMX state")
    (x87_mmx_state_w  . "writes x87/MMX state")
    (x87_mmx_state_cw . "reads and writes x87/MMX state")
    (X87_CONTROL      . "reads or writes the x87 control word")
    (LOCKED           . "the access carries a lock, which orders every other access")
    (ATOMIC           . "an atomic read-modify-write, which orders every other access")
    (RING0            . "a ring-0 instruction: whatever machine state it changes has no field here")
    ;; the gathers, the scatters, their prefetch forms, bndldx/bndstx, the AMX tile moves and the
    ;; xsave family: the bytes they touch are not base + index*scale + displacement of one width,
    ;; so the byte range mem-descriptor would compare is not the one the instruction uses
    (SPECIAL_AGEN_REQUIRED . "the address is not generated the ordinary way, so the access has no \
byte range to compare")))
;; categories whose members transfer control: what runs next is not what follows in the text
(define control-transfer-categories '(COND_BR UNCOND_BR CALL RET INTERRUPT SYSCALL SYSRET))
;; Every XED category whose members' whole architectural effect is in the operand list and the
;; FLAGS row, so that the per-form checks below decide on their own. This is the allow-list the
;; default-deny rests on: a category that is not here is beyond the model whatever its operands
;; say, and a category a later XED version adds is not here either, so its instructions are
;; barriers until somebody classifies them. Classified once over the 97 categories of the table
;; of 2026-08-23; the ones left out hold port I/O (IO, IOSTRINGOP), the protection-key register
;; (PKU), the user-mode monitor (WAITPKG), the trace stream (PTWRITE), the hidden Key Locker key
;; (KEYLOCKER, KEYLOCKER_WIDE), the FS/GS bases (RDWRFSGS), AC (SMAP), the PadLock engine
;; (VIA_PADLOCK), the weakly ordered direct stores (MOVDIR), the cache-line demote hint
;; (CLDEMOTE), every control transfer, and the categories refused-categories above already
;; refuses outright. In the list and yet refused form by form: PUSH and POP (they write rsp),
;; STRINGOP (a suppressed segment-register operand), SERIALIZE and much of MISC (no effect the
;; model can see at all).
;; PREFETCH is in: a prefetch is a hint with no architectural effect, and its memory operand
;; already orders it against an aliasing store. GATHER and SCATTER are in: their effect is the
;; vector register, the mask and the memory the table gives operands for.
(define categories-within-model
  '(AES APX AVX AVX2 AVX512 AVX512_VBMI AVX_IFMA BINARY BITBYTE BLEND BMI1 BMI2 BROADCAST
    COMPRESS CONFLICT CONVERT DATAXFER DECIMAL EXPAND FLAGOP FMA4 FP16 GATHER GFNI KMASK
    LOGICAL LOGICAL_FP LZCNT MISC MMX PCLMULQDQ POP PREFETCH PREFETCHWT1 PUSH RDPID RDRAND
    RDSEED ROTATE SCATTER SEMAPHORE SERIALIZE SETCC SHA SHA512 SHIFT SSE STRINGOP STTNI TBM
    VBMI2 VEX VFMA WIDENOP XOP))
;; The exceptions the table cannot give a reason for, so each carries one here.
;; (a) beyond the model although nothing in its entry says so:
(define beyond-model-mnemonics
  '((cpuid . "serializing: it drains the pipeline and orders every access, and its entry records \
only eax/ebx/ecx/edx")
    (clflush . "writes back and invalidates a cache line; the entry records that as a plain \
memory read, and the ordering it needs has no field here")
    (ud0 . "raises #UD, which has to happen where the instruction stands; its long form reads \
like an ordinary two-operand read (ud2 and udb have empty entries and are refused as having no \
visible effect)")
    (ud1 . "raises #UD, which has to happen where the instruction stands; its entry reads like \
an ordinary two-operand read")))
;; The one fact here that comes from the manual and not from the table: bt, bts, btr and btc with
;; a memory operand and the bit offset in a register touch the byte at
;; base + (operand size / 8) * floor(offset / operand size), which is outside the operand the
;; table describes - so the byte range mem-descriptor compares is the wrong one and an access it
;; calls disjoint need not be. The table records nothing of it (no attribute, and the operand
;; reads as an ordinary memory operand of the operand size), and it was found by reading the list
;; of classes the rules above still let move, not by the rules themselves. Only these forms: with
;; the offset as an immediate the access stays inside the operand, and with no memory operand
;; there is no access.
(define bit-offset-mnemonics '(bt bts btr btc))
(define (bit-offset-outside-operand? mnemonic f)
  (and (memq mnemonic bit-offset-mnemonics)
       (for/or ([op (in-list (form-operands f))])
         (regexp-match? #rx"^MEM" (symbol->string (car op))))
       (for/or ([op (in-list (form-explicit-operands f))])
         (regexp-match? #rx"^REG" (symbol->string (car op))))
       #t))
;; (b) within the model although the entry reads as if it were not - a read of state with no
;; allocation key is otherwise refused, since nothing can order it against the write that
;; produced the value:
(define unkeyed-reads-within-model
  '((rsp . "every write of rsp is beyond the model and so a barrier, so rsp holds still inside a \
region; mem-descriptor compares a base with no key by name for exactly that reason")
    (rip . "nothing but a control transfer writes rip, and every control transfer is a barrier")))
;; (c) an entry that lists no effect at all would read as "this instruction does nothing", which
;; is how a fence gets moved; one instruction really does nothing:
(define no-effect-mnemonics
  '((nop . "its whole effect is nothing (the table marks the wide forms with the NOP attribute)")))

;; The flags the model can actually order, as against the flags the table merely names.
;;
;; A flag is a field of the dependence model only so far as an edge can be built from it, and the
;; flag edges order a write against a *read*. A flag that no instruction within the model tests
;; therefore has a field and no reader: the write is accepted, no edge is built, and the
;; instruction moves freely - which is the same shape of defect as a fence with no dependence.
;; cli and sti are the case that matters: they write if, nothing within the model tests if, so
;; work moves into and out of the window they open (measured: an imul hoisted between cli and the
;; stores it was meant to protect).
;;
;; Which flags are orderable is read off the table, by asking which flags some form tests
;; (`<flag>-tst` in the FLAGS row) - see probes/znver5/round3/flag-scan. Five of the six condition
;; codes below - cf, of, sf, zf, pf - are tested by hundreds of ordinary instructions. af is
;; tested at this layer by lahf and by aas, daa and das as well: `barrier-reasons` does not
;; consult form-64-bit-mode?, so those three match a form here and do read af, and what keeps
;; them out of a 64-bit program is the later operand check and the allocator, which do filter on
;; that field (the table's DAA has not64 in it). The other classes af-tst names, pushf/pushfd/
;; pushfq, are barriers. One reader is all an edge needs either way, and af is an
;; ordinary data-flow flag with none of the machine-state meaning if and df carry, so a write of
;; it need not be a barrier. Every other flag the table names - if,
;; df, ac, iopl, vif, vip, vm, nt, rf, tf, id and the x87 condition codes fc0-fc3 - is tested
;; only by instructions that are barriers for some other reason: pushf/popf (an unkeyed stack
;; access), the string instructions (a suppressed segment operand), in/out and the ins/outs
;; family (category IO), int/iret (control transfer), the VTX calls and the x87 arithmetic
;; (refused categories). So no write of one of them can be ordered against anything.
;;
;; An allow-list, so that the default is deny: a flag a later XED version names is refused until
;; somebody classifies it, and refusing is conservative - a write becomes a barrier that need not
;; have been one, never a move that should not have happened.
;;
;; Reads of these flags need no rule of their own, by the argument that covers rsp: every write
;; of one is now a barrier, so inside a region the flag holds still.
(define orderable-flags '(cf of sf zf af pf))

(define (form-attributes f) (let ([a (list-ref f 3)]) (if (list? a) a '())))

;; Does one of the model's three fields cover this operand of a form?
(define (modelled-operand-role? op)
  (define role (symbol->string (car op)))
  (define suppressed? (and (list-ref op 5) #t))
  (cond
    ;; the EVEX writemask and the broadcast pseudo-operand: read through operand-decors instead
    [(memq (list-ref op 1) '(MASK1 MASKNOT0)) #t]
    [(regexp-match? #rx"^EMX_BROADCAST" role) #t]
    ;; a memory access. An explicit one has an address to compare; a suppressed one (the stack
    ;; slot of push, the destination of stos) has no address written down and is taken to alias
    ;; every other access in the region.
    [(regexp-match? #rx"^MEM" role) #t]
    ;; a register: resolved by instr-use-def, then checked for an allocation key below
    [(regexp-match? #rx"^REG" role) #t]
    ;; the base and index of a suppressed access (stos: BASE0 is rdi) are registers too, and
    ;; instr-use-def resolves them. Written as operands of their own - the moffs forms of mov -
    ;; they are in neither walk, so the model would not see them at all.
    [(regexp-match? #rx"^(BASE|INDEX)" role) suppressed?]
    ;; nothing to order: an immediate, a branch displacement, the address lea computes
    [(regexp-match? #rx"^(IMM|RELBR|AGEN)" role) #t]
    ;; SEG and SCALE (the string instructions, xlat, the segment forms of mov), PTR (a far
    ;; pointer), ABSBR (jmpabs): no field, and for a segment register not even a name
    [else #f]))

;; mnemonic, its XED category, the form match-form picked, the operands as written, and the
;; allocation-key test -> (listof (cons reason explanation)); '() means every effect of this form
;; has a field in the dependence model. The reasons are data for a diagnostic and for the tests.
(define (form-effects-beyond-model mnemonic category f u-ops key?)
  (cond
    [(not f) (list (cons '(no-form) "the table has no form for these operands"))]
    [else
     (define out '())
     (define (add! reason why) (set! out (cons (cons reason why) out)))
     (when (memq category control-transfer-categories)
       (add! (list 'control-transfer category) "control leaves this point"))
     (when (unmodelled-state-instruction? mnemonic category)
       (add! (list 'unmodelled-state category)
             "the category saves, restores or resets machine state as a whole"))
     (unless (memq category categories-within-model)
       (add! (list 'category category)
             "a category whose members' effect the operand list and the FLAGS row do not \
describe, or one nobody has classified"))
     (cond [(assq mnemonic beyond-model-mnemonics)
            => (lambda (p) (add! (list 'beyond-model mnemonic) (cdr p)))])
     (when (bit-offset-outside-operand? mnemonic f)
       (add! (list 'bit-offset mnemonic)
             "addresses memory by a bit offset held in a register, outside the operand the table \
describes"))
     (for ([a (in-list (form-attributes f))])
       (cond [(assq a attributes-beyond-model)
              => (lambda (p) (add! (list 'attribute a) (cdr p)))]))
     (for ([op (in-list (form-operands f))] #:unless (modelled-operand-role? op))
       (add! (list 'operand-role (car op) (if (list-ref op 5) 'suppressed 'explicit))
             "an operand role the model has no field for"))
     ;; what the table says it reads and writes, implicit operands resolved to registers
     (define-values (uses defs fr fw) (instr-use-def f u-ops))
     (define (register-name u) (and (pair? u) (eq? (car u) 'reg) (cadr u)))
     (for ([d (in-list defs)])
       (define n (register-name d))
       (when (and n (not (key? d)))
         (add! (list 'unkeyed-write n)
               "writes a register with no allocation key: no dependence edge can name it")))
     (for ([u (in-list uses)])
       (define n (register-name u))
       (when (and n (not (key? u))
                  (not (assq (or (gpr-base-name n) n) unkeyed-reads-within-model)))
         (add! (list 'unkeyed-read n)
               "reads state with no allocation key: nothing can order it against the write that \
produced the value")))
     (for ([fl (in-list fw)])
       (unless (memq fl orderable-flags)
         (add! (list 'unorderable-flag fl)
               "writes a flag no instruction within the model tests, so the flag has a field \
here but no edge can be built from it")))
     (when (and (null? uses) (null? defs) (null? fr) (null? fw)
                (null? (form-memory-accesses f))
                (not (assq mnemonic no-effect-mnemonics)))
       (add! (list 'no-visible-effect)
             "the entry lists no operand and no flag, so the model would read it as an \
instruction that does nothing"))
     (reverse out)]))
;; Implicit reads the table gives at 32 bits where 64-bit mode uses the whole register: monitor
;; takes the address of the monitored range from rax.
(define address-width-reads '((monitor (eax . rax))))
(define (widen-address-reads mnemonic uses)
  (define fix (assq mnemonic address-width-reads))
  (if fix
      (for/list ([u uses])
        (match u
          [(list 'reg n) (cond [(assq n (cdr fix)) => (lambda (p) (list 'reg (cdr p)))] [else u])]
          [_ u]))
      uses))
;; vector length a VEX/EVEX form is encoded with (128 256 512), #f when its pattern has none
(define (form-vector-length f)
  (cond [(regexp-match #rx"VL(128|256|512)" (list-ref f 5)) => (lambda (m) (string->number (cadr m)))]
        [else #f]))
;; Bytes a memory operand of an instruction covers, #f when that cannot be told. In order: the
;; size keyword; a {1toN} broadcast (one element: the form's vector length over N); the width
;; code the table gives the operand. Codes of a fixed size are in fixed-width-codes; b w d q
;; and the operand-size codes v z y go through form-memory-width (push and pop without a
;; keyword are 64-bit in 64-bit mode); yu follows the register operand; vv is the form's
;; vector length. A prefetch touches no particular number of bytes: it counts as one, so that
;; its address has to lie in the area it is checked against.
;; No size: address-only operands (lea, the bnd instructions), far pointers (p2), descriptor
;; tables (s64), xsave areas (mxsave), bound's pair (a16 a32), tile and bndldx operands.
(define fixed-width-codes
  '((dq . 16) (qq . 32) (zd . 64) (ps . 16) (pd . 16) (ss . 4) (sd . 8) (wrd . 2)
    (xub . 16) (xud . 16) (xuq . 16) (m384 . 48) (m512 . 64)
    (mem16 . 2) (mem16int . 2) (mem32int . 4) (mem32real . 4) (m64int . 8) (m64real . 8)
    (mem80real . 10) (mem80dec . 10) (mem14 . 14) (mem28 . 28) (mem94 . 94) (mem108 . 108)
    (mfpxenv . 512) (mprefetch . 1)))
(define (memory-operand-bytes mnemonic form u-ops i)
  (define u (list-ref u-ops i))
  (define op (and form (< i (length (form-explicit-operands form))) (list-ref (form-explicit-operands form) i)))
  (define vl (and form (form-vector-length form)))
  (define bcst (for/or ([d (list-ref u 7)]) (and (eq? (car d) 'bcst) (cadr d))))
  (or (case (list-ref u 6)
        [(byte) 1] [(word) 2] [(dword) 4] [(qword) 8] [(tbyte) 10] [(xmmword) 16] [(ymmword) 32] [(zmmword) 64]
        [else #f])
      (and bcst vl (exact-positive-integer? bcst) (quotient (quotient vl 8) bcst))
      (and op (not bcst) (regexp-match? #rx"^MEM" (symbol->string (car op)))
           (let ([w (form-memory-width form u-ops i)] [code (list-ref op 3)])
             (cond [(exact-integer? w) (quotient w 8)]
                   [(and (eq? w 'unknown) (memq mnemonic '(push pop))) 8]
                   [(assq code fixed-width-codes) => cdr]
                   [(eq? code 'vv) (and vl (quotient vl 8))]
                   [(eq? code 'yu)
                    (for/or ([o u-ops])
                      (match o
                        [(list* 'reg n _) (let ([ri (reg-name-info n)]) (and ri (eq? (car ri) 'gpr) (memv (cadr ri) '(32 64)) (quotient (cadr ri) 8)))]
                        [(list* 'vreg 'gpr _ view _) (case view [(q) 8] [(d) 4] [else #f])]
                        [_ #f]))]
                   [else #f])))))
;; The general-purpose operands of one instruction share its operand size. The table names the
;; operands that follow it: GPRv (and memory width v) is the operand size, 16, 32 or 64; GPRz
;; (width z) is 16 at operand size 16 and 32 otherwise (movsxd rax, ecx); GPRy (width y) is 64 at
;; operand size 64 and 32 otherwise (crc32 eax, cx). Operands of one kind agree, and the kinds
;; agree with each other; a memory operand without a size keyword takes part with no width.
;; A memory operand that follows the operand size takes a keyword of one of those sizes or none.
;;
;; The assembler takes fewer widths than the table for some instructions
;; (assembler-operand-widths: the encodings exist, the Intel-syntax assembler refuses to spell
;; them - and bswap of a 16-bit register has an undefined result): the form is not admitted,
;; so the instruction has no form.
(define assembler-operand-widths
  ;; mnemonic, width of the second operand this is about (#f: any, or there is none), widths
  ;; the first operand may have
  '((movzx 16 32 64) (movsx 16 32 64) (movsxd #f 64) (bswap #f 32 64)))
(define (user-gpr-width u)
  (match u
    [(list* 'reg n _) (let ([i (reg-name-info n)]) (and i (eq? (car i) 'gpr) (cadr i)))]
    [(list* 'vreg 'gpr _ view _) (case view [(q) 64] [(d) 32] [(w) 16] [(b) 8])]
    [(list 'mem _ _ _ _ _ size _) (case size [(byte) 8] [(word) 16] [(dword) 32] [(qword) 64] [else #f])]
    [_ #f]))
(define (form-admits-operand-widths? mnemonic f u-ops)
  (define rule (assq mnemonic assembler-operand-widths))
  (and (or (not rule) (null? u-ops)
           (let ([src (and (pair? (cdr u-ops)) (user-gpr-width (cadr u-ops)))] [explicit (form-explicit-operands f)])
             ;; a source without a size keyword has the width of the form
             (define src* (or src (and (= (length explicit) 2)
                                       (case (list-ref (cadr explicit) 3) [(w) 16] [(b) 8] [(d) 32] [else #f]))))
             (or (and (cadr rule) (not (eqv? src* (cadr rule))))
                 (and (memv (user-gpr-width (car u-ops)) (cddr rule)) #t))))
       (form-admits-operand-widths*? f u-ops)))
(define (form-admits-operand-widths*? f u-ops)
  (define sized-right?
    (for/and ([op (form-explicit-operands f)] [u u-ops])
      (match u
        [(list 'mem _ _ _ _ _ size _)
         #:when (and size (regexp-match? #rx"^MEM" (symbol->string (car op))) (memq (list-ref op 3) '(v y z)))
         (and (memq size '(word dword qword)) #t)]
        [_ #t])))
  (define groups (make-hasheq))   ; v y z -> widths seen
  (for ([op (form-explicit-operands f)] [u u-ops])
    (define role (symbol->string (car op)))
    (define code
      (cond [(regexp-match? #rx"^MEM" role) (and (memq (list-ref op 3) '(v y z)) (list-ref op 3))]
            [(and (regexp-match? #rx"^REG" role) (list-ref op 1)
                  (regexp-match #rx"^V?GPR(v|y|z)" (symbol->string (list-ref op 1))))
             => (lambda (m) (string->symbol (cadr m)))]
            [else #f]))
    (define width
      (match u
        [(list* 'reg n _) (let ([i (reg-name-info n)]) (and i (eq? (car i) 'gpr) (cadr i)))]
        [(list* 'vreg 'gpr _ view _) (case view [(q) 64] [(d) 32] [(w) 16] [(b) 8])]
        [(list 'mem _ _ _ _ _ size _) (case size [(byte) 8] [(word) 16] [(dword) 32] [(qword) 64] [else #f])]
        [_ #f]))
    (when (and code width) (hash-update! groups code (lambda (l) (if (memv width l) l (cons width l))) '())))
  (define v (hash-ref groups 'v '())) (define y (hash-ref groups 'y '())) (define z (hash-ref groups 'z '()))
  (and sized-right? (<= (length v) 1) (<= (length y) 1) (<= (length z) 1)
       (andmap (lambda (w) (memv w '(16 32 64))) v)
       (andmap (lambda (w) (memv w '(32 64))) y)
       (andmap (lambda (w) (memv w '(16 32))) z)
       (or (null? v)
           (and (or (null? z) (= (car z) (if (= (car v) 16) 16 32)))
                (or (null? y) (= (car y) (if (= (car v) 64) 64 32)))))
       #t))
;; Does every size keyword of the operands name the size the table gives the form's memory
;; operand? (vcvtpd2ps xmm, ymmword ptr [p] is the 256-bit source form, not the 128-bit one;
;; with {1toN} the keyword names one element.) A width the table does not give - address-only
;; operands - is not compared, and neither is one that follows the operand size (codes v y z):
;; form-admits-operand-widths? compares those with the other operands.
(define (form-admits-memory-sizes? mnemonic f u-ops)
  (define explicit (form-explicit-operands f))
  (for/and ([u u-ops] [i (in-naturals)])
    (match u
      [(list 'mem base index scale disp sym size decor)
       #:when (and size (< i (length explicit)) (not (memq (list-ref (list-ref explicit i) 3) '(v y z))))
       (define plain (for/list ([o u-ops] [j (in-naturals)])
                       (if (= i j) (list 'mem base index scale disp sym #f decor) o)))
       (define table (memory-operand-bytes mnemonic f plain i))
       (or (not table) (= table (memory-operand-bytes mnemonic f u-ops i)))]
      [_ #t])))
;; is the form encodable in 64-bit mode?
(define (form-64-bit-mode? f) (not (regexp-match? #rx"not64" (list-ref f 5))))

;; ---------------------------------------------------------------- names the assembler reserves
;; The emitter prints the names of functions, constant blocks and call targets as symbols, into
;; a .S file the C preprocessor reads first. The assemblers read some words as registers, size
;; keywords or operators instead (case-insensitively), and the preprocessor replaces its
;; macros, whatever the source meant. The words are data (config/x86-assembler-names.rktd, with
;; where they come from); the names that start with two underscores or an underscore and a
;; capital letter are the C implementation's as a class, and refused as one.
(define (assembler-reserved-name? name)
  (define s (if (symbol? name) (symbol->string name) name))
  (define n (string->symbol (string-downcase s)))
  (and (or (regexp-match? #rx"^_[_A-Z]" s) (reg-name-info n) (assembler-name-kind n)) #t))
;; the data file -> hasheq name -> kind. ((GROUP "source" (KIND NAME ...) ...) ...)
(define (datum->assembler-names groups)
  (define h (make-hasheq))
  (for ([g groups])
    (match g
      [(list* (? symbol? group) (? string? source) (list (list* (? symbol? kinds) namess) ...))
       (for ([kind kinds] [names namess])
         (for ([n names])
           (unless (and (symbol? n) (regexp-match? #px"^[a-z_][a-z0-9_]*$" (symbol->string n)))
             (error 'x86-assembler-names "~a ~a: ~s is not a lower-case identifier" group kind n))
           (hash-set! h n kind)))]
      [_ (error 'x86-assembler-names "bad group ~s" (if (pair? g) (car g) g))]))
  (when (zero? (hash-count h)) (error 'x86-assembler-names "the table is empty"))
  h)

;; ---------------------------------------------------------------- instruction sets of the levels
;; the data file -> hasheq isa-set -> level name or 'extension.
;; ((level NAME ISA ...) ... (extension ISA ...) ...); the levels are exactly the .simd levels
(define simd-level-names '(sse avx2 avx512))
(define (datum->isa-classes entries)
  (define h (make-hasheq))
  (define (add! cls names)
    (for ([n names])
      (unless (symbol? n) (error 'x86-isa-levels "~s is not an instruction-set name" n))
      (when (hash-ref h n #f) (error 'x86-isa-levels "~a is listed twice" n))
      (hash-set! h n cls)))
  (define levels
    (for/list ([e entries])
      (match e
        [(list* 'level (? symbol? name) names)
         (unless (memq name simd-level-names) (error 'x86-isa-levels "unknown level ~a (the .simd levels are ~a)" name simd-level-names))
         (add! name names) name]
        [(list* 'extension names) (add! 'extension names) #f]
        [_ (error 'x86-isa-levels "bad entry ~s" (if (pair? e) (car e) e))])))
  (for ([l simd-level-names]) (unless (memq l levels) (error 'x86-isa-levels "level ~a is missing" l)))
  (let ([dup (check-duplicates (filter values levels))]) (when dup (error 'x86-isa-levels "level ~a is given twice" dup)))
  h)

;; ---------------------------------------------------------------- decorators
;; What the table says about the EVEX decorators of a form:
;;   {1toN} on the memory operand  attribute BROADCAST_ENABLED; N is the form's vector length
;;                                 over its element size, halved or quartered for the forms
;;                                 whose memory operand is narrower than the vector (NELEM_HALF,
;;                                 NELEM_QUARTER)
;;   {rn-sae} {rd-sae} {ru-sae} {rz-sae}   pattern AVX512_ROUND()
;;   {sae}                                 pattern SAE()
;;   {z}                           the write-mask operand is marked TXT=ZEROSTR
;; A form with AVX512_ROUND() or SAE() is the encoding with EVEX.b set on register operands: it
;; is the form of an instruction written with the decorator, and of no other.
(define (form-broadcast-count f)
  (define p (list-ref f 5))
  (define attrs (or (list-ref f 3) '()))
  (define vl (form-vector-length f))
  (define es (cond [(regexp-match #rx"ESIZE_([0-9]+)_BITS" p) => (lambda (m) (string->number (cadr m)))] [else #f]))
  (define part (cond [(regexp-match? #rx"NELEM_FULL" p) 1] [(regexp-match? #rx"NELEM_HALF" p) 2]
                     [(regexp-match? #rx"NELEM_QUARTER" p) 4] [else #f]))
  (and (memq 'BROADCAST_ENABLED attrs) vl es part (quotient vl (* es part))))
;; -> 'rounding (takes {rX-sae}), 'sae (takes {sae}) or #f
(define (form-rounding f)
  (define p (list-ref f 5))
  (cond [(regexp-match? #rx"AVX512_ROUND\\(\\)" p) 'rounding]
        [(regexp-match? #rx"SAE\\(\\)" p) 'sae]
        [else #f]))
(define (form-zeroing? f)
  (for/or ([op (form-operands f)]) (and (eq? (list-ref op 1) 'MASK1) (eq? (list-ref op 4) 'TXT=ZEROSTR))))
;; do the decorators the operands carry fit the form? (the shapes are matched elsewhere)
;;   a write mask and {z} sit on the first operand; {z} needs a form that can zero
;;   {1toN} sits on the memory operand of a form with that broadcast
;;   a rounding decorator selects the rounding or the SAE form, and they take nothing else
(define (form-admits-decorators? f u-ops)
  (define round (for/or ([u u-ops]) (cond [(assq 'round (operand-decors u)) => cadr] [else #f])))
  (and (for/and ([u u-ops] [i (in-naturals)])
         (define ds (operand-decors u))
         (and (or (= i 0) (not (or (assq 'mask ds) (assq 'z ds))))
              (or (not (assq 'z ds)) (form-zeroing? f))
              (cond [(assq 'bcst ds) => (lambda (d) (and (eq? (car u) 'mem) (eqv? (cadr d) (form-broadcast-count f))))]
                    [else #t])))
       (case (form-rounding f)
         [(rounding) (and (memq round '(rn-sae rd-sae ru-sae rz-sae)) #t)]
         [(sae) (eq? round 'sae)]
         [else (not round)])))

;; ---------------------------------------------------------------- instruction sets
;; .simd declares the widest vector level a function is written for (sse, avx2, avx512). The
;; Is the form's instruction set outside every .simd level and every listed extension
;; (config/x86-isa-levels.rktd)? Such an encoding is correct on a CPU that has the set; nothing
;; in the source or in the callers' CPU tests says the CPU does.
(define (form-beyond-simd-levels? f)
  (not (isa-set-class (form-isa-set f))))
;; forms known to leave bits 16 and up of a mask register they write clear: the instruction sets
;; whose vectors have at most 16 elements and whose mask instructions are 8 or 16 bits wide
;; (AVX512F, AVX512DQ, AVX512CD, at any vector length). #f says nothing about the form.
(define (form-writes-short-mask? f)
  (regexp-match? #rx"^AVX512(F|DQ|CD)(_|$)" (symbol->string (form-isa-set f))))
;; forms that exist only with AVX512BW (the 32- and 64-bit mask instructions among them)
(define (form-needs-avx512bw? f)
  (regexp-match? #rx"^AVX512BW" (symbol->string (form-isa-set f))))

;; ---------------------------------------------------------------- use/def
;; -> (values uses defs flags-read flags-written) where uses/defs are user operands or
;;    (reg fixed-name) for implicit registers; flags are lists of symbols (cf of zf sf pf af).
;; A pure write (action w) through a 16- or 8-bit GPR view is a use as well: the bits it does not
;; write come from the register's old value.
(define (instr-use-def form u-ops)
  (define-values (uses defs fr fw kept) (instr-use-def* form u-ops))
  (values (append uses kept) defs fr fw))
;; The same with those narrow pure writes listed apart (a fifth value) instead of among the uses,
;; for a client that decides by itself whether the bits they keep are read afterwards.
(define (instr-use-def* form u-ops)
  (define uses '()) (define defs '()) (define kept '())
  (define (implicit-action-error op)
    (error 'x86-spec "implicit operand ~a has action ~a, which is not modelled" (list-ref op 1) (list-ref op 2)))
  (define explicit (form-explicit-operands form))
  (for ([op explicit] [u u-ops])
    (define action (list-ref op 2))
    (define (use!) (set! uses (cons u uses)))
    (define (def!) (set! defs (cons u defs)))
    (define decors (operand-decors u))
    ;; a mask decorator reads the mask register; merge-masking (no {z}) also reads the destination
    (for ([d decors] #:when (eq? (car d) 'mask))
      (set! uses (cons (cadr d) uses))
      (when (form-requires-mask? form) (set! defs (cons (cadr d) defs))))
    (define merge? (and (masked? u) (not (assq 'z decors))))
    ;; a conditional write (cmovcc and friends) leaves the old value in place when the condition
    ;; fails, so for allocation it reads its destination like a read-modify-write
    (case action
      [(r cr) (use!)]
      ;; a write of one scalar element into a vector register (movss x, x: width ss) keeps the
      ;; other elements of the destination: a read of it as well
      [(w) (cond [merge? (use!)]
                 [(narrow-gpr-operand? u) (set! kept (cons u kept))]
                 [(and (memq (list-ref op 3) '(ss sd)) (pair? u) (memq (car u) '(reg vreg))) (use!)])
           (def!)]
      [(cw rw crw rcw) (use!) (def!)]
      [else (void)])
    ;; memory operands read their address registers
    (when (and (pair? u) (eq? (car u) 'mem))
      (for ([r (cdr u)] #:when (and (pair? r) (memq (car r) '(reg vreg)))) (set! uses (cons r uses)))))
  (for ([op (form-operands form)] #:when (list-ref op 5))
    (define u (implicit-register op form u-ops))
    (when u
      (case (list-ref op 2)
        [(r cr) (set! uses (cons u uses))]
        [(w) (when (narrow-gpr-operand? u) (set! kept (cons u kept)))
             (set! defs (cons u defs))]
        [(cw rw crw rcw) (set! uses (cons u uses)) (set! defs (cons u defs))]
        [else (implicit-action-error op)])))
  (define fl (form-flags form))
  (define toks (if fl (string-split (symbol->string fl)) '()))
  (define (flag-of tok) (string->symbol (car (string-split tok "-"))))
  (define fr (for/list ([t toks] #:when (regexp-match? #rx"-tst$" t)) (flag-of t)))
  (define fw (for/list ([t toks] #:when (regexp-match? #rx"-(mod|u|0|1|pop|ah)$" t)) (flag-of t)))
  (values (reverse uses) (reverse defs) (remove-duplicates fr) (remove-duplicates fw) (reverse kept)))

;; ------------------------------------------------------------
;; 接口 (docs/system-design.md §2): x86/component/spec.rkt 实现, driver/wiring.rkt 装进系统
;; ------------------------------------------------------------
(require "../../system/util/interface.rkt")
(provide (struct-out x86-spec-impl)
         match-form
         spec-forms
         spec-category
         assembler-name-kind
         isa-set-class)
(define-interface x86-spec
  (match-form mnemonic u-ops)
  (spec-forms mnemonic)
  (spec-category mnemonic)
  ;; lower-case symbol -> what the assemblers read the name as (a kind of
  ;; config/x86-assembler-names.rktd), or #f for a name they leave to the program
  (assembler-name-kind name)
  ;; isa-set of a form -> the .simd level that has it (sse avx2 avx512), 'extension, or #f
  (isa-set-class isa))

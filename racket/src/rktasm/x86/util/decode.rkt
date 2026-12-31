#lang racket/base

;; x86 instruction decoder driven by Intel XED's datafiles (pure).
;;
;; Input is the table written by driver/x86-xed-decode-gen.rkt (see there for its shape).
;; (make-decoder table [#:controls h]) compiles it once; (decode-insn dec bytes start [end])
;; decodes one instruction.
;;
;; How XED decodes, and what is done the same way here:
;;   1. Instruction length decoding (XED src/dec/xed-ild.c, hand-written C): legacy prefixes,
;;      REX, REX2, VEX (C4/C5), EVEX (62), opcode map and nominal opcode, ModRM, SIB, the
;;      ModRM-implied displacement. Ported below (ild); XOP and 3DNow! are not (see ild).
;;      The maps C4 and 62 may select come from the table's map descriptions (XED generates
;;      xed_ild_map_valid_vex / _evex from the same files): VEX 1 2 3 5 7, EVEX 1-7.
;;      Whether an opcode has a ModRM byte is not in the C code: XED's generator derives it
;;      from the patterns (pysrc/ild_modrm.py). Derived here the same way (modrm-table).
;;   2. EOSZ / EASZ: OSZ_NONTERM / ASZ_NONTERM of the spine, unless the pattern names a
;;      nonterminal that binds EOSZ / EASZ (pysrc/ild_eosz.py, ild_easz.py); then that one.
;;   3. Pattern selection: XED hashes the pattern constraints of every form of the opcode
;;      (xed3 static decode); here every form of (vexvalid, map, opcode) is tried and its
;;      constraints checked against the decoder state. More than one surviving form is
;;      reported (insn-ambiguous), not silently resolved.
;;   4. The pattern's nonterminals run in order (ModRM addressing, immediates, refining
;;      prefixes, EVEX tuple sizes ...), interpreted from the datafile rules.
;;   5. Displacements that the ModRM byte does not imply (moffs, branches) and immediates
;;      are read after the form is chosen, at the widths its nonterminals asked for; XED
;;      computes the same widths in the ILD from per-opcode tables generated from the same
;;      nonterminals (pysrc/ild_disp.py, ild_imm.py).
;;   6. OPERANDS of the form are evaluated: register lookups through the nonterminals,
;;      memory operands from BASE0/INDEX/SCALE/SEG0/DISP, immediates, branch targets.
;;
;; Only 64-bit mode is implemented (MODE=2): the ILD below follows the 64-bit paths of xed-ild.c
;; (REX, REX2, EVEX payload layout). The datafile rules for 16/32-bit modes are present but unused.
;; Not ported: XOP (8F, AMD) and 3DNow! (0F 0F) in the ILD; their forms are skipped.
;;
;; Validation (docs/x86-decoder.md): test/x86/decode-diff.rkt against llvm-objdump, and
;; test/x86/decode-fuzz.rkt against LLVM's disassembler on random encodings, with the classes of
;; disagreement (XED policy vs LLVM) listed there.

(require racket/list racket/string racket/match)

(provide make-decoder
         decoder?
         decode-insn
         (struct-out insn)
         insn-address-register-operands
         (struct-out opnd)
         (struct-out mem)
         default-controls
         width-bytes
         decoder-registers)

;; ======================================================================= results

;; one decoded instruction
;;   iclass       symbol (XED ICLASS)
;;   length       bytes
;;   bytes        the instruction bytes
;;   operands     list of opnd (all of them, visibility in opnd-vis)
;;   form         the matched form record (for diagnostics)
;;   state        final field state (immutable hasheq)
;;   ambiguous    number of other forms that also matched (0 normally)
;;   broadcast    EVEX embedded broadcast: elements the memory element is broadcast to (the N of
;;                {1toN}, from the EMX_BROADCAST_1TO<N>_<bits> macro that set BCAST), else #f
(struct insn (iclass length bytes operands form state ambiguous disasm attributes isa-set extension
              broadcast)
  #:transparent)
;; operand
;;   name   REG0 MEM0 IMM0 RELBR ...
;;   kind   'reg 'mem 'agen 'imm 'relbr 'ptr
;;   value  register symbol | mem | integer
;;   vis    'EXPL 'IMPL 'SUPP 'ECOND
;;   action 'r 'w 'rw ...
;;   width  width code symbol (or #f)
;;   bits   operand size in bits (or #f)
;;   xtype  XED element type string (i32, f64 ...) or #f
;;   txt    XED TXT= annotation (ZEROSTR on EVEX masks, BCASTSTR on broadcastable memory ...) or #f
(struct opnd (name kind value vis action width bits xtype txt) #:transparent)
(struct mem (seg base index scale disp disp-width) #:transparent)

;; decoder control operands (XED's chip-dependent "DI" fields, set by set_chip_modes from the
;; chip's ISA sets). XED's own default (no chip) leaves them all 0; the default here is a
;; current CPU: LZCNT/TZCNT, CET (endbr), PAUSE, WBNOINVD, CLDEMOTE, PREFETCHI, MOVRS,
;; IBHF decode as themselves; MPX does not (no current CPU has it); UD0 takes a ModRM byte.
(define default-controls
  (hasheq 'LZCNT 1 'TZCNT 1 'CET 1 'P4 1 'WBNOINVD 1 'CLDEMOTE 1 'PREFETCHIT 1
          'PREFETCHRST 1 'IBHF 1 'MPXMODE 0 'MODE_SHORT_UD0 0 'MODEP5 0))

;; ======================================================================= compiled table

(struct decoder (nts            ; hasheq NT symbol -> vector of crule
                 forms          ; hash (vv map opcode) -> list of cform
                 modrm          ; hash (vv map opcode) -> 'yes 'no 'ignore 'ud0
                 widths         ; hasheq width symbol -> (xtype (b16 b32 b64))
                 registers      ; hasheq reg symbol -> (class bits ...)
                 controls
                 ignored-fields ; seteq-ish hasheq of fields whose constraints the decoder skips (DS)
                 eosz-nts easz-nts
                 maps           ; map descriptions of the table
                 vex-maps       ; map ids valid after C4 / 62: the table's "vex" / "evex" map
                 evex-maps      ; descriptions (XED xed_ild_map_valid_vex / _evex, map_info_rdr.py)
                 bcast-counts)) ; hasheqv BCAST value -> N, from the EMX_BROADCAST_1TO<N>_<bits> macros

;; compiled NT rule: guard = list of (field op value) checked at NT entry;
;; steps = lhs calls/captures in order; rhs = assignments in order
(struct crule (guard steps rhs) #:transparent)
;; compiled instruction form
(struct cform (iclass instr pattern operands iform key guard steps eosz-nts easz-nts) #:transparent)

;; ----------------------------------------------------------------------- tokens

(define (parse-value s)
  (cond
    [(regexp-match #px"^0[xX]([0-9a-fA-F]+)$" s) => (lambda (m) (string->number (cadr m) 16))]
    [(regexp-match #px"^0b([01_]+)$" s) => (lambda (m) (string->number (string-replace (cadr m) "_" "") 2))]
    [(regexp-match #px"^[0-9]+$" s) (string->number s)]
    ;; a few rules write NAME():  (trailing colon), e.g. OUTREG=YMM_R_64():
    [(regexp-match #px"^([A-Za-z0-9_]+)\\(\\):?$" s) => (lambda (m) (list 'nt (string->symbol (cadr m))))]
    [(equal? s "XED_REG_INVALID") 0]
    [else (string->symbol s)]))

;; expand macros (state bits) into primitive tokens
(define (expand-tokens macros toks)
  (append*
   (for/list ([t (in-list toks)])
     (cond [(hash-ref macros t #f) => (lambda (m) (expand-tokens macros m))]
           [else (list t)]))))

;; one lhs token -> step
;;   (guard F = v) (guard F != v)          constraint
;;   (call NT)                             nonterminal
;;   (bits n v) (bits-cap F n)             opcode / modrm bits (literal / captured)
;;   (lit F v)                             F[0b..] literal: a constraint on F
;;   (imm k bits) (disp bits)              immediate / displacement width request
;;   (true)                                otherwise
(define (lhs-token t)
  (cond
    [(member t '("otherwise" "true")) '(true)]
    [(regexp-match #px"^([A-Z_0-9]+)!=(.+)$" t)
     => (lambda (m) (list 'guard (string->symbol (cadr m)) '!= (parse-value (caddr m))))]
    [(regexp-match #px"^([A-Z_0-9]+)=(.+)$" t)
     => (lambda (m) (list 'guard (string->symbol (cadr m)) '= (parse-value (caddr m))))]
    [(regexp-match #px"^([A-Za-z0-9_]+)\\(\\)$" t) => (lambda (m) (list 'call (string->symbol (cadr m))))]
    [(regexp-match #px"^0[xX]([0-9a-fA-F]{2})$" t) => (lambda (m) (list 'bits 8 (string->number (cadr m) 16)))]
    [(regexp-match #px"^0b([01_]+)$" t)
     => (lambda (m) (define b (string-replace (cadr m) "_" "")) (list 'bits (string-length b) (string->number b 2)))]
    [(regexp-match #px"^UIMM([01])\\[i/([0-9]+)\\]$" t)
     => (lambda (m) (list 'imm (string->number (cadr m)) (string->number (caddr m))))]
    [(regexp-match #px"^DISP\\[[a-z]/([0-9]+)\\]$" t) => (lambda (m) (list 'disp (string->number (cadr m))))]
    [(regexp-match #px"^([A-Z_0-9]+)\\[0b([01_]+)\\]$" t)
     => (lambda (m) (define b (string-replace (caddr m) "_" ""))
          (list 'lit (string->symbol (cadr m)) (string-length b) (string->number b 2)))]
    ;; UIMM0[ssss_uuuu] (is4 register + 4 bits, SE_IMM8): captured immediate bits are read like UIMM0[i/8]
    [(regexp-match #px"^(UIMM[01])\\[([a-z_]+)\\]$" t)
     => (lambda (m) (list 'imm (if (equal? (cadr m) "UIMM0") 0 1) (string-length (string-replace (caddr m) "_" ""))))]
    [(regexp-match #px"^([A-Z_0-9]+)\\[([a-z_]+)\\]$" t)
     => (lambda (m) (list 'cap (string->symbol (cadr m)) (string-length (string-replace (caddr m) "_" ""))))]
    [else (list 'unknown t)]))

;; one rhs token -> action
(define (rhs-token t)
  (cond
    [(member t '("nothing" "true" "enc" "XED_RESET" "")) #f]
    [(equal? t "error") '(error)]
    [(regexp-match #px"^([A-Z_0-9]+)=(.+)$" t)
     => (lambda (m)
          (define v (parse-value (caddr m)))
          (cond
            [(and (pair? v) (eq? (car v) 'nt)) (list 'set-nt (string->symbol (cadr m)) (cadr v))]
            ;; F=ssss names bits captured on the left (ESRC=ssss in SE_IMM8); the ILD sets those fields
            [(and (symbol? v) (regexp-match? #px"^[a-z]+$" (symbol->string v))) #f]
            [else (list 'set (string->symbol (cadr m)) v)]))]
    [(regexp-match #px"^([A-Za-z0-9_]+)\\(\\)$" t) => (lambda (m) (list 'call (string->symbol (cadr m))))]
    [else (list 'unknown t)]))

(define (compile-rule macros r)
  (define lhs (map lhs-token (expand-tokens macros (car r))))
  (define rhs (filter values (map rhs-token (expand-tokens macros (cadr r)))))
  (crule (for/list ([s lhs] #:when (memq (car s) '(guard lit)))
           (if (eq? (car s) 'lit) (list 'guard (cadr s) '= (cadddr s)) s))
         (for/list ([s lhs] #:unless (memq (car s) '(guard lit true))) s)
         rhs))

;; ----------------------------------------------------------------------- build

(define (make-decoder table #:controls [controls default-controls])
  (define macros (hash-ref table 'macros))
  (define fields (hash-ref table 'fields))
  (define ignored
    (for/hasheq ([(k v) fields] #:when (equal? (caddr v) "DS")) (values (string->symbol k) #t)))
  (define nts
    (for/hasheq ([(k rules) (hash-ref table 'nts)])
      (values (string->symbol k) (for/vector ([r rules]) (compile-rule macros r)))))
  ;; NTs whose rules assign EOSZ / EASZ directly (XED: ild_nt.get_setting_nts)
  (define (setting-nts field)
    (for/hasheq ([(k rules) nts]
                 #:when (for*/or ([r rules] [a (crule-rhs r)])
                          (and (eq? (car a) 'set) (eq? (cadr a) field))))
      (values k #t)))
  (define eosz-nts (setting-nts 'EOSZ))
  (define easz-nts (setting-nts 'EASZ))
  (define widths
    (for/hasheq ([(k v) (hash-ref table 'widths)]) (values (string->symbol k) v)))
  (define registers
    (for/hasheq ([r (hash-ref table 'registers)])
      (values (string->symbol (string-append "XED_REG_" (car r))) (cdr r))))
  (define group->vv (hash "INSTRUCTIONS" 0 "AVX_INSTRUCTIONS" 1 "EVEX_INSTRUCTIONS" 2 "XOP_INSTRUCTIONS" 3))
  (define forms (make-hash))
  (define skipped '())
  (for* ([v (in-list (hash-ref table 'instructions))]
         [f (in-list (vector-ref v 9))])
    (define vv0 (hash-ref group->vv (vector-ref v 0) #f))
    (define cf (and vv0 (compile-form macros nts eosz-nts easz-nts v f vv0)))
    (cond
      [(not cf) (set! skipped (cons (list (vector-ref v 1) (car f)) skipped))]
      [else
       (for ([k (in-list (cform-key cf))])
         (hash-set! forms k (append (hash-ref forms k '()) (list cf))))]))
  (define modrm (derive-modrm forms))
  (define (space-maps space)              ; map description: (name space esc opcode id ...)
    (for/list ([m (in-list (hash-ref table 'maps))]
               #:when (and (equal? (list-ref m 1) space) (exact-integer? (list-ref m 4))))
      (list-ref m 4)))
  (decoder nts (for/hash ([(k v) forms]) (values k v)) modrm widths registers controls ignored
           eosz-nts easz-nts (hash-ref table 'maps) (space-maps "vex") (space-maps "evex")
           (for*/hasheqv ([(name body) (in-hash macros)]
                          [m (in-value (regexp-match #px"^EMX_BROADCAST_1TO([0-9]+)_[0-9]+$" (format "~a" name)))]
                          #:when m
                          [b (in-list body)]
                          [v (in-value (regexp-match #px"^BCAST=([0-9]+)$" (format "~a" b)))]
                          #:when v)
             (values (string->number (cadr v)) (string->number (cadr m))))))

;; names of the form's register operands that hold an address, at the address size (XED's
;; A_GPR_B / A_GPR_R nonterminals: umonitor eax under 67)
(define (insn-address-register-operands i)
  (for*/list ([tok (in-list (cform-operands (insn-form i)))]
              [m (in-value (regexp-match #px"^([A-Z0-9]+)=A_GPR_[A-Z]+\\(\\)" tok))]
              #:when m)
    (string->symbol (cadr m))))

;; pattern -> cform, or #f for patterns this decoder does not handle (3DNow!, KNC ...)
(define legacy-escapes '((#x0F #x38 2) (#x0F #x3A 3)))
(define (compile-form macros nts eosz-nts easz-nts v f vv0)
  (define toks (expand-tokens macros (car f)))
  (define steps (map lhs-token toks))
  (define guards (for/list ([s steps] #:when (eq? (car s) 'guard)) s))
  (define (guard-val field)
    (for/first ([g guards] #:when (and (eq? (cadr g) field) (eq? (caddr g) '=))) (cadddr g)))
  ;; the bit stream: opcode bytes, then the ModRM byte (MOD/REG/RM fields or a literal byte)
  (define bit-steps (for/list ([s steps] #:when (memq (car s) '(bits cap lit))
                                         #:unless (memq (cadr s) '(SIBSCALE SIBINDEX SIBBASE)))
                      s))
  (define vv (or (guard-val 'VEXVALID) vv0))
  ;; leading escape bytes give the legacy map; VEX/EVEX/REX2 forms name MAP=
  (define-values (map-no rest)
    (let loop ([bs bit-steps])
      (define bytes (for/list ([s bs] #:break (not (and (eq? (car s) 'bits) (= (cadr s) 8)))) (caddr s)))
      (cond
        [(guard-val 'MAP) => (lambda (m) (values m bs))]
        [(and (>= (length bytes) 3) (= (car bytes) #x0F) (assv (cadr bytes) '((#x38 . 2) (#x3A . 3))))
         (values (cdr (assv (cadr bytes) '((#x38 . 2) (#x3A . 3)))) (cddr bs))]
        [(and (>= (length bytes) 2) (= (car bytes) #x0F) (= (cadr bytes) #x0F))
         (values #f bs)]                                               ; 0F 0F: 3DNow!
        ;; 0F then the opcode, which may be a literal byte or bits + SRM (BSWAP: 0x0F 0b11001 SRM[rrr])
        [(and (pair? bytes) (= (car bytes) #x0F) (pair? (cdr bs))) (values 1 (cdr bs))]
        [else (values 0 bs)])))
  (cond
    [(not map-no) #f]
    [else
     ;; opcode: 8 bits = literal bits + captured field bits (SRM)
     (define-values (opc-mask opc-val after-opc)
       (let loop ([bs rest] [n 0] [mask 0] [val 0])
         (cond
           [(= n 8) (values mask val bs)]
           [(null? bs) (values #f #f '())]
           [else
            (match (car bs)
              [(list 'bits k b) (loop (cdr bs) (+ n k) (bitwise-ior (arithmetic-shift mask k) (sub1 (arithmetic-shift 1 k)))
                                      (bitwise-ior (arithmetic-shift val k) b))]
              [(list 'cap _ k) (loop (cdr bs) (+ n k) (arithmetic-shift mask k) (arithmetic-shift val k))]
              [(list 'lit _ k b) (loop (cdr bs) (+ n k) (bitwise-ior (arithmetic-shift mask k) (sub1 (arithmetic-shift 1 k)))
                                       (bitwise-ior (arithmetic-shift val k) b))])])))
     (cond
       [(not opc-mask) #f]
       [else
        ;; the byte after the opcode, when it is a literal byte, is the ModRM byte
        (define modrm-guards
          (match after-opc
            [(list (list 'bits 8 b) _ ...)
             (list (list 'guard 'MOD '= (arithmetic-shift b -6))
                   (list 'guard 'REG '= (bitwise-and (arithmetic-shift b -3) 7))
                   (list 'guard 'RM '= (bitwise-and b 7)))]
            [_ '()]))
        (define has-modrm
          (cond
            [(and (member "MOD[" (map (lambda (t) (if (>= (string-length t) 4) (substring t 0 4) t)) toks))
                  (not (member "MODRM()" toks))
                  (not (for/or ([t toks]) (regexp-match? #rx"VMODRM" t)))
                  (not (member "MOD=3" toks)))
             'ignore]
            [(or (member "MODRM()" toks) (for/or ([t toks]) (regexp-match? #rx"^MOD\\[" t))
                 (pair? modrm-guards))
             'yes]
            [else 'no]))
        (define key
          (for/list ([o (in-range 256)] #:when (= (bitwise-and o opc-mask) opc-val))
            (list vv map-no o)))
        (define lits (for/list ([s steps] #:when (eq? (car s) 'lit)
                                          #:unless (memq (cadr s) '()))
                       (list 'guard (cadr s) '= (cadddr s))))
        (define calls (for/list ([s steps] #:when (eq? (car s) 'call)) (cadr s)))
        (cform (string->symbol (vector-ref v 1)) v (car f) (cadr f) (caddr f) key
               (append guards lits modrm-guards)
               (append (for/list ([s steps] #:when (memq (car s) '(call imm disp unknown))) s)
                       (list (list 'has-modrm has-modrm)))
               (filter (lambda (c) (hash-ref eosz-nts c #f)) calls)
               (filter (lambda (c) (hash-ref easz-nts c #f)) calls))])]))

;; (vv map opcode) -> has-modrm, from the forms (XED pysrc/ild_modrm.py). Conflicts other than
;; UD0 (legacy map 1, 0xFF) take 'yes and are listed by modrm-conflicts in tests.
(define (derive-modrm forms)
  (for/hash ([(k fs) forms])
    (define vals (remove-duplicates (for/list ([f fs]) (cadr (last (cform-steps f))))))
    (values k (cond [(= (length vals) 1) (car vals)]
                    [(equal? k '(0 1 #xFF)) 'ud0]
                    [(memq 'yes vals) 'yes]
                    [else (car vals)]))))

;; ======================================================================= state

(define (fget s f) (hash-ref s f 0))

(define (guard-ok? dec s g)
  (match g
    [(list 'guard f op v)
     (or (hash-ref (decoder-ignored-fields dec) f #f)
         (let ([x (fget s f)])
           (if (eq? op '=) (equal? x v) (not (equal? x v)))))]))

;; evaluate a nonterminal: -> new state, or #f (no rule / error)
(define (eval-nt dec name s)
  (define rules (hash-ref (decoder-nts dec) name #f))
  (unless rules (error 'decode "unknown nonterminal ~a" name))
  (define r (for/first ([r (in-vector rules)]
                        #:when (for/and ([g (in-list (crule-guard r))]) (guard-ok? dec s g)))
              r))
  (and r
       (let* ([s (run-steps dec (crule-steps r) s)]
              [s (and s (run-rhs dec (crule-rhs r) s))])
         s)))

(define (run-steps dec steps s)
  (for/fold ([s s]) ([st (in-list steps)])
    #:break (not s)
    (match st
      [(list 'call n) (eval-nt dec n s)]
      [(list 'imm k bits) (hash-set s (if (= k 0) 'imm0-bits 'imm1-bits) bits)]
      [(list 'disp bits) (if (= 1 (fget s 'ild-disp)) s (hash-set s 'pending-disp bits))]
      [(list 'cap _ _) s]
      [(list 'has-modrm _) s]
      [(list 'unknown _) s]
      [_ s])))

(define (run-rhs dec acts s)
  (for/fold ([s s]) ([a (in-list acts)])
    #:break (not s)
    (match a
      [(list 'set f v) (hash-set s f v)]
      [(list 'set-nt f n) (let ([s2 (eval-nt dec n s)])
                            (and s2 (hash-set s2 f (fget s2 'OUTREG))))]
      [(list 'call n) (eval-nt dec n s)]
      [(list 'error) #f]
      [_ s])))

;; ======================================================================= ILD

(define (u8 bs i) (bytes-ref bs i))
(define (le bs i n signed?)
  (define v (for/fold ([v 0]) ([k (in-range n)]) (bitwise-ior v (arithmetic-shift (bytes-ref bs (+ i k)) (* 8 k)))))
  (if (and signed? (bitwise-bit-set? v (sub1 (* 8 n)))) (- v (arithmetic-shift 1 (* 8 n))) v))

(define prefix-bytes '(#x66 #x67 #x2E #x3E #x26 #x36 #x64 #x65 #xF0 #xF2 #xF3))

;; -> (values state pos) or (values #f reason)
(define (ild dec bs start end)
  (define max-end (min end (+ start 15)))
  (define s0
    (for/fold ([s (hasheq 'MODE 2 'SMODE 2 'REALMODE 0)]) ([(k v) (decoder-controls dec)])
      (hash-set s k v)))
  (let/ec return
    (define (fail why) (return #f why))
    (define (need p) (unless (< p max-end) (fail 'too-short)))
    ;; ---------------- prefixes
    (define-values (s pos)
      (let loop ([s s0] [p start] [rex 0] [first-f2f3 0] [last-f2f3 0] [seg 0] [nprefixes 0])
        (define (done)
          (let* ([s (if (> rex 0)
                        (hash-set* s 'REX 1 'REXW (bitwise-and (arithmetic-shift rex -3) 1)
                                   'REXR (bitwise-and (arithmetic-shift rex -2) 1)
                                   'REXX (bitwise-and (arithmetic-shift rex -1) 1)
                                   'REXB (bitwise-and rex 1))
                        s)]
                 [s (hash-set s 'REP (if (= 1 (fget s 'MODE_FIRST_PREFIX)) first-f2f3 last-f2f3))]
                 [s (hash-set s 'SEG_OVD (case seg [(#x2E) 1] [(#x3E) 2] [(#x26) 3] [(#x64) 4] [(#x65) 5] [(#x36) 6] [else 0]))]
                 [s (hash-set s 'NPREFIXES nprefixes)])
            (values s p)))
        (cond
          [(>= p max-end) (fail 'too-short)]
          [else
           (define b (u8 bs p))
           (define (next s #:rex [r 0] #:seg [sg seg] #:f1 [f1 first-f2f3] #:fl [fl last-f2f3])
             (loop s (add1 p) r f1 fl sg (add1 nprefixes)))
           (case b
             [(#x66) (next (hash-set* s 'OSZ 1 'PREFIX66 1))]
             [(#x67) (next (hash-set s 'ASZ 1))]
             [(#x2E) (next (hash-set (if (= 0 (fget s 'HINT3E)) (hash-set s 'HINT 1) s) 'PREFIX_SEG b))]
             [(#x3E) (next (hash-set (if (memv seg '(#x64 #x65)) s (hash-set* s 'HINT 2 'HINT3E 1)) 'PREFIX_SEG b))]
             [(#x26 #x36) (next (hash-set s 'PREFIX_SEG b))]
             [(#x64 #x65) (next (hash-set* s 'HINT 0 'HINT3E 0 'PREFIX_SEG b) #:seg b)]
             [(#xF0) (next (hash-set s 'LOCK 1))]
             [(#xF3) (next (hash-set s 'ILD_F3 1) #:fl 3 #:f1 (if (= first-f2f3 0) 3 first-f2f3))]
             [(#xF2) (next (hash-set s 'ILD_F2 1) #:fl 2 #:f1 (if (= first-f2f3 0) 2 first-f2f3))]
             [else
              (if (= (bitwise-and b #xF0) #x40)
                  (loop s (add1 p) b first-f2f3 last-f2f3 seg (add1 nprefixes))
                  (done))])])))
    ;; ---------------- VEX / EVEX / REX2 / legacy opcode
    (need pos)
    (define b (u8 bs pos))
    (define (vex-common s p)                     ; after the VEX/EVEX payload: opcode byte
      (need p)
      (when (= 1 (fget s 'REX)) (fail 'bad-rex-prefix))
      (when (or (= 1 (fget s 'PREFIX66)) (= 1 (fget s 'ILD_F2)) (= 1 (fget s 'ILD_F3)))
        (fail 'bad-legacy-prefix))
      (values (hash-set* s 'NOMINAL_OPCODE (u8 bs p) 'POS_NOMINAL_OPCODE p
                         'SRM (bitwise-and (u8 bs p) 7))
              (add1 p)))
    (define pp->vex-prefix #(0 1 3 2))
    (define-values (s2 pos2)
      (cond
        [(= b #xC5)
         (need (+ pos 2))
         (define p1 (u8 bs (+ pos 1)))
         (vex-common (hash-set* s 'REXR (bitwise-and (bitwise-not (arithmetic-shift p1 -7)) 1)
                                'VEXDEST3 (bitwise-and (arithmetic-shift p1 -6) 1)
                                'VEXDEST210 (bitwise-and (arithmetic-shift p1 -3) 7)
                                'VL (bitwise-and (arithmetic-shift p1 -2) 1)
                                'VEX_PREFIX (vector-ref pp->vex-prefix (bitwise-and p1 3))
                                'MAP 1 'VEXVALID 1)
                     (+ pos 2))]
        [(= b #xC4)
         (need (+ pos 3))
         (define p1 (u8 bs (+ pos 1)))
         (define p2 (u8 bs (+ pos 2)))
         (define map (bitwise-and p1 #x1F))
         (unless (memv map (decoder-vex-maps dec)) (fail 'bad-map))
         (vex-common (hash-set* s 'REXR (bitwise-and (bitwise-not (arithmetic-shift p1 -7)) 1)
                                'REXX (bitwise-and (bitwise-not (arithmetic-shift p1 -6)) 1)
                                'REXB (bitwise-and (bitwise-not (arithmetic-shift p1 -5)) 1)
                                'REXW (arithmetic-shift p2 -7)
                                'VEXDEST3 (bitwise-and (arithmetic-shift p2 -6) 1)
                                'VEXDEST210 (bitwise-and (arithmetic-shift p2 -3) 7)
                                'VL (bitwise-and (arithmetic-shift p2 -2) 1)
                                'VEX_PREFIX (vector-ref pp->vex-prefix (bitwise-and p2 3))
                                'MAP map 'VEXVALID 1)
                     (+ pos 3))]
        [(= b #x62)
         (need (+ pos 4))
         (define p1 (u8 bs (+ pos 1)))
         (define p2 (u8 bs (+ pos 2)))
         (define p3 (u8 bs (+ pos 3)))
         ;; APX layout of payload 1: map is 3 bits, bit 3 is REXB4 (decoder_supports_apx: 64-bit mode)
         (define map (bitwise-and p1 7))
         (unless (memv map (decoder-evex-maps dec)) (fail 'bad-map))
         (define mask (bitwise-and p3 7))
         (define z (arithmetic-shift p3 -7))
         (when (and (= mask 0) (= z 1)) (fail 'bad-z-aaa))
         (define s* (hash-set* s 'VEXVALID 2 'MAP map
                               'REXB4 (bitwise-and (arithmetic-shift p1 -3) 1)
                               'REXR (bitwise-and (bitwise-not (arithmetic-shift p1 -7)) 1)
                               'REXX (bitwise-and (bitwise-not (arithmetic-shift p1 -6)) 1)
                               'REXB (bitwise-and (bitwise-not (arithmetic-shift p1 -5)) 1)
                               'REXR4 (bitwise-and (bitwise-not (arithmetic-shift p1 -4)) 1)
                               'REXW (arithmetic-shift p2 -7)
                               'VEXDEST3 (bitwise-and (arithmetic-shift p2 -6) 1)
                               'VEXDEST210 (bitwise-and (arithmetic-shift p2 -3) 7)
                               'UBIT (bitwise-and (arithmetic-shift p2 -2) 1)
                               'VEX_PREFIX (vector-ref pp->vex-prefix (bitwise-and p2 3))
                               'ZEROING z
                               'LLRC (bitwise-and (arithmetic-shift p3 -5) 3)
                               'VL (bitwise-and (arithmetic-shift p3 -5) 3)
                               'BCRC (bitwise-and (arithmetic-shift p3 -4) 1)
                               'VEXDEST4 (bitwise-and (bitwise-not (arithmetic-shift p3 -3)) 1)
                               'MASK mask
                               'NF (bitwise-and (arithmetic-shift p3 -2) 1)
                               'ND (bitwise-and (arithmetic-shift p3 -4) 1)
                               'MUST_USE_EVEX 1))
         (define s** (if (= (bitwise-and p2 3) 1) (hash-set s* 'OSZ 1) s*))
         (define s*** (if (= map 4) (hash-set s** 'SCC (bitwise-and p3 15)) s**))
         (vex-common s*** (+ pos 4))]
        [(= b #xD5)
         (when (= 1 (fget s 'REX)) (fail 'bad-rex-prefix))
         (need (+ pos 2))
         (define r (u8 bs (+ pos 1)))
         (define p (+ pos 2))
         (values (hash-set* s 'REX2 1 'MAP (arithmetic-shift r -7)
                            'REXR4 (bitwise-and (arithmetic-shift r -6) 1)
                            'REXX4 (bitwise-and (arithmetic-shift r -5) 1)
                            'REXB4 (bitwise-and (arithmetic-shift r -4) 1)
                            'REXW (bitwise-and (arithmetic-shift r -3) 1)
                            'REXR (bitwise-and (arithmetic-shift r -2) 1)
                            'REXX (bitwise-and (arithmetic-shift r -1) 1)
                            'REXB (bitwise-and r 1)
                            'NOMINAL_OPCODE (u8 bs p) 'POS_NOMINAL_OPCODE p
                            'SRM (bitwise-and (u8 bs p) 7))
                 (add1 p))]
        [(= b #x0F)
         (need (+ pos 1))
         (define b2 (u8 bs (+ pos 1)))
         (cond
           [(memv b2 '(#x38 #x3A))
            (need (+ pos 2))
            (values (hash-set* s 'MAP (if (= b2 #x38) 2 3) 'NOMINAL_OPCODE (u8 bs (+ pos 2))
                               'POS_NOMINAL_OPCODE (+ pos 2) 'SRM (bitwise-and (u8 bs (+ pos 2)) 7))
                    (+ pos 3))]
           [(= b2 #x0F) (fail 'unsupported-3dnow)]
           [else
            (values (hash-set* s 'MAP 1 'NOMINAL_OPCODE b2 'POS_NOMINAL_OPCODE (+ pos 1)
                               'SRM (bitwise-and b2 7))
                    (+ pos 2))])]
        [else
         (values (hash-set* s 'MAP 0 'NOMINAL_OPCODE b 'POS_NOMINAL_OPCODE pos 'SRM (bitwise-and b 7))
                 (add1 pos))]))
    ;; ---------------- ModRM / SIB / ModRM-implied displacement
    (define key (list (fget s2 'VEXVALID) (fget s2 'MAP) (fget s2 'NOMINAL_OPCODE)))
    (define has-modrm
      (let ([m (hash-ref (decoder-modrm dec) key
                         ;; an empty VEX/EVEX map 0/1 slot takes the legacy map's answer
                         (lambda () (hash-ref (decoder-modrm dec) (list 0 (cadr key) (caddr key)) 'no)))])
        (if (eq? m 'ud0) (if (= 1 (fget s2 'MODE_SHORT_UD0)) 'no 'yes) m)))
    (cond
      [(eq? has-modrm 'no) (values (hash-set s2 'HAS_MODRM 0) pos2)]
      [else
       (need pos2)
       (define m (u8 bs pos2))
       (define mod (arithmetic-shift m -6))
       (define rm (bitwise-and m 7))
       (define s3 (hash-set* s2 'HAS_MODRM 1 'MODRM_BYTE m 'MOD mod 'REG (bitwise-and (arithmetic-shift m -3) 7)
                             'RM rm 'MOD3 (if (= mod 3) 1 0)))
       (when (and (= 2 (fget s3 'VEXVALID)) (= 3 (fget s3 'LLRC)))
         (when (or (not (= mod 3)) (= 0 (fget s3 'BCRC))) (fail 'bad-evex-ll)))
       (cond
         [(eq? has-modrm 'ignore) (values s3 (add1 pos2))]
         [else
          ;; 64-bit mode: 32- and 64-bit addressing share the ModRM/SIB displacement rules
          ;; (has_disp_regular / has_sib_table rows 1 and 2 are the same)
          (define disp-bytes (cond [(= mod 1) 1] [(= mod 2) 4] [(and (= mod 0) (= rm 5)) 4] [else 0]))
          (define has-sib (and (< mod 3) (= rm 4)))
          (define-values (s4 p4)
            (if has-sib
                (begin
                  (need (+ pos2 1))
                  (let ([sib (u8 bs (+ pos2 1))])
                    (values (hash-set* s3 'HAS_SIB 1 'SIBSCALE (arithmetic-shift sib -6)
                                       'SIBINDEX (bitwise-and (arithmetic-shift sib -3) 7)
                                       'SIBBASE (bitwise-and sib 7)
                                       'ild-sib-disp (if (and (= mod 0) (= (bitwise-and sib 7) 5)) 4 0))
                            (+ pos2 2))))
                (values s3 (add1 pos2))))
          (define db (max disp-bytes (fget s4 'ild-sib-disp)))
          (cond
            [(= db 0) (values s4 p4)]
            [else
             (unless (<= (+ p4 db) max-end) (fail 'too-short))
             (values (hash-set* s4 'DISP (le bs p4 db #t) 'DISP_WIDTH (* 8 db) 'ild-disp 1 'POS_DISP p4)
                     (+ p4 db))])])])))

;; ======================================================================= decode

(define (decode-insn dec bs start [end (bytes-length bs)])
  (define-values (s pos) (ild dec bs start end))
  (cond
    [(not s) (values #f pos)]
    [else
     (define key (list (fget s 'VEXVALID) (fget s 'MAP) (fget s 'NOMINAL_OPCODE)))
     (define cands (hash-ref (decoder-forms dec) key '()))
     (define max-end (min end (+ start 15)))
     ;; late_evex_scanner (APX): memory forms take UBIT=1 and REXX4 = ~U
     (define s0 (if (and (= 2 (fget s 'VEXVALID)) (= 0 (fget s 'MOD3)) (= 1 (fget s 'HAS_MODRM)))
                    (hash-set* s 'UBIT 1 'REXX4 (- 1 (fget s 'UBIT)))
                    s))
     (define results
       (for*/list ([f (in-list cands)]
                   [r (in-value (try-form dec f s0))]
                   #:when r)
         (cons f r)))
     (cond
       [(null? results) (values #f 'no-form)]
       [else
        (define f (car (car results)))
        (define st (cdr (car results)))
        ;; displacement not implied by ModRM, then immediates
        (let/ec return
          (define p pos)
          (define (take n signed?)
            (unless (<= (+ p n) max-end) (return #f 'too-short))
            (define v (le bs p n signed?))
            (set! p (+ p n))
            v)
          (define st1
            (let ([pd (fget st 'pending-disp)])
              (if (> pd 0)
                  (hash-set* st 'DISP (take (quotient pd 8) #t) 'DISP_WIDTH pd 'POS_DISP (- p (quotient pd 8)))
                  st)))
          (define st2
            (let ([ib (fget st1 'imm0-bits)])
              (if (> ib 0)
                  (let ([pi p] [v (take (quotient ib 8) #f)])
                    (hash-set* st1 'UIMM0 v 'POS_IMM pi 'IMM_WIDTH (if (> (fget st1 'IMM_WIDTH) 0) (fget st1 'IMM_WIDTH) ib)
                               'ESRC (if (= ib 8) (arithmetic-shift v -4) 0)))
                  st1)))
          (define st3
            (let ([ib (fget st2 'imm1-bits)])
              (if (> ib 0) (hash-set st2 'UIMM1 (take (quotient ib 8) #f)) st2)))
          (define len (- p start))
          (define final (finalize dec f st3))
          (define ops (and (not (symbol? final)) (eval-operands dec f final)))
          (cond
            [(symbol? final) (values #f final)]
            ;; a register lookup without a rule, or one that yields XED_REG_ERROR (mov cr5): XED
            ;; reports XED_ERROR_BAD_REGISTER
            [(for/or ([o (in-list ops)]) (and (eq? (opnd-kind o) 'reg) (memq (opnd-value o) '(ERROR XED_REG_ERROR))))
             (values #f 'bad-register)]
            [else
             (define v (cform-instr f))
             (values (insn (cform-iclass f) len (subbytes bs start p)
                           ops
                           f final (sub1 (length results))
                           (vector-ref v 7) (vector-ref v 6) (vector-ref v 5) (vector-ref v 4)
                           (hash-ref (decoder-bcast-counts dec) (fget final 'BCAST) #f))
                     #f)]))])]))

;; post-decode checks of xed-decode.c (xed_decode_finalize_operand_storage_fields)
(define (finalize dec f st)
  (define attrs (vector-ref (cform-instr f) 6))
  (cond
    [(and (= 1 (fget st 'LOCK)) (not (member "LOCKED" attrs))) 'bad-lock-prefix]
    [else st]))

;; -> final state or #f
(define (try-form dec f s0)
  ;; EOSZ / EASZ from the pattern's binding NTs, else the spine's defaults
  (define (bind field nts default s)
    (define ns (if (null? nts) (list default) nts))
    (define r (for/fold ([r s]) ([n ns]) #:break (not r) (eval-nt dec n r)))
    (and r (hash-set s field (fget r field))))
  (define s1 (bind 'EOSZ (cform-eosz-nts f) 'OSZ_NONTERM s0))
  (define s2 (and s1 (bind 'EASZ (cform-easz-nts f) 'ASZ_NONTERM s1)))
  (and s2
       (for/and ([g (in-list (cform-guard f))]) (guard-ok? dec s2 g))
       (run-steps dec (cform-steps f) s2)))

;; ======================================================================= operands

;; width code -> bytes for the current EOSZ (index 1:16 2:32 3:64)
(define (width-bytes dec w eosz)
  (define e (hash-ref (decoder-widths dec) w #f))
  (and e
       (let* ([ws (cadr e)]
              [v (list-ref ws (case eosz [(1) 0] [(2) 1] [(3) 2] [else 1]))])
         (if (pair? v) (/ (cadr v) 8) v))))

(define (eval-operands dec f st)
  (for*/list ([tok (in-list (cform-operands f))]
              [o (in-value (eval-operand dec tok st))]
              #:when o)
    o))

(define (eval-operand dec tok st)
  (define parts (string-split tok ":"))
  (define head (car parts))
  (define-values (name lookup)
    (match (regexp-match #px"^([A-Z_0-9]+)(?:=(.*))?$" head)
      [(list _ n l) (values (string->symbol n) l)]
      [_ (values (string->symbol head) #f)]))
  (define rest (cdr parts))
  (define vis (or (for/first ([p rest] #:when (member p '("SUPP" "IMPL" "EXPL" "ECOND"))) (string->symbol p)) 'EXPL))
  ;; a write mask (MASK1 / MASKNOT0 lookup) without a TXT= annotation (stores, compares into k) is
  ;; marked MASK, so a printer can treat every write mask alike
  (define txt (or (for/first ([p rest] #:when (regexp-match? #rx"^TXT=" p)) (string->symbol (substring p 4)))
                  (and lookup (regexp-match? #rx"^MASK(1|NOT0)\\(\\)$" lookup) 'MASK)))
  (define attrs (filter (lambda (p) (not (or (member p '("SUPP" "IMPL" "EXPL" "ECOND")) (regexp-match? #rx"^TXT=" p)))) rest))
  (define action (and (pair? attrs) (string->symbol (car attrs))))
  (define width (and (> (length attrs) 1) (string->symbol (cadr attrs))))
  (define xtype (and (> (length attrs) 2) (caddr attrs)))
  ;; width 0 ("vv": EVEX vector of variable size) is NELEM * ELEMENT_SIZE (avx512-operand-widths.txt)
  (define bits (and width (let ([b (width-bytes dec width (fget st 'EOSZ))])
                            (cond [(not b) #f]
                                  [(and (= b 0) (> (fget st 'NELEM) 0)) (* (fget st 'NELEM) (fget st 'ELEMENT_SIZE))]
                                  [else (* 8 b)]))))
  (define (reg-of l)
    (cond
      [(not l) (fget st name)]
      [(regexp-match #px"^([A-Za-z0-9_]+)\\(\\)$" l)
       => (lambda (m) (let ([s2 (eval-nt dec (string->symbol (cadr m)) st)]) (if s2 (fget s2 'OUTREG) 'ERROR)))]
      [else (parse-value l)]))
  (define sname (symbol->string name))
  (cond
    [(regexp-match? #rx"^REG[0-9]$" sname)
     (define r (reg-of lookup))
     ;; width from the register itself when the operand gives none (REG0=GPRv_B():rw)
     (define rbits (or bits (let ([e (hash-ref (decoder-registers dec) r #f)]) (and e (cadr e)))))
     (opnd name 'reg r vis action width rbits xtype txt)]
    [(regexp-match? #rx"^(BASE[01]|INDEX|SEG[01]|OUTREG)$" sname)
     (opnd name 'reg (reg-of lookup) vis action width bits xtype txt)]
    [(memq name '(MEM0 MEM1 AGEN))
     (define n (if (eq? name 'MEM1) 1 0))
     (define dw (fget st 'DISP_WIDTH))
     (define raw (fget st 'DISP))
     ;; EVEX disp8*N (xed-operand-values-interface-uisa.c)
     (define disp (if (and (= dw 8) (> (fget st 'NELEM) 0))
                      (* raw (quotient (* (fget st 'NELEM) (fget st 'ELEMENT_SIZE)) 8))
                      raw))
     (opnd name (if (eq? name 'AGEN) 'agen 'mem)
           (mem (fget st (if (= n 0) 'SEG0 'SEG1)) (fget st (if (= n 0) 'BASE0 'BASE1))
                (if (= n 0) (fget st 'INDEX) 0) (if (= n 0) (fget st 'SCALE) 1)
                (if (= n 0) disp 0) (if (= n 0) dw 0))
           vis action width bits xtype txt)]
    [(eq? name 'IMM0)
     (define w (fget st 'IMM_WIDTH))
     (define v (fget st 'UIMM0))
     (define signed (and (= 1 (fget st 'IMM0SIGNED)) (> w 0) (bitwise-bit-set? v (sub1 w))))
     (opnd name 'imm (if lookup (parse-value lookup) (if signed (- v (arithmetic-shift 1 w)) v))
           vis action width bits xtype txt)]
    [(eq? name 'IMM1) (opnd name 'imm (fget st 'UIMM1) vis action width bits xtype txt)]
    [(eq? name 'RELBR) (opnd name 'relbr (fget st 'DISP) vis action width bits xtype txt)]
    [(eq? name 'PTR) (opnd name 'ptr (list (fget st 'UIMM0) (fget st 'DISP)) vis action width bits xtype txt)]
    [else (opnd name 'other (if lookup lookup (fget st name)) vis action width bits xtype txt)]))

;; ------------------------------------------------------------
;; 接口 (docs/system-design.md §2): x86/component/decode.rkt 实现, driver/wiring-x86.rkt 装进系统
;;   (x86-decode-one bs start [end])  -> (values insn #f) | (values #f reason)
;;   (x86-decode-ready?)              -> #t when the decoder table is where it is looked for
;;   (x86-decode-load!)               loads it now, raising exn:fail:x86-data (x86/util/data-file.rkt)
;;                                    when it is not there; the message names the path
;; ------------------------------------------------------------
(require "../../system/util/interface.rkt")
(provide (struct-out x86-decode-impl)
         x86-decode-one
         x86-decode-ready?
         x86-decode-load!)
(define-interface x86-decode
  (x86-decode-one bs start [end])
  (x86-decode-ready?)
  (x86-decode-load!))

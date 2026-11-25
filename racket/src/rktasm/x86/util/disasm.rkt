#lang racket/base

;; Intel-syntax text for a decoded instruction (x86/util/decode.rkt), in the style of
;; llvm-objdump --x86-asm-syntax=intel (so the two can be compared line by line):
;;   mnemonic: XED ICLASS, lower case, with the condition codes and suffixes spelled the way
;;             LLVM spells them (JZ -> je, JNBE -> ja, ADD_LOCK -> lock add, REP_MOVSB -> rep movsb,
;;             MOVSD_XMM -> movsd ...)
;;   operands: explicit and implicit registers (XED visibility EXPL / IMPL: and eax, imm; shl r, cl),
;;             not implicit immediates (shr eax, not shr eax, 1), and implicit ST0 only in the two-operand
;;             x87 register forms (fucomi st, st(1); fadd st(1), st) as LLVM does; explicit ST(i) is st(i),
;;             implicit ST0 is st
;;   immediates: as LLVM shows them: an 8-bit immediate of a byte operation or a signed one is signed,
;;             a 64-bit one is signed, a signed 16/32-bit one below a 64-bit operation is unsigned
;;   movabs:   MOV with a 64-bit immediate or a 64-bit absolute address (LLVM's name)
;;   memory:   "<size> ptr <seg>:[base + index*scale +/- disp]", RIP-relative kept as rip
;;   numbers:  hex, branch targets as absolute addresses (given the instruction's address)

(require racket/string racket/list racket/match
         "decode.rkt")

(provide insn->intel
         reg-name
         iclass->mnemonic)

;; ---------------------------------------------------------------- names

(define (reg-name r)
  (cond
    [(and (integer? r) (= r 0)) #f]
    [(symbol? r)
     (define s (string-downcase (regexp-replace #rx"^XED_REG_" (symbol->string r) "")))
     (cond
       [(regexp-match #px"^st([0-7])$" s) => (lambda (m) (format "st(~a)" (cadr m)))]
       [(regexp-match #px"^mmx([0-7])$" s) => (lambda (m) (format "mm~a" (cadr m)))]
       [else s])]
    [else (format "~a" r)]))

(define cc-llvm
  '(("O" . "o") ("NO" . "no") ("B" . "b") ("NB" . "ae") ("Z" . "e") ("NZ" . "ne") ("BE" . "be")
    ("NBE" . "a") ("S" . "s") ("NS" . "ns") ("P" . "p") ("NP" . "np") ("L" . "l") ("NL" . "ge")
    ("LE" . "le") ("NLE" . "g")))

(define renamed '((FUCOMIP . "fucompi") (FCOMIP . "fcompi") (XLAT . "xlatb") (FWAIT . "wait")
                  (SYSRET64 . "sysretq") (SYSEXIT64 . "sysexitq") (PREFETCH_EXCLUSIVE . "prefetch")
                  (CALL_FAR . "call") (JMP_FAR . "jmp") (RET_FAR . "retf")))
(define (iclass->mnemonic ic [disasm #f])
  (define s (symbol->string ic))
  (cond
    [(assq ic renamed) => cdr]
    [disasm disasm]
    [(regexp-match #px"^(J|CMOV|SET)(N?[A-Z]+)$" s)
     => (lambda (m)
          (define cc (assoc (caddr m) cc-llvm))
          (if (and cc (not (member s '("JMP" "JCXZ" "JECXZ" "JRCXZ" "SETSSBSY" "JMPABS"))))
              (string-append (string-downcase (cadr m)) (cdr cc))
              (string-downcase s)))]
    [(regexp-match #px"^CMP(N?[A-Z]+)XADD$" s)
     => (lambda (m) (define cc (assoc (cadr m) cc-llvm))
          (if cc (string-append "cmp" (cdr cc) "xadd") (string-downcase s)))]
    [(regexp-match #px"^(.*)_LOCK$" s) => (lambda (m) (string-append "lock " (string-downcase (cadr m))))]
    [(regexp-match #px"^(REP|REPE|REPNE)_(.*)$" s)
     => (lambda (m) (string-append (if (string=? (cadr m) "REPNE") "repne" "rep") " " (string-downcase (caddr m))))]
    [(regexp-match #px"^(.*)_(NEAR|XMM|SSE4|CR|DR)$" s) => (lambda (m) (string-downcase (cadr m)))]
    [else (string-downcase s)]))

(define ptr-names
  '((8 . "byte") (16 . "word") (32 . "dword") (48 . "fword") (64 . "qword") (80 . "tbyte")
    (128 . "xmmword") (256 . "ymmword") (512 . "zmmword")))

(define (hex n)
  (if (< n 0) (format "-0x~a" (number->string (- n) 16)) (format "0x~a" (number->string n 16))))

;; ---------------------------------------------------------------- operands

(define (mem->string m bits agen? seg-ovd [riz #f])
  (match-define (mem seg0 base index scale disp dw) m)
  (define seg (or seg-ovd seg0))
  (define b (reg-name base))
  ;; a SIB byte with index 100 (no index) and a nonzero scale: LLVM keeps it visible as N*riz
  (define i (or (reg-name index) (and riz "riz")))
  (define scale* (if (and (not (reg-name index)) riz) riz scale))
  (define terms
    (append (if b (list b) '())
            (if i (list (if (or (and scale* (> scale* 1)) (not b)) (format "~a*~a" (max 1 (or scale* 1)) i) i)) '())))
  (define body
    (cond
      ;; an absolute address is signed, like every other displacement (LLVM prints the int64)
      [(null? terms) (hex (if (and (= dw 64) (>= disp (expt 2 63))) (- disp (expt 2 64)) disp))]
      [(= disp 0) (string-join terms " + ")]
      [(< disp 0) (format "~a - ~a" (string-join terms " + ") (hex (- disp)))]
      [else (format "~a + ~a" (string-join terms " + ") (hex disp))]))
  (define segs (let ([s (reg-name seg)]) (if s (string-append s ":") "")))
  (define size (and (not agen?) bits (assv bits ptr-names)))
  (string-append (if size (string-append (cdr size) " ptr ") "") segs "[" body "]"))

;; LLVM's immediate text (X86 disassembler translateImmediate + printer):
;;   8-bit:  signed when the operation is 8-bit or the immediate is signed (i8imm), else unsigned (u8imm)
;;   64-bit: signed
;;   16/32-bit: a negative (sign-extended) value is shown unsigned at the operation size below 64
;;   no operation size (ret imm16, enter, push): signed at the immediate's width
;;   shift / rotate counts are unsigned (u8imm)
(define shifts '(SHL SHR SAR ROL ROR RCL RCR SAL))
(define (imm-value o op-bits [ic #f])
  (define v (opnd-value o))
  (define w (opnd-bits o))
  (define (signed v w) (if (>= v (arithmetic-shift 1 (sub1 w))) (- v (arithmetic-shift 1 w)) v))
  (cond
    [(memq ic (list* 'INT 'IN 'OUT shifts)) (if (< v 0) (+ v 256) v)]
    [(and (not op-bits) (memv w '(8 16 32))) (signed (if (< v 0) (+ v (arithmetic-shift 1 w)) v) w)]
    [(eqv? w 8) (if (or (< v 0) (eqv? op-bits 8)) (if (>= v 128) (- v 256) v) v)]
    [(eqv? w 64) (if (>= v (expt 2 63)) (- v (expt 2 64)) v)]
    [(and (< v 0) op-bits (< op-bits 64)) (+ v (arithmetic-shift 1 op-bits))]
    [else v]))

(define (operand->string o addr len op-bits seg-ovd [ic #f] [riz #f])
  (match (opnd-kind o)
    ['reg (if (and (eq? (opnd-vis o) 'IMPL) (eq? (opnd-value o) 'XED_REG_ST0)) "st" (reg-name (opnd-value o)))]
    ['mem (mem->string (opnd-value o) (opnd-bits o) #f (and (eq? (opnd-name o) 'MEM0) seg-ovd) (and (eq? (opnd-name o) 'MEM0) riz))]
    ['agen (mem->string (opnd-value o) #f #t seg-ovd (and (eq? (opnd-name o) 'AGEN) riz))]
    ['imm (hex (imm-value o op-bits ic))]
    ['relbr (hex (+ addr len (opnd-value o)))]
    ['ptr (format "~a:~a" (hex (car (opnd-value o))) (hex (cadr (opnd-value o))))]
    [_ #f]))

;; -> "mnemonic op, op" (tab between mnemonic and operands, as llvm-objdump)
;; implicit x87 ST0 is shown only in LLVM's two-register x87 forms (fucomi st, st(1); fadd st(1), st)
(define (x87? r) (and (symbol? r) (regexp-match? #rx"^XED_REG_ST[0-7]$" (symbol->string r))))
(define x87-two-register
  '(FADD FADDP FSUB FSUBP FSUBR FSUBRP FMUL FMULP FDIV FDIVP FDIVR FDIVRP FCOMI FCOMIP FUCOMI FUCOMIP
    FCMOVB FCMOVE FCMOVBE FCMOVU FCMOVNB FCMOVNE FCMOVNBE FCMOVNU))
(define (shown? o ops [ic #f])
  (case (opnd-vis o)
    [(EXPL) #t]
    [(IMPL)
     (and (eq? (opnd-kind o) 'reg)
          (or (not (x87? (opnd-value o)))
              (and (memq ic x87-two-register)
                   (for/or ([p (in-list ops)])
                     (and (eq? (opnd-vis p) 'EXPL) (eq? (opnd-kind p) 'reg) (x87? (opnd-value p)))))))]
    [else #f]))

;; string instructions: LLVM shows their (XED-suppressed) operands
;;   movs: dst, src  stos: dst, acc  lods: acc, src  scas: acc, dst  cmps: src, dst  ins: dst, dx  outs: dx, src
(define (string-operands i seg-ovd)
  (define m (regexp-match #px"^(?:REP|REPE|REPNE)?_?(MOVS|STOS|LODS|SCAS|CMPS|INS|OUTS)([BWDQ])$"
                          (symbol->string (insn-iclass i))))
  (and m
       (let* ([sz (cadr (assoc (caddr m) '(("B" 8) ("W" 16) ("D" 32) ("Q" 64))))]
              [ptr (cdr (assv sz ptr-names))]
              [a32? (= 1 (hash-ref (insn-state i) 'ASZ 0))]
              [di (if a32? "edi" "rdi")] [si (if a32? "esi" "rsi")]
              [dst (format "~a ptr es:[~a]" ptr di)]
              [src (format "~a ptr ~a[~a]" ptr (if seg-ovd (string-append (reg-name seg-ovd) ":") "") si)]
              [acc (case sz [(8) "al"] [(16) "ax"] [(32) "eax"] [(64) "rax"])])
         (case (cadr m)
           [("MOVS") (list dst src)] [("STOS") (list dst acc)] [("LODS") (list acc src)]
           [("SCAS") (list acc dst)] [("CMPS") (list src dst)] [("INS") (list dst "dx")]
           [("OUTS") (list "dx" src)]))))

;; LLVM writes the implicit xmm0 of these
(define xmm0-shown '(SHA256RNDS2 BLENDVPS BLENDVPD PBLENDVB))
;; EVEX decorations (XED TXT= annotations): {kN} {z} after the destination, {1toN} after a
;; broadcast memory operand, {rn-sae} / {sae} as an operand after the one that carries it
(define (mask-decoration? o) (memq (opnd-txt o) '(ZEROSTR MASK)))
(define (round-text st)
  (case (hash-ref st 'ROUNDC 0)
    [(1) "{rn-sae}"] [(2) "{rd-sae}"] [(3) "{ru-sae}"] [(4) "{rz-sae}"]
    [else (and (= 1 (hash-ref st 'SAE 0)) "{sae}")]))

(define (insn->intel i [addr 0])
  (define st (insn-state i))
  ;; the segment prefix as written (LLVM shows cs:/ds:/es:/ss: even where 64-bit mode ignores them)
  (define seg-ovd
    (case (hash-ref st 'PREFIX_SEG 0)
      [(#x2E) 'XED_REG_CS] [(#x3E) 'XED_REG_DS] [(#x26) 'XED_REG_ES] [(#x64) 'XED_REG_FS] [(#x65) 'XED_REG_GS] [(#x36) 'XED_REG_SS]
      [else #f]))
  (define all (insn-operands i))
  ;; operation size: the first explicit or implicit register / memory operand's width
  (define op-bits
    (for/first ([o (in-list all)]
                #:when (and (memq (opnd-vis o) '(EXPL IMPL)) (memq (opnd-kind o) '(reg mem)) (opnd-bits o)
                            (not (mask-decoration? o))))
      (opnd-bits o)))
  ;; SIB with index 100 and no REX.X: no index register. LLVM shows it as riz when the SIB byte is
  ;; not needed: a nonzero scale, or scale 1 with a base other than rsp / r12 (the SIB that has no
  ;; base, mod 00 base 101, is needed for an absolute disp32)
  (define riz (and (= 1 (hash-ref st 'HAS_SIB 0)) (= 4 (hash-ref st 'SIBINDEX 0)) (= 0 (hash-ref st 'REXX 0))
                   (= 0 (hash-ref st 'REXX4 0)) (not (= 2 (hash-ref st 'VEXVALID 0)))
                   (or (> (hash-ref st 'SIBSCALE 0) 0)
                       (not (or (= 4 (hash-ref st 'SIBBASE 0))
                                (and (= 5 (hash-ref st 'SIBBASE 0)) (= 0 (hash-ref st 'MOD 0))))))
                   (expt 2 (hash-ref st 'SIBSCALE 0))))
  (define vl-bits (case (hash-ref st 'VL 0) [(0) 128] [(1) 256] [(2) 512] [else 128]))
  (define bcast? (and (= 2 (hash-ref st 'VEXVALID 0)) (= 1 (hash-ref st 'BCRC 0)) (not (= 3 (hash-ref st 'MOD 0)))))
  (define rounding #f)                       ; {rn-sae} ... goes last, as LLVM prints it
  (define texts0
    (let loop ([os all] [acc '()])           ; acc: reversed list of strings
      (cond
        [(null? os) (reverse acc)]
        [else
         (define o (car os))
         (cond
           [(mask-decoration? o)
            (define k (opnd-value o))
            (define deco (string-append
                          (if (and (symbol? k) (not (eq? k 'XED_REG_K0))) (format " {~a}" (reg-name k)) "")
                          (if (and (= 1 (hash-ref st 'ZEROING 0)) (symbol? k) (not (eq? k 'XED_REG_K0))) " {z}" "")))
            (loop (cdr os) (if (and (pair? acc) (not (string=? deco "")))
                               (cons (string-append (car acc) deco) (cdr acc))
                               acc))]
           [(or (shown? o all (insn-iclass i))
                (and (eq? (opnd-value o) 'XED_REG_XMM0) (memq (insn-iclass i) xmm0-shown)))
            (define txt0 (operand->string o addr (insn-length i) op-bits seg-ovd (insn-iclass i) riz))
            (define txt
              (and txt0
                   (if (and bcast? (eq? (opnd-kind o) 'mem) (eq? (opnd-txt o) 'BCASTSTR)
                            (> (hash-ref st 'ELEMENT_SIZE 0) 0))
                       (format "~a{1to~a}" txt0 (quotient vl-bits (hash-ref st 'ELEMENT_SIZE)))
                       txt0)))
            (define rnd (and (memq (opnd-txt o) '(ROUNDC SAESTR)) (round-text st)))
            (when rnd (set! rounding rnd))
            (loop (cdr os) (append (if txt (list txt) '()) acc))]
           [else (loop (cdr os) acc)])])))
  ;; {rn-sae} / {sae}: last, but before a trailing immediate (vrndscaless ..., {sae}, 0xa1)
  (define texts
    (cond
      [(not rounding) texts0]
      [(and (pair? texts0) (regexp-match? #px"^-?0x[0-9a-f]+$" (last texts0)))
       (append (drop-right texts0 1) (list rounding (last texts0)))]
      [else (append texts0 (list rounding))]))
  (define alias (predicate-alias i))
  (define mn
    (if (and (eq? (insn-iclass i) 'MOV)
             (for/or ([o (in-list all)])
               (or (and (eq? (opnd-kind o) 'imm) (eqv? (opnd-bits o) 64))
                   (and (eq? (opnd-kind o) 'mem) (eqv? (mem-disp-width (opnd-value o)) 64)))))
        "movabs"
        (cond
          [alias (car alias)]
          ;; REX.W far return / sysexit: LLVM's q forms
          [(and (memq (insn-iclass i) '(RET_FAR SYSEXIT)) (= 1 (hash-ref st 'REXW 0)))
           (string-append (iclass->mnemonic (insn-iclass i) (insn-disasm i)) "q")]
          [else (iclass->mnemonic (insn-iclass i) (insn-disasm i))])))
  ;; an alias absorbs the predicate immediate (the last operand)
  (define texts*
    (cond
      ;; 86/87 register form: LLVM puts the ModRM.reg register first
      [(and (eq? (insn-iclass i) 'XCHG) (= 2 (length texts)) (= 3 (hash-ref st 'MOD 0))
            (memv (hash-ref st 'NOMINAL_OPCODE 0) '(#x86 #x87)) (= 0 (hash-ref st 'MAP 0)) (= 0 (hash-ref st 'VEXVALID 0)))
       (reverse texts)]
      [alias (drop-right texts 1)]
      [(string-operands i seg-ovd) => values]
      ;; 91-97: LLVM puts the accumulator first
      [(and (eq? (insn-iclass i) 'XCHG) (= 2 (length texts)) (= (bytes-length (insn-bytes i)) (add1 (hash-ref (insn-state i) 'POS_NOMINAL_OPCODE 0)))
            (<= #x91 (hash-ref (insn-state i) 'NOMINAL_OPCODE 0) #x97) (= 0 (hash-ref (insn-state i) 'MAP 0)))
       (reverse texts)]
      ;; no size: far call / jmp through memory, descriptor-table loads and stores
      [(memq (insn-iclass i) '(CALL_FAR JMP_FAR SIDT SGDT LIDT LGDT LFS LGS LSS))
       (map (lambda (t) (regexp-replace #rx"^[a-z]+ ptr " t "")) texts)]
      ;; cache-line operands (XED width mprefetch, 64 bytes): LLVM says byte
      [(for/or ([o (in-list all)]) (eq? (opnd-width o) 'mprefetch))
       (map (lambda (t) (regexp-replace #rx"^zmmword ptr " t "byte ptr ")) texts)]
      [else texts]))
  ;; LLVM's pseudo prefixes: {vex} where an EVEX form has the same name (AVX-VNNI, AVX-IFMA ...),
  ;; {nf} for APX no-flags forms
  (define pseudo
    (string-append
     (if (and (= 1 (hash-ref st 'VEXVALID 0))
              (member (format "~a" (insn-extension i)) '("AVX_VNNI" "AVX_IFMA")))
         "{vex} " "")
     (if (and (= 2 (hash-ref st 'VEXVALID 0)) (= 4 (hash-ref st 'MAP 0)) (= 1 (hash-ref st 'NF 0))) "{nf} " "")))
  (define mn* (string-append pseudo mn))
  (if (null? texts*) mn* (string-append mn* "\t" (string-join texts* ", "))))

;; LLVM's predicate aliases: cmp{ps,pd,ss,sd} imm 0-7 (VEX/EVEX vcmp 0-31), vpcmp{,u}{b,w,d,q} 0-7
;; (3 and 7 have no alias) -> (mnemonic) or #f. (LLVM 23 prints pclmulqdq with its immediate.)
(define cmp-preds
  #("eq" "lt" "le" "unord" "neq" "nlt" "nle" "ord" "eq_uq" "nge" "ngt" "false" "neq_oq" "ge" "gt" "true"
    "eq_os" "lt_oq" "le_oq" "unord_s" "neq_us" "nlt_uq" "nle_uq" "ord_s" "eq_us" "nge_uq" "ngt_uq" "false_os"
    "neq_os" "ge_oq" "gt_oq" "true_us"))
(define vpcmp-preds #("eq" "lt" "le" #f "neq" "nlt" "nle" #f))
(define (predicate-alias i)
  (define ic (symbol->string (insn-iclass i)))
  (define imm (for/last ([o (in-list (insn-operands i))] #:when (and (eq? (opnd-kind o) 'imm) (eq? (opnd-vis o) 'EXPL)))
                (opnd-value o)))
  (cond
    [(not imm) #f]
    [(regexp-match #px"^(V?)CMP(PS|PD|SS|SD)(_XMM)?$" ic)
     => (lambda (m)
          (and (< imm (if (string=? (cadr m) "V") 32 8))
               (list (string-append (string-downcase (cadr m)) "cmp" (vector-ref cmp-preds imm)
                                    (string-downcase (caddr m))))))]
    [(regexp-match #px"^VPCMP(U?)(B|W|D|Q)$" ic)
     => (lambda (m)
          (define p (and (< imm 8) (vector-ref vpcmp-preds imm)))
          (and p (list (string-append "vpcmp" p (string-downcase (cadr m)) (string-downcase (caddr m))))))]
    [else #f]))

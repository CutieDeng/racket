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
;;   memory:   "<size> ptr <seg>:[base + index*scale +/- disp]", RIP-relative kept as rip; a SIB
;;             without index shown as riz (eiz under 67) where LLVM shows it
;;   prefixes: lock, rep / repne, xacquire / xrelease, addr32 where LLVM prints them (insn->intel)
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

(define (mem->string m bits agen? seg-ovd [riz #f] [moffs? #f])
  (match-define (mem seg0 base index scale disp dw) m)
  (define seg (or seg-ovd seg0))
  (define b (reg-name base))
  ;; a SIB byte with index 100 (no index) and a nonzero scale: LLVM keeps it visible as N*riz
  ;; (N*eiz under 67); riz is (scale . "riz" | "eiz")
  (define i (or (reg-name index) (and riz (cdr riz))))
  (define scale* (if (and (not (reg-name index)) riz) (car riz) scale))
  (define terms
    (append (if b (list b) '())
            (if i (list (if (or (and scale* (> scale* 1)) (not b)) (format "~a*~a" (max 1 (or scale* 1)) i) i)) '())))
  (define body
    (cond
      ;; an absolute address is signed, like every other displacement (LLVM prints the int64),
      ;; except a 32-bit moffs (67 A0-A3), which LLVM holds as an unsigned immediate
      [(null? terms)
       (hex (cond [(and (= dw 64) (>= disp (expt 2 63))) (- disp (expt 2 64))]
                  [(and moffs? (= dw 32) (< disp 0)) (+ disp (expt 2 32))]
                  [else disp]))]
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
;;   no operation size (ret imm16, enter, push): signed at the immediate's width, except the
;;             16-bit forms LLVM has for 66 push imm16 / 66 ret[f] imm16 (PUSH16i, RET16, LRET16:
;;             u16imm), unsigned
;;   shift / rotate counts are unsigned (u8imm)
(define shifts '(SHL SHR SAR ROL ROR RCL RCR SAL))
(define imm16-unsigned-with-66 '(PUSH RET_NEAR RET_FAR))
(define (imm-value o op-bits [ic #f] [osz16? #f])
  (define v (opnd-value o))
  (define w (opnd-bits o))
  (define (signed v w) (if (>= v (arithmetic-shift 1 (sub1 w))) (- v (arithmetic-shift 1 w)) v))
  (cond
    [(memq ic (list* 'INT 'IN 'OUT shifts)) (if (< v 0) (+ v 256) v)]
    [(and (not op-bits) (eqv? w 16) osz16? (memq ic imm16-unsigned-with-66)) (if (< v 0) (+ v 65536) v)]
    [(and (not op-bits) (memv w '(8 16 32))) (signed (if (< v 0) (+ v (arithmetic-shift 1 w)) v) w)]
    [(eqv? w 8) (if (or (< v 0) (eqv? op-bits 8)) (if (>= v 128) (- v 256) v) v)]
    [(eqv? w 64) (if (>= v (expt 2 63)) (- v (expt 2 64)) v)]
    [(and (< v 0) op-bits (< op-bits 64)) (+ v (arithmetic-shift 1 op-bits))]
    [else v]))

(define (operand->string o addr len op-bits seg-ovd [ic #f] [riz #f] [osz16? #f] [moffs? #f])
  (match (opnd-kind o)
    ['reg (if (and (eq? (opnd-vis o) 'IMPL) (eq? (opnd-value o) 'XED_REG_ST0)) "st" (reg-name (opnd-value o)))]
    ['mem (mem->string (opnd-value o) (opnd-bits o) #f (and (eq? (opnd-name o) 'MEM0) seg-ovd) (and (eq? (opnd-name o) 'MEM0) riz)
                       moffs?)]
    ['agen (mem->string (opnd-value o) #f #t seg-ovd (and (eq? (opnd-name o) 'AGEN) riz))]
    ['imm (hex (imm-value o op-bits ic osz16?))]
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
  ;; SIB with index 100 and no REX.X: no index register. LLVM shows it as riz (eiz under 67) when
  ;; the SIB byte is not needed: a nonzero scale, or scale 1 with a base other than rsp / r12 (the
  ;; SIB that has no base, mod 00 base 101, is needed for an absolute disp32). Same for VEX and
  ;; EVEX (EVEX.X is REXX; APX X4 is REXX4); a VSIB index is a vector register, never absent.
  (define a32? (= 1 (hash-ref st 'ASZ 0)))
  (define riz (and (= 1 (hash-ref st 'HAS_SIB 0)) (= 4 (hash-ref st 'SIBINDEX 0)) (= 0 (hash-ref st 'REXX 0))
                   (= 0 (hash-ref st 'REXX4 0))
                   (or (> (hash-ref st 'SIBSCALE 0) 0)
                       (not (or (and (= 4 (hash-ref st 'SIBBASE 0)) (= 0 (hash-ref st 'REXB4 0))) ; rsp / r12, not r20 / r28
                                (and (= 5 (hash-ref st 'SIBBASE 0)) (= 0 (hash-ref st 'MOD 0))))))
                   (cons (expt 2 (hash-ref st 'SIBSCALE 0)) (if a32? "eiz" "riz"))))
  (define legacy-map0? (and (= 0 (hash-ref st 'VEXVALID 0)) (= 0 (hash-ref st 'MAP 0))))
  (define opcode (hash-ref st 'NOMINAL_OPCODE 0))
  ;; MOV A0-A3: the address is an immediate (moffs), not a ModRM displacement
  (define moffs? (and (eq? (insn-iclass i) 'MOV) legacy-map0? (<= #xA0 opcode #xA3)))
  ;; 66 without REX.W: LLVM's 16-bit push / ret imm16 forms
  (define osz16? (and (= 1 (hash-ref st 'PREFIX66 0)) (= 0 (hash-ref st 'REXW 0))))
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
            (define txt0 (operand->string o addr (insn-length i) op-bits seg-ovd (insn-iclass i) riz osz16? moffs?))
            ;; {1toN}: N is the broadcast's element count (BCAST), not VL / element size: the two
            ;; differ for conversions (vcvtph2pd zmm, word ptr [m]{1to8})
            (define txt
              (and txt0
                   (if (and bcast? (eq? (opnd-kind o) 'mem) (eq? (opnd-txt o) 'BCASTSTR) (insn-broadcast i))
                       (format "~a{1to~a}" txt0 (insn-broadcast i))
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
          ;; far call / jmp through memory: LLVM's FARCALL16m/64m, FARJMP16m/64m print lcall / ljmp,
          ;; only the 32-bit operand size (no 66, no REX.W) prints call / jmp
          [(and (memq (insn-iclass i) '(CALL_FAR JMP_FAR)) (not (= 2 (hash-ref st 'EOSZ 0))))
           (string-append "l" (iclass->mnemonic (insn-iclass i) (insn-disasm i)))]
          ;; REP_MOVS / STOS / LODS / INS / OUTS: XED takes F2 as a repeat too; LLVM names the byte
          [(and (regexp-match? #px"^REP_" (symbol->string (insn-iclass i))) (= 2 (hash-ref st 'REP 0)))
           (regexp-replace #px"^rep " (iclass->mnemonic (insn-iclass i) (insn-disasm i)) "repne ")]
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
      ;; 90-97 (90 is XCHG only with REX.B / REX2.B): LLVM puts the accumulator first
      [(and (eq? (insn-iclass i) 'XCHG) (= 2 (length texts)) (= (bytes-length (insn-bytes i)) (add1 (hash-ref (insn-state i) 'POS_NOMINAL_OPCODE 0)))
            (<= #x90 (hash-ref (insn-state i) 'NOMINAL_OPCODE 0) #x97) (= 0 (hash-ref (insn-state i) 'MAP 0)))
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
  ;; legacy prefixes LLVM prints (X86InstPrinterCommon::printInstFlags, in its order):
  ;;   lock    F0 (XED's _LOCK iclasses spell it already; XCHG with memory takes F0 without one)
  ;;   rep / repne   an F3 / F2 on a form other than the REP_ / REPE_ / REPNE_ string forms, unless
  ;;           LLVM's decoder took a prefix as mandatory (below); not F3 with opcode byte 90 in any
  ;;           map (LLVM: pause, and the same test catches 0F 90 seto). A refining prefix XED
  ;;           requires (F3 for movss, popcnt) is shown too when it is not next to the 0F escape:
  ;;           LLVM then decodes the same instruction but does not count the prefix as part of it
  ;;   xacquire / xrelease   instead of repne / rep when LLVM's decoder reads the last F2 / F3 as an
  ;;           HLE hint (below)
  ;;   addr32  67 where no operand shows a 32-bit address: no memory operand with a base or index
  ;;           register (eip, eiz count), no address register operand (umonitor eax), no string
  ;;           operands, not JECXZ, not a moffs MOV
  ;; LLVM's decoder (X86DisassemblerDecoder.cpp readPrefixes) looks at the byte after each prefix;
  ;; the rules below are what LLVM 23's disassembler does on the test/x86 cases and the fuzz seeds:
  ;;   mandatory  on a 0F-map opcode (0F, 0F 38, 0F 3A, or REX2 with M0=1): an F2 / F3 directly followed
  ;;              by 0F, 66, REX or REX2, or a 66 directly followed by 0F or REX; then it prints no
  ;;              rep / repne at all. A one-byte opcode never has one (f3 66 9c is rep pushf)
  ;;   HLE hint   an F2 / F3 followed by F0, 86, 87, 90-97 (not F3 90), or an F3 followed by 88, 89,
  ;;              C6, C7
  (define pre (let ([n (hash-ref st 'NPREFIXES 0)] [bs (insn-bytes i)])
                (for/list ([k (in-range n)])
                  (cons (bytes-ref bs k) (and (< (add1 k) (bytes-length bs)) (bytes-ref bs (add1 k)))))))
  (define (rex? b) (and b (<= #x40 b #x4F)))
  (define llvm-mandatory?
    (and (= 0 (hash-ref st 'VEXVALID 0)) (> (hash-ref st 'MAP 0) 0)
         (for/or ([p (in-list pre)])
           (define nx (cdr p))
           (case (car p)
             [(#xF2 #xF3) (or (eqv? nx #x0F) (eqv? nx #x66) (rex? nx) (eqv? nx #xD5))]
             [(#x66) (or (eqv? nx #x0F) (rex? nx))]
             [else #f]))))
  (define hle
    (let ([p (for/last ([p (in-list pre)] #:when (memv (car p) '(#xF2 #xF3))) p)])
      (and p
           (let ([b (car p)] [nx (cdr p)])
             (and nx
                  (or (= nx #xF0) (memv nx '(#x86 #x87))
                      (and (<= #x90 nx #x97) (not (and (= b #xF3) (= nx #x90))))
                      (and (= b #xF3) (memv nx '(#x88 #x89 #xC6 #xC7))))
                  (if (= b #xF2) "xacquire " "xrelease "))))))
  (define-values (lock? mn0)
    (cond [(regexp-match #px"^lock (.*)$" mn) => (lambda (m) (values #t (cadr m)))]
          [else (values (= 1 (hash-ref st 'LOCK 0)) mn)]))
  (define rep (hash-ref st 'REP 0))
  (define rep-text
    (cond
      [(regexp-match? #px"^(REP|REPE|REPNE)_" (symbol->string (insn-iclass i))) ""]
      [(and (memv rep '(2 3)) hle) hle]
      [(and (memv rep '(2 3)) (not llvm-mandatory?)
            (not (and (= rep 3) (= opcode #x90))))
       (if (= rep 2) "repne " "rep ")]
      [else ""]))
  (define addr32-needed?
    (or (string-operands i seg-ovd)
        moffs?
        (eq? (insn-iclass i) 'JECXZ)
        (let ([names (insn-address-register-operands i)])
          (for/or ([o (in-list all)])
            (and (eq? (opnd-kind o) 'reg) (eq? (opnd-vis o) 'EXPL) (memq (opnd-name o) names))))
        (for/or ([o (in-list all)])
          (and (memq (opnd-kind o) '(mem agen)) (shown? o all (insn-iclass i))
               (let ([m (opnd-value o)])
                 (or (reg-name (mem-base m)) (reg-name (mem-index m))
                     (and riz (memq (opnd-name o) '(MEM0 AGEN)))))))))
  (define addr32 (if (and a32? (not addr32-needed?)) "addr32 " ""))
  ;; LLVM splits an HLE hint off as an instruction of its own (the prefix bytes up to it), so it
  ;; comes before lock, and an addr32 from a 67 ahead of the hint byte comes before the hint
  (define addr32-before-hle?
    (and (member rep-text '("xacquire " "xrelease ")) (not (string=? addr32 ""))
         (let ([k67 (for/first ([p (in-list pre)] [k (in-naturals)] #:when (= (car p) #x67)) k)]
               [khle (for/last ([p (in-list pre)] [k (in-naturals)] #:when (memv (car p) '(#xF2 #xF3))) k)])
           (and k67 khle (< k67 khle)))))
  (define mn* (cond
                [addr32-before-hle? (string-append addr32 rep-text (if lock? "lock " "") pseudo mn0)]
                [(member rep-text '("xacquire " "xrelease "))
                 (string-append rep-text (if lock? "lock " "") pseudo addr32 mn0)]
                [else (string-append (if lock? "lock " "") rep-text pseudo addr32 mn0)]))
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

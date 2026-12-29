#lang racket/base

;; 由 x86/component/parse.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出

(require racket/string
         racket/list
         racket/match
         racket/path
         "spec.rkt"
         "../../parser/util/unroll.rkt"
         "macro.rkt")

(provide (struct-out fn)
         fn-schedule-request
         (struct-out rodata)
         (struct-out instr)
         (struct-out label)
         parse-string
         parse-operands
         literal->integer
         spill-area
         spill-area?
         incoming-area
         incoming-area?
         frame-area?
         local-label-name)


(struct fn (name export? ins outs inouts body save line [simd #:auto] [frame #:auto] [spill #:auto] [sched #:auto]) #:transparent #:mutable #:auto-value 'sse)
;; What .sched said about a function: 'on, 'off or #f when the directive is absent (the auto
;; fields share the auto-value 'sse, so that is what absent looks like).
(define (fn-schedule-request f) (let ([v (fn-sched f)]) (and (memq v '(on off)) v)))
(struct rodata (name align lines line) #:transparent)
(struct instr (mnemonic ops text line) #:transparent)
(struct label (name line) #:transparent)
;; What stands in the symbol field of the memory operand of an allocator's spill slot
;; ([rsp + spill area + offset]): a value of its own type, which no source text can produce,
;; so no name a program gives a constant block can be taken for it.
(struct spill-area-marker ())
(define spill-area (spill-area-marker))
(define (spill-area? v) (spill-area-marker? v))
;; The same for an argument the caller left on the stack ([rsp + incoming area + offset],
;; offset counted from the byte above the return address): where that is from rsp depends on
;; what the prologue pushes and allocates, which the emitter knows.
(struct incoming-area-marker ())
(define incoming-area (incoming-area-marker))
(define (incoming-area? v) (incoming-area-marker? v))
;; either: a stack location the allocator wrote, not the program
(define (frame-area? v) (or (spill-area? v) (incoming-area? v)))
;; the assembler name of a label of a function: local to the object file, and apart from the
;; labels of the other functions as long as the names come out different (parse-string checks)
(define (local-label-name fn-name label) (format ".L~a_~a" fn-name label))

(define (strip-comment s)
  (define m (regexp-match-positions #rx";|//|#" s))
  (string-trim (if m (substring s 0 (caar m)) s)))

(define (parse-error line msg . args)
  (error 'x86-parse "line ~a: ~a" line (apply format msg args)))

;; ---- operands
;; The operand syntax is a closed grammar: an operand list is split into tokens, every token
;; has to be consumed by a rule below, and every field is checked here or (where the answer
;; depends on the instruction form) by x86/util/operand-check.rkt. Nothing of the source text
;; reaches the emitter: it prints the structures built here.
;;
;;   operands := [ operand { "," operand } ]
;;   operand  := register decor*                       (reg NAME [DECOR]) / (vreg CLASS NAME VIEW [DECOR])
;;             | [ "-" ] NUMBER                         (imm N)
;;             | [ SIZE "ptr" ] "[" address "]" decor*  (mem BASE INDEX SCALE DISP SYMBOL SIZE DECOR)
;;             | SYMBOL                                 (label NAME)
;;             | "{" rounding "}"                       joins the vector register operand before it;
;;                                                      no vector register follows it
;;   address  := [ "-" ] term { ( "+" | "-" ) term }
;;   term     := register [ "*" ( 1 | 2 | 4 | 8 ) ] | [ "-" ] NUMBER | SYMBOL
;;               (the sign before a number: a ${expr} may expand to a negative one)
;;   decor    := "{" ( "z" | mask-register | "1to" N ) "}"      N: 2 4 8 16 32
;;               (in either case, like the register names: {K1}{Z}, {1TO16}, {RN-SAE})
;;   rounding := "sae" | "rn-sae" | "rd-sae" | "ru-sae" | "rz-sae"
;;   NUMBER   := "0" | nonzero-digit digit* | "0x" hex-digit+
;; A decimal number with a leading zero is refused (an assembler reads it as octal); so are
;; 0b..., 12h, 1e3 and every other spelling.
(define (literal->integer t)
  (cond
    [(regexp-match? #px"^0[xX][0-9a-fA-F]+$" t) (string->number (substring t 2) 16)]
    [(regexp-match? #px"^(0|[1-9][0-9]*)$" t) (string->number t)]
    [else #f]))
(define (parse-reg-token t)
  (define s (string-downcase t))
  (cond
    [(regexp-match #px"^(q|d|w|b|xmm|ymm|zmm|k)\\.([a-z_][a-z0-9_]*)$" s)
     => (lambda (m) (list 'vreg (case (cadr m) [("q" "d" "w" "b") 'gpr] [("xmm") 'xmm] [("ymm") 'ymm] [("zmm") 'zmm] [("k") 'k])
                          (string->symbol (caddr m)) (string->symbol (cadr m))))]
    [(reg-name-info (string->symbol s)) (list 'reg (string->symbol s))]
    [else #f]))
(define (vreg-prefixed? t) (regexp-match? #px"^(?i:q|d|w|b|xmm|ymm|zmm|k)\\." t))

;; tokens: (id . "text") (num . "text") (punct . #\c)
(define (tokenize s fail)
  (define n (string-length s))
  (let loop ([i 0] [acc '()])
    (cond
      [(= i n) (reverse acc)]
      [else
       (define c (string-ref s i))
       (define (run ok?) (let scan ([j i]) (if (and (< j n) (ok? (string-ref s j))) (scan (add1 j)) j)))
       (define (word-char? c) (or (char-alphabetic? c) (char-numeric? c) (memv c '(#\_ #\.))))
       (cond
         [(char-whitespace? c) (loop (add1 i) acc)]
         [(and (char<=? c #\z) (or (char-alphabetic? c) (memv c '(#\_ #\.))))
          (define j (run (lambda (c) (and (char<=? c #\z) (word-char? c)))))
          (loop j (cons (cons 'id (substring s i j)) acc))]
         [(char<=? #\0 c #\9)
          (define j (run (lambda (c) (and (char<=? c #\z) (word-char? c)))))
          (loop j (cons (cons 'num (substring s i j)) acc))]
         [(memv c '(#\[ #\] #\{ #\} #\+ #\- #\* #\,)) (loop (add1 i) (cons (cons 'punct c) acc))]
         [else (fail "unexpected character ~s" (string c))])])))

(define size-keywords '("byte" "word" "dword" "qword" "xmmword" "ymmword" "zmmword" "tbyte"))
(define rounding-modes '(sae rn-sae rd-sae ru-sae rz-sae))
(define (operand-register? u) (and (pair? u) (memq (car u) '(reg vreg)) #t))
(define (register-class+width r)
  (match r
    [(list* 'reg n _) (let ([i (reg-name-info n)]) (cons (car i) (cadr i)))]
    [(list* 'vreg cls _ view _) (cons cls (case view [(q) 64] [(d) 32] [(w) 16] [(b) 8] [(xmm) 128] [(ymm) 256] [(zmm) 512] [(k) 64]))]))

;; -> list of operands
(define (parse-operands s line)
  (define (fail fmt . args) (parse-error line "~a in ~s" (apply format fmt args) s))
  (define toks (tokenize s fail))
  (define (peek) (and (pair? toks) (car toks)))
  (define (next!) (begin0 (car toks) (set! toks (cdr toks))))
  (define (punct? t c) (and t (eq? (car t) 'punct) (char=? (cdr t) c)))
  (define (id? t) (and t (eq? (car t) 'id)))
  (define (num? t) (and t (eq? (car t) 'num)))
  (define (show t) (cond [(not t) "the end of the operands"] [(eq? (car t) 'punct) (format "~s" (string (cdr t)))] [else (format "~s" (cdr t))]))
  (define (expect! c what)
    (unless (punct? (peek) c) (fail "expected ~a, found ~a" what (show (peek))))
    (next!))
  (define (number! t)
    (or (literal->integer (cdr t))
        (fail "~s is not a number (decimal without a leading zero, or 0x hexadecimal)" (cdr t))))
  (define (register! t)
    (or (parse-reg-token (cdr t))
        (and (vreg-prefixed? (cdr t)) (fail "bad virtual register ~s" (cdr t)))))
  ;; "{" already seen as the next token
  (define (decor!)
    (next!)
    (define t (peek))
    (define d
      (cond
        [(and (id? t) (string-ci=? (cdr t) "z")) (next!) '(z)]
        [(and (num? t) (regexp-match #px"^1(?i:to)([0-9]+)$" (cdr t)))
         => (lambda (m) (next!)
              (define k (string->number (cadr m)))
              (unless (and (memv k '(2 4 8 16 32)) (regexp-match? #px"^[1-9]" (cadr m))) (fail "bad broadcast {~a}" (cdr t)))
              (list 'bcst k))]
        [(and (id? t) (register! t))
         => (lambda (r) (next!)
              (unless (eq? (car (register-class+width r)) 'k) (fail "{~a}: a write mask is a k register" (cdr t)))
              (list 'mask r))]
        [(and (id? t) (memq (string->symbol (string-downcase (cdr t))) '(sae rn rd ru rz)))
         (fail "{sae} and {rn-sae} ... are written as an operand of their own, after the last register")]
        [else (fail "unknown decorator starting with ~a" (show t))]))
    (expect! #\} "}")
    d)
  (define (decors!)
    (let loop ([ds '()])
      (cond [(punct? (peek) #\{)
             (define d (decor!))
             (when (assq (car d) ds) (fail "a decorator is given twice"))
             (loop (cons d ds))]
            [else (reverse ds)])))
  (define (rounding!)
    (next!)
    (define t (peek))
    (unless (id? t) (fail "expected sae or a rounding mode after {, found ~a" (show t)))
    (next!)
    (define name
      (cond [(punct? (peek) #\-)
             (next!)
             (define u (peek))
             (unless (id? u) (fail "expected sae, found ~a" (show u)))
             (next!)
             (string-append (string-downcase (cdr t)) "-" (string-downcase (cdr u)))]
            [else (string-downcase (cdr t))]))
    (define mode (string->symbol name))
    (unless (memq mode rounding-modes) (fail "unknown rounding decorator {~a}" name))
    (expect! #\} "}")
    mode)
  (define (memory! size)
    (next!)   ; [
    (define base #f) (define index #f) (define scale 1) (define disp 0) (define sym #f)
    (define (add-register! r scaled?)
      (define cw (register-class+width r))
      (define vector? (and (memq (car cw) '(xmm ymm zmm)) #t))
      (unless (or vector? (eq? (car cw) 'rip) (and (eq? (car cw) 'gpr) (= (cdr cw) 64)))
        (fail "an address register is a 64-bit general-purpose register, rip, or a vector index"))
      (cond [(and (not scaled?) (not vector?) (not base)) (set! base r)]
            [(not index) (set! index r)]
            [else (fail "too many registers in an address")]))
    (let loop ([sign0 (cond [(punct? (peek) #\-) (next!) -1] [else 1])] [first? #t])
      ;; a number may carry a sign of its own after the operator
      (define sign
        (cond [(and (not first?) (punct? (peek) #\-) (pair? (cdr toks)) (num? (cadr toks))) (next!) (- sign0)]
              [else sign0]))
      (define t (peek))
      (cond
        [(num? t) (next!) (set! disp (+ disp (* sign (number! t))))]
        [(and (id? t) (register! t))
         => (lambda (r)
              (next!)
              (when (< sign 0) (fail "a register cannot be subtracted in an address"))
              (cond [(punct? (peek) #\*)
                     (next!)
                     (define k (peek))
                     (unless (and (num? k) (memv (literal->integer (cdr k)) '(1 2 4 8)))
                       (fail "the scale of an index register is 1, 2, 4 or 8, found ~a" (show k)))
                     (next!)
                     (add-register! r #t)
                     (set! scale (literal->integer (cdr k)))]
                    [else (add-register! r #f)]))]
        [(id? t)
         (next!)
         (when (< sign 0) (fail "a symbol cannot be subtracted in an address"))
         (when sym (fail "more than one symbol in an address"))
         (set! sym (string->symbol (cdr t)))]
        [else (fail "expected a register, a number or a symbol in an address, found ~a" (show t))])
      (cond [(punct? (peek) #\]) (next!)]
            [(punct? (peek) #\+) (next!) (loop 1 #f)]
            [(punct? (peek) #\-) (next!) (loop -1 #f)]
            [else (fail "expected +, - or ] in an address, found ~a" (show (peek)))]))
    (define (class-of r) (and r (car (register-class+width r))))
    ;; [r*1] without a base is printed, and encoded, as the base register r
    (when (and index (not base) (= scale 1) (eq? (class-of index) 'gpr))
      (set! base index) (set! index #f))
    (when (eq? (class-of index) 'rip) (fail "rip cannot be an index register"))
    (when (and (eq? (class-of base) 'rip) index) (fail "rip cannot be combined with an index register"))
    (when (and index (equal? index '(reg rsp))) (fail "rsp cannot be an index register"))
    (when (and sym (not (and (eq? (class-of base) 'rip) (not index))))
      (fail "a symbol is addressed relative to rip: [rip + ~a]" sym))
    (unless (<= (- (expt 2 31)) disp (sub1 (expt 2 31)))
      (fail "the displacement ~a does not fit in 32 signed bits" disp))
    (define decor (decors!))
    (list 'mem base index scale disp sym size decor))
  (define (operand!)
    (define t (peek))
    (cond
      [(and (id? t) (member (string-downcase (cdr t)) size-keywords))
       (next!)
       (unless (and (id? (peek)) (string-ci=? (cdr (peek)) "ptr")) (fail "expected ptr after ~a" (cdr t)))
       (next!)
       (unless (punct? (peek) #\[) (fail "expected [ after ~a ptr, found ~a" (cdr t) (show (peek))))
       (memory! (string->symbol (string-downcase (cdr t))))]
      [(punct? t #\[) (memory! #f)]
      [(or (num? t) (punct? t #\-))
       (define neg? (and (punct? t #\-) (next!) #t))
       (define k (peek))
       (unless (num? k) (fail "expected a number after -, found ~a" (show k)))
       (next!)
       (define v (if neg? (- (number! k)) (number! k)))
       (unless (and (<= (- (expt 2 63)) v) (< v (expt 2 64))) (fail "the immediate ~a does not fit in 64 bits" (cdr k)))
       (list 'imm v)]
      [(and (id? t) (register! t))
       => (lambda (r)
            (next!)
            (define ds (decors!))
            (when (assq 'bcst ds) (fail "{1toN} belongs to a memory operand"))
            (if (null? ds) r (append r (list ds))))]
      [(id? t)
       (next!)
       ;; a name the assembler would read as a register or keyword is no label of the function
       (when (assembler-reserved-name? (cdr t)) (fail "~s is not an operand of this assembler (a register, keyword or macro name it does not have as an operand)" (cdr t)))
       (list 'label (string->symbol (cdr t)))]
      [else (fail "expected an operand, found ~a" (show t))]))
  (cond
    [(null? toks) '()]
    [else
     (let loop ([acc '()])
       (define acc*
         (cond
           ;; {sae} / {rn-sae}: an operand of its own in the syntax, a property of the register
           ;; operand before it in the structure. The assemblers take it in one place, after
           ;; the last vector register operand (vaddpd zmm, zmm, zmm, {rn-sae};
           ;; vcmppd k, zmm, zmm, {sae}, 2; vcvtsi2sd xmm, xmm, {rn-sae}, rax).
           [(punct? (peek) #\{)
            (define mode (rounding!))
            (unless (and (pair? acc) (operand-register? (car acc))
                         (memq (car (register-class+width (car acc))) '(xmm ymm zmm)))
              (fail "{~a} follows the last vector register operand" mode))
            (define prev (car acc))
            (define ds (operand-decors prev))
            (when (assq 'round ds) (fail "more than one rounding decorator"))
            (define bare (match prev [(list 'reg n _ ...) (list 'reg n)] [(list 'vreg c n v _ ...) (list 'vreg c n v)]))
            (cons (append bare (list (append ds (list (list 'round mode))))) (cdr acc))]
           [else
            (define u (operand!))
            (when (and (ormap (lambda (a) (and (assq 'round (operand-decors a)) #t)) acc)
                       (operand-register? u) (memq (car (register-class+width u)) '(xmm ymm zmm)))
              (fail "{sae} or a rounding decorator follows the last vector register operand"))
            (cons u acc)]))
       (cond [(null? toks) (reverse acc*)]
             [else (expect! #\, "a comma or the end of the operands") 
                   (when (null? toks) (fail "an operand is missing after the last comma"))
                   (loop acc*)]))]))

;; ---- names and data
;; A name the module defines (function, constant block, label) or calls is printed as an
;; assembler symbol; one the assembler reads as a register or a keyword would be read as that.
(define (check-name! what name line)
  (when (assembler-reserved-name? name)
    (parse-error line "~a ~a: the assembler or the C preprocessor reads this name as a register, a keyword or a macro (config/x86-assembler-names.rktd; names that start with __ or _ and a capital letter are the compiler's)" what name)))
;; An alignment is a power of two below 2^32: the assemblers refuse more (clang: "invalid
;; alignment value" for .p2align 32, "alignment must be smaller than 2**32" for .align), and
;; the sh_addralign of a section has to hold it.
(define max-alignment-exponent 31)
;; a line of a constant block: a data directive and its values, each within the directive's width
(define data-directives '(("byte" . 8) ("word" . 16) ("short" . 16) ("long" . 32) ("int" . 32) ("quad" . 64)))
(define (check-data-line! s line)
  (define m (regexp-match #px"^\\.([a-z0-9]+)\\s+(.*)$" s))
  (define bits (and m (cond [(assoc (cadr m) data-directives) => cdr] [else #f])))
  (unless bits (parse-error line "a constant block holds .byte .word .short .long .int .quad lines, not ~s" s))
  (for ([v (regexp-split #rx"," (caddr m))])
    (define t (string-trim v))
    (define neg? (regexp-match? #rx"^-" t))
    (define n (literal->integer (if neg? (substring t 1) t)))
    (unless n (parse-error line "~s is not a number (decimal without a leading zero, or 0x hexadecimal) in ~s" t s))
    (define val (if neg? (- n) n))
    (unless (and (<= (- (expt 2 (sub1 bits))) val) (< val (expt 2 bits)))
      (parse-error line "~a does not fit in the ~a bits of .~a" t bits (cadr m)))))

;; ---- lines
(define (parse-string text [source 'x86-asm])
  ;; parameterised macros (x86/macro.rkt), then the shared compile-time unrolling
  ;; (.for var, lo, hi / ${expr}) from the AArch64 frontend. The whole source is wrapped in an
  ;; implicit one-trip .for so that ${expr} is evaluated on every line, not only inside loops
  ;; (the AArch64 pass substitutes only in loop bodies); line numbers stay the originals.
  (define raw (for/list ([l (regexp-split #rx"\r?\n" text)] [n (in-naturals 1)]) (list l n #f)))
  (define wrapped (append (list (list ".for __top, 0, 1" 0 #f)) (expand-macros raw source) (list (list ".endfor" 0 #f))))
  (define lines (expand-for-lines wrapped source))
  (define items '())
  (define cur #f)        ; fn being filled
  (define cur-ro #f)     ; rodata being filled
  (define sig-mode #f)   ; inside "( ... )" of .function
  (define (add-item! x) (set! items (cons x items)))
  (define (add-body! x)
    (cond [cur (set-fn-body! cur (cons x (fn-body cur)))]
          [else (parse-error (if (instr? x) (instr-line x) (label-line x)) "instruction outside .function")]))
  (for ([l lines])
    (define raw (car l)) (define ln (cadr l))
    (define s (strip-comment raw))
    (cond
      [(string=? s "") (void)]
      [sig-mode
       (cond
         [(string=? s ")") (set! sig-mode #f)]
         [(regexp-match #px"^(in|out|inout)\\s*:\\s*(.*)$" s)
          => (lambda (m)
               (define regs (parse-operands (caddr m) ln))
               (for ([r regs])
                 (unless (and (memq (car r) '(reg vreg)) (null? (operand-decors r)))
                   (parse-error ln "a signature names registers, not ~s" (caddr m))))
               (case (cadr m)
                 [("in") (set-fn-ins! cur (append (fn-ins cur) regs))]
                 [("out") (set-fn-outs! cur (append (fn-outs cur) regs))]
                 [("inout") (set-fn-inouts! cur (append (fn-inouts cur) regs))]))]
         [else (parse-error ln "bad signature line ~s" s)])]
      [cur-ro
       (cond
         [(string=? s ".end")
          (add-item! (rodata (rodata-name cur-ro) (rodata-align cur-ro) (reverse (rodata-lines cur-ro)) (rodata-line cur-ro)))
          (set! cur-ro #f)]
         [else
          (check-data-line! s ln)
          (set! cur-ro (rodata (rodata-name cur-ro) (rodata-align cur-ro) (cons s (rodata-lines cur-ro)) (rodata-line cur-ro)))])]
      [(regexp-match #px"^\\.function\\s+([A-Za-z_][A-Za-z0-9_]*)\\s*(export)?\\s*\\(\\s*(\\))?$" s)
       => (lambda (m)
            (when cur (parse-error ln ".function inside .function"))
            (check-name! "function" (cadr m) ln)
            (set! cur (fn (string->symbol (cadr m)) (and (caddr m) #t) '() '() '() '() 'all ln))
            (set! sig-mode (not (cadddr m))))]
      [(regexp-match #px"^\\.rodata\\s+([A-Za-z_][A-Za-z0-9_]*)(?:\\s+align=([0-9]+))?$" s)
       => (lambda (m)
            (when cur (parse-error ln ".rodata inside .function"))
            (check-name! "constant block" (cadr m) ln)
            (define align (if (caddr m) (literal->integer (caddr m)) 64))
            ;; the emitter prints the alignment as a power of two
            (unless (and align (positive? align) (= align (expt 2 (sub1 (integer-length align))))
                         (<= align (expt 2 max-alignment-exponent)))
              (parse-error ln "align=~a: the alignment of a constant block is a power of two, at most 2^~a" (caddr m) max-alignment-exponent))
            (set! cur-ro (rodata (string->symbol (cadr m)) align '() ln)))]
      [(string=? s ".end")
       (unless cur (parse-error ln ".end without .function"))
       (set-fn-body! cur (reverse (fn-body cur)))
       (add-item! cur) (set! cur #f)]
      [(regexp-match #px"^\\.save\\s+(all|none)$" s)
       => (lambda (m) (unless cur (parse-error ln ".save outside .function")) (set-fn-save! cur (string->symbol (cadr m))))]
      [(regexp-match #px"^\\.simd\\s+(sse|avx2|avx512)$" s)
       => (lambda (m) (unless cur (parse-error ln ".simd outside .function")) (set-fn-simd! cur (string->symbol (cadr m))))]
      ;; .sched on|off: whether the operation scheduler reorders this function
      ;; (x86/util/schedule.rkt). Absent, the driver decides (--sched, --sched-only, ASMP_SCHED);
      ;; the auto fields of this struct share one auto-value, so absent reads as 'sse.
      [(regexp-match #px"^\\.sched\\s+(on|off)$" s)
       => (lambda (m) (unless cur (parse-error ln ".sched outside .function")) (set-fn-sched! cur (string->symbol (cadr m))))]
      [(regexp-match #px"^\\.call\\s+([A-Za-z_][A-Za-z0-9_]*)\\s*\\((.*)\\)\\s*$" s)
       => (lambda (m)
            (unless cur (parse-error ln ".call outside .function"))
            (check-name! "call target" (cadr m) ln)
            (define args (parse-operands (caddr m) ln))
            (add-body! (instr 'call (cons (list 'label (string->symbol (cadr m))) args) s ln)))]
      [(regexp-match #px"^\\.frame\\s+([0-9]+)$" s)
       => (lambda (m)
            (unless cur (parse-error ln ".frame outside .function"))
            (set-fn-frame! cur (or (literal->integer (cadr m)) (parse-error ln ".frame ~a: not a number (decimal without a leading zero)" (cadr m)))))]
      [(regexp-match #px"^([A-Za-z_.][A-Za-z0-9_.]*):$" s)
       => (lambda (m)
            (check-name! "label" (cadr m) ln)
            (add-body! (label (string->symbol (cadr m)) ln)))]
      ;; printed from the parsed number
      [(regexp-match #px"^\\.(p2align|align)\\s+([0-9]+)$" s)
       => (lambda (m)
            (define v (or (literal->integer (caddr m)) (parse-error ln ".~a ~a: not a number (decimal without a leading zero)" (cadr m) (caddr m))))
            (when (and (string=? (cadr m) "align") (not (and (positive? v) (= v (expt 2 (sub1 (integer-length v)))) (<= v (expt 2 max-alignment-exponent)))))
              (parse-error ln ".align ~a: the alignment is a power of two, at most 2^~a" v max-alignment-exponent))
            (when (and (string=? (cadr m) "p2align") (> v max-alignment-exponent))
              (parse-error ln ".p2align ~a: the exponent is at most ~a" v max-alignment-exponent))
            (add-body! (instr '.directive '() (format ".~a ~a" (cadr m) v) ln)))]
      ;; a repeat prefix and its string instruction are one instruction (the table's REP_MOVSB,
      ;; REPE_CMPSB, REPNE_SCASB ...): mnemonic rep_movsb, printed back as "rep movsb"
      [(regexp-match #px"^(?i:(rep|repe|repz|repne|repnz))\\s+([A-Za-z][A-Za-z0-9]*)\\s*(.*)$" s)
       => (lambda (m)
            (define prefix (case (string-downcase (cadr m)) [("repz") "repe"] [("repnz") "repne"] [else (string-downcase (cadr m))]))
            (define mn (string->symbol (string-append prefix "_" (string-downcase (caddr m)))))
            (add-body! (instr mn (parse-operands (cadddr m) ln) s ln)))]
      [(regexp-match #px"^([A-Za-z][A-Za-z0-9.]*)(?:\\s+(.*)|(\\[.*))?$" s)
       => (lambda (m)
            (define mn (string->symbol (string-downcase (cadr m))))
            (add-body! (instr mn (parse-operands (or (caddr m) (cadddr m) "") ln) s ln)))]
      [else (parse-error ln "cannot parse ~s" s)]))
  (when cur (parse-error (fn-line cur) ".function without .end"))
  (when cur-ro (parse-error (rodata-line cur-ro) ".rodata without .end"))
  (when sig-mode (parse-error 0 "signature without )"))
  (define result (reverse items))
  ;; a symbol in an address is a name this file defines: a constant block, a function, or a
  ;; label of the function the instruction is in (the emitter prints that one as the
  ;; function's local label). Nothing else is printed into an address, so the assembler never
  ;; resolves a name on its own terms.
  (define globals (for/list ([x result]) (if (fn? x) (fn-name x) (rodata-name x))))
  (let ([dup (check-duplicates (for/list ([x result]) (if (fn? x) (fn-name x) (rodata-name x))))])
    (when dup (parse-error 0 "~a is defined more than once" dup)))
  ;; the names the emitter prints are one name each: a label is printed with its function's
  ;; name in front (local-label-name), and two of those can come out the same
  (let ([seen (make-hash)])
    (define (claim! printed what line)
      (define prev (hash-ref seen printed #f))
      ;; the same thing twice (a label defined twice in one function) is reported below
      (when (and prev (not (equal? (car prev) what)))
        (parse-error line "~a and ~a (line ~a) are both printed as ~a: rename one" what (car prev) (cdr prev) printed))
      (hash-set! seen printed (cons what line)))
    (for ([x result])
      (if (fn? x)
          (claim! (symbol->string (fn-name x)) (format "function ~a" (fn-name x)) (fn-line x))
          (claim! (symbol->string (rodata-name x)) (format "constant block ~a" (rodata-name x)) (rodata-line x))))
    (for* ([f result] #:when (fn? f) [x (fn-body f)] #:when (label? x))
      (claim! (local-label-name (fn-name f) (label-name x)) (format "label ~a of ~a" (label-name x) (fn-name f)) (label-line x))))
  ;; a call goes to a function: of this file, or one the file does not define (an external
  ;; symbol). A label is not a function (calls inside a function are not modelled: the return
  ;; address on the stack, where the callee returns to), and a constant block is data.
  (let ([all-labels (for*/list ([f result] #:when (fn? f) [x (fn-body f)] #:when (label? x)) (label-name x))]
        [functions (for/list ([x result] #:when (fn? x)) (fn-name x))]
        [blocks (for/list ([x result] #:when (rodata? x)) (rodata-name x))])
    (for* ([f result] #:when (fn? f) [x (fn-body f)]
           #:when (and (instr? x) (eq? (instr-mnemonic x) 'call) (pair? (instr-ops x)) (eq? (car (car (instr-ops x))) 'label)))
      (define target (cadr (car (instr-ops x))))
      (cond [(memq target functions) (void)]
            [(memq target blocks)
             (parse-error (instr-line x) "~a: ~a is a constant block, not a function" (instr-text x) target)]
            [(memq target all-labels)
             (parse-error (instr-line x) "~a: ~a is a label, not a function (a call to a label is not modelled)" (instr-text x) target)])))
  (for ([f result] #:when (fn? f))
    (define labels (for/list ([x (fn-body f)] #:when (label? x)) (label-name x)))
    (for ([l labels])
      (when (memq l globals)
        (parse-error (fn-line f) "~a: the label ~a has the name of a function or constant block of this file" (fn-name f) l)))
    (for* ([x (fn-body f)] #:when (instr? x) [u (instr-ops x)])
      (match u
        [(list 'mem _ _ _ _ sym _ _)
         (when (and sym (not (memq sym globals)) (not (memq sym labels)))
           (parse-error (instr-line x) "~a: ~a is not a constant block or a function of this file, nor a label of this function" (instr-text x) sym))]
        [_ (void)])))
  result)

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
         (struct-out rodata)
         (struct-out instr)
         (struct-out label)
         parse-string)


(struct fn (name export? ins outs inouts body save line [simd #:auto] [frame #:auto] [spill #:auto]) #:transparent #:mutable #:auto-value 'sse)
(struct rodata (name align lines line) #:transparent)
(struct instr (mnemonic ops text line) #:transparent)
(struct label (name line) #:transparent)

(define (strip-comment s)
  (define m (regexp-match-positions #rx";|//|#" s))
  (string-trim (if m (substring s 0 (caar m)) s)))

(define (parse-error line msg . args)
  (error 'x86-parse "line ~a: ~a" line (apply format msg args)))

;; ---- operands
(define (parse-reg-token t line)
  (define s (string-downcase t))
  (cond
    [(regexp-match #px"^(q|d|w|b|xmm|ymm|zmm|k)\\.([a-z_][a-z0-9_]*)$" s)
     => (lambda (m) (list 'vreg (case (cadr m) [("q" "d" "w" "b") 'gpr] [("xmm") 'xmm] [("ymm") 'ymm] [("zmm") 'zmm] [("k") 'k])
                          (string->symbol (caddr m)) (string->symbol (cadr m))))]
    [(reg-name-info (string->symbol s)) (list 'reg (string->symbol s))]
    [else #f]))
(define (parse-number s)
  (define t (string-downcase (string-trim s)))
  (cond
    [(regexp-match #px"^-?0x[0-9a-f]+$" t)
     (define neg (char=? (string-ref t 0) #\-))
     (define v (string->number (substring t (if neg 3 2)) 16))
     (if neg (- v) v)]
    [(regexp-match #px"^-?[0-9]+$" t) (string->number t)]
    [else #f]))
;; EVEX decorators: {k1} / {k.name} -> (mask reg), {z} -> (z), {1to16} -> (bcst 16), anything else -> (raw text)
(define (parse-decor s line)
  (define t (string-downcase (substring s 1 (sub1 (string-length s)))))
  (cond
    [(string=? t "z") '(z)]
    [(regexp-match #px"^1to([0-9]+)$" t) => (lambda (m) (list 'bcst (string->number (cadr m))))]
    [(parse-reg-token t line) => (lambda (r) (list 'mask r))]
    [else (list 'raw s)]))
(define (parse-decors t line) (map (lambda (d) (parse-decor d line)) (regexp-match* #rx"{[^}]*}" t)))
(define (parse-mem s line)
  ;; "[qword ptr]" already stripped by caller; s is the inside of [...]
  ;; ("a - 8" is the part "- 8": the sign joins its number)
  (define parts (map (lambda (p) (regexp-replace #px"^-\\s+" (string-trim p) "-"))
                     (regexp-split #rx"\\+" (regexp-replace* #rx"-" s "+-"))))
  (define base #f) (define index #f) (define scale 1) (define disp 0) (define sym #f)
  (for ([p parts] #:unless (string=? p ""))
    (cond
      ;; an address is base + index*scale + displacement + symbol, each at most once: a part
      ;; that does not fit is an error, never dropped
      [(regexp-match #px"^([a-z0-9.]+)\\*([1248])$" p)
       => (lambda (m)
            (when index (parse-error line "more than one index register in [~a]" s))
            (set! index (or (parse-reg-token (cadr m) line) (parse-error line "bad index ~a" p)))
            (set! scale (string->number (caddr m))))]
      [(parse-number p) => (lambda (n) (set! disp (+ disp n)))]
      [(parse-reg-token p line)
       => (lambda (r)
            (cond [(not base) (set! base r)]
                  [(not index) (set! index r)]
                  [else (parse-error line "more than two registers in [~a]" s)]))]
      [(regexp-match #px"^[A-Za-z_.][A-Za-z0-9_.]*$" p)
       (when sym (parse-error line "more than one symbol in [~a]" s))
       (set! sym (string->symbol p))]
      [(regexp-match? #rx"^-" p) (parse-error line "only a number can be subtracted in [~a]" s)]
      [else (parse-error line "bad memory operand part ~s" p)]))
  ;; rip-relative addressing has no index, and rip is no index
  (define (rip? r) (and r (memq (cadr r) '(rip eip)) #t))
  (when (or (rip? index) (and (rip? base) index))
    (parse-error line "rip cannot be combined with another register in [~a]" s))
  (list 'mem base index scale disp sym))
(define (parse-operand s line)
  (define t (string-trim s))
  (cond
    [(regexp-match #px"^(?:(byte|word|dword|qword|xmmword|ymmword|zmmword|tbyte) ptr )?\\[(.*)\\](\\{[^}]*\\})*$" t)
     => (lambda (m) (define size (cadr m))
          (define decor (parse-decors t line))
          (define mem (parse-mem (caddr m) line))
          (append mem (list (and size (string->symbol size)) decor)))]
    [(parse-number t) => (lambda (n) (list 'imm n))]
    [(regexp-match #px"^([a-z0-9.]+)(\\{[^}]*\\})+$" (string-downcase t))
     => (lambda (m) (define r (parse-reg-token (cadr m) line))
          (if r (append r (list (parse-decors t line))) (parse-error line "bad operand ~s" t)))]
    [(parse-reg-token t line) => values]
    [(regexp-match #px"^[A-Za-z_.][A-Za-z0-9_.]*$" t) (list 'label (string->symbol t))]
    [else (parse-error line "bad operand ~s" t)]))
(define (split-operands s)
  ;; split on commas outside brackets/braces
  (define out '()) (define cur '()) (define depth 0)
  (for ([c s])
    (cond
      [(memv c '(#\[ #\{ #\()) (set! depth (add1 depth)) (set! cur (cons c cur))]
      [(memv c '(#\] #\} #\))) (set! depth (sub1 depth)) (set! cur (cons c cur))]
      [(and (char=? c #\,) (= depth 0)) (set! out (cons (list->string (reverse cur)) out)) (set! cur '())]
      [else (set! cur (cons c cur))]))
  (set! out (cons (list->string (reverse cur)) out))
  (filter (lambda (x) (not (string=? x ""))) (map string-trim (reverse out))))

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
               (define regs (for/list ([t (split-operands (caddr m))]) (or (parse-reg-token t ln) (parse-error ln "bad signature register ~s" t))))
               (case (cadr m)
                 [("in") (set-fn-ins! cur (append (fn-ins cur) regs))]
                 [("out") (set-fn-outs! cur (append (fn-outs cur) regs))]
                 [("inout") (set-fn-inouts! cur (append (fn-inouts cur) regs))]))]
         [else (parse-error ln "bad signature line ~s" s)])]
      [cur-ro
       (if (string=? s ".end")
           (begin (add-item! (rodata (rodata-name cur-ro) (rodata-align cur-ro) (reverse (rodata-lines cur-ro)) (rodata-line cur-ro)))
                  (set! cur-ro #f))
           (set! cur-ro (rodata (rodata-name cur-ro) (rodata-align cur-ro) (cons s (rodata-lines cur-ro)) (rodata-line cur-ro))))]
      [(regexp-match #px"^\\.function\\s+([A-Za-z_][A-Za-z0-9_.-]*)\\s*(export)?\\s*\\(\\s*(\\))?$" s)
       => (lambda (m)
            (when cur (parse-error ln ".function inside .function"))
            (set! cur (fn (string->symbol (cadr m)) (and (caddr m) #t) '() '() '() '() 'all ln))
            (set! sig-mode (not (cadddr m))))]
      [(regexp-match #px"^\\.rodata\\s+([A-Za-z_][A-Za-z0-9_]*)(?:\\s+align=([0-9]+))?$" s)
       => (lambda (m) (set! cur-ro (rodata (string->symbol (cadr m)) (if (caddr m) (string->number (caddr m)) 64) '() ln)))]
      [(string=? s ".end")
       (unless cur (parse-error ln ".end without .function"))
       (set-fn-body! cur (reverse (fn-body cur)))
       (add-item! cur) (set! cur #f)]
      [(regexp-match #px"^\\.save\\s+(all|none)$" s)
       => (lambda (m) (unless cur (parse-error ln ".save outside .function")) (set-fn-save! cur (string->symbol (cadr m))))]
      [(regexp-match #px"^\\.simd\\s+(sse|avx2|avx512)$" s)
       => (lambda (m) (unless cur (parse-error ln ".simd outside .function")) (set-fn-simd! cur (string->symbol (cadr m))))]
      [(regexp-match #px"^\\.call\\s+([A-Za-z_][A-Za-z0-9_]*)\\s*\\((.*)\\)\\s*$" s)
       => (lambda (m)
            (unless cur (parse-error ln ".call outside .function"))
            (define args (for/list ([t (split-operands (caddr m))]) (parse-operand t ln)))
            (add-body! (instr 'call (cons (list 'label (string->symbol (cadr m))) args) s ln)))]
      [(regexp-match #px"^\\.frame\\s+([0-9]+)$" s)
       => (lambda (m) (unless cur (parse-error ln ".frame outside .function")) (set-fn-frame! cur (string->number (cadr m))))]
      [(regexp-match #px"^([A-Za-z_.][A-Za-z0-9_.]*):$" s)
       => (lambda (m) (add-body! (label (string->symbol (cadr m)) ln)))]
      [(regexp-match #px"^\\.(p2align|align)\\s+[0-9]+$" s) (add-body! (instr '.directive '() s ln))]
      ;; a repeat prefix and its string instruction are one instruction (the table's REP_MOVSB,
      ;; REPE_CMPSB, REPNE_SCASB ...): mnemonic rep_movsb, printed back as "rep movsb"
      [(regexp-match #px"^(?i:(rep|repe|repz|repne|repnz))\\s+([A-Za-z][A-Za-z0-9]*)\\s*(.*)$" s)
       => (lambda (m)
            (define prefix (case (string-downcase (cadr m)) [("repz") "repe"] [("repnz") "repne"] [else (string-downcase (cadr m))]))
            (define mn (string->symbol (string-append prefix "_" (string-downcase (caddr m)))))
            (define ops (for/list ([t (split-operands (cadddr m))]) (parse-operand t ln)))
            (add-body! (instr mn ops s ln)))]
      [(regexp-match #px"^([A-Za-z][A-Za-z0-9.]*)\\s*(.*)$" s)
       => (lambda (m)
            (define mn (string->symbol (string-downcase (cadr m))))
            (define ops (for/list ([t (split-operands (caddr m))]) (parse-operand t ln)))
            (add-body! (instr mn ops s ln)))]
      [else (parse-error ln "cannot parse ~s" s)]))
  (when cur (parse-error (fn-line cur) ".function without .end"))
  (reverse items))

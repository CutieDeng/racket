#lang racket/base
;; XED ISA datafiles -> normalized x86 instruction table (.rktd); the x86 module's counterpart of
;; driver/gen-encoding-fields.rkt. Reads an Intel XED checkout (the pinned release of
;; x86/data/xed-pin.rktd, prepared by x86/data/prepare-xed.sh; see docs/x86-64-backend-plan.md §1).
;;   (iclass . #hash((category . C) (forms . (form ...))))
;;   form = (isa-set extension flags attributes operands pattern)
;;   operand = (role lookup action width xtype implicit?)   role: REG0/REG1/MEM0/IMM0/... ; lookup: GPRv_R / XMM_B3 / XED_REG_RDX ...
;; usage: racket driver/x86-xed-convert.rkt [--version V] [--commit C] <xed-dir> <out.rktd>
;; The checkout is the one x86/data/prepare-xed.sh prepares (pinned version, sha256 checked);
;; the output carries the attribution header of driver/x86-xed-checkout.rkt, whose identity is
;; the checkout's own unless --version/--commit say otherwise (see that file).
(require racket/list racket/string racket/file racket/pretty "x86-xed-checkout.rkt")
(define-values (positional id-version id-commit)
  (xed-gen-command-line (current-command-line-arguments)
                        "racket driver/x86-xed-convert.rkt [--version V] [--commit C] <xed-dir> <out.rktd>"
                        2 2))
(define xed (car positional))
(define out (cadr positional))
;; The instruction files are the ones named *isa*.txt. XED keeps some instructions in files
;; with other names; of those only the classes listed here are read, (file class ...). The
;; rest (AMD system and 3DNow! instructions, alternative NOP encodings, ...) stays out until
;; something needs it: each adds forms that the form choice has to be checked against.
(define extra-classes '(("xed-amd-prefetch.txt" "PREFETCHW")))
(define extra-files (map car extra-classes))
(define (wanted-block? f b)
  (define name (let-values ([(base name dir?) (split-path f)]) (path->string name)))
  (cond [(assoc name extra-classes) => (lambda (e) (and (member (cdr (assoc "ICLASS" b)) (cdr e)) #t))]
        [else #t]))
(define files (for/list ([f (in-directory (build-path xed "datafiles"))]
                         #:when (or (regexp-match? #rx"isa[^/]*[.]txt$" (path->string f))
                                    (let-values ([(base name dir?) (split-path f)]) (member (path->string name) extra-files))))
                f))
(define (parse-file f)
  (define blocks '()) (define cur #f)
  (for ([line (file->lines f)])
    (define l (string-trim (car (regexp-split #rx"#" (string-append line " ")))))
    (cond
      [(string=? l "{") (set! cur '())]
      [(string=? l "}") (when (and cur (assoc "ICLASS" cur)) (set! blocks (cons (reverse cur) blocks))) (set! cur #f)]
      [(and cur (regexp-match #px"^([A-Z_0-9]+)\\s*:\\s*(.*)$" l))
       => (lambda (m) (set! cur (cons (cons (cadr m) (string-trim (caddr m))) cur)))]
      [else (void)]))
  (reverse blocks))
(define (parse-operand tok)
  ;; NAME[=LOOKUP]:ACTION[:WIDTH[:XTYPE]][:...]   e.g. REG0=XMM_R():rw:dq:i32  MEM0:rw:v  REG2=XED_REG_XMM0:r:SUPP:dq:u8  IMM0:r:b
  (define parts (string-split tok ":"))
  (define head (car parts))
  (define role+lookup (string-split head "="))
  (define role (car role+lookup))
  (define lookup (and (pair? (cdr role+lookup)) (regexp-replace #rx"\\(\\)$" (cadr role+lookup) "")))
  (define rest (cdr parts))
  (define implicit? (and (member "SUPP" rest) #t))
  (define rest* (filter (lambda (s) (not (member s '("SUPP" "IMPL" "ECOND" "EXPL")))) rest))
  (list (string->symbol role) (and lookup (string->symbol lookup))
        (and (pair? rest*) (string->symbol (car rest*)))
        (and (> (length rest*) 1) (string->symbol (cadr rest*)))
        (and (> (length rest*) 2) (string->symbol (caddr rest*)))
        implicit?))
(define (block->forms b)
  (define (get k) (define p (assoc k b)) (and p (cdr p)))
  (define isa-set (or (get "ISA_SET") (get "EXTENSION")))
  (define flags (get "FLAGS")) (define attrs (get "ATTRIBUTES"))
  ;; pair consecutive PATTERN/OPERANDS entries in order
  (let loop ([l b] [pat #f] [acc '()])
    (cond
      [(null? l) (reverse acc)]
      [(equal? (caar l) "PATTERN") (loop (cdr l) (cdar l) acc)]
      [(equal? (caar l) "OPERANDS")
       (loop (cdr l) #f (cons (list (string->symbol isa-set) (string->symbol (or (get "EXTENSION") "?"))
                                    (and flags (string->symbol (regexp-replace* #rx"[ \\[\\]]+" (string-downcase flags) " ")))
                                    (and attrs (map string->symbol (string-split attrs)))
                                    (map parse-operand (string-split (cdar l)))
                                    pat)
                              acc))]
      [else (loop (cdr l) pat acc)])))
(define table (make-hash))
(for* ([f files] [b (parse-file f)] #:when (wanted-block? f b))
  (define ic (string->symbol (cdr (assoc "ICLASS" b))))
  (define cat (let ([p (assoc "CATEGORY" b)]) (and p (string->symbol (cdr p)))))
  (define e (hash-ref! table ic (lambda () (make-hash (list (cons 'category cat) (cons 'forms '()))))))
  (hash-set! e 'forms (append (hash-ref e 'forms) (block->forms b))))
(with-output-to-file out #:exists 'truncate
  (lambda ()
    (write-xed-attribution xed "driver/x86-xed-convert.rkt" #:version id-version #:commit id-commit)
    (pretty-write (for/list ([k (sort (hash-keys table) symbol<?)]) (cons k (hash-ref table k))))))
(define nforms (for/sum ([(k v) table]) (length (hash-ref v 'forms))))
(printf "iclasses ~a, forms ~a, written ~a (~a KB)\n" (hash-count table) nforms out (quotient (file-size out) 1024))
;; coverage of non-APX forms for the first kernels, grouped by ISA set
(define want '(SHA256RNDS2 SHA256MSG1 SHA256MSG2 PSHUFD PSHUFB PALIGNR PADDD MOVDQU VMOVDQU VPSHUFB VPALIGNR VPADDD VPXOR
               MULX ADCX ADOX RORX VAESENC VAESENCLAST VPCLMULQDQ VPTERNLOGQ VPMADD52LUQ VPROLQ))
(for ([m want])
  (define forms (hash-ref (hash-ref table m) 'forms))
  (define sets (remove-duplicates (map car forms)))
  (printf "  ~a: ~a forms; isa-sets ~a\n" m (length forms) sets))

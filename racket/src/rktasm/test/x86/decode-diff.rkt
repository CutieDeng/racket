#lang racket/base
;; Differential check of the XED-table decoder against llvm-objdump.
;;   racket test/x86/decode-diff.rkt [--samples N] [--show-equal] <binary> ...
;; For every instruction llvm-objdump lists (x86_64 slice, __text / .text), the same bytes
;; are decoded here at the same address and compared:
;;   length    our length != the byte count llvm-objdump shows
;;   fail      we found no form (or the ILD rejected the bytes)
;;   ambiguous more than one form matched
;;   text      Intel text differs after normalization (see normalize)
;; Needs x86/data/xed-decode.rktd (driver/x86-xed-decode-gen.rkt) and llvm-objdump
;; ($LLVM_OBJDUMP, else PATH, else /opt/homebrew/opt/llvm/bin).
(require racket/list racket/string racket/port racket/system racket/match racket/cmdline
         "../../x86/util/decode.rkt" "../../x86/util/disasm.rkt")

(module test racket/base)   ; not part of raco test: needs binaries and llvm-objdump
(define samples 4)
(define show-top 40)
(define files
  (command-line
   #:once-each
   [("--samples") n "examples per category" (set! samples (string->number n))]
   [("--top") n "categories shown" (set! show-top (string->number n))]
   #:args fs fs))

(define here (let-values ([(b n d) (split-path (resolved-module-path-name
                                                (variable-reference->resolved-module-path (#%variable-reference))))])
               b))
(define table-path (build-path here 'up 'up "x86" "data" "xed-decode.rktd"))
(unless (file-exists? table-path)
  (printf "SKIP: ~a missing (committed; write it with: sh x86/data/prepare-xed.sh regen)\n" (simplify-path table-path))
  (exit 0))
(define objdump
  (or (getenv "LLVM_OBJDUMP")
      (let ([p (find-executable-path "llvm-objdump")]) (and p (path->string p)))
      (let ([p "/opt/homebrew/opt/llvm/bin/llvm-objdump"]) (and (file-exists? p) p))
      (begin (printf "SKIP: llvm-objdump not found\n") (exit 0))))

(define dec (make-decoder (call-with-input-file table-path read)))

;; llvm-objdump line: "100000746:\t48 8b 56 60\tmov\trdx, qword ptr [rsi + 0x60]"
(define (macho? file)
  (define m (call-with-input-file file (lambda (in) (read-bytes 4 in))))
  (member m (list (bytes #xca #xfe #xba #xbe) (bytes #xcf #xfa #xed #xfe))))
;; Mach-O: --no-symbolic-operands (otherwise call _foo, [rip + _sym]); a prefix LLVM prints on
;; its own line ("lock", then the instruction) is joined to the next line
(define (llvm-lines file)
  (define out
    (with-output-to-string
      (lambda ()
        (parameterize ([current-error-port (open-output-nowhere)])
          (apply system* objdump "-d" "--x86-asm-syntax=intel" "--arch=x86_64"
                 (append (if (macho? file) '("--macho" "--no-symbolic-operands") '()) (list file)))))))
  (define raw
    (for*/list ([l (in-list (string-split out "\n"))]
                [m (in-value (regexp-match #px"^\\s*([0-9a-f]+):\\s+([0-9a-f]{2}(?: [0-9a-f]{2})*)\\s*\t(.*)$" l))]
                #:when m)
      (list (string->number (cadr m) 16)
            (apply bytes (map (lambda (h) (string->number h 16)) (string-split (caddr m))))
            (cadddr m))))
  (let loop ([l raw] [acc '()])
    (match l
      ['() (reverse acc)]
      [(list (list a1 b1 (and t1 (pregexp #px"^(lock|rep|repne|data16|cs|ds|es|ss|fs|gs|rex[.a-z]*)\\s*$")))
             (list a2 b2 t2) more ...)
       #:when (= a2 (+ a1 (bytes-length b1)))
       (loop more (cons (list a1 (bytes-append b1 b2) (string-append (string-trim t1) " " t2)) acc))]
      [(cons e more) (loop more (cons e acc))])))

;; strip comments, collapse blanks
(define (normalize s)
  (let* ([s (regexp-replace #px"\\s+#.*$" s "")]
         [s (regexp-replace* #px" <[^>]*>" s "")]
         [s (regexp-replace* #px"[ \t]+" s " ")])
    (string-trim s)))

(define counts (make-hash))
(define cats (make-hash))            ; category -> list of examples
(define (bump! k) (hash-update! counts k add1 0))
(define (note! cat ex)
  (bump! cat)
  (hash-update! cats cat (lambda (l) (if (< (length l) samples) (cons ex l) l)) '()))

(for ([f files])
  (for ([e (llvm-lines f)])
    (match-define (list addr bs text) e)
    (bump! 'total)
    (define hexs (string-join (for/list ([b bs]) (string-append (if (< b 16) "0" "") (number->string b 16))) " "))
    (define llvm (normalize text))
    (define-values (i err) (with-handlers ([exn:fail? (lambda (x) (values #f (list 'exception (exn-message x))))])
                             (decode-insn dec bs 0)))
    (define llvm-mn (car (string-split llvm)))
    (cond
      [(regexp-match? #rx"^<unknown>|^\\(bad\\)|^[.](long|byte|short|quad)" llvm) (bump! 'llvm-data)]
      [(not i) (note! (list 'fail llvm-mn err) (list hexs llvm))]
      [(not (= (insn-length i) (bytes-length bs)))
       (note! (list 'length llvm-mn (insn-iclass i)) (list hexs llvm (insn-length i)))]
      [else
       (when (> (insn-ambiguous i) 0) (note! (list 'ambiguous (insn-iclass i)) (list hexs llvm)))
       (define ours (normalize (insn->intel i addr)))
       (if (string=? ours llvm)
           (bump! 'equal)
           (note! (list 'text llvm-mn (insn-iclass i)) (list hexs llvm ours)))])))

(define total (- (hash-ref counts 'total 0) (hash-ref counts 'llvm-data 0)))
(printf "instructions ~a (llvm-objdump lines ~a, of them data/<unknown> ~a); equal text ~a (~a%)\n"
        total (hash-ref counts 'total 0) (hash-ref counts 'llvm-data 0) (hash-ref counts 'equal 0)
        (if (> total 0) (/ (round (* 100000.0 (/ (hash-ref counts 'equal 0) total))) 1000) 0))
(for ([k '(fail length ambiguous text)])
  (printf "~a: ~a\n" k (for/sum ([(c n) counts] #:when (and (pair? c) (eq? (car c) k))) n)))
(define sorted (sort (for/list ([(c n) counts] #:when (pair? c)) (cons c n)) > #:key cdr))
(for ([p (take sorted (min show-top (length sorted)))])
  (printf "\n~a  x~a\n" (car p) (cdr p))
  (for ([ex (reverse (hash-ref cats (car p) '()))])
    (printf "    ~s\n" ex)))

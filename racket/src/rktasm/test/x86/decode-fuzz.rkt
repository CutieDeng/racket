#lang racket/base
;; Randomized differential check of the XED-table decoder against llvm-mc --disassemble.
;;   racket test/x86/decode-fuzz.rkt [--count N] [--seed S] [--samples K] [--space legacy|vex|evex|rex2|all]
;; Branch targets are compared as displacements (both sides print target - (pc + length) with pc 0).
;; Each case is 15 random bytes shaped like an instruction: optional legacy prefixes and REX,
;; then one of the encoding spaces (legacy map 0, 0F, 0F38, 0F3A, VEX C5/C4, EVEX, REX2), then
;; random ModRM/SIB/displacement/immediate bytes. Both decoders decode the first instruction:
;;   both-invalid / agree           validity, length and (normalized) text match
;;   only-ours / only-llvm          one side rejects the bytes
;;   length                         both accept, lengths differ
;;   text                           same length, Intel text differs
;; The oracle is LLVM's C disassembler API (test/x86/llvm-disasm.rkt): one instruction per call.
;; (llvm-mc --disassemble is no use here: it decodes its input as one byte stream, so a case's
;; instruction can run into the next case.)
(module test racket/base)   ; not part of raco test: needs libLLVM
(require racket/list racket/string racket/port racket/system racket/match racket/cmdline
         "../../x86/util/decode.rkt" "../../x86/util/disasm.rkt" "llvm-disasm.rkt")

(define count 20000)
(define seed 1)
(define samples 3)
(define top 40)
(define space 'all)
(void (command-line
       #:once-each
       [("--count") n "cases" (set! count (string->number n))]
       [("--seed") n "PRNG seed" (set! seed (string->number n))]
       [("--samples") n "examples per category" (set! samples (string->number n))]
       [("--top") n "categories shown" (set! top (string->number n))]
       [("--space") s "legacy | vex | evex | rex2 | all" (set! space (string->symbol s))]))

(define here (let-values ([(b n d) (split-path (resolved-module-path-name
                                                (variable-reference->resolved-module-path (#%variable-reference))))])
               b))
(define table-path (build-path here 'up 'up "x86" "data" "xed-decode.rktd"))
(unless (file-exists? table-path)
  (printf "SKIP: ~a missing\n" (simplify-path table-path)) (exit 0))
(unless (llvm-disasm-available?) (printf "SKIP: libLLVM not found (set LLVM_LIB)\n") (exit 0))
(define dec (make-decoder (call-with-input-file table-path read)))

;; ---------------------------------------------------------------- generator
(random-seed seed)
(define (rb) (random 256))
(define (pick l) (list-ref l (random (length l))))
(define legacy-prefixes '(#x66 #x67 #xF2 #xF3 #xF0 #x2E #x3E #x26 #x36 #x64 #x65))
(define (gen-case)
  (define pre (for/list ([_ (in-range (pick '(0 0 0 0 1 1 2 3)))]) (pick legacy-prefixes)))
  (define sp (if (eq? space 'all) (pick '(legacy legacy legacy 0f 0f 0f38 0f3a vex2 vex3 vex3 evex evex evex rex2)) space))
  (define sp* (if (eq? sp 'vex) (pick '(vex2 vex3)) (if (eq? sp 'legacy) (pick '(legacy 0f 0f38 0f3a)) sp)))
  (define rex (if (and (memq sp* '(legacy 0f 0f38 0f3a)) (zero? (random 3))) (list (+ #x40 (random 16))) '()))
  (define head
    (case sp*
      [(legacy) (list (rb))]
      [(0f) (list #x0F (rb))]
      [(0f38) (list #x0F #x38 (rb))]
      [(0f3a) (list #x0F #x3A (rb))]
      [(vex2) (list #xC5 (rb) (rb))]
      [(vex3) (list #xC4 (bitwise-ior (bitwise-and (rb) #xE0) (pick (list 1 1 2 2 3 3 (random 32)))) (rb) (rb))]
      [(evex) (list #x62 (bitwise-ior (bitwise-and (rb) #xF8) (pick '(1 2 3 5 6 4 1 2))) (bitwise-ior (rb) 4) (rb) (rb))]
      [(rex2) (list #xD5 (rb) (rb))]))
  (define body (append pre rex head))
  (apply bytes (append body (for/list ([_ (in-range (- 15 (length body)))]) (rb)))))

(define cases (for/list ([_ (in-range count)]) (gen-case)))

;; ---------------------------------------------------------------- compare
(define (normalize s)
  (let* ([s (regexp-replace* #px"[ \t]+" s " ")]) (string-trim s)))
(define counts (make-hash))
(define cats (make-hash))
(define (note! cat ex)
  (hash-update! counts cat add1 0)
  (hash-update! cats cat (lambda (l) (if (< (length l) samples) (cons ex l) l)) '()))
(define (hexs bs n) (string-join (for/list ([b (in-bytes bs 0 (min n (bytes-length bs)))]) (string-append (if (< b 16) "0" "") (number->string b 16))) " "))
(for ([c cases])
  (define llvm (let-values ([(n t) (llvm-decode c 0 0)]) (and t (cons t n))))
  (define-values (i why) (with-handlers ([exn:fail? (lambda (x) (values #f (list 'exception (exn-message x))))])
                           (decode-insn dec c 0)))
  (cond
    [(and (not i) (not llvm)) (hash-update! counts 'both-invalid add1 0)]
    [(not i) (note! (list 'only-llvm (car (string-split (car llvm))) why) (list (hexs c (cdr llvm)) (car llvm)))]
    [(not llvm) (note! (list 'only-ours (insn-iclass i)) (list (hexs c (insn-length i)) (normalize (insn->intel i (- (insn-length i))))))]
    [(not (= (insn-length i) (cdr llvm)))
     (note! (list 'length (car (string-split (car llvm))) (insn-iclass i))
            (list (hexs c (max (insn-length i) (cdr llvm))) (car llvm) (cdr llvm) (insn-length i)))]
    [else
     (define ours (normalize (insn->intel i (- (insn-length i)))))
     ;; LLVM shows prefixes the instruction ignores (rep mov, addr32 bswap); drop the ones ours lacks
     (define theirs
       (let loop ([t (normalize (car llvm))])
         (match (regexp-match #px"^(lock )?(rep|repne|xacquire|xrelease|addr32|data16|data32|notrack|rex64|cs|ds|es|ss|fs|gs|lock) (.*)$" t)
           [(list _ l p rest) #:when (not (regexp-match? (pregexp (string-append "^" (or l "") p " ")) ours))
            (loop (string-append (or l "") rest))]
           [_ t])))
     (if (string=? ours theirs)
         (hash-update! counts 'agree add1 0)
         (note! (list 'text (car (string-split theirs)) (insn-iclass i)) (list (hexs c (insn-length i)) theirs ours)))]))

(printf "cases ~a (seed ~a, space ~a): agree ~a, both invalid ~a\n" count seed space
        (hash-ref counts 'agree 0) (hash-ref counts 'both-invalid 0))
(for ([k '(only-ours only-llvm length text)])
  (printf "~a: ~a\n" k (for/sum ([(c n) counts] #:when (and (pair? c) (eq? (car c) k))) n)))
(define sorted (sort (for/list ([(c n) counts] #:when (pair? c)) (cons c n)) > #:key cdr))
(for ([p (take sorted (min top (length sorted)))])
  (printf "\n~a  x~a\n" (car p) (cdr p))
  (for ([ex (reverse (hash-ref cats (car p) '()))]) (printf "    ~s\n" ex)))

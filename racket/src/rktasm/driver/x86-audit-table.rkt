#lang racket/base
;; Audit: apply the default-deny barrier rules to every instruction class of the XED-derived
;; table, so that what is left movable can be read off instead of guessed at. The rules are
;; re-stated here against the raw table (category, attributes, operand roles/actions/suppressed
;; flag, FLAGS row) and not imported, so that a mistake in x86/util/spec.rkt does not hide here.
;; "key?" is approximated the way x86/util/regkey.rkt defines it: a GPR that is not a view of
;; rsp, an xmm/ymm/zmm, or a mask register has a key; every other name has none.
(require racket/list racket/string)

;; A driver: it reads the table and prints the audit. Like the other generators here it resolves
;; its default path against the current directory, so run it from racket/src/rktasm. The table is
;; generated from a checkout of Intel XED and is committed (x86/data/README.md), so a complete
;; checkout has it; say what is missing instead of failing on an open error.
(define table-path
  (let ([argv (current-command-line-arguments)])
    (if (positive? (vector-length argv))
        (string->path (vector-ref argv 0))
        (build-path "x86" "data" "xed-x86.rktd"))))
(unless (file-exists? table-path)
  (printf "x86-audit-table: SKIP (\u672a\u8fd0\u884c): \u627e\u4e0d\u5230 ~a\n" table-path)
  (printf "  \u8fd9\u5f20\u8868\u662f\u751f\u6210\u7269\uff0c\u5e76\u4e14\u5165\u5e93\uff1b\u7528 sh x86/data/prepare-xed.sh regen \u518d\u751f\u6210\uff08\u9489\u5728 x86/data/xed-pin.rktd\uff09\u3002\n")
  (printf "  \u8981\u4ece\u522b\u5904\u8dd1\uff0c\u628a\u8868\u7684\u8def\u5f84\u4f5c\u4e3a\u7b2c\u4e00\u4e2a\u53c2\u6570\u4f20\u8fdb\u6765\u3002\n")
  (exit 0))
(define T (with-input-from-file table-path read))
(define refused-categories
  '(AMX_TILE AVX512_4FMAPS AVX512_4VNNIW AVX512_VP2INTERSECT CET FCMOV FRED HRESET INTERRUPT LEGACY
    LKGS MPX MSRLIST PBNDKB PCONFIG SEGOP SGX SYSCALL SYSRET SYSTEM TSX_LDTRK UINTR VTX X87_ALU
    XSAVE XSAVEOPT))
(define accepted-in-refused '(ENDBR64 ENDBR32 INT3 RDTSC RDTSCP XGETBV))
(define refused-mnemonics '(FXSAVE FXSAVE64 FXRSTOR FXRSTOR64 FEMMS XEND XABORT))
(define control-transfer-categories '(COND_BR UNCOND_BR CALL RET INTERRUPT SYSCALL SYSRET))
(define serializing '(CPUID CLFLUSH UD0 UD1))
(define beyond-attrs '(xmm_state_r xmm_state_w xmm_state_cw x87_mmx_state_r x87_mmx_state_w
                       x87_mmx_state_cw X87_CONTROL LOCKED ATOMIC RING0 SPECIAL_AGEN_REQUIRED))
(define bit-offset '(BT BTS BTR BTC))
(define no-effect-exception '(NOP))
(define categories-within-model
  '(AES APX AVX AVX2 AVX512 AVX512_VBMI AVX_IFMA BINARY BITBYTE BLEND BMI1 BMI2 BROADCAST
    COMPRESS CONFLICT CONVERT DATAXFER DECIMAL EXPAND FLAGOP FMA4 FP16 GATHER GFNI KMASK
    LOGICAL LOGICAL_FP LZCNT MISC MMX PCLMULQDQ POP PREFETCH PREFETCHWT1 PUSH RDPID RDRAND
    RDSEED ROTATE SCATTER SEMAPHORE SERIALIZE SETCC SHA SHA512 SHIFT SSE STRINGOP STTNI TBM
    VBMI2 VEX VFMA WIDENOP XOP))
(define gpr64 '(rax rcx rdx rbx rsp rbp rsi rdi r8 r9 r10 r11 r12 r13 r14 r15))
(define (keyed-name? n)
  (define s (symbol->string n))
  (cond
    [(regexp-match? #rx"^(xmm|ymm|zmm)[0-9]+$" s) #t]
    [(regexp-match? #rx"^k[0-7]$" s) #t]
    [(member s '("rsp" "esp" "sp" "spl" "rip" "eip" "ip")) #f]
    [(regexp-match? #px"^(r[a-d]x|e[a-d]x|[a-d]x|[a-d]l|[a-d]h|rsi|rdi|rbp|esi|edi|ebp|si|di|bp|sil|dil|bpl|r([89]|1[0-5])[bwd]?)$" s) #t]
    [else #f]))
;; XED lookup name of a suppressed register operand -> the register it names, #f when the table
;; drops it (rIP) or the name depends on the operand size (OrAX: then it is a keyed GPR anyway)
(define (suppressed-register lk)
  (define s (symbol->string lk))
  (cond
    [(regexp-match #rx"^XED_REG_(.+)$" s) => (lambda (m) (string->symbol (string-downcase (cadr m))))]
    [(regexp-match? #px"^(Or|Ar)(AX|CX|DX|BX|SI|DI|BP)$" s) 'rax]      ; a keyed GPR
    [(regexp-match? #px"^(Or|Ar)(SP)$" s) 'rsp]
    [(equal? s "rIP") 'rip]
    [else #f]))
(define (modelled-role? role suppressed?)
  (define s (symbol->string role))
  (cond
    [(regexp-match? #rx"^EMX_BROADCAST" s) #t]
    [(regexp-match? #rx"^(MEM|REG|IMM|RELBR|AGEN)" s) #t]
    [(regexp-match? #rx"^(BASE|INDEX)" s) suppressed?]
    [else #f]))
;; The six condition codes are tested by ordinary instructions, so a dependence edge can carry
;; them; every other flag the table names is tested only by instructions that are barriers for
;; another reason (pushf/popf, the string instructions, in/out, int/iret, the VTX calls, x87),
;; so a write of one can be ordered against nothing. Allow-list: a new flag is refused.
(define orderable-flags '(cf of sf zf af pf))
;; FLAGS row -> the flags it writes. The row is a bar-quoted SYMBOL in the .rktd
;; (|must [ vif-mod iopl-tst if-mod |), not a string - reading it as a string silently matches
;; nothing, which is how the first version of this audit reported no change at all.
(define (flags-written fl)
  (if fl
      (for/list ([m (in-list (regexp-match* #px"([a-z0-9]+)-(?:mod|u|0|1|pop|ah)"
                                            (format "~a" fl) #:match-select cadr))])
        (string->symbol m))
      '()))
(define (reads? a) (and (memq a '(r cr rw crw rcw)) #t))
(define (writes? a) (and (memq a '(w cw rw crw rcw)) #t))
;; -> list of rule names that fire on this form
(define (form-refused ic category f)
  (define attrs (if (list? (list-ref f 3)) (list-ref f 3) '()))
  (define ops (list-ref f 4))
  (append
   (if (memq category control-transfer-categories) '(control-transfer) '())
   (if (or (memq ic refused-mnemonics)
           (and (memq category refused-categories) (not (memq ic accepted-in-refused))))
       '(unmodelled-state) '())
   (if (memq ic serializing) '(beyond-model) '())
   (if (memq category categories-within-model) '() (list (list 'category category)))
   (for/list ([a attrs] #:when (memq a beyond-attrs)) (list 'attribute a))
   (for/list ([op ops] #:unless (modelled-role? (car op) (and (list-ref op 5) #t)))
     (list 'operand-role (car op)))
   (append*
    (for/list ([op ops] #:when (and (list-ref op 5)
                                    (regexp-match? #rx"^(REG|BASE|INDEX)" (symbol->string (car op)))))
      (define n (suppressed-register (list-ref op 1)))
      (cond
        [(not n) '()]
        [(keyed-name? n) '()]
        [(memq n '(rsp rip)) (if (writes? (list-ref op 2)) (list (list 'unkeyed-write n)) '())]
        [(writes? (list-ref op 2)) (list (list 'unkeyed-write n))]
        [(reads? (list-ref op 2)) (list (list 'unkeyed-read n))]
        [else '()])))
   (if (and (memq ic bit-offset)
            (for/or ([op ops]) (regexp-match? #rx"^MEM" (symbol->string (car op))))
            (for/or ([op ops]) (and (not (list-ref op 5))
                                    (regexp-match? #rx"^REG" (symbol->string (car op))))))
       '(bit-offset) '())
   ;; a write of a flag that no form within the model tests: the flag has a field but no edge can
   ;; be built from it (round 4). Scanned off the FLAGS row, which is the raw XED string.
   (for/list ([fl (in-list (flags-written (list-ref f 2)))] #:unless (memq fl orderable-flags))
     (list 'unorderable-flag fl))
   (if (and (null? ops) (not (list-ref f 2)) (not (memq ic no-effect-exception)))
       '(no-visible-effect) '())))

(define by-cat (make-hash))
(for ([e T])
  (define ic (car e))
  (define cat (hash-ref (cdr e) 'category))
  (define forms (hash-ref (cdr e) 'forms))
  (define all (for/and ([f forms]) (pair? (form-refused ic cat f))))
  (hash-update! by-cat cat (lambda (l) (cons (cons ic all) l)) '()))
(printf "category                 iclasses  refused  left movable\n")
(define movable-small '())
(for ([cat (sort (hash-keys by-cat) string<? #:key symbol->string)])
  (define l (hash-ref by-cat cat))
  (define mov (for/list ([p l] #:unless (cdr p)) (symbol->string (car p))))
  (printf "~a ~a ~a ~a\n"
          (let ([s (symbol->string cat)]) (string-append s (make-string (max 0 (- 24 (string-length s))) #\space)))
          (let ([s (number->string (length l))]) (string-append s (make-string (max 0 (- 9 (string-length s))) #\space)))
          (let ([s (number->string (- (length l) (length mov)))]) (string-append s (make-string (max 0 (- 9 (string-length s))) #\space)))
          (length mov))
  (when (and (pair? mov) (< (length mov) 25))
    (set! movable-small (cons (cons cat (sort mov string<?)) movable-small))))
(printf "\n== every class with at least one form still movable, in each category that has fewer than 25 of them ==\n")
(printf "(the filter is only a way of hiding the thousands of ordinary arithmetic classes)\n")
(for ([p (reverse movable-small)])
  (printf "~a: ~a\n" (car p) (string-join (cdr p) " ")))

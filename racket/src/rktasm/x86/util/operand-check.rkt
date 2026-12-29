#lang racket/base
;; Checks of parsed operands that need the instruction form (x86/util/parse.rkt checks what an
;; operand says by itself). An instruction is accepted only when every value in it is one the
;; chosen encoding can hold: the emitter prints the structures, and the assembler must have no
;; choice left that changes a value (truncating an immediate, picking another memory size).
;;
;;   immediates      the value fits the immediate field of a form the operands match
;;   size keywords   "qword ptr" etc. agree with the width the table gives the memory operand
;;   decorators      when no form matches: which decorator none of the forms takes
(require racket/list racket/match "spec.rkt")
(provide matching-forms immediate-problem memory-size-problem decorator-problem operand-width-problem
         immediate-fits? form-immediate-widths immediate-meaning-problem)

;; the forms of a mnemonic whose shapes and decorators take the operands (64-bit mode only)
(define (matching-forms mnemonic u-ops #:decorators? [decorators? #t] #:sizes? [sizes? #t] #:widths? [widths? #t])
  (for/list ([f (spec-forms mnemonic)]
             #:when (form-64-bit-mode? f)
             #:when (let ([shapes (form-shapes f)])
                      (and (= (length shapes) (length u-ops))
                           (andmap operand-matches? shapes u-ops)
                           (or (not decorators?) (form-admits-decorators? f u-ops))
                           (or (not widths?) (form-admits-operand-widths? mnemonic f u-ops))
                           (or (not sizes?) (form-admits-memory-sizes? mnemonic f u-ops)))))
    f))

;; ---------------------------------------------------------------- immediates
;; The table's pattern names how a form encodes its immediate:
;;   SIMM8()    8 bits, sign-extended to the operand size (8 bits as they are in a form whose
;;              operands all have fixed widths: the rotate count of rorx)
;;   SIMMz()    16 bits at operand size 16, else 32 bits; sign-extended to the operand size
;;   UIMM8() SE_IMM8() UIMM8_1()   8 bits as they are
;;   UIMM16() UIMM32()             16, 32 bits as they are
;;   UIMMv()    the operand size, as it is (mov r64, imm64)
;; and no name at all for the shift and rotate forms whose count is the constant 1.
;; The operand size is that of the explicit operand of variable size (form-operand-size), 8 for
;; a BYTEOP form, 64 for a form that defaults to 64 bits (DF64(): push).
;; -> (list (cons field-bits operand-bits) ...) per immediate operand in syntax order, with
;;    'one for the constant-1 forms and #f where the width cannot be told
(define (form-immediate-widths form u-ops)
  (define p (list-ref form 5))
  (define attrs (or (list-ref form 3) '()))
  (define size
    (or (form-operand-size form u-ops)
        (and (memq 'BYTEOP attrs) 8)
        (and (regexp-match? #rx"DF64\\(\\)" p) 64)))
  (define (has? name) (regexp-match? (regexp (string-append "(^| )" name "\\(\\)")) p))
  (for/list ([op (form-explicit-operands form)]
             #:when (regexp-match? #rx"^IMM" (symbol->string (car op))))
    (cond
      [(eq? (car op) 'IMM1) (and (has? "UIMM8_1") (cons 8 8))]
      [(has? "SIMM8") (cons 8 (or size 8))]
      [(has? "SIMMz") (and size (cons (if (= size 16) 16 32) size))]
      [(or (has? "UIMM8") (has? "SE_IMM8")) (cons 8 8)]
      [(has? "UIMM16") (cons 16 16)]
      [(has? "UIMM32") (cons 32 32)]
      [(has? "UIMMv") (and size (cons size size))]
      [(regexp-match? #rx"(^| )ONE\\(\\)" p) 'one]
      [else #f])))
;; A value is written as the signed or the unsigned reading of the operand's bits (-1 and
;; 0xffffffff are the same 32-bit operand); those bits must be what the field, sign-extended
;; when it is narrower than the operand, expands to.
(define (immediate-fits? v widths)
  (cond
    [(eq? widths 'one) (= v 1)]
    [else
     (define field (car widths)) (define operand (cdr widths))
     (and (<= (- (expt 2 (sub1 operand))) v) (< v (expt 2 operand))
          (let ([s (if (>= v (expt 2 (sub1 operand))) (- v (expt 2 operand)) v)])
            (or (= field operand)
                (and (<= (- (expt 2 (sub1 field))) s) (< s (expt 2 (sub1 field)))))))]))
;; -> #f, or the reason no form of the mnemonic that matches the operands can hold the
;; immediates (the assembler picks among those forms by the value)
(define (immediate-problem mnemonic u-ops)
  (define imms (for/list ([u u-ops] #:when (eq? (car u) 'imm)) (cadr u)))
  (cond
    [(null? imms) #f]
    [else
     (define all (for/list ([f (matching-forms mnemonic u-ops)]) (form-immediate-widths f u-ops)))
     (define known (filter (lambda (ws) (andmap values ws)) all))
     (cond
       [(for/or ([ws known]) (and (= (length ws) (length imms)) (andmap immediate-fits? imms ws))) #f]
       [(null? known) "the width of the immediate cannot be told from the operands"]
       [else
        (define (range w)
          (cond [(eq? w 'one) "the constant 1"]
                [(= (car w) (cdr w)) (format "~a bits" (car w))]
                [else (format "~a bits sign-extended to ~a" (car w) (cdr w))]))
        (format "the immediate ~a does not fit: this instruction takes ~a"
                (for/first ([v imms] [i (in-naturals)]
                            #:unless (for/or ([ws known]) (and (< i (length ws)) (immediate-fits? v (list-ref ws i)))))
                  v)
                (let ([i (or (for/first ([v imms] [i (in-naturals)]
                                         #:unless (for/or ([ws known]) (and (< i (length ws)) (immediate-fits? v (list-ref ws i)))))
                               i)
                             0)])
                  (let ([alts (remove-duplicates (for/list ([ws known] #:when (< i (length ws))) (range (list-ref ws i))))])
                    (apply string-append (add-between alts " or ")))))])]))

;; ---------------------------------------------------------------- what an immediate means
;; An immediate the field holds can still say something other than what it looks like: a count
;; the processor masks, an element index beyond the vector, a predicate with reserved bits.
;; The encoding is what was written, so this is not an error; the allocator notes it
;; (suspicious category immediate-semantic-range) and says what the processor does.
;;
;;   (MNEMONIC ...) RULE     w: width of the first operand (general-purpose register or sized
;;                           memory); m: the count mask, 63 for w = 64 and 31 otherwise
;;   shift           shl shr sar sal. The processor uses count & m. Plain: 0 .. w-1. A masked
;;                   count of w or more (w = 8, 16 only) shifts every bit out: the result is the
;;                   same for every operand.
;;   rotate          rol ror. The processor rotates by (count & m) mod w. Plain: 0 .. w-1; a
;;                   masked count of w or more (w = 8, 16) is the rotation by the remainder
;;                   (with the flags of a non-zero count).
;;   rotate-carry    rcl rcr rotate w+1 bits (the operand and CF): by (count & 31) mod 9 for
;;                   w = 8, mod 17 for w = 16, by count & m for w = 32, 64. Plain: 0 .. w for
;;                   w = 8, 16 (a count of w is a rotation of its own), 0 .. m otherwise.
;;   double-shift    shld shrd. The processor uses count & m; a masked count greater than w
;;                   (w = 16 only: 17 .. 31) leaves the result and the flags undefined. A
;;                   count equal to w is defined (the destination becomes the source operand):
;;                   the manual's operation text tests COUNT > SIZE for the undefined case.
;;                   Plain: 0 .. w.
;;   bit-offset      bt bts btr btc with an immediate: the processor uses offset mod w.
;;   masked-count    rorx: the processor uses count & m.
;;   (below N)       0 <= value < N: element indices, comparison predicates, rounding controls
;;   (bits MASK)     0 <= value and no bit outside MASK: selectors with reserved bits
;;   lanes           0 <= value < number of 128-bit lanes of the widest vector operand
;; (Intel SDM vol. 2, the Operation sections of SAL/SAR/SHL/SHR, RCL/RCR/ROL/ROR, SHLD, SHRD
;; and BT; written from the manual's text as remembered, not checked on hardware.)
(define immediate-meanings
  '(((shl shr sar sal) shift)
    ((rol ror) rotate)
    ((rcl rcr) rotate-carry)
    ((shld shrd) double-shift)
    ((bt bts btr btc) bit-offset)
    ((rorx) masked-count)
    ((pextrb vpextrb pinsrb vpinsrb) (below 16))
    ((pextrw vpextrw pinsrw vpinsrw) (below 8))
    ((pextrd vpextrd pinsrd vpinsrd extractps vextractps) (below 4))
    ((pextrq vpextrq pinsrq vpinsrq) (below 2))
    ((cmpps cmppd cmpss cmpsd) (below 8))
    ((vcmpps vcmppd vcmpss vcmpsd vcmpph vcmpsh) (below 32))
    ((vpcmpb vpcmpub vpcmpw vpcmpuw vpcmpd vpcmpud vpcmpq vpcmpuq) (below 8))
    ((pclmulqdq vpclmulqdq) (bits #x11))
    ((roundps roundpd roundss roundsd vroundps vroundpd vroundss vroundsd) (below 16))
    ((sha1rnds4) (below 4))
    ((vextracti128 vextractf128 vinserti128 vinsertf128
      vextracti64x4 vextractf64x4 vinserti64x4 vinsertf64x4
      vextracti32x8 vextractf32x8 vinserti32x8 vinsertf32x8) (below 2))
    ((vextracti32x4 vextractf32x4 vinserti32x4 vinsertf32x4
      vextracti64x2 vextractf64x2 vinserti64x2 vinsertf64x2) lanes)))
;; -> #f, or what the processor does with the last immediate of the instruction
(define (immediate-meaning-problem mnemonic u-ops)
  (define rule (for/first ([e immediate-meanings] #:when (memq mnemonic (car e))) (cadr e)))
  (define v (for/last ([u u-ops] #:when (eq? (car u) 'imm)) (cadr u)))
  (define w (and (pair? u-ops) (user-gpr-width (car u-ops))))
  (define (vector-bits u)
    (match u
      [(list* 'reg n _) (let ([i (reg-name-info n)]) (if (and i (memq (car i) '(xmm ymm zmm))) (cadr i) 0))]
      [(list* 'vreg cls _ _) (case cls [(xmm) 128] [(ymm) 256] [(zmm) 512] [else 0])]
      [_ 0]))
  (define (outside n) (format "the immediate ~a is outside 0 to ~a, the values the instruction defines for it" v (sub1 n)))
  (cond
    [(not (and rule v)) #f]
    [(memq rule '(shift rotate rotate-carry double-shift bit-offset masked-count))
     (cond
       [(not w) #f]
       [else
        (define m (if (= w 64) 63 31))
        (define c (bitwise-and v m))       ; the count the processor sees (the field is 8 bits)
        (define masked (if (= c v) "" (format "the processor uses the low ~a bits of the count ~a, which is ~a; " (if (= m 63) 6 5) v c)))
        (case rule
          [(shift)
           (cond [(>= c w) (format "~aa count of ~a shifts all ~a bits of the operand out: the result does not depend on the operand (0, or the sign in every bit for sar)" masked c w)]
                 [(= c v) #f]
                 [else (format "~athe instruction shifts by ~a" masked c)])]
          [(rotate)
           (cond [(>= c w) (format "~aa count of ~a rotates the ~a-bit operand by ~a mod ~a = ~a (the flags are those of a non-zero count)" masked c w c w (modulo c w))]
                 [(= c v) #f]
                 [else (format "~athe instruction rotates by ~a" masked c)])]
          [(rotate-carry)
           (define span (if (memv w '(8 16)) (add1 w) #f))   ; the operand and CF
           (cond [(and span (>= c span)) (format "~aa count of ~a rotates the ~a bits of the operand and CF by ~a mod ~a = ~a" masked c span c span (modulo c span))]
                 [(= c v) #f]
                 [else (format "~athe instruction rotates by ~a" masked c)])]
          [(double-shift)
           (cond [(> c w) (format "~aa count of ~a is greater than the ~a bits of the operand: the result and the flags are undefined" masked c w)]
                 [(= c v) #f]
                 [else (format "~athe instruction shifts by ~a" masked c)])]
          [(bit-offset)
           (and (not (and (<= 0 v) (< v w)))
                (format "the bit offset ~a is outside the ~a bits of the operand: the processor uses the offset mod ~a, which is bit ~a" v w w (modulo v w)))]
          [(masked-count) (and (not (= c v)) (format "~athe instruction rotates by ~a" masked c))])])]
    [else
     (match rule
       [(list 'below n) (and (not (and (<= 0 v) (< v n))) (outside n))]
       [(list 'bits mask)
        (and (not (and (<= 0 v) (zero? (bitwise-and v (bitwise-not mask)))))
             (format "the immediate ~a has bits outside 0x~a, which the instruction reserves" v (number->string mask 16)))]
       ['lanes (let ([bits (apply max 0 (map vector-bits u-ops))])
                 (and (> bits 0) (not (and (<= 0 v) (< v (quotient bits 128))))
                      (format "the immediate ~a is outside 0 to ~a, the 128-bit lanes of the ~a-bit vector" v (sub1 (quotient bits 128)) bits)))])]))

;; ---------------------------------------------------------------- operand widths
;; -> #f when the operand widths are not why no form matches, else a sentence saying so
(define (operand-width-problem mnemonic u-ops)
  (and (null? (matching-forms mnemonic u-ops #:decorators? #f #:sizes? #f))
       (pair? (matching-forms mnemonic u-ops #:decorators? #f #:sizes? #f #:widths? #f))
       (if (assq mnemonic assembler-operand-widths)
           (format "~a is not written with operands of these widths (the general-purpose operands do not have the widths one operand size gives them, the assembler does not take them, or the result is undefined)" mnemonic)
           "the general-purpose operands do not have the widths one operand size gives them (they are the same width, except where the instruction extends or narrows)")))

;; ---------------------------------------------------------------- size keywords
;; -> #f when the size keywords are not why no form matches, else what is wrong with them
(define (memory-size-problem mnemonic u-ops)
  (define others (matching-forms mnemonic u-ops #:sizes? #f))
  (cond
    [(or (null? others) (pair? (matching-forms mnemonic u-ops))) #f]
    [else
     (for/or ([u u-ops] [i (in-naturals)])
       (match u
         [(list 'mem base index scale disp sym size decor)
          #:when size
          (define plain (for/list ([o u-ops] [j (in-naturals)])
                          (if (= i j) (list 'mem base index scale disp sym #f decor) o)))
          (define sizes (remove-duplicates (filter values (for/list ([f others]) (memory-operand-bytes mnemonic f plain i)))))
          (and (pair? sizes) (not (memv (memory-operand-bytes mnemonic (car others) u-ops i) sizes))
               (format "~a ptr: the memory operand of this instruction is ~a bytes~a" size
                       (apply string-append (add-between (map number->string (sort sizes <)) " or "))
                       (if (assq 'bcst decor) " per broadcast element" "")))]
         [_ #f]))]))

;; ---------------------------------------------------------------- decorators
;; -> #f when the decorators are not why no form matches, else what is wrong with them
(define (decorator-problem mnemonic u-ops)
  (define shaped (matching-forms mnemonic u-ops #:decorators? #f #:sizes? #f))
  (define decors (append* (for/list ([u u-ops]) (operand-decors u))))
  (cond
    [(or (null? shaped) (null? decors)) #f]
    [(pair? (matching-forms mnemonic u-ops #:sizes? #f)) #f]
    [else
     (define (strip u keep?)
       (match u
         [(list 'reg n ds) (list 'reg n (filter keep? ds))]
         [(list 'vreg c n v ds) (list 'vreg c n v (filter keep? ds))]
         [(list 'mem b x s d y z ds) (list 'mem b x s d y z (filter keep? ds))]
         [_ u]))
     ;; the first decorator that no form takes even alone
     (define alone
       (for/or ([kind '(mask z bcst round)])
         (and (assq kind decors)
              (null? (for/list ([f shaped]
                                #:when (form-admits-decorators? f (for/list ([u u-ops]) (strip u (lambda (d) (eq? (car d) kind))))))
                       f))
              kind)))
     (define (show kind)
       (case kind
         [(mask) "a write mask (it goes on the first operand of an instruction that has one)"]
         [(z) "{z} (it goes on the first operand of an instruction that can zero)"]
         [(bcst) (let ([ns (remove-duplicates (filter values (map form-broadcast-count shaped)))])
                   (if (null? ns) "a {1toN} broadcast"
                       (format "this {1toN} broadcast (with these operands: ~a)"
                               (apply string-append (add-between (map (lambda (n) (format "{1to~a}" n)) ns) " or ")))))]
         [(round) (let ([kinds (remove-duplicates (filter values (map form-rounding shaped)))])
                    (cond [(null? kinds) "{sae} or a rounding mode"]
                          [(equal? kinds '(sae)) "a rounding mode (it takes {sae})"]
                          [(equal? kinds '(rounding)) "{sae} (it takes {rn-sae}, {rd-sae}, {ru-sae} or {rz-sae})"]
                          [else "this rounding decorator"]))]))
     (if alone
         (format "~a does not take ~a" mnemonic (show alone))
         (format "~a does not take these decorators together" mnemonic))]))

#lang racket/base

(require
 racket/format
 racket/math
 "template.rkt"
) ; end require

(provide
 render-template
 render-fstring
 write-template
 format-fstring-value
 template->sql
 html-render
) ; end provide

;; write-template — 把模板各段直接流写到端口, 不物化整串。
;;
;; 目的: 与 printf 性能对齐。(display t"x={v}") 经此路径 = 写字面段 +
;; 逐插值直接写端口, 与 (printf "x=~a" v) 等量工作; 相比 f"" 的
;; (string-append ...) 省掉整条输出串的分配 (用户指出的"多一次拷贝")。
;;
;; 快路径: 插值无 format-spec 且无 conversion (常见的 {v}) → 直接
;; (display value port), 语义等同 ~a 但省掉中间字符串; 否则走
;; format-fstring-value 格式化后 write-string (仅带格式的插值才分配)。
(define (write-template tpl port)
  (define-values (strings interpolations)
    (checked-template-parts 'write-template tpl))
  (unless (output-port? port)
    (raise-argument-error 'write-template "output-port?" port))
  (let loop ((strings strings) (interpolations interpolations))
    (write-string (car strings) port)
    (cond
      ((null? interpolations) (void))
      (else
       (define i (car interpolations))
       (define spec (interpolation-format-spec i))
       (define conv (interpolation-conversion i))
       ;; the macros store "no conversion" as ""
       (if (and (not spec) (no-conversion? conv))
           ;; 快路径: {v} 无格式 → 直接写端口 (≡ printf ~a, 零中间串)
           (display (interpolation-value i) port)
           ;; 慢路径: 带 format-spec/conversion, 仅此时分配格式化串
           (write-string
            (format-fstring-value (interpolation-value i) spec conv) port))
       (loop (cdr strings) (cdr interpolations))))))

;; 装填 template.rkt 的流式渲染钩子 → (display a-template) 走 write-template。
(set-box! template-write-hook write-template)

(define (checked-template-parts who tpl)
  (unless (template? tpl)
    (raise-argument-error who "template?" tpl)
  ) ; end unless template?
  (define strings (template-strings tpl))
  (define interpolations (template-interpolations tpl))
  (unless (and (list? strings)
               (andmap string? strings)
          ) ; end and
    (raise-argument-error who "(listof string?)" strings)
  ) ; end unless strings
  (unless (and (list? interpolations)
               (andmap interpolation? interpolations)
          ) ; end and
    (raise-argument-error who "(listof interpolation?)" interpolations)
  ) ; end unless interpolations
  (unless (= (length strings)
             (add1 (length interpolations))
          ) ; end =
    (raise-arguments-error who
                           "template strings and interpolations have incompatible lengths"
                           "strings"
                           strings
                           "interpolations"
                           interpolations
    ) ; end raise-arguments-error
  ) ; end unless length invariant
  (values strings interpolations)
) ; end define checked-template-parts

;; By default each interpolation is formatted with its format spec and
;; conversion, exactly as `f"..."` and `write-template` format it, so
;; the four ways to turn a template into text agree.  Passing either
;; keyword replaces that: the interpolation goes through
;; `interpolation->string` (default: its value) and then
;; `value->string` (default: `~a`), and the spec and conversion are
;; the caller's business.
(define (render-template tpl
                         #:interpolation->string (interpolation->string #f)
                         #:value->string (value->string #f)
        ) ; end define formals
  (render-template/who
   'render-template
   tpl
   (if (or interpolation->string value->string)
       (let ((project (or interpolation->string interpolation-value))
             (finish (or value->string ~a))
            ) ; end let bindings
         (lambda (part)
           (finish (project part))
         ) ; end lambda
       ) ; end let
       format-interpolation
   ) ; end if
  ) ; end render-template/who
) ; end define render-template

(define (format-interpolation part)
  (format-fstring-value (interpolation-value part)
                        (interpolation-format-spec part)
                        (interpolation-conversion part)
  ) ; end format-fstring-value
) ; end define format-interpolation

;; `who` names the public function in argument and result errors;
;; `part->string` turns one interpolation into its text.
(define (render-template/who who tpl part->string)
  (define-values (strings interpolations)
    (checked-template-parts who tpl)
  ) ; end define-values
  (define out (open-output-string))
  (let loop ((strings strings)
             (interpolations interpolations)
        ) ; end loop bindings
    (write-string (car strings) out)
    (cond
      ((null? interpolations)
       (void)
      ) ; end no more interpolations
      (else
       (define text (part->string (car interpolations)))
       (unless (string? text)
         (raise-result-error who "string?" text)
       ) ; end unless string
       (write-string text out)
       (loop (cdr strings)
             (cdr interpolations)
       ) ; end loop
      ) ; end interpolation part
    ) ; end cond
  ) ; end let loop
  (get-output-string out)
) ; end define render-template/who

(define (render-fstring tpl)
  (render-template/who 'render-fstring tpl format-interpolation)
) ; end define render-fstring

(define (format-fstring-value value format-spec conversion)
  (define converted-value (apply-conversion value conversion))
  (cond
    ;; No format spec, or an empty one (`{x}` and `{x:}`): the value
    ;; as `~a` writes it.  Any non-empty spec goes through the format
    ;; mini-language, whose reference is Python: an untyped flonum is
    ;; then written with the shortest digits and Python's exponent
    ;; form, so `{1e-7:>8}` is "   1e-07" while `{1e-7}` and `{1e-7:}`
    ;; are "1e-7".
    ((or (not format-spec)
         (equal? format-spec "")
     ) ; end or
     (~a converted-value)
    ) ; end no format spec
    ((converted-by-string-conversion? conversion)
     (format-string-value converted-value format-spec)
    ) ; end string conversion
    (else
     (format-value converted-value format-spec)
    ) ; end ordinary value
  ) ; end cond
) ; end define format-fstring-value

(define (apply-conversion value conversion)
  (cond
    ((no-conversion? conversion) value)
    ((equal? conversion "s") (~a value))
    ((equal? conversion "r") (~v value))
    ((equal? conversion "a") (~v value))
    (else
     (raise-arguments-error 'format-fstring-value
                            "unsupported conversion"
                            "conversion"
                            conversion
     ) ; end raise-arguments-error
    ) ; end unsupported conversion
  ) ; end cond
) ; end define apply-conversion

;; "No conversion" is "" from the macros; #f and 'none are accepted
;; from hand-built interpolations.
(define (no-conversion? conversion)
  (or (equal? conversion "")
      (not conversion)
      (eq? conversion 'none)
  ) ; end or
) ; end define no-conversion?

(define (converted-by-string-conversion? conversion)
  (not (no-conversion? conversion))
) ; end define converted-by-string-conversion?

(struct format-options (fill align sign zero? width precision type explicit-fill? alternate?) #:transparent)

(define (format-value value spec)
  (define options (parse-format-spec spec))
  (define type (format-options-type options))
  (cond
    ((not type)
     (cond
       ((exact-integer? value)
        (format-integer-value value options)
       ) ; end integer
       ((real? value)
        (format-real-value value options)
       ) ; end real
       (else
        (format-string-value (~a value) spec)
       ) ; end string-like fallback
     ) ; end cond
    ) ; end default type
    ((eqv? type #\s)
     (if (string? value)
         (format-string-value value spec)
         (raise-arguments-error 'format-fstring-value
                                "unknown format code 's' for non-string value"
                                "format-spec"
                                spec
                                "value"
                                value
         ) ; end raise-arguments-error
     ) ; end if
    ) ; end string-like format
    ((memv type '(#\d #\b #\o #\x #\X))
     (format-integer-value value options)
    ) ; end integer format
    ((memv type '(#\f #\F #\e #\E #\g #\G #\%))
     (format-real-value value options)
    ) ; end real format
    (else
     (raise-arguments-error 'format-fstring-value
                            "unsupported format type (supported: s d b o x X e E f F g G %)"
                            "format-spec"
                            spec
     ) ; end raise-arguments-error
    ) ; end unsupported type
  ) ; end cond
) ; end define format-value

(define (format-string-value value spec)
  (define options (parse-format-spec spec))
  (define type (format-options-type options))
  (unless (or (not type) (char=? type #\s))
    (raise-arguments-error 'format-fstring-value
                           "numeric format type cannot be used after string conversion"
                           "format-spec"
                           spec
    ) ; end raise-arguments-error
  ) ; end unless string type
  (when (format-options-sign options)
    (raise-arguments-error 'format-fstring-value
                           (if (eqv? (format-options-sign options) #\space)
                               "space not allowed in string format specifier"
                               "sign not allowed in string format specifier"
                           ) ; end if
                           "format-spec"
                           spec
    ) ; end raise-arguments-error
  ) ; end when sign
  (when (format-options-alternate? options)
    (raise-arguments-error 'format-fstring-value
                           "alternate form (#) not allowed in string format specifier"
                           "format-spec"
                           spec
    ) ; end raise-arguments-error
  ) ; end when alternate
  (when (or (eqv? (format-options-align options) #\=)
            (and (format-options-zero? options)
                 (not (format-options-align options))
                 (not (format-options-explicit-fill? options))
            ) ; end and
        ) ; end or
    (raise-arguments-error 'format-fstring-value
                           "= alignment is not allowed in string format specifier"
                           "format-spec"
                           spec
    ) ; end raise-arguments-error
  ) ; end when sign-aware alignment
  (define text (if (format-options-precision options)
                   (substring value
                              0
                              (min (string-length value)
                                   (format-options-precision options)
                              ) ; end min
                   ) ; end substring
                   value
               ) ; end if
  ) ; end define text
  (apply-alignment text options #f)
) ; end define format-string-value

(define (format-integer-value value options)
  ;; The integer presentation types need an exact integer: 1.0 is not
  ;; a `d`, and `number->string` cannot print a flonum in base 2/8/16.
  (unless (exact-integer? value)
    (raise-argument-error 'format-fstring-value "exact-integer?" value)
  ) ; end unless exact integer
  (when (format-options-precision options)
    (raise-arguments-error 'format-fstring-value
                           "precision not allowed in integer format specifier"
                           "precision"
                           (format-options-precision options)
    ) ; end raise-arguments-error
  ) ; end when precision
  (define type (format-options-type options))
  (define base
    (case type
      ((#\b) 2)
      ((#\o) 8)
      ((#\x #\X) 16)
      (else 10)
    ) ; end case
  ) ; end define base
  (define is-negative? (negative? value))
  (define digits (number->string (abs value) base))
  (define cased-digits
    (if (eqv? type #\X)
        (string-upcase digits)
        digits
    ) ; end if
  ) ; end define cased-digits
  (apply-number-alignment (sign-prefix is-negative? (format-options-sign options))
                          (integer-prefix type (format-options-alternate? options))
                          cased-digits
                          options
  ) ; end apply-alignment
) ; end define format-integer-value

(define (format-real-value value options)
  (unless (real? value)
    (raise-argument-error 'format-fstring-value "real?" value)
  ) ; end unless real
  ;; Without a presentation type `#` only asks for a decimal point,
  ;; which the untyped form always has (`{1.0:#}` is "1.0").
  (when (and (format-options-alternate? options)
             (format-options-type options)
        ) ; end and
    (raise-arguments-error 'format-fstring-value
                           "alternate form (#) is not supported for real format specifier"
                           "format-type"
                           (format-options-type options)
    ) ; end raise-arguments-error
  ) ; end when alternate
  (define type (format-options-type options))
  (define percent? (eqv? type #\%))
  (define base-value (if percent? (* value 100) value))
  (define is-negative?
    (or (negative? base-value)
        (eqv? base-value -0.0)
    ) ; end or
  ) ; end define is-negative?
  (define unsigned-number
    (cond
      ((and (flonum? base-value) (nan? base-value)) "nan")
      ((and (flonum? base-value) (infinite? base-value)) "inf")
      (else
       (define magnitude (abs (inexact->exact base-value)))
       (define precision (format-options-precision options))
       (case type
         ((#\f #\F #\%)
          (fixed-notation magnitude (or precision 6))
         ) ; end fixed
         ((#\e #\E)
          (exponential-notation magnitude (or precision 6))
         ) ; end exponential
         ((#\g #\G)
          (general-notation magnitude (or precision 6))
         ) ; end general
         (else
          ;; No presentation type.  Without a precision every digit
          ;; of the number is kept (the shortest digits that read back
          ;; as the same flonum; an exact rational as it is written).
          ;; With a precision it is that many significant digits.
          (cond
            (precision
             (significant-notation magnitude
                                   precision
                                   (format-options-alternate? options)
             ) ; end significant-notation
            ) ; end precision
            ((flonum? base-value)
             (if (format-options-alternate? options)
                 (with-decimal-point (shortest-notation (abs base-value)))
                 (shortest-notation (abs base-value))
             ) ; end if
            ) ; end flonum
            (else
             (number->string (abs base-value))
            ) ; end exact rational
          ) ; end cond
         ) ; end default
       ) ; end case
      ) ; end finite
    ) ; end cond
  ) ; end define unsigned-number
  (define cased
    (if (memv type '(#\F #\E #\G))
        (string-upcase unsigned-number)
        unsigned-number
    ) ; end if
  ) ; end define cased
  (define unsigned-text
    (if percent?
        (string-append cased "%")
        cased
    ) ; end if
  ) ; end define unsigned-text
  (apply-number-alignment (sign-prefix is-negative? (format-options-sign options))
                          ""
                          unsigned-text
                          options
  ) ; end apply-alignment
) ; end define format-real-value

;; The three notations work on the exact value of the number, so a
;; flonum is rounded from its exact binary value and a tie goes to
;; the even digit (`round` on exact rationals), as in Python:
;; 0.125 -> "0.12", 2.5 -> "2".

;; `magnitude` is an exact nonnegative rational.
(define (fixed-notation magnitude precision)
  (define digits
    (number->string (round (* magnitude (expt 10 precision))))
  ) ; end define digits
  (cond
    ((zero? precision)
     digits
    ) ; end no fraction
    (else
     (define padded
       (if (<= (string-length digits) precision)
           (string-append (make-string (- (add1 precision) (string-length digits)) #\0)
                          digits
           ) ; end string-append
           digits
       ) ; end if
     ) ; end define padded
     (define split (- (string-length padded) precision))
     (string-append (substring padded 0 split)
                    "."
                    (substring padded split)
     ) ; end string-append
    ) ; end fraction
  ) ; end cond
) ; end define fixed-notation

;; Returns (values digits exponent): `digits` is a string of
;; `precision` + 1 decimal digits d0 d1 ..., and the rounded value is
;; d0.d1... * 10^exponent.
(define (scientific-digits magnitude precision)
  (cond
    ((zero? magnitude)
     (values (make-string (add1 precision) #\0) 0)
    ) ; end zero
    (else
     (define exponent (order-of-magnitude magnitude))
     (define scaled (round (* magnitude (expt 10 (- precision exponent)))))
     (if (>= scaled (expt 10 (add1 precision)))
         ;; rounding carried into a new leading digit: 9.99 -> 10.0
         (values (number->string (quotient scaled 10))
                 (add1 exponent)
         ) ; end values
         (values (number->string scaled)
                 exponent
         ) ; end values
     ) ; end if
    ) ; end nonzero
  ) ; end cond
) ; end define scientific-digits

(define (exponent-suffix exponent)
  (define digits (number->string (abs exponent)))
  (string-append "e"
                 (if (negative? exponent) "-" "+")
                 (if (< (string-length digits) 2) "0" "")
                 digits
  ) ; end string-append
) ; end define exponent-suffix

(define (mantissa-text digits)
  (if (= (string-length digits) 1)
      digits
      (string-append (substring digits 0 1) "." (substring digits 1))
  ) ; end if
) ; end define mantissa-text

(define (exponential-notation magnitude precision)
  (define-values (digits exponent) (scientific-digits magnitude precision))
  (string-append (mantissa-text digits) (exponent-suffix exponent))
) ; end define exponential-notation

;; `g`: `precision` significant digits; fixed notation when the
;; decimal exponent is in [-4, precision), exponential otherwise;
;; trailing zeros of the fraction are dropped.
(define (general-notation magnitude precision)
  (define significant (max 1 precision))
  (define-values (digits exponent) (scientific-digits magnitude (sub1 significant)))
  (cond
    ((and (<= -4 exponent)
          (< exponent significant)
     ) ; end and
     (strip-fraction-zeros
      (fixed-notation magnitude (max 0 (- significant 1 exponent)))
     ) ; end strip-fraction-zeros
    ) ; end fixed
    (else
     (string-append (strip-fraction-zeros (mantissa-text digits))
                    (exponent-suffix exponent)
     ) ; end string-append
    ) ; end exponential
  ) ; end cond
) ; end define general-notation

;; No presentation type and no precision, for a finite nonnegative
;; flonum: the shortest digits that identify it, in fixed notation
;; with at least one digit after the point when the decimal exponent
;; is in [-4, 16), in exponential notation otherwise (Python's `repr`:
;; "0.1", "1e-07", "1e+16", "123456789.0").  `{x}` without any format
;; spec is `~a` and spells exponents the Racket way ("1e-07" there is
;; "1e-7").
(define (shortest-notation value)
  ;; `number->string` gives the shortest digits; take them apart
  (define text (number->string value))
  (define e-index
    (for/first ((ch (in-string text))
                (index (in-naturals))
                #:when (char=? ch #\e)
               ) ; end for/first clauses
      index
    ) ; end for/first
  ) ; end define e-index
  (define mantissa (if e-index (substring text 0 e-index) text))
  (define written-exponent
    (if e-index
        (string->number (substring text (add1 e-index)))
        0
    ) ; end if
  ) ; end define written-exponent
  (define point-index
    (for/first ((ch (in-string mantissa))
                (index (in-naturals))
                #:when (char=? ch #\.)
               ) ; end for/first clauses
      index
    ) ; end for/first
  ) ; end define point-index
  (define integer-part (if point-index (substring mantissa 0 point-index) mantissa))
  (define fraction-part (if point-index (substring mantissa (add1 point-index)) ""))
  (define all-digits (string-append integer-part fraction-part))
  (define leading-zeros
    (let loop ((index 0))
      (if (and (< index (string-length all-digits))
               (char=? (string-ref all-digits index) #\0)
          ) ; end and
          (loop (add1 index))
          index
      ) ; end if
    ) ; end let loop
  ) ; end define leading-zeros
  (cond
    ((= leading-zeros (string-length all-digits))
     "0.0"
    ) ; end zero
    (else
     (define digits
       (let loop ((end (string-length all-digits)))
         (if (char=? (string-ref all-digits (sub1 end)) #\0)
             (loop (sub1 end))
             (substring all-digits leading-zeros end)
         ) ; end if
       ) ; end let loop
     ) ; end define digits
     ;; value = d.ddd * 10^exponent
     (define exponent
       (+ written-exponent (string-length integer-part) -1 (- leading-zeros))
     ) ; end define exponent
     (define count (string-length digits))
     (cond
       ((or (< exponent -4)
            (>= exponent 16)
        ) ; end or
        (string-append (mantissa-text digits) (exponent-suffix exponent))
       ) ; end exponential
       ((negative? exponent)
        (string-append "0." (make-string (- (- exponent) 1) #\0) digits)
       ) ; end below one
       ((>= exponent (sub1 count))
        (string-append digits (make-string (- exponent (sub1 count)) #\0) ".0")
       ) ; end integral
       (else
        (string-append (substring digits 0 (add1 exponent))
                       "."
                       (substring digits (add1 exponent))
        ) ; end string-append
       ) ; end fraction
     ) ; end cond
    ) ; end nonzero
  ) ; end cond
) ; end define shortest-notation

;; No presentation type, with a precision: `precision` significant
;; digits; fixed notation with at least one digit after the point when
;; the decimal exponent is in [-4, precision - 1), exponential
;; otherwise (Python's rule: 3.14159 with .3 is "3.14", 100.0 with .3
;; is "1e+02", 1.0 with .3 is "1.0").
;; With `keep-zeros?` (the `#` flag) trailing zeros stay and a decimal
;; point is always written: 1.0 with #.3 is "1.00", 5.0 with #.1 is
;; "5.e+00".
(define (significant-notation magnitude precision (keep-zeros? #f))
  (define (trim text)
    (if keep-zeros?
        text
        (strip-fraction-zeros text)
    ) ; end if
  ) ; end define trim
  (define significant (max 1 precision))
  (define-values (digits exponent) (scientific-digits magnitude (sub1 significant)))
  (cond
    ((and (<= -4 exponent)
          (< exponent (sub1 significant))
     ) ; end and
     (define text
       (trim (fixed-notation magnitude (- significant 1 exponent)))
     ) ; end define text
     (if (for/or ((ch (in-string text))) (char=? ch #\.))
         text
         (string-append text ".0")
     ) ; end if
    ) ; end fixed
    (keep-zeros?
     (with-decimal-point
      (string-append (mantissa-text digits) (exponent-suffix exponent))
     ) ; end with-decimal-point
    ) ; end exponential, zeros kept
    (else
     (string-append (trim (mantissa-text digits))
                    (exponent-suffix exponent)
     ) ; end string-append
    ) ; end exponential
  ) ; end cond
) ; end define significant-notation

;; `text` with a decimal point after its digits when it has none
;; ("1e-07" -> "1.e-07").
(define (with-decimal-point text)
  (cond
    ((for/or ((ch (in-string text))) (char=? ch #\.))
     text
    ) ; end has a point
    (else
     (define e-index
       (for/first ((ch (in-string text))
                   (index (in-naturals))
                   #:when (char=? ch #\e)
                  ) ; end for/first clauses
         index
       ) ; end for/first
     ) ; end define e-index
     (if e-index
         (string-append (substring text 0 e-index) "." (substring text e-index))
         (string-append text ".")
     ) ; end if
    ) ; end no point
  ) ; end cond
) ; end define with-decimal-point

(define (strip-fraction-zeros text)
  (cond
    ((not (for/or ((ch (in-string text))) (char=? ch #\.)))
     text
    ) ; end no fraction
    (else
     (let loop ((end (string-length text)))
       (define last (string-ref text (sub1 end)))
       (cond
         ((char=? last #\0) (loop (sub1 end)))
         ((char=? last #\.) (substring text 0 (sub1 end)))
         (else (substring text 0 end))
       ) ; end cond
     ) ; end let loop
    ) ; end fraction
  ) ; end cond
) ; end define strip-fraction-zeros

(define (sign-prefix negative? sign)
  (cond
    (negative? "-")
    ((eqv? sign #\+) "+")
    ((eqv? sign #\space) " ")
    (else "")
  ) ; end cond
) ; end define sign-prefix

(define (integer-prefix type alternate?)
  (cond
    ((not alternate?) "")
    ((eqv? type #\b) "0b")
    ((eqv? type #\o) "0o")
    ((eqv? type #\x) "0x")
    ((eqv? type #\X) "0X")
    (else "")
  ) ; end cond
) ; end define integer-prefix

(define (parse-format-spec spec)
  (unless (string? spec)
    (raise-argument-error 'format-fstring-value "string?" spec)
  ) ; end unless string
  (define length (string-length spec))
  (define index 0)
  (define fill #\space)
  (define align #f)
  (define explicit-fill? #f)
  (when (and (< 1 length)
             (alignment-char? (string-ref spec 1))
        ) ; end and
    (set! fill (string-ref spec 0))
    (set! align (string-ref spec 1))
    (set! explicit-fill? #t)
    (set! index 2)
  ) ; end when fill align
  (when (and (not align)
             (< index length)
             (alignment-char? (string-ref spec index))
        ) ; end and
    (set! align (string-ref spec index))
    (set! index (add1 index))
  ) ; end when align
  (define sign #f)
  (when (and (< index length)
             (sign-char? (string-ref spec index))
        ) ; end and
    (set! sign (string-ref spec index))
    (set! index (add1 index))
  ) ; end when sign
  (define alternate? #f)
  (when (and (< index length)
             (char=? (string-ref spec index) #\#)
        ) ; end and
    (set! alternate? #t)
    (set! index (add1 index))
  ) ; end when alternate
  (define zero? #f)
  (when (and (< index length)
             (char=? (string-ref spec index) #\0)
        ) ; end and
    (set! zero? #t)
    (set! index (add1 index))
  ) ; end when zero
  (define-values (width next-index) (read-digits spec index))
  (set! index next-index)
  (when (and (< index length)
             (memv (string-ref spec index) '(#\, #\_))
        ) ; end and
    (raise-arguments-error 'format-fstring-value
                           "the grouping option (, or _) is not supported"
                           "format-spec"
                           spec
    ) ; end raise-arguments-error
  ) ; end when grouping
  (define precision #f)
  (when (and (< index length)
             (char=? (string-ref spec index) #\.)
        ) ; end and
    (define-values (parsed-precision after-precision)
      (read-digits spec (add1 index))
    ) ; end define-values
    (unless parsed-precision
      (raise-arguments-error 'format-fstring-value
                             "expected precision after ."
                             "format-spec"
                             spec
      ) ; end raise-arguments-error
    ) ; end unless precision
    (set! precision parsed-precision)
    (set! index after-precision)
  ) ; end when precision
  (define type #f)
  (when (< index length)
    (set! type (string-ref spec index))
    (set! index (add1 index))
  ) ; end when type
  (unless (= index length)
    (raise-arguments-error 'format-fstring-value
                           "could not parse format spec"
                           "format-spec"
                           spec
    ) ; end raise-arguments-error
  ) ; end unless fully parsed
  (format-options fill align sign zero? width precision type explicit-fill? alternate?)
) ; end define parse-format-spec

(define (read-digits spec index)
  (define length (string-length spec))
  (let loop ((index index)
             (digits '())
        ) ; end loop bindings
    (cond
      ((and (< index length)
            (char-numeric? (string-ref spec index))
       ) ; end and
       (loop (add1 index)
             (cons (string-ref spec index) digits)
       ) ; end loop
      ) ; end digit
      ((null? digits)
       (values #f index)
      ) ; end no digits
      (else
       (values (string->number (list->string (reverse digits)))
               index
       ) ; end values
      ) ; end done
    ) ; end cond
  ) ; end let loop
) ; end define read-digits

(define (alignment-char? ch)
  (memv ch '(#\< #\> #\^ #\=))
) ; end define alignment-char?

(define (sign-char? ch)
  (memv ch '(#\+ #\- #\space))
) ; end define sign-char?

(define (apply-number-alignment sign prefix digits options)
  (define text (string-append sign prefix digits))
  (define width (format-options-width options))
  (cond
    ((or (not width) (<= width (string-length text))) text)
    (else
     (define fill-string
       (string (if (and (format-options-zero? options)
                        (not (format-options-explicit-fill? options))
                   ) ; end and
                   #\0
                   (format-options-fill options)
               ) ; end if
       ) ; end string
     ) ; end define fill-string
     (define align (or (format-options-align options) #\>))
     (define pad-count (- width (string-length text)))
     (cond
       ((or (eqv? align #\=)
            (and (format-options-zero? options)
                 (not (format-options-align options))
            ) ; end and
        ) ; end or
        (string-append sign
                       prefix
                       (make-padding fill-string pad-count)
                       digits
        ) ; end string-append
       ) ; end sign-aware padding
       ((eqv? align #\<)
        (string-append text (make-padding fill-string pad-count))
       ) ; end left align
       ((eqv? align #\^)
        (define left-count (quotient pad-count 2))
        (define right-count (- pad-count left-count))
        (string-append (make-padding fill-string left-count)
                       text
                       (make-padding fill-string right-count)
        ) ; end string-append
       ) ; end center align
       (else
        (string-append (make-padding fill-string pad-count) text)
       ) ; end right align
     ) ; end cond
    ) ; end needs padding
  ) ; end cond
) ; end define apply-number-alignment

(define (apply-alignment text options numeric?)
  (define width (format-options-width options))
  (cond
    ((or (not width) (<= width (string-length text))) text)
    (else
     (define fill-string
       (string (if (and (format-options-zero? options)
                        (not (format-options-explicit-fill? options))
                   ) ; end and
                   #\0
                   (format-options-fill options)
               ) ; end if
       ) ; end string
     ) ; end define fill-string
     (define align
       (or (format-options-align options)
           (if numeric? #\> #\<)
       ) ; end or
     ) ; end define align
     (define pad-count (- width (string-length text)))
     (cond
       ((and numeric?
             (or (eqv? align #\=)
                 (and (format-options-zero? options)
                      (not (format-options-align options))
                 ) ; end and
             ) ; end or
             (has-sign-prefix? text)
        ) ; end and
        (string-append (substring text 0 1)
                       (make-padding fill-string pad-count)
                       (substring text 1)
        ) ; end string-append
       ) ; end sign-aware padding
       ((eqv? align #\<)
        (string-append text (make-padding fill-string pad-count))
       ) ; end left align
       ((eqv? align #\^)
        (define left-count (quotient pad-count 2))
        (define right-count (- pad-count left-count))
        (string-append (make-padding fill-string left-count)
                       text
                       (make-padding fill-string right-count)
        ) ; end string-append
       ) ; end center align
       (else
        (string-append (make-padding fill-string pad-count) text)
       ) ; end right align
     ) ; end cond
    ) ; end needs padding
  ) ; end cond
) ; end define apply-alignment

(define (has-sign-prefix? text)
  (and (positive? (string-length text))
       (memv (string-ref text 0) '(#\+ #\- #\space))
  ) ; end and
) ; end define has-sign-prefix?

;; One string of `count` fill characters.  (A list of `count`
;; one-character strings passed to `string-append` took about 20
;; bytes per character of padding on top of the result.)
(define (make-padding fill-string count)
  (make-string count (string-ref fill-string 0))
) ; end define make-padding

(define (template->sql tpl)
  (define-values (strings interpolations)
    (checked-template-parts 'template->sql tpl)
  ) ; end define-values
  (define out (open-output-string))
  (define params
    (let loop ((strings strings)
               (interpolations interpolations)
          ) ; end loop bindings
      (write-string (car strings) out)
      (cond
        ((null? interpolations)
         '()
        ) ; end no more interpolations
        (else
         (define part (car interpolations))
         (unless (identifier? (interpolation-syntax part))
           (raise-arguments-error 'template->sql
                                  "SQL template only accepts identifier slots"
                                  "interpolation"
                                  part
           ) ; end raise-arguments-error
         ) ; end unless identifier
         (write-string "?" out)
         (cons (interpolation-value part)
               (loop (cdr strings)
                     (cdr interpolations)
               ) ; end loop
         ) ; end cons
        ) ; end interpolation part
      ) ; end cond
    ) ; end let loop
  ) ; end define params
  (values (get-output-string out)
          params
  ) ; end values
) ; end define template->sql

;; Formats each interpolation (or applies `interpolation->string`) and
;; escapes the result.
(define (html-render tpl #:interpolation->string (interpolation->string #f))
  (render-template/who
   'html-render
   tpl
   (lambda (part)
     (html-escape (if interpolation->string
                      (interpolation->string part)
                      (format-interpolation part)
                  ) ; end if
     ) ; end html-escape
   ) ; end lambda
  ) ; end render-template/who
) ; end define html-render

(define (html-escape value)
  (define out (open-output-string))
  (for ((ch (in-string (if (string? value) value (~a value)))))
    (write-string
     (case ch
       ((#\<) "&lt;")
       ((#\>) "&gt;")
       ((#\&) "&amp;")
       ((#\") "&quot;")
       ;; attribute values may be single-quoted: <a title='{x}'>
       ((#\') "&#39;")
       (else (string ch))
     ) ; end case
     out
    ) ; end write-string
  ) ; end for
  (get-output-string out)
) ; end define html-escape

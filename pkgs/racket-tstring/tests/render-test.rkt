#lang racket/base

(require
 rackunit
 racket/format
 "../main.rkt"
 "../private/render.rkt"
) ; end require

(define name "Alice")

(define hello-interpolation
  (interpolation name #'name #f "")
) ; end define hello-interpolation

(define hello-template
  (template (list "hello " "")
            (list hello-interpolation)
  ) ; end template
) ; end define hello-template

(check-true (template? hello-template))
(check-equal? (template-parts hello-template) (list "hello " hello-interpolation ""))
(check-equal? (template-strings hello-template) (list "hello " ""))
(check-equal? (map interpolation-value (template-interpolations hello-template)) (list "Alice"))
(check-equal? (render-template hello-template) "hello Alice")
(check-equal? (render-fstring hello-template) "hello Alice")

(check-equal? (format-fstring-value 123 "010" "") "0000000123")
(check-equal? (format-fstring-value -123 "010" "") "-000000123")
(check-equal? (format-fstring-value -123 ">010" "") "000000-123")
(check-equal? (format-fstring-value -123 "<010" "") "-123000000")
(check-equal? (format-fstring-value -123 "x>010" "") "xxxxxx-123")
(check-equal? (format-fstring-value "abc" ">010" "") "0000000abc")
(check-equal? (format-fstring-value "abc" "0>10" "") "0000000abc")
(check-equal? (format-fstring-value 123 "#x" "") "0x7b")
(check-equal? (format-fstring-value 123 "#010x" "") "0x0000007b")
(check-equal? (format-fstring-value -123 "#010x" "") "-0x000007b")
(check-equal? (format-fstring-value 123 "#010X" "") "0X0000007B")
(check-equal? (format-fstring-value 123 "#b" "") "0b1111011")
(check-equal? (format-fstring-value 123 "#o" "") "0o173")

(check-exn
 exn:fail?
 (lambda ()
   (format-fstring-value "abc" "010" "")
 ) ; end lambda
) ; end check-exn string sign-aware zero padding

(check-exn
 exn:fail?
 (lambda ()
   (format-fstring-value "abc" "=010" "")
 ) ; end lambda
) ; end check-exn string sign-aware alignment

(check-exn
 exn:fail?
 (lambda ()
   (format-fstring-value 123 "s" "")
 ) ; end lambda
) ; end check-exn numeric string type

(check-exn
 exn:fail?
 (lambda ()
   (format-fstring-value 1.23 "s" "")
 ) ; end lambda
) ; end check-exn real string type

(check-exn
 exn:fail?
 (lambda ()
   (format-fstring-value "abc" "+10s" "")
 ) ; end lambda
) ; end check-exn string sign

(check-exn
 exn:fail?
 (lambda ()
   (format-fstring-value "abc" " 10s" "")
 ) ; end lambda
) ; end check-exn string space sign

(check-exn
 exn:fail?
 (lambda ()
   (format-fstring-value "abc" "#10s" "")
 ) ; end lambda
) ; end check-exn string alternate

(check-exn
 exn:fail?
 (lambda ()
   (format-fstring-value 123 ".2d" "")
 ) ; end lambda
) ; end check-exn integer precision

(check-exn
 exn:fail?
 (lambda ()
   (format-fstring-value 1.0 "#g" "")
 ) ; end lambda
) ; end check-exn unsupported real alternate

(define sum-template
  (template (list "sum = " "")
            (list (interpolation 3 #'(+ 1 2) #f ""))
  ) ; end template
) ; end define sum-template

(check-equal? (render-template sum-template) "sum = 3")
(check-equal? (render-template sum-template
                               #:value->string number->string
              ) ; end render-template
              "sum = 3"
) ; end check-equal?

(define id 42)
(define status "active")

(define sql-template
  (template (list "WHERE id = " " AND status = " "")
            (list (interpolation id #'id #f "")
                  (interpolation status #'status #f "")
            ) ; end list
  ) ; end template
) ; end define sql-template

(define-values (sql params)
  (template->sql sql-template)
) ; end define-values

(check-equal? sql "WHERE id = ? AND status = ?")
(check-equal? params (list 42 "active"))

(check-exn
 exn:fail?
 (lambda ()
   (template->sql sum-template)
 ) ; end lambda
) ; end check-exn

(define html-template
  (template (list "<p>" "</p>")
            (list (interpolation "<script>&\"" #'user-input #f ""))
  ) ; end template
) ; end define html-template

(check-equal? (html-render html-template)
              "<p>&lt;script&gt;&amp;&quot;</p>"
) ; end check-equal?

(check-exn
 exn:fail:contract?
  (lambda ()
    (render-template
     (template (list "too " "many " "strings")
               '()
     ) ; end template
    ) ; end render-template
  ) ; end lambda
) ; end check-exn

;; ---- html-render escapes both quote characters ----

(check-equal? (html-render
               (template (list "<a title='" "'>")
                         (list (interpolation "x' onmouseover='alert(1)" #'user #f ""))
               ) ; end template
              ) ; end html-render
              "<a title='x&#39; onmouseover=&#39;alert(1)'>"
) ; end check-equal?

;; ---- real formats round the exact value, ties to even ----

(check-equal? (format-fstring-value 2.5 ".0f" "") "2")
(check-equal? (format-fstring-value 1.5 ".0f" "") "2")
(check-equal? (format-fstring-value 0.125 ".2f" "") "0.12")
(check-equal? (format-fstring-value 99.95 ".1f" "") "100.0")
(check-equal? (format-fstring-value 1/3 ".3f" "") "0.333")
(check-equal? (format-fstring-value -0.0 ".1f" "") "-0.0")
(check-equal? (format-fstring-value -0.04 ".1f" "") "-0.0")
(check-equal? (format-fstring-value 1e21 ".1f" "") "1000000000000000000000.0")
(check-equal? (format-fstring-value 0.5 "%" "") "50.000000%")
(check-equal? (format-fstring-value 2.5 ".0%" "") "250%")
(check-equal? (format-fstring-value 12345.678 "e" "") "1.234568e+04")
(check-equal? (format-fstring-value 1234.5 "10.2e" "") "  1.23e+03")
(check-equal? (format-fstring-value 123.456 ".0e" "") "1e+02")
(check-equal? (format-fstring-value 1e-10 "E" "") "1.000000E-10")
(check-equal? (format-fstring-value 0.0 "e" "") "0.000000e+00")
(check-equal? (format-fstring-value 1.5 "g" "") "1.5")
(check-equal? (format-fstring-value 0.0 "g" "") "0")
(check-equal? (format-fstring-value 0.000012345 "g" "") "1.2345e-05")
(check-equal? (format-fstring-value 0.0001 "g" "") "0.0001")
(check-equal? (format-fstring-value 123456789.0 "g" "") "1.23457e+08")
(check-equal? (format-fstring-value 100000.0 "g" "") "100000")
(check-equal? (format-fstring-value 1000000.0 "g" "") "1e+06")
(check-equal? (format-fstring-value 999999.5 "g" "") "1e+06")
(check-equal? (format-fstring-value 9.9999999 ".3g" "") "10")
(check-equal? (format-fstring-value 3.14159 ".3G" "") "3.14")
(check-equal? (format-fstring-value 255 "g" "") "255")

;; infinities and nan have no digits to format
(check-equal? (format-fstring-value +inf.0 ".2f" "") "inf")
(check-equal? (format-fstring-value -inf.0 "f" "") "-inf")
(check-equal? (format-fstring-value +inf.0 "E" "") "INF")
(check-equal? (format-fstring-value +nan.0 "8.2f" "") "     nan")

;; integer presentation types need an exact integer
(check-exn #rx"^format-fstring-value: .*exact-integer[?]"
           (lambda ()
             (format-fstring-value 1.0 "d" "")
           ) ; end lambda
) ; end check-exn
(check-exn #rx"^format-fstring-value: .*exact-integer[?]"
           (lambda ()
             (format-fstring-value 2.0 "x" "")
           ) ; end lambda
) ; end check-exn
(check-equal? (format-fstring-value 2.0 "" "") "2.0")
(check-equal? (format-fstring-value 2.0 "5" "") "  2.0")

;; ---- no presentation type ----

;; without a precision no digits and no sign are lost
(check-equal? (format-fstring-value 1e-7 ">8" "") "   1e-07")
(check-equal? (format-fstring-value 1.2345e-05 "12" "") "  1.2345e-05")
;; (the digits of a denormal come from `number->string`, which differs
;; between the CS and BC builds: only require that none are lost)
(check-equal? (string->number (format-fstring-value 5e-324 "1" "")) 5e-324)
(check-equal? (format-fstring-value 1e22 "5" "") "1e+22")
(check-equal? (format-fstring-value 1e16 "1" "") "1e+16")
(check-equal? (format-fstring-value 1e15 "1" "") "1000000000000000.0")
(check-equal? (format-fstring-value 123456789.0 "1" "") "123456789.0")
(check-equal? (format-fstring-value 0.0001 "1" "") "0.0001")
(check-equal? (format-fstring-value 0.00001 "1" "") "1e-05")
(check-equal? (format-fstring-value 123.456 "1" "") "123.456")
;; an empty spec is no spec: the value as `~a` writes it.  A non-empty
;; spec follows Python, also in how it spells an exponent.
(for ((value (in-list (list 1e-7 1e22 100.0 -0.0 1/3 42 "s" 'sym))))
  (check-equal? (format-fstring-value value "" "") (~a value))
  (check-equal? (format-fstring-value value #f "") (~a value))
) ; end for empty spec
(check-equal? (format-fstring-value 1e-7 ">8" "") "   1e-07")
;; `#` without a presentation type asks for a decimal point
(check-equal? (format-fstring-value 1.0 "#" "") "1.0")
(check-equal? (format-fstring-value 1e-7 "#" "") "1.e-07")
(check-equal? (format-fstring-value 1.0 "#.3" "") "1.00")
(check-equal? (format-fstring-value 100.0 "#.3" "") "1.00e+02")
(check-equal? (format-fstring-value 5.0 "#.1" "") "5.e+00")
(check-equal? (format-fstring-value 2.0 "#08" "") "000002.0")
(check-equal? (format-fstring-value -0.0 ">6" "") "  -0.0")
(check-equal? (format-fstring-value -0.0 " " "") "-0.0")
(check-equal? (format-fstring-value 0.1 "8" "") "     0.1")
(check-equal? (format-fstring-value 1/3 ">6" "") "   1/3")
;; with a precision: that many significant digits
(check-equal? (format-fstring-value 3.14159 ".3" "") "3.14")
(check-equal? (format-fstring-value 1.0 ".3" "") "1.0")
(check-equal? (format-fstring-value 2.0 ".2" "") "2.0")
(check-equal? (format-fstring-value 100.0 ".3" "") "1e+02")
(check-equal? (format-fstring-value 12345678.0 ".2" "") "1.2e+07")
(check-equal? (format-fstring-value 1e100 ".17" "") "1e+100")
(check-equal? (format-fstring-value 0.5 ".0" "") "0.5")
(check-equal? (format-fstring-value -1.5 "08.3" "") "-00001.5")
(check-equal? (format-fstring-value 1e-5 ".3" "") "1e-05")

;; options that are not implemented say so
(check-exn #rx"grouping option .* is not supported"
           (lambda ()
             (format-fstring-value 1234567 ",d" "")
           ) ; end lambda
) ; end check-exn
(check-exn #rx"grouping option .* is not supported"
           (lambda ()
             (format-fstring-value 1234567.0 "10_.2f" "")
           ) ; end lambda
) ; end check-exn
(check-exn #rx"unsupported format type"
           (lambda ()
             (format-fstring-value 65 "c" "")
           ) ; end lambda
) ; end check-exn
(check-exn #rx"unsupported format type"
           (lambda ()
             (format-fstring-value 1.5 "n" "")
           ) ; end lambda
) ; end check-exn
(check-exn #rx"alternate form .* is not supported"
           (lambda ()
             (format-fstring-value 1.5 "#g" "")
           ) ; end lambda
) ; end check-exn

;; padding is one string, whatever the width
(check-equal? (string-length (format-fstring-value 1 ">3000000" "")) 3000000)
(check-equal? (format-fstring-value 1 "*^7" "") "***1***")

;; ---- argument checks name the function that was called ----

(check-exn #rx"^template: " (lambda () (template 1 2)))
(check-exn #rx"^template: " (lambda () (template '("a") '(1 2))))
(check-exn #rx"^template: " (lambda () (template '("a" "b") '())))
(check-exn #rx"^interpolation: " (lambda () (interpolation 1 2 3 4)))
(check-exn #rx"^interpolation: " (lambda () (interpolation 1 #'x 3 "")))
(check-exn #rx"^interpolation: " (lambda () (interpolation 1 #'x #f "z")))
(check-exn #rx"^html-render: " (lambda () (html-render 5)))
(check-exn #rx"^write-template: .*output-port[?]"
           (lambda ()
             (write-template hello-template 5)
           ) ; end lambda
) ; end check-exn
(check-exn #rx"^render-template: .*string[?]"
           (lambda ()
             (render-template hello-template #:value->string (lambda (v) 1))
           ) ; end lambda
) ; end check-exn

;; ---- renderers apply format specs and conversions ----

(define formatted-template
  (template (list "<b>" "</b> " " " "")
            (list (interpolation 3.14159 #'x ".2f" "")
                  (interpolation "q<" #'y #f "r")
                  (interpolation 7 #'z "03d" "")
            ) ; end list
  ) ; end template
) ; end define formatted-template

(check-equal? (render-template formatted-template) "<b>3.14</b> \"q<\" 007")
(check-equal? (render-fstring formatted-template) "<b>3.14</b> \"q<\" 007")
(check-equal? (html-render formatted-template) "<b>3.14</b> &quot;q&lt;&quot; 007")
(check-equal? (let ((out (open-output-string)))
                (write-template formatted-template out)
                (get-output-string out)
              ) ; end let
              (render-template formatted-template)
) ; end check-equal?
;; a caller-supplied conversion replaces the default formatting
(check-equal? (render-template formatted-template #:value->string ~s)
              "<b>3.14159</b> \"q<\" 7"
) ; end check-equal?
(check-equal? (render-template formatted-template
                               #:interpolation->string
                               (lambda (part)
                                 (interpolation-expression part)
                               ) ; end lambda
              ) ; end render-template
              "<b>#f</b> #f #f"
) ; end check-equal?
(check-equal? (html-render formatted-template
                           #:interpolation->string
                           (lambda (part)
                             (interpolation-value part)
                           ) ; end lambda
              ) ; end html-render
              "<b>3.14159</b> q&lt; 7"
) ; end check-equal?

;; "no conversion" may be "", #f or 'none
(for ((conversion (in-list (list "" #f 'none))))
  (define part (interpolation 42 #'n "04d" conversion))
  (check-equal? (render-template (template (list "" "") (list part))) "0042")
  (check-equal? (render-template (template (list "" "")
                                           (list (interpolation 42 #'n #f conversion))
                                 ) ; end template
                ) ; end render-template
                "42"
  ) ; end check-equal?
) ; end for no conversion

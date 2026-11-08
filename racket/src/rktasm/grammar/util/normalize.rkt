#lang racket/base

;; ============================================================
;; grammar/util/normalize.rkt - 源行 -> 供 MRS 语法匹配的指令文本 (纯)
;; ============================================================
;;
;; instruction-text: 一行 rktasm GNU 输入 (.for 展开后) -> GNU 指令文本, 不是指令
;; (空行、标号行、伪指令) 时 #f。去掉 // 与 ; 注释、行首标号 ("loop:" "1:"), 其余
;; 由 GNU 解析器读成 AST、再由 print.rkt 印出: 与校验 (syntax/component/validator.rkt)、
;; use-def、names.rkt 同一个翻译 (虚拟寄存器的代号、fp/lr、hs/lo、元素下标 @n、组写法
;; zN*k.T、重定位)。解析器读不了的行 (只用于解析报错时判断 MRS 是否收这一行) 返回
;; 去掉注释与标号的原文。
;;
;; register-list-respellings: 指令文本 -> 寄存器列表换写法的文本 (0-2 个, 不含原文)。
;; clang 与 GNU as 对连号的列表两种写法都收 ({z0.h-z1.h} 与 {z0.h, z1.h};
;; {v0.4s-v3.4s} 与逗号写法), MRS 语法每个编码只列一种。两种: 区间全部展开成
;; 逗号 (Z/V 号按 32 绕回, P/PN 按 16); 再把连号的逗号列表全部写成区间。

(require racket/list
         racket/match
         racket/string
         "print.rkt"
         "../../parser/util/gnu-parser.rkt")

(provide instruction-text
         register-list-respellings)

(define (instruction-text line)
  (define body (strip-labels (string-trim (strip-comment line))))
  (cond
    [(string=? body "") #f]
    [(regexp-match? #rx"^\\." body) #f]
    [else
     (define ins (with-handlers ([exn:fail? (lambda (e) #f)])
                   (parse-instruction-line body #f 0)))
     (if ins
         (let-values ([(text _spans) (instruction->text ins)]) text)
         body)]))

(define (strip-comment s)
  (let loop ([i 0] [in-string? #f])
    (cond
      [(>= i (string-length s)) s]
      [in-string?
       (loop (add1 i) (not (char=? (string-ref s i) #\")))]
      [(char=? (string-ref s i) #\") (loop (add1 i) #t)]
      [(and (char=? (string-ref s i) #\/) (< (add1 i) (string-length s))
            (char=? (string-ref s (add1 i)) #\/))
       (substring s 0 i)]
      [(char=? (string-ref s i) #\;) (substring s 0 i)]
      [else (loop (add1 i) #f)])))

(define label-prefix #px"^(?:[a-zA-Z_.$][a-zA-Z0-9_.$]*|[0-9]+):\\s*")

(define (strip-labels s)
  (match (regexp-match label-prefix s)
    [(list m) (strip-labels (string-trim (substring s (string-length m))))]
    [_ s]))

(define list-register-rx "(?i:(?:pn|[zvp])[0-9]+(?:\\.[0-9a-z]+)?)")

(define (list-file-size kind) (if (member (string-downcase kind) '("p" "pn")) 16 32))

(define (register-list-respellings text)
  (define commas (expand-register-ranges text))
  (define ranges (contract-register-lists commas))
  (remove-duplicates (filter (lambda (t) (not (equal? t text))) (list commas ranges))))

(define (expand-register-ranges text)
  (regexp-replace* #px"(?i:\\{\\s*(pn|[zvp])([0-9]+)(\\.[0-9a-z]+)?\\s*-\\s*(?:pn|[zvp])([0-9]+)(?:\\.[0-9a-z]+)?\\s*\\})"
                   text
                   (lambda (all kind a element b)
                     (define r (list-file-size kind))
                     (define n (add1 (modulo (- (string->number b) (string->number a)) r)))
                     (format "{~a}"
                             (string-join
                              (for/list ([k (in-range n)])
                                (format "~a~a~a" kind (modulo (+ (string->number a) k) r) (or element "")))
                              ", ")))))

(define (contract-register-lists text)
  (regexp-replace* (pregexp (string-append "\\{\\s*(" list-register-rx "(?:\\s*,\\s*" list-register-rx ")+)\\s*\\}"))
                   text
                   (lambda (all inner)
                     (define regs (regexp-split #px"\\s*,\\s*" inner))
                     (define parsed
                       (for/list ([r (in-list regs)])
                         (match-define (list _ kind n element) (regexp-match #px"^(?i:(pn|[zvp]))([0-9]+)(.*)$" r))
                         (list kind (string->number n) element)))
                     (if (for/and ([x (in-list parsed)] [y (in-list (cdr parsed))])
                           (and (string-ci=? (car x) (car y)) (string-ci=? (caddr x) (caddr y))
                                (= (cadr y) (modulo (add1 (cadr x)) (list-file-size (car x))))))
                         (format "{~a-~a}" (car regs) (last regs))
                         all))))

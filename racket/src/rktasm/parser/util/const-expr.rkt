#lang racket/base

;; ============================================================
;; parser/util/const-expr.rkt - GNU 写法的整数常量表达式 (纯)
;; ============================================================
;;
;; 立即数位置的常量表达式 (#~2、#(31-2)、#(1<<4)、#-+4、#0x10 + 2、#'a'; 评审 2 V-23): clang 21
;; (ELF) 与 GNU as 2.42 都按 GNU 的优先级求值, 2026-11-11 实测 30 个表达式结果相同:
;;   一元  + - ~
;;   二元  * / % << >>  高于  | & ^  高于  + -, 同级左结合 (1+2<<3 为 17, 8|6&3 为 2,
;;         3 | 4 + 1 为 8)
;;   64 位回绕; / 与 % 向零截断; >> 为逻辑右移 (-9 >> 1 为 0x7ffffffffffffffb)
;; 两者不同或少用的不收 (返回 #f): 移位量不在 [0, 63] (1<<64: GNU as 得 0 并警告, clang 得 1)、
;; 除数为 0、比较 (== < ...)、逻辑 (&& || !)、二元 !。符号不在此列 (sym+8 是重定位的加数)。
;;
;; parse-gnu-constant-expression: 文本 -> 有符号 64 位整数 | #f
;; parse-symbol-addend: 符号之后的文本 (空, 或以 + - 开头) -> 加数 | #f。整段接在 0 后面求值,
;; sym - 8 + 16 的加数是 8 (同级左结合; 评审 3 F-1: 原先第一个 - 当符号、其后整段当操作数)
;; 整数字面量按 integer-literal.rkt (0x、0b、0 开头八进制); 字符字面量 'c' 为其码 (可打印 ASCII,
;; 不含引号与反斜杠)。转义 '\c': \n \t \b \f \r 按 C, 其余取 c 本身 ('\0' 为 48、'\a' 为 97、'\\' 为
;; 92); [ ] 与 ( ) 同为括号 (#[1+2] 为 3)。两者 clang 21 与 GNU as 2.42 实测相同 (评审 3 V-16: 原先
;; 都不收); '\x41'、'\101' 两者都拒。

(require racket/string
         "integer-literal.rkt")

(provide parse-gnu-constant-expression
         parse-symbol-addend)

(define (parse-symbol-addend rest)
  (define r (string-trim rest))
  (cond
    [(string=? r "") 0]
    [(regexp-match? #px"^[+-]" r) (parse-gnu-constant-expression (string-append "0" r))]
    [else #f]))


(define (wrap64 v)
  (define u (bitwise-and v (sub1 (arithmetic-shift 1 64))))
  (if (>= u (arithmetic-shift 1 63)) (- u (arithmetic-shift 1 64)) u))

;; 记号: 整数 | 'lp 'rp | 运算符 symbol; 不认识的字符时 #f
(define (tokenize s)
  (let loop ([i 0] [acc '()])
    (cond
      [(>= i (string-length s)) (reverse acc)]
      [else
       (define c (string-ref s i))
       (cond
         [(char-whitespace? c) (loop (add1 i) acc)]
         [(memv c '(#\( #\[)) (loop (add1 i) (cons 'lp acc))]
         [(memv c '(#\) #\])) (loop (add1 i) (cons 'rp acc))]
         [(regexp-match #px"^(<<|>>)" s i) => (lambda (m) (loop (+ i 2) (cons (string->symbol (car m)) acc)))]
         [(memv c '(#\+ #\- #\~ #\* #\/ #\% #\| #\& #\^))
          (loop (add1 i) (cons (string->symbol (string c)) acc))]
         [(regexp-match #px"^'([ !#-&(-\\[\\]-~])'" s i)
          => (lambda (m) (loop (+ i 3) (cons (char->integer (string-ref (cadr m) 0)) acc)))]
         [(regexp-match #px"^'\\\\([ -~])'" s i)
          => (lambda (m)
               (define e (string-ref (cadr m) 0))
               (loop (+ i 4) (cons (case e
                                     [(#\n) 10] [(#\t) 9] [(#\b) 8] [(#\f) 12] [(#\r) 13]
                                     [else (char->integer e)])
                                   acc)))]
         [(regexp-match #px"^[0-9][0-9a-zA-Z]*" s i)
          => (lambda (m)
               (define v (parse-gnu-integer (car m)))
               (and v (loop (+ i (string-length (car m))) (cons v acc))))]
         [else #f])])))

(define levels '((+ -) (\| & ^) (* / % << >>)))   ; 低到高

(define (apply-op op a b)
  (case op
    [(+) (wrap64 (+ a b))]
    [(-) (wrap64 (- a b))]
    [(*) (wrap64 (* a b))]
    [(/) (and (not (zero? b)) (wrap64 (quotient a b)))]
    [(%) (and (not (zero? b)) (wrap64 (remainder a b)))]
    [(<<) (and (<= 0 b 63) (wrap64 (arithmetic-shift a b)))]
    [(>>) (and (<= 0 b 63) (wrap64 (arithmetic-shift (bitwise-and a (sub1 (arithmetic-shift 1 64))) (- b))))]
    [(\|) (wrap64 (bitwise-ior a b))]
    [(&) (wrap64 (bitwise-and a b))]
    [(^) (wrap64 (bitwise-xor a b))]))

;; 递归下降: (values 值 剩余记号) 或 (values #f #f)
(define (parse-level k toks)
  (cond
    [(= k (length levels)) (parse-unary toks)]
    [else
     (define-values (v rest) (parse-level (add1 k) toks))
     (let loop ([v v] [rest rest])
       (cond
         [(not v) (values #f #f)]
         [(and (pair? rest) (memq (car rest) (list-ref levels k)))
          (define-values (w rest2) (parse-level (add1 k) (cdr rest)))
          (if w
              (loop (apply-op (car rest) v w) rest2)
              (values #f #f))]
         [else (values v rest)]))]))

(define (parse-unary toks)
  (cond
    [(null? toks) (values #f #f)]
    [(memq (car toks) '(+ - ~))
     (define-values (v rest) (parse-unary (cdr toks)))
     (values (and v (case (car toks) [(+) v] [(-) (wrap64 (- v))] [(~) (wrap64 (bitwise-not v))])) rest)]
    [(eq? (car toks) 'lp)
     (define-values (v rest) (parse-level 0 (cdr toks)))
     (if (and v (pair? rest) (eq? (car rest) 'rp))
         (values v (cdr rest))
         (values #f #f))]
    [(exact-integer? (car toks)) (values (car toks) (cdr toks))]
    [else (values #f #f)]))

(define (parse-gnu-constant-expression s)
  (define toks (tokenize s))
  (and toks (pair? toks)
       (let-values ([(v rest) (parse-level 0 toks)])
         (and v (null? rest) v))))

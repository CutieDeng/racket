#lang racket/base

;; ============================================================
;; grammar/util/syntax-text.rkt - 编码的 MRS 写法, 报错提示用 (纯)
;; ============================================================
;;
;; mnemonic-syntaxes: grammar × 助记符 -> 该助记符各编码的写法文本 (去重, 按出现序)。
;; 规则有 display 的写 display (<Xd>、<T>), 可省的部分加 { }, 字面量原样;
;; 递归的列表规则 (瓦片列表等) 展开一层后写 "..."。
;; 用于 'mrs 校验 "没有编码在语法上匹配" 的报错 (评审 1 R3-8: 原先只说不匹配)。

(require racket/list
         racket/match
         racket/string
         "grammar.rkt")

(provide mnemonic-syntaxes
         closest-syntaxes)

(define (encoding-syntax-text g e)
  (define rules (grammar-rules g))
  (define tokens (grammar-tokens g))
  (define (empty-alt? a)
    (for/and ([x (in-list a)])
      (match (hash-ref rules x #f) [(list 'rule _ '()) #t] [_ #f])))
  (define (render syms seen)
    (apply string-append (for/list ([s (in-list syms)]) (render1 s seen))))
  (define (render1 s seen)
    (cond
      [(string? s) s]
      [(hash-ref tokens s #f)
       (case s [(SPACE) " "] [(COMMA) ", "] [(DOT) "."] [(BANG) "!"] [else (format "<~a>" s)])]
      [(memq s seen) "..."]
      [else
       (define seen* (cons s seen))
       (match (hash-ref rules s #f)
         [(list 'rule d body) (or d (render body seen*))]
         [(list 'choice d alts)
          (define non-empty (filter (lambda (a) (not (empty-alt? a))) alts))
          (cond
            [(and (< (length non-empty) (length alts)) (pair? non-empty))
             (define inner (if (= 1 (length non-empty))
                               (render (car non-empty) seen*)
                               (or d (string-join (for/list ([a non-empty]) (render a seen*)) "|"))))
             ;; 可省的空白不写; 可省的 # 写成 #
             (cond [(string=? (string-trim inner) "") ""]
                   [(string=? inner "#") "#"]
                   [else (string-append "{" inner "}")])]
            [d d]
            [else (string-join (for/list ([a (in-list alts)]) (render a seen*)) "|")])]
         [_ ""])]))
  (regexp-replace* #rx">#" (string-trim (render (encoding-symbols e) '())) "> #"))

(define (mnemonic-syntaxes g mnemonic)
  (define m (string-downcase mnemonic))
  (remove-duplicates
   (for*/list ([e (in-list (candidate-encodings g m))]
               [t (in-value (encoding-syntax-text g e))]
               #:when (regexp-match? (pregexp (string-append "^(?i:" (regexp-quote m) ")(?:\\s|$)")) t))
     t)))

;; 顶层 (不在 { } [ ] 里) 逗号分开的操作数
(define (operands text)
  (define body (let ([m (regexp-match #px"^\\S+\\s+(.*)$" text)]) (if m (cadr m) "")))
  (let loop ([cs (string->list body)] [depth 0] [cur '()] [acc '()])
    (define (flush) (let ([t (string-trim (list->string (reverse cur)))]) (if (string=? t "") acc (cons t acc))))
    (cond
      [(null? cs) (reverse (flush))]
      [else
       (define c (car cs))
       (case c
         [(#\{ #\[) (loop (cdr cs) (add1 depth) (cons c cur) acc)]
         [(#\} #\]) (loop (cdr cs) (sub1 depth) (cons c cur) acc)]
         [(#\,) (if (zero? depth) (loop (cdr cs) depth '() (flush)) (loop (cdr cs) depth (cons c cur) acc))]
         [else (loop (cdr cs) depth (cons c cur) acc)])])))

;; 操作数的种类: g 通用寄存器、v SIMD/FP、z SVE、p 谓词、i 立即数、m 内存、l 列表 (末尾带
;; [下标] 的列表为 L)、n 其他名字。写法里的 <Xd>、<Vt>.<T> 按 display 的首字母
(define (operand-kind op)
  (define o (string-downcase (string-trim op #px"[{}]\\s*" #:right? #f)))
  (cond
    [(regexp-match? #px"^\\{.*\\}\\s*\\[" (string-trim op)) #\L]
    [(regexp-match? #px"^\\{" (string-trim op)) #\l]
    [(regexp-match? #px"^\\[" o) #\m]
    [(regexp-match? #px"^#" o) #\i]
    [(regexp-match? #px"^<?[xwr]([0-9a-z|]|$)|^(sp|wsp|xzr|wzr)$" o) #\g]
    [(regexp-match? #px"^<?[vqdshb]([0-9a-z]|$)" o) #\v]
    [(regexp-match? #px"^<?z" o) #\z]
    [(regexp-match? #px"^<?p" o) #\p]
    [(regexp-match? #px"^<?[0-9-]|^<imm|^<const|^<shift|^<amount" o) #\i]
    [else #\n]))

(define (kinds text) (list->string (map operand-kind (operands text))))

(define (edit-distance a b)
  (define n (string-length b))
  (for/fold ([prev (build-list (add1 n) values)] #:result (list-ref prev n))
            ([ca (in-string a)] [i (in-naturals 1)])
    (for/fold ([row (list i)] #:result (reverse row))
              ([cb (in-string b)] [j (in-naturals 1)])
      (cons (min (add1 (car row)) (add1 (list-ref prev j))
                 (+ (list-ref prev (sub1 j)) (if (char=? ca cb) 0 1)))
            row))))

;; text 的助记符的写法里, 操作数种类序列与 text 最接近的 k 种 (同样接近的按出现序); 及总数
(define (closest-syntaxes g text k)
  (define m (car (regexp-match #px"^\\S*" text)))
  (define all (mnemonic-syntaxes g m))
  (define want (kinds text))
  (define ranked
    (map cdr (sort (for/list ([s (in-list all)] [i (in-naturals)])
                     (cons (cons (edit-distance want (kinds s)) i) s))
                   (lambda (a b) (or (< (caar a) (caar b))
                                     (and (= (caar a) (caar b)) (< (cdar a) (cdar b))))))))
  (values (take ranked (min k (length ranked))) (length all)))

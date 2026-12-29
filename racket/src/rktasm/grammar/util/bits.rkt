#lang racket/base

;; ============================================================
;; grammar/util/bits.rkt - 选项候选对应的编码位串 (纯)
;; ============================================================
;;
;; MRS 开源版没有 "写法 -> 字段取值" 的表。位串的来源, 依次:
;;   1. 候选规则名: <前缀>_<位串>..._<写法>, 位串个数 = 字段个数
;;      (Tb_00_1_16B: size=00, Q=1)。MRS 只给每个写法一个代表位串
;;      (R_00x_W 不含 W 的 option=010), 所以只用于排列与数值候选
;;   2. 排列推出: 元素大小在本选项各元素大小中的序号 ("=rank:<字段>", 每个
;;      非 Q 字段一个), 与各写法都是 64/128 位整寄存器时的 Q。对 MRS 带位串的
;;      候选验证过: 序号 1666/1666 对操作数对, Q 4121/4121
;;   3. 仍没有时: 规则名为伪字段 ("=<规则名>")、候选序号为值, 使同一选项规则
;;      在几个位置取同一写法 (sdiv Zdn.T, Pg/M, Zdn.T, Zm.T)

(require racket/list
         racket/match
         racket/string)

(provide rule-name-bits
         bits-compatible?
         element-literal-size
         choice-alternative-literals
         choice-alternative-bits)

;; "__<数>" 是 MRS 的去重后缀, 不是位串 (Tb_B__10 不是 size=10; 评审 2 V-11 对拍时发现)
(define (rule-name-bits rid k)
  (define toks
    (let ([all (string-split (if (symbol? rid) (symbol->string rid) rid) "_" #:trim? #f)])
      (takef all (lambda (t) (not (string=? t ""))))))
  (define start
    (for/first ([t (in-list (cdr toks))] [j (in-naturals 1)]
                #:when (regexp-match? #rx"^[01x]+$" t))
      j))
  (and start (<= (+ start k) (length toks))
       (let ([bits (take (drop toks start) k)])
         (and (andmap (lambda (b) (regexp-match? #rx"^[01x]+$" b)) bits) bits))))

(define (bits-compatible? a b)
  (or (not (= (string-length a) (string-length b)))
      (for/and ([x (in-string a)] [y (in-string b)])
        (or (char=? x y) (char=? x #\x) (char=? y #\x)))))

;; "16B" -> (values 16 8); "B" -> (values #f 8); 否则 (values #f #f)
(define (element-literal-size l)
  (match (regexp-match #rx"^([0-9]*)([BHSDQ])$" (string-upcase l))
    [(list _ n e)
     (values (and (positive? (string-length n)) (string->number n))
             (case e [("B") 8] [("H") 16] [("S") 32] [("D") 64] [("Q") 128]))]
    [_ (values #f #f)]))

;; 选项规则各候选展开成的单个字面量 (大写); 不出文字的候选为 ""; 其他为 #f
;; rules: hasheq 规则名 -> (list 种类 display 体) (compile.rkt)
(define cosmetic '(hash OPT_SPACE SPACE))

(define (literals-of rules syms)
  (let loop ([syms syms] [acc '()])
    (match syms
      ['() (reverse acc)]
      [(cons (? string? s) rest) (loop rest (cons (regexp-replace #rx"^#" s "") acc))]
      [(cons (? symbol? s) rest)
       (cond
         [(memq s cosmetic) (loop rest acc)]
         [(hash-ref rules s #f)
          => (lambda (r)
               (match r
                 [(list 'rule _ body)
                  (define inner (literals-of rules body))
                  (and inner (loop rest (append (reverse inner) acc)))]
                 [_ #f]))]
         [else #f])])))

(define (choice-alternative-literals rules rid)
  (match (hash-ref rules rid #f)
    [(list 'choice _ alts)
     (for/list ([a (in-list alts)])
       (match (literals-of rules a)
         [(list l) (string-upcase l)]
         ['() ""]
         [_ #f]))]
    [_ '()]))

;; 各候选的 ((字段 . 位串) ...): fields 为选项 display 的 encoded_in 字段;
;; element? 为排列选项 (加推出的位); widths 为字段位宽 (hash)
(define (choice-alternative-bits rules rid fields widths element?)
  (match-define (list 'choice _ alts) (hash-ref rules rid))
  (define lits (choice-alternative-literals rules rid))
  (define ids (for/list ([a (in-list alts)]) (match a [(list (? symbol? s)) s] [_ #f])))
  (define parsed (for/list ([id (in-list ids)]) (and id (pair? fields) (rule-name-bits id (length fields)))))
  (define named
    (if (and (pair? fields) (andmap values parsed))
        (for/list ([b (in-list parsed)])
          (for/list ([f (in-list fields)] [bb (in-list b)]
                     #:when (= (string-length bb) (hash-ref widths f -1)))
            (cons f bb)))
        (map (lambda (_) '()) alts)))
  (define derived
    (if (and element? (pair? fields) (andmap values lits))
        (for/list ([l (in-list lits)] [b (in-list named)])
          (append b (element-derived-bits lits l fields b)))
        named))
  (if (andmap null? derived)
      (for/list ([i (in-range (length alts))])
        (list (cons (format "=~a" rid) (number->string i))))
      derived))

(define (element-derived-bits lits l fields bits)
  (define sizes
    (sort (remove-duplicates
           (for/list ([x (in-list lits)]) (let-values ([(_n e) (element-literal-size x)]) e)))
          (lambda (a b) (and a b (< a b)))))
  (define-values (count esize) (element-literal-size l))
  (define full-width?
    (for/and ([x (in-list lits)])
      (let-values ([(n e) (element-literal-size x)]) (and n e (memv (* n e) '(64 128))))))
  (append
   (if (and esize (memv esize sizes))
       (for/list ([f (in-list fields)] #:unless (equal? f "Q"))
         (cons (string-append "=rank:" f) (number->string (index-of sizes esize))))
       '())
   (if (and (member "Q" fields) (not (assoc "Q" bits)) full-width? count)
       (list (cons "Q" (if (= (* count esize) 128) "1" "0")))
       '())))

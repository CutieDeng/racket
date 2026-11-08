#lang racket/base

;; ============================================================
;; grammar/util/normalize.rkt - 源行 -> 供 MRS 语法匹配的指令文本 (纯)
;; ============================================================
;;
;; instruction-text: 一行 rktasm GNU 输入 (.for 展开后) -> 小写的 GNU 指令文本,
;; 不是指令 (空行、标号行、伪指令) 时 #f。
;;   - 去掉 // 与 ; 注释、行首标号 ("loop:" "1:")
;;   - 同义写法换成 MRS 的写法: fp/lr -> x29/x30, 条件 hs/lo -> cs/cc
;;     (b.hs 与操作数 lo)
;;   - 虚拟寄存器 x.name / w.name / z.name.B / p.mask/m / v.name.4S 换成物理
;;     编号: 同名同号 (x. 与 w. 共用), 不与本行出现的物理寄存器同号, 使绑定
;;     操作数 (同一寄存器) 的相等关系不变。谓词从 0 编起 (Pg 只有 3 位)
;;   - 元素下标 v0.s@1 -> v0.s[1]
;;   以上改写只作用于操作数 (b.eq 的 "b." 不是虚拟寄存器)
;;
;; register-list-respellings: 指令文本 -> 寄存器列表换写法的文本 (0-2 个, 不含原文)。
;; clang 与 GNU as 对连号的列表两种写法都收 ({z0.h-z1.h} 与 {z0.h, z1.h};
;; {v0.4s-v3.4s} 与逗号写法), MRS 语法每个编码只列一种。两种: 区间全部展开成
;; 逗号 (Z/V 号按 32 绕回, P/PN 按 16); 再把连号的逗号列表全部写成区间。

(require racket/list
         racket/match
         racket/string)

(provide instruction-text
         virtual-register-bases
         register-list-respellings)

;; 虚拟寄存器替代编号的起点: 先 0; 不匹配时再试对齐的起点 (CASP 等成对的须偶数起,
;; SME2 多向量列表须 2/4 对齐, 与物理寄存器并用时从 0 数可能错开; 评审 1 R1-11)
(define virtual-register-bases '(0 4 8 16))

(define (instruction-text line #:base [base 0])
  (define code (string-downcase (string-trim (strip-comment line))))
  (define body (strip-labels code))
  (cond
    [(string=? body "") #f]
    [(regexp-match? #rx"^\\." body) #f]
    [else
     (match-define (list _ mnemonic operands) (regexp-match #px"^([^\\s]*)(.*)$" body))
     (string-append (rewrite-condition-suffix mnemonic)
                    (rewrite-lanes (rewrite-synonyms (rename-virtual-registers operands base))))]))

(define (rewrite-condition-suffix m)
  (regexp-replace #px"\\.(hs|lo)$" m (lambda (all c) (if (equal? c "hs") ".cs" ".cc"))))

(define (rewrite-synonyms s)
  (regexp-replace* #px"(?<![a-z0-9_.$])(fp|lr|hs|lo)(?![a-z0-9_.$])" s
                   (lambda (all w)
                     (case w [("fp") "x29"] [("lr") "x30"] [("hs") "cs"] [("lo") "cc"]))))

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

(define label-prefix #px"^(?:[a-z_.$][a-z0-9_.$]*|[0-9]+):\\s*")

(define (strip-labels s)
  (match (regexp-match label-prefix s)
    [(list m) (strip-labels (string-trim (substring s (string-length m))))]
    [_ s]))

;; 虚拟寄存器: 种类字母 + "." + 名字 (名字后可跟 .元素 或 /m)
(define virtual-rx #px"(?<![a-z0-9_.])([xwbhsdqvzp])\\.([a-z_][a-z0-9_]*)")
(define physical-rx #px"(?<![a-z0-9_.])(pn|[xwbhsdqvzp])([0-9]+)(?![a-z0-9_])")

(define (register-class k)
  (case k
    [("x" "w") 'gpr]
    [("p" "pn") 'pred]
    [else 'vec]))

(define (rename-virtual-registers s [base 0])
  (define used
    (for/fold ([h (hash)]) ([m (in-list (regexp-match* physical-rx s #:match-select cdr))])
      (hash-update h (register-class (car m)) (lambda (l) (cons (string->number (cadr m)) l)) '())))
  (define-values (out _assigned _used)
    (for/fold ([out s] [assigned (hash)] [used used])
              ([m (in-list (remove-duplicates (regexp-match* virtual-rx s #:match-select cdr)))])
      (match-define (list kind name) m)
      (define cls (register-class kind))
      (define key (cons cls name))
      (define n (or (hash-ref assigned key #f)
                    (for/first ([i (in-naturals base)] #:unless (memv i (hash-ref used cls '()))) i)))
      (values (regexp-replace* (pregexp (string-append "(?<![a-z0-9_.])" kind "\\." name "(?![a-z0-9_])"))
                               out (string-append kind (number->string n)))
              (hash-set assigned key n)
              (hash-update used cls (lambda (l) (cons n l)) '()))))
  out)

(define (rewrite-lanes s)
  (regexp-replace* #px"@([0-9]+)" s "[\\1]"))

(define list-register-rx "(?:pn|[zvp])[0-9]+(?:\\.[0-9a-z]+)?")

(define (list-file-size kind) (if (member kind '("p" "pn")) 16 32))

(define (register-list-respellings text)
  (define commas (expand-register-ranges text))
  (define ranges (contract-register-lists commas))
  (remove-duplicates (filter (lambda (t) (not (equal? t text))) (list commas ranges))))

(define (expand-register-ranges text)
  (regexp-replace* #px"\\{\\s*(pn|[zvp])([0-9]+)(\\.[0-9a-z]+)?\\s*-\\s*(?:pn|[zvp])([0-9]+)(?:\\.[0-9a-z]+)?\\s*\\}"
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
                         (match-define (list _ kind n element) (regexp-match #px"^(pn|[zvp])([0-9]+)(.*)$" r))
                         (list kind (string->number n) element)))
                     (if (for/and ([x (in-list parsed)] [y (in-list (cdr parsed))])
                           (and (equal? (car x) (car y)) (equal? (caddr x) (caddr y))
                                (= (cadr y) (modulo (add1 (cadr x)) (list-file-size (car x))))))
                         (format "{~a-~a}" (car regs) (last regs))
                         all))))

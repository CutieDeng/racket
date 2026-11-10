#lang racket/base

;; ============================================================
;; grammar/util/match.rkt - 用 MRS 汇编语法匹配指令文本 (纯)
;; ============================================================
;;
;; 输入: 规则表 (规则名 -> 规则, 见 compile.rkt)、编码的符号表、指令文本 (GNU 写法,
;; 见 normalize.rkt)。输出: 全部完整匹配的绑定列表 (上限 match-limit)。
;;
;; 绑定: (listof binding), binding 为
;;   (binding display 规则 文本 候选 数值 有符号? 起点 终点)
;;     display  规则的 display ("<Xn|SP>", "<imm>", "<T>" ...)
;;     规则     规则名 (symbol)
;;     文本     该规则匹配到的原文 (小写)
;;     候选     选项规则时为选中候选的序号, 否则 #f
;;     数值     规则内匹配到的数值记号, 按出现顺序: 整数、实数、'reloc (重定位)、
;;              (label 文本) (标号)
;;     有符号?  数值里有来自 SInteger 记号的
;;     起点/终点 该规则匹配到的原文在文本中的位置 [起点, 终点)
;; 只为带 display 的规则出绑定。
;;
;; 终结符 (MRS tokens) 按 MRS 给的正则; 在此之上的汇编器写法 (GNU as 与 clang
;; 都收) 明列如下, 取值是否合法交给 check.rkt:
;;   整数    十六进制 0x...、负号 (UInteger 也收, 由字段范围判定)
;;   实数    负号
;;   立即数  :reloc:symbol (如 :lo12:sym), 取值记为 'reloc
;;   <label> 符号名或局部数字标号 (1f / 1b), 可带 +/- 常数
;;   SPACE   在文本末尾也算匹配: MRS 在空的可选组前也写 SPACE ('SHUH' SPACE
;;           {∅ | PH}), 汇编器收 "shuh"
;; 字面量不分大小写; 文本已小写。

(require racket/list
         racket/match
         racket/string)

(provide (struct-out binding)
         match-text
         match-limit)

(struct binding (display rule text alternative numbers signed? start end) #:transparent)

(define match-limit (make-parameter 16))

;; rules: hasheq 规则名 -> (list 种类 display 体)
;; tokens: hasheq 终结符名 -> 锚定在开头的正则 (由 MRS 的正则编译)
(define (match-text rules tokens syms text)
  (define n (string-length text))
  (define results '())
  (define count 0)
  (define (done pos binds)
    (when (and (< count (match-limit)) (= (skip-space text pos) n))
      (set! count (add1 count))
      (set! results (cons (filter binding? (reverse binds)) results)))
    (void))
  (let/ec escape
    (match-seq rules tokens text syms 0 '() #f
               (lambda (pos binds)
                 (done pos binds)
                 (when (>= count (match-limit)) (escape (void))))))
  (reverse results))

(define (skip-space text pos)
  (let loop ([p pos])
    (if (and (< p (string-length text)) (char-whitespace? (string-ref text p)))
        (loop (add1 p))
        p)))

;; 匹配符号序列; k: (pos binds) -> void
;; ctx: 最内层的 display (数值记号据此决定是否收标号)
(define (match-seq rules tokens text syms pos binds ctx k)
  (if (null? syms)
      (k pos binds)
      (match-one rules tokens text (car syms) pos binds ctx
                 (lambda (p b) (match-seq rules tokens text (cdr syms) p b ctx k)))))

(define (match-one rules tokens text sym pos binds ctx k)
  (cond
    [(string? sym)
     (define lit (string-downcase sym))
     (define end (+ pos (string-length lit)))
     (when (and (<= end (string-length text)) (string=? (substring text pos end) lit))
       (k end binds))]
    [(hash-ref tokens sym #f)
     => (lambda (rx) (match-token sym rx text pos binds ctx k))]
    [(hash-ref rules sym #f)
     => (lambda (r) (match-rule rules tokens text sym r pos binds ctx k))]
    [else (error 'match-text "未知规则: ~a" sym)]))

(define (match-rule rules tokens text rid r pos binds ctx k)
  (match-define (list kind display0 body) r)
  ;; hash ("#") 与 OPT_SPACE 的 display 只是写法, 不出绑定
  (define display (and (not (memq rid '(hash OPT_SPACE))) display0))
  (define ctx* (or display ctx))
  (define (finish alternative)
    (lambda (p b)
      (if display
          (let ([nums (numbers-since b binds)])
            (k p (cons (binding display rid (substring text pos p) alternative
                                (map car nums) (ormap cdr nums) pos p)
                       b)))
          (k p b))))
  (case kind
    [(rule) (match-seq rules tokens text body pos binds ctx* (finish #f))]
    [(choice)
     (for ([alt (in-list body)] [i (in-naturals)]
           ;; OPT_SPACE 取空时不能把前面的词与后面的字母数字粘成一个 ("lsl12": GNU as 收,
           ;; clang 不收; "lsl#12"、"lsl 12" 都收; 评审 1 探测)
           #:unless (and (eq? rid 'OPT_SPACE) (null? alt) (glued? text pos)))
       (match-seq rules tokens text alt pos binds ctx* (finish i)))]))

(define (glued? text pos)
  (and (> pos 0) (< pos (string-length text))
       (char-alphabetic? (string-ref text (sub1 pos)))
       (let ([c (string-ref text pos)]) (or (char-alphabetic? c) (char-numeric? c)))))

;; 数值记号记作 (num 值 有符号?) 放在 binds 前部 (外层 display 也会收到);
;; b 是 base 前面加了若干项, 取其中的 ((值 . 有符号?) ...), 按出现顺序
(define (numbers-since b base)
  (let loop ([b b] [acc '()])
    (cond
      [(eq? b base) acc]
      [(and (pair? (car b)) (eq? (caar b) 'num)) (loop (cdr b) (cons (cons (cadar b) (caddar b)) acc))]
      [else (loop (cdr b) acc)])))

(define integer-rx #px"^-?(?:0x[0-9a-f]+|[0-9]+)")
(define real-rx #px"^-?(?:[0-9]+\\.[0-9]*|[0-9]+)(?:e[-+]?[0-9]+)?")
;; 符号: 标识符、"带引号的名字" 或数字局部标号的引用 1f/1b (评审 2 F-6: :lo12:1f、1f + 4 两个
;; 汇编器都收); 可带加数 sym+8、sym - 0x10
(define symbol-addend-rx "(?:\"[^\"]+\"|[a-z_.$][a-z0-9_.$]*|[0-9]+[fb](?![a-z0-9_.$]))(?:\\s*[-+]\\s*(?:0x[0-9a-f]+|[0-9]+))?")
(define reloc-rx (pregexp (string-append "^:[a-z0-9_]+:" symbol-addend-rx)))
(define label-rx (pregexp (string-append "^(?:" symbol-addend-rx ")")))

(define (match-token name rx text pos binds ctx k)
  (define (at rx) (regexp-match rx text pos))
  (define (emit len value)
    (k (+ pos len) (if value (cons (list 'num value (eq? name 'SInteger)) binds) binds)))
  (case name
    [(UInteger SInteger)
     ;; 各种写法都试 (回溯): <label> 处 "1f" 既是整数 1 加 "f" 又是局部标号
     (cond
       [(at integer-rx)
        => (lambda (m) (emit (string-length (car m)) (parse-integer (car m))))])
     (cond
       [(at reloc-rx) => (lambda (m) (emit (string-length (car m)) 'reloc))])
     (cond
       [(and (equal? ctx "<label>") (at label-rx))
        => (lambda (m) (emit (string-length (car m)) (list 'label (car m))))])
     (void)]
    [(Real)
     (cond
       [(at real-rx) => (lambda (m) (emit (string-length (car m)) (string->number (car m) 10)))])
     (void)]
    [(SPACE)
     (cond
       [(regexp-match rx text pos) => (lambda (m) (emit (string-length (car m)) #f))]
       [(= pos (string-length text)) (emit 0 #f)])
     (void)]
    [else
     ;; COMMA / DOT / BANG: MRS 正则
     (define m (regexp-match rx text pos))
     (when m (emit (string-length (car m)) #f))]))

(define (parse-integer s)
  (define neg? (string-prefix? s "-"))
  (define body (if neg? (substring s 1) s))
  (define v (if (string-prefix? body "0x")
                (string->number (substring body 2) 16)
                (string->number body 10)))
  (if neg? (- v) v))

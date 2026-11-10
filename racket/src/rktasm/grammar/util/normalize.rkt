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
         racket/string
         (only-in "../../parser/util/ast.rkt" register-kind-file))

(provide instruction-text
         virtual-register-bases
         register-list-respellings)

;; 虚拟寄存器替代编号的起点: 先 0; 不匹配时再试对齐的起点 (CASP 等成对的须偶数起,
;; SME2 多向量列表须 2/4 对齐, 与物理寄存器并用时从 0 数可能错开; 评审 1 R1-11)
(define virtual-register-bases '(0 4 8 16))

(define (instruction-text line #:base [base 0])
  (define body (strip-labels (string-trim (strip-comment line))))
  (cond
    [(string=? body "") #f]
    [(regexp-match? #rx"^\\." body) #f]
    [else
     (match-define (list _ mnemonic0 operands0) (regexp-match #px"^([^\\s]*)(.*)$" body))
     ;; 虚拟寄存器的名字区分大小写 (w.km 与 x.Km 是两个; 解析器同), 先编号再转小写
     (define mnemonic (string-downcase mnemonic0))
     (define operands (string-downcase (rename-virtual-registers operands0 base)))
     (string-append (rewrite-condition-suffix mnemonic)
                    (rewrite-fcm-zero mnemonic
                                      (rewrite-assembler-aliases
                                       mnemonic
                                       (rewrite-spelling
                                        (rewrite-relocations
                                         (rewrite-lanes (rewrite-synonyms operands)))))))]))

;; 重定位写成 GNU 的一种写法 (校验只看这一种): Apple 的 sym@pageoff+8 -> :lo12:sym+8、
;; sym@page -> sym (ADRP)、sym@gotpage -> :got:sym、sym@gotpageoff -> :got_lo12:sym;
;; 修饰的别名 :lo12_nc: -> :lo12:、:page: -> :pg_hi21:、:gotpage: -> :got:、
;; :got_lo12_nc:/:gotpageoff: -> :got_lo12: (gnu-parser 读成同一种重定位)
;; (原先 Apple 写法不改, 评审 1 C 组之后 MRS 匹配不上被拒)
(define (rewrite-relocations s)
  (let* ([s (regexp-replace* #px"(\"[^\"]+\"|[a-z_.$][a-z0-9_.$]*)@(gotpageoff|gotpage|pageoff|page)\\b" s
                             (lambda (all sym kind)
                               (case kind
                                 [("page") sym]
                                 [("pageoff") (string-append ":lo12:" sym)]
                                 [("gotpage") (string-append ":got:" sym)]
                                 [("gotpageoff") (string-append ":got_lo12:" sym)])))]
         [s (regexp-replace* #px":(lo12_nc|page|gotpage|got_lo12_nc|gotpageoff):" s
                             (lambda (all m)
                               (case m
                                 [("lo12_nc") ":lo12:"]
                                 [("page") ":pg_hi21:"]
                                 [("gotpage") ":got:"]
                                 [else ":got_lo12:"])))])
    s))

;; 两个汇编器都收、MRS 写法没有的拼写 (评审 1 手写批次):
;;   # -4、#- 4 -> #-4; #+4 -> #4; lsl#12 -> lsl #12; [ x1 ] -> [x1] ({ v0.16b } 同);
;;   内存操作数的 ", lsl #0]" -> "]"
(define (rewrite-spelling s)
  (let* ([s (regexp-replace* #px"#\\s+" s "#")]
         [s (regexp-replace* #px"#([+-])\\s+" s "#\\1")]
         [s (regexp-replace* #px"#\\+" s "#")]
         [s (regexp-replace* #px"\\b(lsl|lsr|asr|ror|msl|mul|[su]xt[bhwx])#" s "\\1 #")]
         [s (regexp-replace* #px"([\\[{])\\s+" s "\\1")]
         [s (regexp-replace* #px"\\s+([\\]}])" s "\\1")]
         [s (regexp-replace* #px",\\s*lsl\\s+#0\\]" s "]")])
    s))

;; 两个汇编器都收、MRS 没有的按助记符的写法, 换成同义的 MRS 写法 (只用于校验):
;;   PSEL 的 <Pd>、<Pn> 都写成 pn8 一类 (同一编码): 换成 p8。只换一个 (psel pn8, p9, ...)
;;     GNU as 拒, 不换
;;   UXTB/UXTH 的目的写成 x (uxtb x0, w1; 结果与 uxtb w0, w1 相同, 高 32 位为 0): 换成 w
(define (rewrite-assembler-aliases mnemonic s)
  (cond
    [(and (equal? mnemonic "psel") (regexp-match #px"^(\\s*)pn([0-9]+)(\\s*,\\s*)pn([0-9]+)(.*)$" s))
     => (lambda (m) (string-append (list-ref m 1) "p" (list-ref m 2) (list-ref m 3) "p" (list-ref m 4) (list-ref m 5)))]
    [(and (member mnemonic '("uxtb" "uxth")) (regexp-match #px"^(\\s*)x([0-9]+|zr)(\\s*,\\s*w.*)$" s))
     => (lambda (m) (string-append (list-ref m 1) "w" (list-ref m 2) (list-ref m 3)))]
    [else s]))

;; AdvSIMD/标量的 FCM<cc> ..., #0 (clang 与 GNU as 都收) -> #0.0; SVE 的与 FCMP/FCMPE 不收 #0
(define (rewrite-fcm-zero mnemonic s)
  (if (and (regexp-match? #px"^fcm(eq|ge|gt|le|lt)$" mnemonic)
           (not (regexp-match? #px"(?<![a-z0-9_.])[zp][0-9]" s)))
      (regexp-replace #px",\\s*#0$" s ", #0.0")
      s))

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

(define label-prefix #px"^(?:[A-Za-z_.$][A-Za-z0-9_.$]*|[0-9]+):\\s*")

(define (strip-labels s)
  (match (regexp-match label-prefix s)
    [(list m) (strip-labels (string-trim (substring s (string-length m))))]
    [_ s]))

;; 虚拟寄存器: 种类字母 + "." + 名字 (名字后可跟 .元素 或 /m)
;; 在转小写之前用: 虚拟寄存器的种类小写、名字同解析器 ([A-Za-z0-9_]+); 物理寄存器不分大小写
(define virtual-rx #px"(?<![A-Za-z0-9_.])([xwbhsdqvzp])\\.([A-Za-z0-9_]+)")
(define physical-rx #px"(?<![A-Za-z0-9_.])((?i:pn|[xwbhsdqvzp]))([0-9]+)(?![A-Za-z0-9_])")

(define (register-class k) (register-kind-file (string->symbol (string-downcase k))))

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
      (values (regexp-replace* (pregexp (string-append "(?<![A-Za-z0-9_.])" kind "\\." name "(?![A-Za-z0-9_])"))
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

;; 区间两端种类与元素后缀须相同、至少两个寄存器 (评审 1 R1-4: {v0.4s-v1.2d}、
;; {v0.4s-z1.4s}、{v0.4s-v0.4s} 原先照展开); 不符时不展开 (MRS 不会匹配)
(define (expand-register-ranges text)
  (regexp-replace* #px"\\{\\s*(pn|[zvp])([0-9]+)(\\.[0-9a-z]+)?\\s*-\\s*(pn|[zvp])([0-9]+)(\\.[0-9a-z]+)?\\s*\\}"
                   text
                   (lambda (all kind a element kind2 b element2)
                     (if (or (not (equal? kind kind2)) (not (equal? element element2))
                             (equal? a b))
                         all
                         (expand-range kind a element b)))))

(define (expand-range kind a element b)
  (define r (list-file-size kind))
  (define n (add1 (modulo (- (string->number b) (string->number a)) r)))
  (format "{~a}"
          (string-join
           (for/list ([k (in-range n)])
             (format "~a~a~a" kind (modulo (+ (string->number a) k) r) (or element "")))
           ", ")))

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

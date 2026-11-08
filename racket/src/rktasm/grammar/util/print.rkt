#lang racket/base

;; ============================================================
;; grammar/util/print.rkt - AST 指令 -> 供 MRS 语法匹配的文本与操作数区间 (纯)
;; ============================================================
;;
;; instruction->text: ast-ins -> (values 文本 区间), 区间为每个 AST 操作数在文本中
;; 的 (起点 . 终点)。文本是 GNU 写法 (不转小写: 标号与符号名区分大小写, 语法由
;; match.rkt 不分大小写比较), 与 normalize.rkt 对源行的结果同形:
;;   - 虚拟寄存器按名字给物理编号 (x./w. 共用; 同类里避开本指令出现的物理号)。
;;     寄存器列表的成员连号 (列表里有已知号的成员时由它推出, 否则取按列表长度对齐
;;     的空号), 组写法 z.a*k 的起始号按 k 对齐: 分配器给列表与组连号对齐的寄存器
;;     (pipeline/component/regalloc/allocator.rkt assign-group-colors), 校验用的代号
;;     也要满足序列的规则 (check.rkt §8), 否则 {v.a.16b, v.b.16b} 在 v1 被占时印成
;;     {v0.16b, v2.16b} 而被拒
;;   - 元素下标写作 [n]; 寄存器列表的公共下标写在列表后 ({v0.s, v1.s}[1])
;;   - 移位/扩展与其后的量用空格相连 (lsl #3), 其余操作数用 ", " (同 emit)
;;   - 重定位: PAGEOFF/GOTPAGEOFF 一类写作 :lo12:sym, PAGE 一类写作符号名
;;   - 十六进制写的立即数 (ast-imm/hex) 仍写十六进制: 浮点立即数位置上它是原始编码
;;   - 条件 hs/lo 写作 cs/cc (MRS 只列 CS/CC; 同 normalize.rkt)
;;   - 寄存器列表默认逗号分隔 ({v0.4s, v1.4s}, AdvSIMD 的写法); #:ranges? 为真时
;;     连号的写成区间 ({z0.h-z1.h}, SME2 多向量的写法)

(require racket/list
         racket/match
         racket/string
         "../../parser/util/ast.rkt")

(provide instruction->text)

(define (register-class kind)
  (case kind
    [(x w) 'gpr]
    [(p pn) 'pred]
    [else 'vec]))

(define (instruction->text ins #:ranges? [ranges? #f])
  (match-define (ast-ins mnem suffix operands _) ins)
  (define numbering (virtual-numbering operands))
  (define head (if suffix (format "~a.~a" mnem (condition-name suffix)) (format "~a" mnem)))
  (define out (open-output-string))
  (write-string head out)
  (define spans
    (for/fold ([spans '()] [prev #f] #:result (reverse spans))
              ([op (in-list operands)] [i (in-naturals)])
      (write-string (cond [(zero? i) " "]
                          [(and (or (ast-shift? prev) (ast-extend? prev))
                                (ast-imm? op))
                           " "]
                          [else ", "])
                    out)
      (define start (file-position out))
      (write-string (operand->text op numbering ranges?) out)
      (values (cons (cons start (file-position out)) spans) op)))
  (values (get-output-string out) spans))

;; 虚拟寄存器 -> 编号: 名字 (含 x./w. 同名) 一个号, 避开同类物理号。先编寄存器列表
;; (成员连号), 再编其余 (组写法按组大小对齐)
(define (virtual-numbering operands)
  (define regs (append-map operand-registers operands))
  (define used0
    (for/fold ([h (hash)]) ([r (in-list regs)] #:when (number? (ast-reg-id r)))
      (hash-update h (register-class (ast-reg-kind r)) (lambda (l) (cons (ast-reg-id r) l)) '())))
  (define (virtual? r) (and (symbol? (ast-reg-id r)) (not (memq (ast-reg-id r) '(sp zr)))))
  (define (key r) (cons (register-class (ast-reg-kind r)) (ast-reg-id r)))
  ;; 起始号: 对齐 align、start..start+n-1 都不在 taken 里的最小者
  (define (free-start taken n align)
    (for/first ([i (in-naturals)]
                #:when (zero? (modulo i align))
                #:unless (for/or ([k (in-range n)]) (memv (+ i k) taken)))
      i))
  (define (power-of-two n) (if (and (> n 1) (zero? (bitwise-and n (sub1 n)))) n 1))
  (define-values (assigned1 used1)
    (for/fold ([assigned (hash)] [used used0])
              ([op (in-list operands)] #:when (ast-reglist? op))
      (define rs (ast-reglist-regs op))
      (define cls (register-class (ast-reg-kind (car rs))))
      (define (known r) (cond [(number? (ast-reg-id r)) (ast-reg-id r)]
                              [(virtual? r) (hash-ref assigned (key r) #f)]
                              [else #f]))
      (define base
        (or (for/first ([r (in-list rs)] [i (in-naturals)] #:when (known r)) (- (known r) i))
            (free-start (hash-ref used cls '()) (length rs) (power-of-two (length rs)))))
      (for/fold ([assigned assigned] [used used])
                ([r (in-list rs)] [i (in-naturals)]
                 #:when (and (virtual? r) (not (hash-ref assigned (key r) #f))))
        (values (hash-set assigned (key r) (+ base i))
                (hash-update used cls (lambda (l) (cons (+ base i) l)) '())))))
  (for/fold ([assigned assigned1] [used used1] #:result assigned)
            ([r (in-list regs)] #:when (virtual? r))
    (define cls (register-class (ast-reg-kind r)))
    (cond
      [(hash-ref assigned (key r) #f) (values assigned used)]
      [else
       (define span (or (ast-reg-group-size r) 1))
       (define n (free-start (hash-ref used cls '()) span span))
       (values (hash-set assigned (key r) n)
               (hash-set used cls (append (for/list ([k (in-range span)]) (+ n k))
                                          (hash-ref used cls '()))))])))

(define (operand-registers op)
  (match op
    [(? ast-reg?) (list op)]
    [(ast-reglist regs _) regs]
    [(ast-mem base offset _ _ _ _) (filter ast-reg? (list base offset))]
    [(ast-form pieces _) (filter ast-reg? pieces)]
    [_ '()]))

(define (reg-number r numbering)
  (define id (ast-reg-id r))
  (if (number? id)
      id
      (hash-ref numbering (cons (register-class (ast-reg-kind r)) id) 0)))

(define (reg-name r numbering #:index? [index? #t])
  (match-define (ast-reg kind id group-size index element pred-mode _) r)
  (define base
    (match* (kind id)
      [('x 'sp) "sp"] [('w 'sp) "wsp"] [('x 'zr) "xzr"] [('w 'zr) "wzr"]
      [(_ _)
       (define n (reg-number r numbering))
       (cond
         ;; 组中的一个: 基号 + 组内序号
         [(and group-size index) (format "~a~a" kind (+ n index))]
         [group-size
          (format "{~a~a~a-~a~a~a}" kind n (if element (format ".~a" element) "")
                  kind (+ n group-size -1) (if element (format ".~a" element) ""))]
         [else (format "~a~a" kind n)])]))
  (string-append
   base
   (if (and element (not group-size)) (format ".~a" element) "")
   (if (and element group-size index) (format ".~a" element) "")
   (if (and index (not group-size) index?) (format "[~a]" index) "")
   (case pred-mode [(m) "/m"] [(z) "/z"] [else ""])))

(define (condition-name c)
  (case (string->symbol (string-downcase (format "~a" c)))
    [(hs) "cs"] [(lo) "cc"] [else (format "~a" c)]))

(define (reloc-text name reloc)
  (define s (format "~a" name))
  (cond
    [(not reloc) s]
    [(regexp-match? #rx"(?i:off|lo12)" (format "~a" reloc)) (string-append ":lo12:" s)]
    [else s]))

(define (imm-text v)
  (if (negative? v) (format "#-0x~a" (number->string (- v) 16)) (format "#0x~a" (number->string v 16))))

(define (operand->text op numbering [ranges? #f])
  (match op
     [(? ast-reg?) (reg-name op numbering)]
     [(ast-imm/hex v _) (imm-text v)]
     [(ast-imm v _) (format "#~a" v)]
     [(ast-label name reloc _) (reloc-text name reloc)]
     [(ast-name name _) (format "~a" name)]
     [(ast-form pieces _)
      (apply string-append (for/list ([x (in-list pieces)]) (if (string? x) x (reg-name x numbering))))]
     [(ast-shift kind amount _) (if amount (format "~a #~a" kind amount) (format "~a" kind))]
     [(ast-extend kind amount _) (if amount (format "~a #~a" kind amount) (format "~a" kind))]
     [(ast-cond code _) (condition-name code)]
     [(ast-reglist regs _)
      (define idx (and (pair? regs) (ast-reg-index (car regs))
                       (andmap (lambda (r) (equal? (ast-reg-index r) (ast-reg-index (car regs)))) regs)
                       (ast-reg-index (car regs))))
      (define names (for/list ([r (in-list regs)]) (reg-name r numbering #:index? (not idx))))
      (define consecutive?
        (and ranges? (>= (length regs) 2)
             (for/and ([a (in-list regs)] [b (in-list (cdr regs))])
               (and (eq? (ast-reg-kind a) (ast-reg-kind b))
                    (equal? (ast-reg-element a) (ast-reg-element b))
                    (= (add1 (reg-number a numbering)) (reg-number b numbering))))))
      (format "{~a}~a"
              (if consecutive?
                  (string-append (car names) "-" (last names))
                  (string-join names ", "))
              (if idx (format "[~a]" idx) ""))]
     [(ast-mem base offset mode shift extend _)
      (define (piece x)
        (match x
          [(? ast-reg?) (reg-name x numbering)]
          [(ast-imm v _) (format "#~a" v)]
          [(ast-label name reloc _) (reloc-text name reloc)]
          [_ (format "~a" x)]))
      (define mods
        (string-append
         (if shift (format ", ~a" (operand->text shift numbering)) "")
         (if extend (format ", ~a" (operand->text extend numbering)) "")))
      (case mode
        [(post) (format "[~a], ~a" (piece base) (if offset (piece offset) ""))]
        [(pre) (format "[~a~a~a]!" (piece base) (if offset (format ", ~a" (piece offset)) "") mods)]
        [else (format "[~a~a~a]" (piece base) (if offset (format ", ~a" (piece offset)) "") mods)])]
     [_ (format "~a" op)]))

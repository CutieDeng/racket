#lang racket/base

;; ============================================================
;; pipeline/util/regalloc/frame-lower.rkt - 局部槽引用换成 x29 的立即数偏移 (纯)
;; ============================================================
;;
;; 设计见 docs/frame-ir-design.md 4.7。在保存区的大小确定之后 (analyze-save-load)、
;; .save/.restore 展开之前调用。局部区在保存区之上:
;;
;;   高地址  ── 局部区 (.frame 的参数那么多字节, 对齐到 16)
;;           ── 保存区 (cs 字节)
;;   保存区底 ── 首个 .save 之后的 sp
;;   x29     ── 建帧时的 sp = 保存区底 + f (f ≤ 0: .save 与建帧点之间的 sub sp)
;;
;; 槽偏移 off、指令里的立即数 k (槽内偏移) -> x29 + (-f) + cs + off + k。
;;
;; 认的指令形式是白名单: 基址为局部槽的立即数访存 (ldr/str 一类与 ldp/stp), 与
;; add xN, local.名字, #k 取地址。换算后的立即数编码不了、访问越出局部区, 都报错。
;;
;; (lower-frame-locals fn context) -> fn*    出错时 raise (error 'frame-lower …)

(require racket/match
         racket/list
         racket/pvector
         racket/intmap
         "../../../parser/util/ast.rkt"
         "../../../semantic/util/control-flow.rkt"
         "save-load.rkt"
         (only-in "save-points.rkt" frame-setup-info-sp-offset))

(provide lower-frame-locals
         function-local-refs?)

(define (align-up n a) (* a (quotient (+ n a -1) a)))

(define (operand-refs op)
  (cond [(local-ref? op) (list op)]
        [(ast-mem? op) (append (operand-refs (ast-mem-base op)) (operand-refs (ast-mem-offset op)))]
        [(ast-reglist? op) (append-map operand-refs (ast-reglist-regs op))]
        [else '()]))

(define (statement-refs st)
  (if (ast-ins? st) (append-map operand-refs (ast-ins-operands st)) '()))

(define (function-local-refs? fn)
  (for*/or ([(k b) (in-intmap (asm-function-blocks fn))]
            [st (in-pvector (basic-block-instructions b))])
    (pair? (statement-refs st))))

;; 单寄存器的立即数访存: 助记符 -> 访问的字节数 (#f: 取数据寄存器的宽度)
(define single-access
  (hasheq 'ldr #f 'str #f 'ldur #f 'stur #f
          'ldrb 1 'strb 1 'ldrsb 1 'ldrh 2 'strh 2 'ldrsh 2 'ldrsw 4))
(define unscaled-mnemonics '(ldur stur))

(define (plain-loc l)
  (srcloc (srcloc-source l) (srcloc-line l) (srcloc-column l) (srcloc-position l) (srcloc-span l)))

(define (where st)
  (define l (ast-ins-loc st))
  (if (and (srcloc? l) (srcloc-line l))
      (format "~a:~a: ~a" (or (srcloc-source l) "<unknown>") (srcloc-line l) (ast->string st))
      (ast->string st)))

(define (lower-frame-locals fn context)
  (cond
    [(not (function-local-refs? fn)) fn]
    [else
     (define name (asm-function-name fn))
     (define (fail st fmt . args)
       (error 'frame-lower "~a: 函数 ~a 的局部槽引用: ~a" (where st) name (apply format fmt args)))
     (define first-st
       (for*/first ([(k b) (in-intmap (asm-function-blocks fn))]
                    [st (in-pvector (basic-block-instructions b))]
                    #:when (pair? (statement-refs st)))
         st))
     ;; 局部区的字节数: .frame 的参数 (frame-locals.rkt 已改成总数)
     (define local-bytes
       (for*/fold ([n 0]) ([(k b) (in-intmap (asm-function-blocks fn))]
                           [st (in-pvector (basic-block-instructions b))]
                           #:when (and (ast-directive? st) (eq? (ast-directive-kind st) 'frame)))
         (match (ast-directive-args st) [(list (? exact-integer? v)) (max n v)] [_ n])))
     (define total (save-load-context-total-stack-size context))
     (define setup (save-load-context-frame-setup context))
     (define f (and setup (frame-setup-info-sp-offset setup)))
     (unless f
       (fail first-st "建帧点不在首个 .save 之后的同一块里, 或其间对 sp 的调整算不出; 写成 .save 之后紧跟 .frame"))
     ;; 溢出区放在帧记录之上时 (spill-layout.rkt), 溢出重写已按旧规则挪过 [x29, #正偏移], 与这里的
     ;; 换算冲突; 这种布局在阶段 B 取消
     (let ([layout (fn-get-info fn 'fp-spill-layout #f)])
       (when (and (pair? layout) (eq? (car layout) 'above))
         (fail first-st "这个函数要溢出, 溢出区只能放在帧记录之上, 与局部槽的换算不兼容 (阶段 B 之前不支持); 让 .frame 紧跟 .save")))
     (define cs (- total (align-up local-bytes 16)))
     ;; 引用处的帧指针 (栈帧分析记下的) 要是这里用的建帧点建的: 函数里再建一次帧时两者不同
     (define (delta st r)
       (define slot (frame-note-depth (ast-reg-loc r)))
       (when (and (pair? slot) (not (= (cdr slot) (- f))))
         (fail st "这里的帧指针不是首个 .save 之后的那个建帧点建的 (函数里又建了一次帧); 带局部槽的函数只建一次帧"))
       (+ (- f) cs (local-ref-offset r)))
     (define (plain r) (struct-copy ast-reg r [loc (plain-loc (ast-reg-loc r))]))
     ;; 槽偏移 off 处起 width 字节在不在局部区里
     (define (check-range st r k width)
       (define off (local-ref-offset r))
       (unless (exact-integer? off)
         (fail st "槽还没有排布 (内部错误: 没有经过 resolve-frame-locals)"))
       (unless (and (>= k 0) (<= (+ off k width) local-bytes))
         (fail st "访问 [~a, ~a) 越出局部区 (~a 字节)" (+ off k) (+ off k width) local-bytes)))
     (define (lower st)
       (define m (ast-ins-mnemonic st))
       (define ops (ast-ins-operands st))
       (define (rebuild ops*) (ast-ins m (ast-ins-suffix st) ops* (ast-ins-loc st)))
       (match ops
         ;; add xN, local, #k
         [(list (? ast-reg? d) (? local-ref? r) (? ast-imm? imm))
          #:when (and (eq? m 'add) (not (local-ref? d)))
          (define k (ast-imm-value imm))
          (check-range st r k 0)          ; 取地址: 可以是局部区末尾之后的那个地址
          (define v (+ k (delta st r)))
          (unless (<= 0 v 4095)
            (fail st "换算后的立即数 ~a 超出 add 的范围 [0, 4095]" v))
          (rebuild (list d (plain r) (ast-imm v (ast-imm-loc imm))))]
         ;; 访存: 数据寄存器在前, 最后一个操作数是基址为局部槽的访存
         [(list (? ast-reg? data) ... (? ast-mem? mem))
          #:when (and (local-ref? (ast-mem-base mem))
                      (not (ormap local-ref? data))
                      (not (memq (ast-mem-index-mode mem) '(pre post))) (not (ast-mem-shift mem)) (not (ast-mem-extend mem))
                      (or (not (ast-mem-offset mem)) (ast-imm? (ast-mem-offset mem))))
          (define r (ast-mem-base mem))
          (define k (if (ast-mem-offset mem) (ast-imm-value (ast-mem-offset mem)) 0))
          (define v (+ k (delta st r)))
          ;; z、p 的大小随向量长度变 (register-kind-bytes 为 #f): 不认
          (define (unit reg)
            (or (register-kind-bytes (ast-reg-kind reg))
                (fail st "不认识的访存形式 (z、p 寄存器的访存不支持局部槽)")))
          (cond
            [(and (memq m '(ldp stp)) (= (length data) 2) (= (unit (car data)) (unit (cadr data))))
             (define u (unit (car data)))
             (check-range st r k (* 2 u))
             (unless (and (zero? (remainder v u)) (<= -64 (quotient v u) 63))
               (fail st "换算后的偏移 ~a 编码不了 (~a 的偏移须是 ~a 的倍数, 在 [~a, ~a] 里); 把槽往前排或改用单条访存"
                     v m u (* -64 u) (* 63 u)))]
            [(and (hash-has-key? single-access m) (= (length data) 1))
             (define u (or (hash-ref single-access m) (unit (car data))))
             (check-range st r k u)
             (unless (if (memq m unscaled-mnemonics)
                         (<= -256 v 255)
                         (or (and (>= v 0) (zero? (remainder v u)) (<= (quotient v u) 4095))
                             (<= -256 v 255)))
               (fail st "换算后的偏移 ~a 编码不了" v))]
            [else (fail st "不认识的访存形式; 认 ldr/str/ldur/stur/ldrb/strb/ldrh/strh/ldrsb/ldrsh/ldrsw 与 ldp/stp")])
          (rebuild (append data
                           (list (struct-copy ast-mem mem
                                              [base (plain r)]
                                              [offset (ast-imm v (if (ast-mem-offset mem)
                                                                     (ast-imm-loc (ast-mem-offset mem))
                                                                     (ast-mem-loc mem)))]))))]
         [_ (fail st "不认识的形式; 认基址为 local 的立即数访存与 add xN, local.名字, #k")]))
     (define new-blocks
       (for/fold ([m (asm-function-blocks fn)]) ([(k b) (in-intmap (asm-function-blocks fn))])
         (intmap-set m k
                     (struct-copy basic-block b
                                  [instructions
                                   (for/pvector ([st (in-pvector (basic-block-instructions b))])
                                     (if (pair? (statement-refs st)) (lower st) st))]))))
     (struct-copy asm-function fn [blocks new-blocks])]))

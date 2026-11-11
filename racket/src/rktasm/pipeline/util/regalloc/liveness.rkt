#lang racket

;; ============================================================
;; pipeline/util/regalloc/liveness.rkt - 活跃变量分析
;; ============================================================

(require "abi-reads.rkt"
         "call-clobbers.rkt"
         "abi.rkt"
         racket/list
         "../../../semantic/util/control-flow.rkt"
         "../../../semantic/util/use-def.rkt"
         "../../../parser/util/ast.rkt"
         "types.rkt"
         racket/pvector
         racket/intmap
         racket/intbits)

(provide
  (struct-out bb-liveness)
  (struct-out fn-liveness)
  analyze-liveness
  regalloc-stmt-use-def
  fn-has-save-directive?
  get-live-in
  get-live-out
  get-live-at-instruction
  liveness-get-reg-index
  liveness-get-index-reg
  format-liveness)

;; ============================================================
;; 数据结构
;; ============================================================

(struct bb-liveness
  (live-in live-out live-gen live-kill)
  #:transparent)

(struct fn-liveness
  (reg-index index-reg block-info num-vars
   lr-tracked?    ; x30 的隐式读写是否参与 (regalloc-stmt-use-def)
   abi-refs       ; (ins -> (listof operand-ref)) | #f - ABI 规定的隐式读写 (abi-reads.rkt)
   callee-saved)  ; (listof reg-ref) | #f - .save all / .restore all 读写的
  #:transparent)

;; analyze-liveness 内部算的时候用 (还没有 fn-liveness)
(struct stmt-ctx (lr-tracked? abi-refs callee-saved))

;; 函数的 ABI 隐式读写 (契约表挂在函数信息 'call-contracts 上, 流水线开始时挂; 没挂的 #f)
(define (fn-abi-refs fn)
  (define contracts (fn-get-info fn 'call-contracts #f))
  (and contracts
       (let* ([name (asm-function-name fn)]
              [saved (fn-saved-refs fn)])
         (lambda (ins)
           (define base (abi-implicit-refs contracts name (lambda (l) (and (fn-get-id fn l) #t)) ins))
           ;; 返回时还读本函数 .save 保存、.restore 恢复的 callee-saved (评审 2 U-3: 原先 .restore all
           ;; 只记写 x29/x30, 恢复之后算的值分到 x19, 返回调用方的 x19 被改)
           ;; 尾调用 (b 到别的函数、br) 同样: 被调方直接返回到本函数的调用方
           (if (and (pair? saved)
                    (or (memq (ast-ins-mnemonic ins) '(ret retaa retab retaasppc retabsppc retaasppcr retabsppcr
                                                        br braa braaz brab brabz))
                        (and (eq? (ast-ins-mnemonic ins) 'b) (not (ast-ins-suffix ins))
                             (let ([ops (ast-ins-operands ins)])
                               (and (= 1 (length ops)) (ast-label? (car ops))
                                    (not (fn-get-id fn (ast-label-name (car ops)))))))))
               (cons (operand-ref 'implicit 'use saved #f) base)
               base)))))

;; .save all 涉及的 callee-saved (本函数契约的 preserved, 可分配的; GPR 与 FPR): 保存读它们、
;; 恢复写它们 (原先只记 x29/x30)
(define (fn-callee-saved-refs fn)
  (define contracts (fn-get-info fn 'call-contracts #f))
  (define abi (and contracts (hash-ref (call-contracts-by-name contracts) (asm-function-name fn)
                                       (call-contracts-platform contracts))))
  (if abi
      (append (for/list ([n (in-intbits (reg-callee-saved (abi-config-gpr abi)))]) (reg-ref 'x n 'direct))
              (for/list ([n (in-intbits (reg-callee-saved (abi-config-fpr abi)))]) (reg-ref 'v n 'direct)))
      (list (reg-ref 'x 29 'direct) (reg-ref 'x 30 'direct))))

;; 本函数 .save 保存的寄存器 (返回时读): 有 .save all 的为全部 callee-saved, 显式列表的为列表的并
(define (fn-saved-refs fn)
  (define lists
    (for*/list ([kv (in-intmap-pairs (asm-function-blocks fn))]
                [st (in-pvector (basic-block-instructions (cdr kv)))]
                #:when (and (ast-directive? st) (eq? (ast-directive-kind st) 'save!)))
      (define args (ast-directive-args st))
      (if (pair? args) (car args) '())))
  (cond
    [(null? lists) '()]
    [(memq 'all lists) (fn-callee-saved-refs fn)]
    [else (append-map (lambda (regs) (append-map (lambda (r) (extract-regs-from-operand r 'use)) regs)) lists)]))

;; ============================================================
;; 语句的寄存器读写
;; ============================================================

;; 检查函数是否有 save! 声明
(define (fn-has-save-directive? fn)
  (define found #f)
  (fn-for-each-block fn
    (lambda (block)
      (unless found
        (for ([ins (in-pvector (basic-block-instructions block))])
          (when (and (ast-directive? ins)
                     (eq? (ast-directive-kind ins) 'save!))
            (set! found #t))))))
  found)

;; 指令按 extract-use-def。save!/load! 指示 (save-load.rkt 展开成存取栈槽) 读/写所列
;; 寄存器; 'all 至少保存并恢复 x29、x30 (collect-used-callee-saved), 记为读/写这两个。
;; 否则 ret 隐式读的 x30 会被看成从函数入口一直活到 ret, 保存/恢复之间也不能分配。
;; 其余语句 #f。
;; x30 的隐式读写 (ret、bl、paciasp ...) 只在函数有 save! 时参与: 没有 save! 时 x30
;; 整个函数禁用 (interference.rkt), 没有虚拟寄存器拿得到它, 这些读写不约束分配,
;; 进了干涉图只抬高度数。lr: fn-liveness (取其 lr-tracked?) 或布尔
(define (regalloc-stmt-use-def stmt lr)
  (cond
    [(ast-ins? stmt)
     (define abi-refs (cond [(fn-liveness? lr) (fn-liveness-abi-refs lr)]
                            [(stmt-ctx? lr) (stmt-ctx-abi-refs lr)]
                            [else #f]))
     (define ud0 (extract-use-def stmt))
     ;; ret/bl/svc/尾调用按 ABI 读写的寄存器 (评审 2 U-2/U-5)
     (define ud (if abi-refs
                    (let ([extra (abi-refs stmt)])
                      (if (null? extra)
                          ud0
                          (use-def-result (use-def-result-mnemonic ud0)
                                          (append (use-def-result-operands ud0) extra))))
                    ud0))
     (if (cond [(fn-liveness? lr) (fn-liveness-lr-tracked? lr)]
               [(stmt-ctx? lr) (stmt-ctx-lr-tracked? lr)]
               [else lr])
         ud
         (drop-implicit-lr ud))]
    [(and (ast-directive? stmt) (memq (ast-directive-kind stmt) '(save! load!)))
     (define role (if (eq? (ast-directive-kind stmt) 'save!) 'use 'def))
     (define listed (let ([args (ast-directive-args stmt)]) (if (pair? args) (car args) '())))
     (define regs
       (if (eq? listed 'all)
           (let ([cs (cond [(fn-liveness? lr) (fn-liveness-callee-saved lr)]
                           [(stmt-ctx? lr) (stmt-ctx-callee-saved lr)]
                           [else #f])])
             (or cs (list (reg-ref 'x 29 'direct) (reg-ref 'x 30 'direct))))
           (append-map (lambda (r) (extract-regs-from-operand r role)) listed)))
     (use-def-result (ast-directive-kind stmt) (list (operand-ref 0 role regs #f)))]
    [else #f]))

(define (drop-implicit-lr ud)
  (define refs (use-def-result-operands ud))
  (define (implicit-lr? r)
    (and (eq? (operand-ref-index r) 'implicit)
         (for/and ([x (in-list (operand-ref-regs r))])
           (and (eq? (reg-ref-kind x) 'x) (eqv? (reg-ref-id x) 30)))))
  (if (ormap implicit-lr? refs)
      (use-def-result (use-def-result-mnemonic ud) (filter (lambda (r) (not (implicit-lr? r))) refs))
      ud))

;; ============================================================
;; 收集变量
;; ============================================================

;; 收集所有变量 (纯函数式版本)
;; 使用 reg-om 自动去重并保持排序
(define (collect-all-variables fn lr?)
  (define var-map
    (for*/fold ([m reg-om-empty])
               ([kv (in-intmap-pairs (asm-function-blocks fn))]
                [ins (in-pvector (basic-block-instructions (cdr kv)))]
                [use-def (in-value (regalloc-stmt-use-def ins lr?))]
                #:when use-def)
      (define m1
        (for/fold ([acc m])
                  ([ref (in-list (use-def-flat-defs use-def))])
          (define rid (reg-ref->reg-id ref))
          (reg-om-set acc rid #t)))
      (for/fold ([acc m1])
                ([ref (in-list (use-def-flat-uses use-def))])
        (define rid (reg-ref->reg-id ref))
        (reg-om-set acc rid #t))))
  ;; reg-om 已按 reg<? 升序排序，提取键
  (for/list ([kv (in-reg-om var-map)])
    (car kv)))

(define (build-var-index-map vars)
  (for/fold ([reg-index reg-om-empty]
             [index-reg (pvector-empty)])
            ([var (in-list vars)]
             [i (in-naturals)])
    (values (reg-om-set reg-index var i)
            (pvector-cons-right index-reg var))))

;; ============================================================
;; 计算 gen/kill
;; ============================================================

(define (compute-gen-kill block reg-index lr?)
  (define gen intbits-empty)
  (define kill intbits-empty)
  (for ([ins (in-pvector (basic-block-instructions block))])
    (define use-def (regalloc-stmt-use-def ins lr?))
    (when use-def
      (for ([ref (in-list (use-def-flat-uses use-def))])
        (define rid (reg-ref->reg-id ref))
        (define idx (reg-om-ref reg-index rid #f))
        (when idx
          (unless (intbits-ref kill idx)
            (set! gen (intbits-set gen idx)))))
      (for ([ref (in-list (use-def-flat-defs use-def))])
        (define rid (reg-ref->reg-id ref))
        (define idx (reg-om-ref reg-index rid #f))
        (when idx
          (set! kill (intbits-set kill idx))))))
  (values gen kill))

;; ============================================================
;; 主分析函数
;; ============================================================

(define (analyze-liveness fn)
  (define lr? (stmt-ctx (fn-has-save-directive? fn) (fn-abi-refs fn)
                       (and (fn-get-info fn 'call-contracts #f) (fn-callee-saved-refs fn))))
  (define vars (collect-all-variables fn lr?))
  (define num-vars (length vars))
  (define-values (reg-index index-reg) (build-var-index-map vars))

  (define block-gen-kill
    (for/fold ([m intmap-empty])
              ([kv (in-intmap-pairs (asm-function-blocks fn))])
      (define blk-id-val (car kv))
      (define block (cdr kv))
      (define-values (gen kill) (compute-gen-kill block reg-index lr?))
      (intmap-set m blk-id-val (cons gen kill))))

  (define initial-block-info
    (for/fold ([m intmap-empty])
              ([kv (in-intmap-pairs (asm-function-blocks fn))])
      (define blk-id-val (car kv))
      (define gen-kill (intmap-ref block-gen-kill blk-id-val))
      (intmap-set m blk-id-val
                       (bb-liveness intbits-empty intbits-empty
                                    (car gen-kill) (cdr gen-kill)))))

  (define (iterate block-info)
    (define changed? #f)
    (define new-info
      (for/fold ([m block-info])
                ([kv (in-intmap-pairs/reverse (asm-function-blocks fn))])
        (define blk-id-val (car kv))
        (define block (cdr kv))
        (define old-liveness (intmap-ref m blk-id-val))
        (define gen (bb-liveness-live-gen old-liveness))
        (define kill (bb-liveness-live-kill old-liveness))
        (define old-out (bb-liveness-live-out old-liveness))

        (define new-out
          (for/fold ([out intbits-empty])
                    ([succ-bbid (in-list (fn-successors fn (basic-block-id block)))])
            (when succ-bbid
              (define succ-key (if (bb-id? succ-bbid) (bb-id-val succ-bbid) succ-bbid))
              (define succ-info (intmap-ref m succ-key #f))
              (when succ-info
                (set! out (intbits-union out (bb-liveness-live-in succ-info)))))
            out))

        (define new-in (intbits-union gen (intbits-subtract new-out kill)))

        (unless (and (= new-out old-out)
                     (= new-in (bb-liveness-live-in old-liveness)))
          (set! changed? #t))

        (intmap-set m blk-id-val (bb-liveness new-in new-out gen kill))))

    (if changed? (iterate new-info) new-info))

  (define final-block-info (iterate initial-block-info))
  (fn-liveness reg-index index-reg final-block-info num-vars
               (stmt-ctx-lr-tracked? lr?) (stmt-ctx-abi-refs lr?) (stmt-ctx-callee-saved lr?)))

;; ============================================================
;; 查询函数
;; ============================================================

(define (get-live-in liveness bb-id)
  (define key (if (bb-id? bb-id) (bb-id-val bb-id) bb-id))
  (define info (intmap-ref (fn-liveness-block-info liveness) key #f))
  (if info (bb-liveness-live-in info) intbits-empty))

(define (get-live-out liveness bb-id)
  (define key (if (bb-id? bb-id) (bb-id-val bb-id) bb-id))
  (define info (intmap-ref (fn-liveness-block-info liveness) key #f))
  (if info (bb-liveness-live-out info) intbits-empty))

(define (get-live-at-instruction fn liveness block ins-index)
  (define reg-index (fn-liveness-reg-index liveness))
  (define instructions (basic-block-instructions block))
  (define n-instructions (pvector-length instructions))
  (define initial-live (get-live-out liveness (basic-block-id block)))

  (for/fold ([live initial-live])
            ([i (in-range (sub1 n-instructions) (sub1 ins-index) -1)])
    (define use-def (regalloc-stmt-use-def (pvector-ref instructions i) liveness))
    (if use-def
        (let* ([live1 (for/fold ([l live])
                               ([ref (in-list (use-def-flat-defs use-def))])
                        (define rid (reg-ref->reg-id ref))
                        (define idx (reg-om-ref reg-index rid #f))
                        (if idx (intbits-clear l idx) l))]
               [live2 (for/fold ([l live1])
                               ([ref (in-list (use-def-flat-uses use-def))])
                        (define rid (reg-ref->reg-id ref))
                        (define idx (reg-om-ref reg-index rid #f))
                        (if idx (intbits-set l idx) l))])
          live2)
        live)))

(define (liveness-get-reg-index liveness reg)
  (reg-om-ref (fn-liveness-reg-index liveness) reg #f))

(define (liveness-get-index-reg liveness idx)
  (pvector-ref (fn-liveness-index-reg liveness) idx))

;; ============================================================
;; 辅助
;; ============================================================

(define (in-intmap-pairs/reverse m)
  (in-list (reverse (for/list ([kv (in-intmap-pairs m)]) kv))))

;; ============================================================
;; 格式化
;; ============================================================

(define (format-liveness fn liveness)
  (define lines '())
  (define (add-line! s) (set! lines (cons s lines)))

  (add-line! (format "=== 活跃变量分析: ~a ===" (asm-function-name fn)))
  (add-line! (format "变量数: ~a" (fn-liveness-num-vars liveness)))
  (add-line! "")
  (add-line! "变量索引:")
  (for ([i (in-range (fn-liveness-num-vars liveness))])
    (define reg (pvector-ref (fn-liveness-index-reg liveness) i))
    (add-line! (format "  [~a] ~a" i (format-reg-id reg))))

  (add-line! "")
  (add-line! "块活跃信息:")
  (fn-for-each-block fn
    (lambda (block)
      (define bb-id (basic-block-id block))
      (define info (intmap-ref (fn-liveness-block-info liveness) (bb-id-val bb-id) #f))
      (when info
        (add-line! (format "  bb~a:" (bb-id-val bb-id)))
        (add-line! (format "    live-in:  ~a" (format-live-vars liveness (bb-liveness-live-in info))))
        (add-line! (format "    live-out: ~a" (format-live-vars liveness (bb-liveness-live-out info))))
        (add-line! (format "    gen:      ~a" (format-live-vars liveness (bb-liveness-live-gen info))))
        (add-line! (format "    kill:     ~a" (format-live-vars liveness (bb-liveness-live-kill info)))))))

  (string-join (reverse lines) "\n"))

(define (format-live-vars liveness bs)
  (if (intbits-empty? bs)
      "{}"
      (format "{ ~a }"
              (string-join
               (for/list ([i (in-intbits bs)])
                 (format-reg-id (pvector-ref (fn-liveness-index-reg liveness) i)))
               ", "))))

(define (format-reg-id r)
  (define class-str (case (reg-id-class r) [(gpr) "x"] [(fpr) "v"] [(predicate) "p"] [else "?"]))
  (if (reg-id-virtual? r)
      (format "~a.~a" (if (eq? (reg-id-width r) 32) "w" class-str) (reg-id-id r))
      (format "~a~a" (if (eq? (reg-id-width r) 32) "w" class-str) (reg-id-id r))))

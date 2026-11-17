#lang racket/base

;; ============================================================
;; pipeline/util/regalloc/save-points.rkt - .save/.restore 的位置角色与建帧点 (纯)
;; ============================================================
;;
;; save-load.rkt 展开 .save/.restore、rewriter.rkt 预留与还回溢出区都要知道:
;;   - 哪个 save! 是首个 (分配保存区), 哪些 load! 是结尾 (释放保存区): 函数里第一个
;;     save!; 之后 (本块其后与后继块) 再到不了别的 load! 的 load! (都到得了时, 如全在循环里,
;;     取最后一个 load!)。评审 3 R-4: 原先取每个出口块里最后一个 load!, 出口块里没有时只取全函数
;;     最后一个; 两条路径各自 .restore all 再汇到共用的 ret 块时, 第一条路径的被当成中途恢复,
;;     不释放保存区, 返回时 sp 少加 (exit 139)。
;;     原先只有 save-load 这样判定, 重写器在每个 load! 前都还回溢出区, 中途的 .restore
;;     也还, sp 多还一次 (评审 2 R-9)。两处共用 (epilogue-load-locs);
;;   - 建帧点 (mov fp, sp 或 .frame) 在哪、此刻 sp 比保存区底低多少字节: 中途的
;;     .save/.restore 在建帧点之后按 x29 寻址 (溢出区预留在建帧点之后, sp 已不在保存
;;     区底, 原先按 [sp, #off] 存进了溢出区)。只有 save-load 用 (frame-setup): 从首个
;;     save! 往后、同一块里找, 首个 save! 可以不在入口块。重写器的溢出区预留点另取入口块
;;     的第一个建帧点 (frame-pointer.rkt entry-frame-setup-index); 首个 save! 在入口块、
;;     在它之前时两者是同一条 (评审 2 S-7: 原先这里写两处共用建帧点, 重写器实际自己找)。
;; 位置为 (cons 块号 下标), 下标是块内语句的序号。

(require racket/list
         racket/match
         racket/pvector
         racket/intmap
         "../../../parser/util/ast.rkt"
         "../../../semantic/util/control-flow.rkt"
         (only-in "../../../semantic/util/frame-pointer.rkt" frame-pointer-mov? frame-directive? sp-reg?))

(provide first-save-loc
         epilogue-load-locs
         frame-setup
         (struct-out frame-setup-info))

(define (directive-kind? st kind)
  (and (ast-directive? st) (eq? (ast-directive-kind st) kind)))

;; 按块序列出 kind 指示的位置
(define (directive-locs fn kind)
  (for/fold ([acc '()] #:result (reverse acc))
            ([kv (in-intmap-pairs (asm-function-blocks fn))])
    (for/fold ([acc acc]) ([st (in-pvector (basic-block-instructions (cdr kv)))] [i (in-naturals)])
      (if (directive-kind? st kind) (cons (cons (car kv) i) acc) acc))))

;; 首个 save! 的位置, 没有时 #f
(define (first-save-loc fn)
  (define locs (directive-locs fn 'save!))
  (and (pair? locs) (car locs)))

;; 结尾 load! 的位置集合: hash (cons 块号 下标) -> #t
(define (epilogue-load-locs fn)
  (define loads (directive-locs fn 'load!))
  (define load-blocks (for/hash ([l (in-list loads)]) (values (car l) #t)))
  ;; 从 b 的后继出发 (含经回边回到 b) 能不能到含 load! 的块
  (define (load-reachable-after? b)
    (let loop ([work (map bb-id-val (fn-successors fn (bb-id b)))] [seen (hash)])
      (cond
        [(null? work) #f]
        [(hash-ref seen (car work) #f) (loop (cdr work) seen)]
        [(hash-ref load-blocks (car work) #f) #t]
        [else (loop (append (cdr work) (map bb-id-val (fn-successors fn (bb-id (car work)))))
                    (hash-set seen (car work) #t))])))
  (define final
    (for/list ([l (in-list loads)]
               #:unless (for/or ([m (in-list loads)]) (and (equal? (car m) (car l)) (> (cdr m) (cdr l))))
               #:unless (load-reachable-after? (car l)))
      l))
  (define chosen
    (cond
      [(pair? final) final]
      [(pair? loads) (list (last loads))]
      [else '()]))
  (for/hash ([l (in-list chosen)]) (values l #t)))

;; 建帧点: loc 为位置; sp-offset 为此刻 sp 相对保存区底的字节数 (≤ 0; 首个 save! 与建帧点
;; 在同一块、其间只有立即数的 sub/add sp 时才知道, 否则 #f)
(struct frame-setup-info (loc sp-offset) #:transparent)

;; 函数的建帧点 (首个 save! 之后, 同一块里第一条 mov fp, sp 或 .frame); 没有 save! 或没有
;; 建帧点时 #f
(define (frame-setup fn)
  (define fs (first-save-loc fn))
  (and fs
       (let* ([block (intmap-ref (asm-function-blocks fn) (car fs))]
              [instrs (pvector->list (basic-block-instructions block))])
         (let loop ([sts (drop instrs (add1 (cdr fs)))] [i (add1 (cdr fs))] [off 0])
           (match sts
             ['() #f]
             [(cons st rest)
              (cond
                [(or (frame-pointer-mov? st) (frame-directive? st))
                 (frame-setup-info (cons (car fs) i) off)]
                [else (loop rest (add1 i) (and off (sp-step st off)))])])))))

;; 语句对 sp 偏移的影响 (spill-layout.rkt sp-delta): 立即数的 sub/add sp, sp (含 #n, lsl #12) 与
;; 立即数的前/后变址改变; 其他写 sp 的 (addvl、寄存器加减、mov sp) 使偏移未知 (#f); 不写 sp 的
;; 不变。溢出区在帧记录之上时它的 sub sp 在首个 .save 与建帧点之间, 算进偏移 (合并 v9.3-dev 时)
(define (sp-step st off)
  (define x (sp-delta st))
  (and off x (+ off x)))

;; (sp-delta st) -> sp 的变化 (分配为负) | #f (写 sp 但认不出); 不写 sp 的为 0
(define (sp-delta st)
  ;; #n 或 #n, lsl #12
  (define (imm-amount ops)
    (match ops
      [(list (? ast-imm? n)) (ast-imm-value n)]
      [(list (? ast-imm? n) (ast-shift 'lsl #f _) (? ast-imm? s))
       #:when (eqv? (ast-imm-value s) 12)
       (* (ast-imm-value n) 4096)]
      [(list (? ast-imm? n) (ast-shift 'lsl s _))
       #:when (eqv? s 12)
       (* (ast-imm-value n) 4096)]
      [_ #f]))
  (cond
    [(not (ast-ins? st)) 0]
    [else
     (define ops (ast-ins-operands st))
     (define mem (for/first ([op (in-list ops)]
                             #:when (and (ast-mem? op) (sp-reg? (ast-mem-base op))
                                         (memq (ast-mem-index-mode op) '(pre post))))
                   op))
     (match (cons (ast-ins-mnemonic st) ops)
       [(list 'sub (? sp-reg?) (? sp-reg?) rest ...) (let ([n (imm-amount rest)]) (and n (- n)))]
       [(list 'add (? sp-reg?) (? sp-reg?) rest ...) (imm-amount rest)]
       [(list _ (? sp-reg?) _ ...) #f]
       [_ (cond
            [(not mem) 0]
            [(ast-imm? (ast-mem-offset mem)) (ast-imm-value (ast-mem-offset mem))]
            [else #f])])]))

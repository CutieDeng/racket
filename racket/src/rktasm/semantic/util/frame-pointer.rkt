#lang racket/base

;; ============================================================
;; semantic/util/frame-pointer.rkt - 帧指针 x29 的建立 (纯)
;; ============================================================
;;
;; 函数是否把 x29 用作帧指针。干涉图 (x29 不得分配给虚拟寄存器)、溢出重写 (溢出槽按
;; x29 寻址)、内联 (入口前缀) 三处原先各写一份, 判定窗口不同 (干涉 8/16 条、重写 5/10
;; 条), 且只有重写器认 .frame (评审 2 R-5: .frame 函数的 x29 照样分配给虚拟寄存器,
;; 溢出槽按 x29 寻址、.alloca 的尾声 mov sp, x29 读到虚拟寄存器的值 → 段错误)。
;;
;; 两个问题, 后者蕴含前者 (重写器按 x29 寻址时, 干涉图一定禁 x29):
;;   fn-entry-frame-pointer?    入口建帧: 入口块里有建帧点 (mov x29, sp 或 .frame), 它之前有 .save
;;                              或 stp x29, x30, [sp, #-N]! —— 溢出槽可按 x29 寻址;
;;   fn-frame-pointer-reserved? x29 是帧指针: 函数里任何位置有建帧点。
;; 评审 3 R-5: 原先入口建帧要求 .save 在入口块前 8 条、mov x29, sp 在前 16 条, 保留 x29 只另认
;; .frame; .save all 之前有 8 条以上语句时 x29 分给了虚拟寄存器, .alloca 的尾声 mov sp, x29 读到
;; 它的值 (exit 138)

(require racket/pvector
         (only-in racket/list last)
         "../../parser/util/ast.rkt"
         "control-flow.rkt")

(provide sp-reg?
         fp-reg?
         lr-reg?
         frame-record-push?
         frame-record-pop?
         frame-pointer-mov?
         frame-directive?
         save-directive?
         fn-entry-frame-pointer?
         fn-frame-pointer-reserved?
         entry-frame-setup-index)

(define (sp-reg? op)
  (and (ast-reg? op) (eq? (ast-reg-id op) 'sp)))

(define (fp-reg? op)
  (and (ast-reg? op)
       (or (and (eq? (ast-reg-kind op) 'x) (equal? (ast-reg-id op) 29))
           (eq? (ast-reg-id op) 'fp))))

(define (lr-reg? op)
  (and (ast-reg? op)
       (or (and (eq? (ast-reg-kind op) 'x) (equal? (ast-reg-id op) 30))
           (eq? (ast-reg-id op) 'lr))))

;; stp x29, x30, [sp, #-N]!
(define (frame-record-push? ins)
  (and (ast-ins? ins)
       (eq? (ast-ins-mnemonic ins) 'stp)
       (let ([ops (ast-ins-operands ins)])
         (and (>= (length ops) 3)
              (fp-reg? (car ops))
              (lr-reg? (cadr ops))
              (ast-mem? (caddr ops))
              (eq? (ast-mem-index-mode (caddr ops)) 'pre)
              (sp-reg? (ast-mem-base (caddr ops)))))))

;; ldp x29, x30, [sp], #N (ldr x29, [sp], #N): 弹出帧记录, 之后 x29 是调用方的
(define (frame-record-pop? ins)
  (and (ast-ins? ins)
       (memq (ast-ins-mnemonic ins) '(ldp ldr))
       (let ([ops (ast-ins-operands ins)])
         (and (pair? ops)
              (fp-reg? (car ops))
              (let ([mem (last ops)])
                (and (ast-mem? mem)
                     (eq? (ast-mem-index-mode mem) 'post)
                     (sp-reg? (ast-mem-base mem))))))))

;; mov x29, sp
(define (frame-pointer-mov? ins)
  (and (ast-ins? ins)
       (eq? (ast-ins-mnemonic ins) 'mov)
       (let ([ops (ast-ins-operands ins)])
         (and (= (length ops) 2)
              (fp-reg? (car ops))
              (sp-reg? (cadr ops))))))

;; .frame: 保存之后建立帧指针 (save-load.rkt 展开成 add x29, sp, #0)
(define (frame-directive? ins)
  (and (ast-directive? ins) (eq? (ast-directive-kind ins) 'frame)))

(define (save-directive? ins)
  (and (ast-directive? ins) (eq? (ast-directive-kind ins) 'save!)))

(define (fn-entry-frame-pointer? fn)
  (define entry-bb (fn-entry-block fn))
  (define k (entry-frame-setup-index fn))
  (and entry-bb k
       (for/or ([ins (in-pvector (basic-block-instructions entry-bb))] [i (in-range k)])
         (or (save-directive? ins) (frame-record-push? ins)))))

;; 入口块里建帧点 (第一条 mov x29, sp 或 .frame) 的下标, 没有时 #f。溢出区预留在它之后
;; (rewriter.rkt), 跨它的虚拟寄存器要拆开 (frame-split.rkt); 原先两处各找一遍 (评审 2 S-7)。
;; 中途 .save/.restore 的寻址另有 save-points.rkt frame-setup: 从首个 .save 往后找, 首个
;; .save 可以不在入口块
(define (entry-frame-setup-index fn)
  (define entry (fn-entry-block fn))
  (and entry
       (for/first ([ins (in-pvector (basic-block-instructions entry))]
                   [k (in-naturals)]
                   #:when (or (frame-pointer-mov? ins) (frame-directive? ins)))
         k)))

(define (fn-frame-pointer-reserved? fn)
  (or (fn-entry-frame-pointer? fn)
      (let/ec k
        (fn-for-each-block fn
          (lambda (block)
            (for ([ins (in-pvector (basic-block-instructions block))])
              (when (or (frame-directive? ins) (frame-pointer-mov? ins)) (k #t)))))
        #f)))

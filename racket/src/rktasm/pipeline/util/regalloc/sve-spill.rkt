#lang racket/base

;; ============================================================
;; pipeline/util/regalloc/sve-spill.rkt - 可伸缩值的溢出槽 (纯)
;; ============================================================
;;
;; SVE 的 z 寄存器是 VL 字节、谓词 p 是 VL/8 字节, VL 在运行时才知道。原先溢出时
;; z 按 128 位 q 存取 (VL > 128 时丢高位), 谓词当 GPR 存取 (评审 1 R5-8)。
;;
;; 布局: 定长溢出区 (S 字节, 由 `sub sp, sp, #S` 预留, 位于 [fp-S, fp)) 之下再用
;; `addvl sp, sp, #-K` 预留 K 个 VL; 记 B = fp - S, u = 用户按 [x29, #-k, mul vl] 用的
;; VL 个数 (评审 2 R-12: 原先不计, 用户的 z 局部量与 z 槽 0 同址):
;;   p 槽 k (0 起):  用户的 u 个 VL 之下, 以 PL = VL/8 为单位   ldr/str p, [Xb, #-(8·u + k + 1), mul vl]
;;   z 槽 j (0 起):  谓词区 (⌈np/8⌉ 个 VL) 之下               ldr/str z, [Xb, #-(u + ⌈np/8⌉ + j + 1), mul vl]
;; K = u + nz + ⌈np/8⌉。立即数范围 [-256, 255] (z 以 VL、p 以 PL 计)。谓词原先排在全部 z 槽之下,
;; 偏移 -(8·(u+nz) + k + 1): 32 个 z 加 1 个谓词时 -257, 报 "可伸缩溢出槽过多" (评审 3 R-12);
;; 现在谓词偏移与 z 的个数无关addvl 的立即数范围
;; [-32, 31], K 超出时拆成几条 (原先写成一条 addvl sp, sp, #-44, 两个汇编器都拒)。

(require racket/list
         "../../../parser/util/ast.rkt"
         "types.rkt")

(provide (struct-out sve-slot)
         scalable-vreg-ids
         sve-slot-assignment
         sve-units
         sve-access-instruction
         sve-adjust-instructions
         sp-adjust-instructions)

;; kind: 'z | 'p; index: 槽序号
(struct sve-slot (kind index) #:transparent)

;; 函数里以 z 写出的虚拟寄存器名 (同名的 v/q 视图也是这个值)
(define (scalable-vreg-ids fn-instructions)
  (for*/fold ([ids '()] #:result (remove-duplicates ids))
             ([ins (in-list fn-instructions)]
              #:when (ast-ins? ins)
              [op (in-list (ast-ins-operands ins))]
              [r (in-list (operand-registers op))])
    (if (and (eq? (ast-reg-kind r) 'z) (symbol? (ast-reg-id r)))
        (cons (ast-reg-id r) ids)
        ids)))

;; 溢出的可伸缩值 -> sve-slot (reg-om)。z-ids: scalable-vreg-ids;
;; members: reg-id -> 合并进它的虚拟寄存器 id 表 (含自身)
(define (sve-slot-assignment spilled z-ids members)
  (define-values (m nz np)
    (for/fold ([m reg-om-empty] [nz 0] [np 0])
              ([r (in-list spilled)])
      (cond
        [(eq? (reg-id-class r) 'predicate)
         (values (reg-om-set m r (sve-slot 'p np)) nz (add1 np))]
        [(and (eq? (reg-id-class r) 'fpr)
              (for/or ([id (in-list (members r))]) (memq id z-ids)))
         (values (reg-om-set m r (sve-slot 'z nz)) (add1 nz) np)]
        [else (values m nz np)])))
  (values m nz np))

(define (sve-units nz np)
  (+ nz (quotient (+ np 7) 8)))

;; ldr/str 可伸缩值: op 'ldr | 'str; temp: 临时寄存器号; np: 溢出的谓词个数; base: 地址寄存器号
;; (Xb = fp - S); skip: 槽之上用户占用的 VL 个数 (u)
(define (sve-access-instruction op slot temp np base loc #:skip [skip 0])
  (define imm
    (case (sve-slot-kind slot)
      [(z) (- (+ skip (quotient (+ np 7) 8) (sve-slot-index slot) 1))]
      [(p) (- (+ (* 8 skip) (sve-slot-index slot) 1))]
      ;; 可伸缩槽只有 z 与 p (评审 3 S-4: 原先没有 else)
      [else (error 'sve-access-instruction "可伸缩槽的种类 ~a 不是 z 或 p" (sve-slot-kind slot))]))
  (unless (<= -256 imm)
    (error 'sve-spill "可伸缩溢出槽过多: ~a 槽偏移 ~a 超出 [-256, 255]" (sve-slot-kind slot) imm))
  (ast-ins op #f
           (list (ast-reg (sve-slot-kind slot) temp #f #f #f #f no-srcloc)
                 (ast-mem (ast-reg 'x base #f #f #f #f no-srcloc)
                          (ast-imm imm no-srcloc) 'offset
                          (ast-shift '|mul vl| #f no-srcloc) #f no-srcloc))
           loc))

;; sp 加 n 个 VL: addvl sp, sp, #k, 每条 k 在 [-32, 31] 之内
(define (sve-adjust-instructions n loc)
  (define sp (ast-reg 'x 'sp #f #f #f #f no-srcloc))
  (let loop ([n n] [acc '()])
    (cond
      [(zero? n) (reverse acc)]
      [else
       (define k (max -32 (min 31 n)))
       (loop (- n k) (cons (ast-ins 'addvl #f (list sp sp (ast-imm k no-srcloc)) loc) acc))])))

;; sub/add sp, sp, #n 的指令表: n ≤ 4095 一条; n < 2^24 拆成 #hi, lsl #12 与 #lo (ADD/SUB 立即数只有
;; 12 位, 可左移 12); 更大报错。评审 3 F-7: 原先照写 sub sp, sp, #8240, 两个汇编器都拒
(define (sp-adjust-instructions op n loc)
  (define (sp) (ast-reg 'x 'sp #f #f #f #f no-srcloc))
  (cond
    [(zero? n) '()]
    [(<= n 4095) (list (ast-ins op #f (list (sp) (sp) (ast-imm n no-srcloc)) loc))]
    [(< n (arithmetic-shift 1 24))
     (define hi (arithmetic-shift n -12))
     (define lo (bitwise-and n 4095))
     (append (list (ast-ins op #f (list (sp) (sp) (ast-imm hi no-srcloc) (ast-shift 'lsl #f no-srcloc) (ast-imm 12 no-srcloc)) loc))
             (if (zero? lo) '() (list (ast-ins op #f (list (sp) (sp) (ast-imm lo no-srcloc)) loc))))]
    [else (error 'sp-adjust "栈上要调整 ~a 字节, 超出 sub/add sp 立即数 (#imm12, lsl #12) 能表示的 2^24" n)]))


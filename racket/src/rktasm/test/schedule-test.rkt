#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; 操作级列表调度器单元测试 (docs/operation-scheduler-spec.md §5.1)

(require rackunit
         "../pipeline/component/schedule.rkt"
         "../pipeline/util/regalloc/types.rkt"
         "../parser/util/ast.rkt"
         "../parser/component/gnu-parser.rkt"
         (only-in "../parser/component/frontend.rkt"
                  parse-string parse-results-items parse-result-ok? parse-result-instruction)
         (only-in "../semantic/util/control-flow.rkt" build-cfg control-flow-graph-functions
                  cfg-get-function-by-name fn-for-each-block basic-block-instructions)
         racket/pvector
         "../system/util/config.rkt")

;; 调度组件的节配置 (默认值来自组装层 driver/wiring.rkt)
(define sched-cfg (system-config-pipeline-schedule default-config))

(define (vreg name) (reg-id 'gpr 64 name #t))
(define (mk idx uses defs [lat 1] [mem 'none] [order 'none]) (sched-node idx #f uses defs lat mem order))

;; ------------------------------------------------------------
;; U1: DAG RAW/WAR/WAW 边
;; ------------------------------------------------------------
(define a (vreg 'a)) (define b (vreg 'b)) (define c (vreg 'c))
(let ()
  ;; 0: def a ; 1: use a def b (RAW 0->1) ; 2: def a (WAW 0->2, WAR 1->2)
  (define nodes (vector (mk 0 '() (list a))
                        (mk 1 (list a) (list b))
                        (mk 2 '() (list a))))
  (define-values (succs preds) (build-region-dag nodes))
  (check-true (and (member 1 (vector-ref succs 0)) #t) "RAW 0->1")
  (check-true (and (member 2 (vector-ref succs 0)) #t) "WAW 0->2")
  (check-true (and (member 2 (vector-ref succs 1)) #t) "WAR 1->2"))

;; ------------------------------------------------------------
;; U2: NZCV 进位链保持连续有序
;; ------------------------------------------------------------
(define (ins mnem . regs)
  ;; 构造一个 ast-ins；第一个 reg 为 def，其余为 use (供 extract-use-def)
  (ast-ins mnem #f
           (map (lambda (r) (ast-reg 'x (reg-id-id r) #f #f #f #f no-srcloc)) regs)
           no-srcloc))
(let ()
  (define r0 (vreg 'r0)) (define r1 (vreg 'r1)) (define x (vreg 'x)) (define y (vreg 'y))
  ;; adds r0,x,y ; <indep mov z,w> ; adcs r1,x,y  -> 进位链 adds->adcs 必须保持序
  ;; 用 sched-node 直接建模 NZCV：adds def NZCV，adcs use+def NZCV
  (define NZ (reg-id 'nzcv 0 'nzcv #f))
  (define z (vreg 'z)) (define w (vreg 'w))
  (define nodes (vector (mk 0 (list x y) (list r0 NZ))       ; adds
                        (mk 1 (list w) (list z))              ; indep mov
                        (mk 2 (list x y NZ) (list r1 NZ))))   ; adcs (reads NZCV)
  (define order (list-schedule-region nodes sched-cfg))
  (check-true (< (index-of order 0) (index-of order 2)) "adds before adcs (NZCV RAW)"))

;; ------------------------------------------------------------
;; U4: 排列不变 (输出是输入的排列)
;; ------------------------------------------------------------
(let ()
  (define nodes (for/vector ([i (in-range 8)])
                  (mk i (if (> i 0) (list (vreg (string->symbol (format "v~a" (sub1 i))))) '())
                      (list (vreg (string->symbol (format "v~a" i)))))))
  (define order (list-schedule-region nodes sched-cfg))
  (check-equal? (sort order <) (build-list 8 values) "输出是 0..7 的排列"))

;; ------------------------------------------------------------
;; U6: 确定性 (同输入同输出)
;; ------------------------------------------------------------
(let ()
  (define (mknodes)
    (vector (mk 0 '() (list a)) (mk 1 '() (list b)) (mk 2 (list a b) (list c))))
  (check-equal? (list-schedule-region (mknodes) sched-cfg) (list-schedule-region (mknodes) sched-cfg) "确定性"))

;; ------------------------------------------------------------
;; U7: 纯依赖链 → 恒等 (无重排空间)
;; ------------------------------------------------------------
(let ()
  (define v0 (vreg 'v0)) (define v1 (vreg 'v1)) (define v2 (vreg 'v2)) (define v3 (vreg 'v3))
  (define nodes (vector (mk 0 (list v0) (list v1))
                        (mk 1 (list v1) (list v2))
                        (mk 2 (list v2) (list v3))))
  (check-equal? (list-schedule-region nodes sched-cfg) '(0 1 2) "纯链恒等"))

;; ------------------------------------------------------------
;; F2/ILP: 独立长延迟节点被提前 (关键路径优先)
;; ------------------------------------------------------------
(let ()
  ;; 0: 高延迟(12) 无依赖 ; 1: 低延迟依赖0的输出 ; 2: 高延迟(12) 无依赖(独立)
  ;; 关键路径优先应把两个高延迟节点(0,2)排在前面
  (define m0 (vreg 'm0)) (define m2 (vreg 'm2)) (define d1 (vreg 'd1))
  (define nodes (vector (sched-node 0 #f '() (list m0) 12 'none 'none)
                        (sched-node 1 #f (list m0) (list d1) 1 'none 'none)
                        (sched-node 2 #f '() (list m2) 12 'none 'none)))
  (define order (list-schedule-region nodes sched-cfg))
  ;; 节点2(独立高延迟)应在节点1(低延迟)之前被调度
  (check-true (< (index-of order 2) (index-of order 1)) "独立高延迟节点提前 (ILP)"))

;; ------------------------------------------------------------
;; P1: NEON/crypto 代价模型 (延迟 + 端口)
;; ------------------------------------------------------------
(let ()
  (define (i0 mnem) (ast-ins mnem #f '() no-srcloc))
  (check-equal? (stmt-latency (i0 'aese)) 2 "aese 延迟=2")
  (check-equal? (stmt-latency (i0 'pmull)) 3 "pmull 延迟=3")
  (check-equal? (stmt-latency (i0 'eor)) 1 "eor 延迟=1")
  (check-equal? (stmt-port (i0 'aese)) 'crypto "aese -> crypto 端口")
  (check-equal? (stmt-port (i0 'aesmc)) 'crypto "aesmc -> crypto 端口")
  (check-equal? (stmt-port (i0 'pmull)) 'crypto "pmull -> crypto 端口 (与 AES 共享)")
  (check-equal? (stmt-port (i0 'eor)) 'simd "eor -> simd 端口")
  (check-equal? (stmt-port (i0 'ld1)) 'ld "ld1 -> load 端口")
  (check-equal? (port-capacity 'crypto) 1 "crypto 端口容量=1 (实测 AES/PMULL 共享单管线)")
  (check-true (> (port-capacity 'simd) 1) "simd 端口更宽"))

;; ------------------------------------------------------------
;; P2: 端口感知调度 —— crypto 端口(容量1)串行化独立 AES,期间独立 simd 填空
;; ------------------------------------------------------------
(let ()
  (define (pn idx mnem defs lat) (sched-node idx (ast-ins mnem #f '() no-srcloc) '() defs lat 'none 'none))
  ;; 三个独立 aese (crypto) + 一个独立 eor (simd),彼此无依赖
  (define nodes (vector (pn 0 'aese (list (vreg 'q0)) 2)
                        (pn 1 'aese (list (vreg 'q1)) 2)
                        (pn 2 'aese (list (vreg 'q2)) 2)
                        (pn 3 'eor  (list (vreg 'q3)) 1)))
  ;; 端口开 (默认): crypto 每周期只发 1 个 aese, simd 在第 0 周期即可填入 -> eor(3)
  ;; 先于第三个 aese(2) 被排出。
  (define order-on (list-schedule-region nodes sched-cfg))
  (check-true (< (index-of order-on 3) (index-of order-on 2))
              "端口开: simd 填 crypto 端口空档 (eor 先于第三个 aese)")
  ;; 端口关: 无端口约束,三个 aese 按关键路径(延迟2 > eor 1)聚在前 -> eor 最后。
  (define order-off (list-schedule-region nodes (struct-copy pipeline-schedule-config sched-cfg [ports? #f])))
  (check-true (> (index-of order-off 3) (index-of order-off 2))
              "端口关: 无约束,eor 排在 aese 之后 (端口模型确有作用)"))

(displayln "schedule-test: all checks done")

;; ------------------------------------------------------------
;; U-ZA: SME 的 ZA/ZT0 操作数按读且写排序; smstart/smstop 为屏障
;; ------------------------------------------------------------
(let ()
  (define (line->ins text)
    (define-values (items _s)
      (parse-gnu-line/state text 't 2
                            (let-values ([(n s) (parse-gnu-line/state ".asmp.function f export" 't 1 (make-gnu-state))]) s)))
    (findf ast-ins? items))
  (define ZA (reg-id 'za 0 'za #f))
  (for ([t (list "mova za0h.b[w12, 1], p1/m, z1.b" "fmla za.s[w8, 0, vgx2], {z0.s-z1.s}, z2.s"
                 "zero { zt0 }" "ld1q { za0h.q[w12, 0] }, p1/z, [x0]")])
    (define ud (stmt-use-def (line->ins t) (hash)))
    (check-true (and (member ZA (car ud)) (member ZA (cdr ud)) #t) t))
  (check-false (member ZA (car (stmt-use-def (line->ins "add x0, x1, x2") (hash)))))
  (check-true (and (barrier? (line->ins "smstart")) #t))
  (check-false (barrier? (line->ins "add x0, x1, x2"))))

;; ------------------------------------------------------------
;; U-EFF: 访存/屏障/NZCV 按 MRS 编码 (grammar/util/effects.rkt)
;; ------------------------------------------------------------
(let ()
  (define st (let-values ([(n s) (parse-gnu-line/state ".asmp.function f export" 't 1 (make-gnu-state))]) s))
  (define (line->ins text)
    (define-values (items _s) (parse-gnu-line/state text 't 2 st))
    (findf ast-ins? items))
  (define NZ (reg-id 'nzcv 0 'nzcv #f))
  (define (flags t)
    (define ud (stmt-use-def (line->ins t) (hash)))
    (list (and (member NZ (car ud)) #t) (and (member NZ (cdr ud)) #t)))
  ;; (读 写)
  (for ([c (list '("adds x0, x1, x2" (#f #t)) '("ccmp x0, x1, #0, ne" (#t #t))
                 '("fcmp d0, d1" (#f #t)) '("fcsel d0, d1, d2, eq" (#t #f))
                 '("ands x0, x1, #1" (#f #t)) '("and x0, x1, #1" (#f #f))
                 '("cmpeq p0.b, p1/z, z0.b, z1.b" (#f #t)) '("fcmeq p0.h, p1/z, z0.h, z1.h" (#f #f))
                 '("whilelo p0.s, x0, x1" (#f #t)) '("ptrue p0.s" (#f #f)) '("ptrues p0.s" (#f #t))
                 '("adc x0, x1, x2" (#t #f)))])
    (check-equal? (flags (car c)) (cadr c) (car c)))
  (for ([c (list '("ld1r {v0.4s}, [x0]" load) '("ld1d {z0.d}, p0/z, [x0]" load)
                 '("st1d {z0.d}, p0, [x0]" store) '("ldadd x0, x1, [x2]" both) '("cas x0, x1, [x2]" both)
                 '("prfm pldl1keep, [x0]" none) '("add x0, x1, x2" none))])
    (check-equal? (ins-memory-class (line->ins (car c))) (cadr c) (car c)))
  (for ([t (list "dsb ish" "isb" "mrs x0, tpidr_el0" "svc #0" "bti c")])
    (check-true (and (barrier? (line->ins t)) #t) t)))

;; ------------------------------------------------------------
;; U-ORD: 访存定序 (acquire / release / RCsc / 独占) 按 MRS 编码
;; ------------------------------------------------------------
(let ()
  (define st (let-values ([(n s) (parse-gnu-line/state ".asmp.function f export" 't 1 (make-gnu-state))]) s))
  (define (line->ins text)
    (define-values (items _s) (parse-gnu-line/state text 't 2 st))
    (findf ast-ins? items))
  (for ([c (list '("ldar x9, [x0]" acquire) '("ldapr x9, [x0]" acquire-pc)
                 '("ldaprb w9, [x0]" acquire-pc) '("ldapur x9, [x0, #8]" acquire-pc)
                 '("stlr x9, [x0]" release) '("stlur x9, [x0, #8]" release)
                 '("ldxr x9, [x0]" exclusive) '("ldaxr x9, [x0]" exclusive)
                 '("stxr w10, x9, [x0]" exclusive) '("stlxr w10, x9, [x0]" exclusive)
                 '("ldaxp x10, x11, [x0]" exclusive)
                 '("ldadd x1, x9, [x0]" none) '("ldadda x1, x9, [x0]" acquire)
                 '("ldaddl x1, x9, [x0]" release) '("ldaddal x1, x9, [x0]" acq-rel)
                 '("stadd x1, [x0]" none) '("staddl x1, [x0]" release)
                 '("cas x9, x1, [x0]" none) '("casa x9, x1, [x0]" acquire)
                 '("casl x9, x1, [x0]" release) '("casal x9, x1, [x0]" acq-rel)
                 '("caspal x10, x11, x12, x13, [x0]" acq-rel) '("swpal x1, x9, [x0]" acq-rel)
                 '("ldr x9, [x0]" none) '("stp x1, x2, [x0]" none) '("prfm pstl1keep, [x0]" none)
                 '("dmb ish" none))])
    (check-equal? (ins-memory-order (line->ins (car c))) (cadr c) (car c)))

  ;; DAG 边: 寄存器互不相关, 只看访存/定序边
  (define (nodes-of lines)
    (for/vector ([t (in-list lines)] [i (in-naturals)])
      (define s (line->ins t))
      (define ud (stmt-use-def s (hash)))
      (sched-node i s (car ud) (cdr ud) (stmt-latency s) (ins-memory-class s) (ins-memory-order s))))
  (define (edge? nodes i j)
    (define-values (succs preds) (build-region-dag nodes))
    (and (member j (vector-ref succs i)) #t))
  (define (edge-of? . lines) (edge? (nodes-of lines) 0 1))
  ;; acquire: 其后的普通 load 不得提前 (修复前无边: load 只依赖可能别名的 store)
  (check-true (edge-of? "ldar x9, [x0]" "ldr x10, [x1]") "ldar -> 后随 ldr")
  (check-true (edge-of? "ldapr x9, [x0]" "ldr x10, [x1]") "ldapr -> 后随 ldr")
  (check-true (edge-of? "ldadda x1, x9, [x0]" "ldr x10, [x2, #8]") "ldadda -> 后随 ldr")
  ;; release: 其前的普通 store 不得推后 (同基址相距 56 字节, 别名分析判不别名)
  (check-true (edge-of? "str x3, [x0, #64]" "stlur x1, [x0, #8]") "str -> 后随 stlur")
  (check-true (edge-of? "ldr x3, [x1]" "stlr x1, [x0]") "ldr -> 后随 stlr")
  ;; 独占: 双向
  (check-true (edge-of? "ldr x10, [x1]" "ldxr x9, [x0]") "ldr -> 后随 ldxr")
  (check-true (edge-of? "ldxr x9, [x0]" "ldr x10, [x1]") "ldxr -> 后随 ldr")
  ;; 无定序的仍自由: 证明了不相交的两个普通 load、acquire 与非访存指令
  ;; (异基址的两个 load 可能是同一地址, 按读-读一致性有边, 见 U-CORR)
  (check-false (edge-of? "ldr x9, [x0]" "ldr x10, [x0, #8]") "ldr / ldr 不相交无边")
  (check-false (edge-of? "ldar x9, [x0]" "add x5, x6, x7") "ldar / add 无边")
  (check-false (edge-of? "add x5, x6, x7" "stlr x1, [x0]") "add / stlr 无边")
  ;; RCsc: 在前的 release -> 在后的 acquire; acquire-pc 不受此约束。
  ;; 有偏移的 acquire 只有 RCpc 的 LDAPUR, 故把它的定序改写成 'acquire 来单测这条规则
  (define rc (nodes-of '("stlur x1, [x0, #64]" "ldapur x2, [x0, #8]")))
  (check-false (edge? rc 0 1) "stlur / ldapur (RCpc) 无边")
  (vector-set! rc 1 (struct-copy sched-node (vector-ref rc 1) [order 'acquire]))
  (check-true (edge? rc 0 1) "stlur -> 后随 RCsc acquire")

  ;; 端到端: 修复前调度器把 ldr 提到 ldar 之前、把 stlur 提到 str 之前
  (define (scheduled lines)
    (define nodes (nodes-of lines))
    (for/list ([i (in-list (list-schedule-region nodes sched-cfg))])
      (vector-ref (list->vector lines) i)))
  (define acq '("ldar x9, [x0]" "add x9, x9, #1" "ldr x10, [x1]" "mul x10, x10, x10"
                "mul x10, x10, x10" "mul x10, x10, x10" "add x0, x10, x9"))
  (define s1 (scheduled acq))
  (check-true (< (index-of s1 "ldar x9, [x0]") (index-of s1 "ldr x10, [x1]")) "调度后 ldar 仍在 ldr 前")
  (define rel '("mul x3, x3, x3" "mul x3, x3, x3" "mul x3, x3, x3" "str x3, [x0, #64]"
                "stlur x1, [x0, #8]"))
  (define s2 (scheduled rel))
  (check-true (< (index-of s2 "str x3, [x0, #64]") (index-of s2 "stlur x1, [x0, #8]")) "调度后 str 仍在 stlur 前"))

;; ------------------------------------------------------------
;; U-NZCV-CALL: .call 既读又写标志 (被调方可以读进入时的标志, 也可以用标志返回结果;
;; 独立复审 r11 F8)。它与前后的写者、读者之间的次序经 RAW/WAR/WAW 链保持
;; ------------------------------------------------------------
(let ()
  (define NZ (reg-id 'nzcv 0 'nzcv #f))
  (define (call idx) (sched-node idx (ast-directive 'call 'fl (hash) no-srcloc) '() '() 12 'none 'none))
  (define (w idx) (mk idx '() (list NZ)))            ; cmp / adds: 只写
  (define (rw idx) (mk idx (list NZ) (list NZ)))     ; adcs: 读且写
  (define (r idx) (mk idx (list NZ) (list a)))       ; cset: 只读
  (define (edge? nodes i j)
    (define-values (succs preds) (build-region-dag nodes))
    (and (member j (vector-ref succs i)) #t))
  ;; `.call; cmp; cset`: clobber 不得推后到其后的真写者之后
  (define ccs (vector (call 0) (w 1) (r 2)))
  (check-true (edge? ccs 0 1) ".call -> 后随 cmp")
  (check-equal? (list-schedule-region ccs sched-cfg) '(0 1 2) ".call; cmp; cset 保持原序")
  ;; 区段末尾 (后随 nop 再 b.eq): 不靠 live-out 特判
  (check-true (edge? (vector (mk 0 '() (list b) 3) (call 1) (w 2)) 1 2) ".call -> 区段末 cmp")
  ;; clobber 不插进 adds 与 adcs 之间: 链尾是 adcs (进位不再读) 也一样
  (check-true (edge? (vector (w 0) (rw 1) (call 2)) 1 2) "adcs -> 后随 .call")
  ;; 链: adcs -> cmp -> .call, cset -> cmp -> .call
  (let ([n (vector (w 0) (rw 1) (w 2) (call 3))])
    (check-true (and (edge? n 1 2) (edge? n 2 3)) "adcs -> cmp -> 后随 .call"))
  (let ([n (vector (w 0) (r 1) (w 2) (call 3))])
    (check-true (and (edge? n 1 2) (edge? n 2 3)) "cset -> cmp -> 后随 .call"))
  ;; .call 之后的读者读的是被调方留下的标志; 此前的写者排在 .call 之前
  (let ([n (vector (w 0) (call 1) (r 2))])
    (check-true (and (edge? n 0 1) (edge? n 1 2)) "cmp -> .call -> cset")
    (check-equal? (list-schedule-region n sched-cfg) '(0 1 2) "adds; .call; cset 保持原序"))
  ;; 被调方把进入时的标志当输入: 置标志的指令不得排到 .call 之后
  (check-true (edge? (vector (w 0) (call 1)) 0 1) "cmp -> 后随 .call")
  ;; 两个 .call 之间保持原序 (后一个读前一个留下的标志)
  (check-true (edge? (vector (call 0) (call 1)) 0 1) ".call -> .call"))

;; ------------------------------------------------------------
;; U-ALIAS: 别名判定按访问的字节区间; mul vl 偏移只与同单位的比较
;; ------------------------------------------------------------
(let ()
  (define st (let-values ([(n s) (parse-gnu-line/state ".asmp.function f export" 't 1 (make-gnu-state))]) s))
  (define (line->ins text)
    (define-values (items _s) (parse-gnu-line/state text 't 2 st))
    (findf ast-ins? items))
  (define (nodes-of lines)
    (for/vector ([t (in-list lines)] [i (in-naturals)])
      (define s (line->ins t))
      (define ud (stmt-use-def s (hash)))
      (sched-node i s (car ud) (cdr ud) (stmt-latency s) (ins-memory-class s) (ins-memory-order s))))
  (define (edge-of? . lines)
    (define-values (succs preds) (build-region-dag (nodes-of lines)))
    (and (member 1 (vector-ref succs 0)) #t))
  ;; 修复前: 同基址偏移相距 >= 16 即不别名, 不看宽度; mul vl 的偏移当字节;
  ;; 向量基址 (gather/scatter) 当标量基址
  (check-true (edge-of? "stp q0, q1, [x0, #0]" "ldr q2, [x0, #16]") "stp q (32 字节) / ldr q #16")
  (check-true (edge-of? "stp q0, q1, [x0, #32]" "ldr x1, [x0, #56]") "stp q #32 / ldr x #56")
  (check-true (edge-of? "str z0, [x0, #0, mul vl]" "ldr q2, [x0, #16]") "str z mul vl / ldr q #16")
  (check-true (edge-of? "str p0, [x0, #128, mul vl]" "ldr z1, [x0, #16, mul vl]")
              "str p #128 (VL/8 一单位) / ldr z #16")
  (check-true (edge-of? "st1d {z0.d}, p0, [z1.d, #8]" "ld1d {z2.d}, p0/z, [z1.d, #248]")
              "基址为向量 (gather/scatter) 不判")
  ;; 其余按区间相交 (修复前因无偏移或相距 < 16 已有边)
  (check-true (edge-of? "stp x1, x2, [x0, #16]" "ldr x3, [x0, #24]") "stp x / ldr x #24")
  (check-true (edge-of? "st1 {v0.16b-v3.16b}, [x0]" "ldr x1, [x0, #56]") "st1 64 字节 / ldr #56")
  (check-true (edge-of? "st64b x2, [x0]" "ldr x1, [x0, #56]") "st64b / ldr #56")
  (check-true (edge-of? "str w1, [x0, #4]" "ldr x2, [x0]") "str w #4 / ldr x #0")
  (check-true (edge-of? "st1b {z0.h}, p0, [x0, #1, mul vl]" "ldr z1, [x0, #1, mul vl]")
              "st1b {z.h} (半个 VL 一单位) / ldr z")
  (check-true (edge-of? "st1d {z0.d}, p0, [x0, #1, mul vl]" "ld1d {z1.d}, p0/z, [x0, #1, mul vl]")
              "st1d / ld1d 同一单位同偏移")
  (check-true (edge-of? "st1d {z0.d, z1.d}, pn8, [x0, #2, mul vl]" "ld1d {z2.d}, p0/z, [x0, #3, mul vl]")
              "两个向量的 st1d 盖住 #3")
  ;; 证明了不相交的仍无边
  (check-false (edge-of? "str x1, [x0, #8]" "ldr x2, [x0, #16]") "str x #8 / ldr x #16")
  (check-false (edge-of? "stp q0, q1, [x0]" "ldr q2, [x0, #32]") "stp q / ldr q #32")
  (check-false (edge-of? "str z0, [x0]" "ldr z1, [x0, #1, mul vl]") "str z / ldr z #1 mul vl")
  (check-false (edge-of? "st1d {z0.d}, p0, [x0, #1, mul vl]" "ld1d {z1.d}, p0/z, [x0, #2, mul vl]")
               "st1d #1 / ld1d #2 mul vl"))

;; ------------------------------------------------------------
;; U-NONTRANS: load 依赖此前每个可能别名的 store ("可能别名"不传递)
;; ------------------------------------------------------------
(let ()
  (define st (let-values ([(n s) (parse-gnu-line/state ".asmp.function f export" 't 1 (make-gnu-state))]) s))
  (define (line->ins text)
    (define-values (items _s) (parse-gnu-line/state text 't 2 st))
    (findf ast-ins? items))
  (define (nodes-of lines)
    (for/vector ([t (in-list lines)] [i (in-naturals)])
      (define s (line->ins t))
      (define ud (stmt-use-def s (hash)))
      (sched-node i s (car ud) (cdr ud) (stmt-latency s) (ins-memory-class s) (ins-memory-order s))))
  ;; str [x0]、str [x0, #32] 互不别名, 都可能与 ldr [x1] 别名: 修复前只有最近的 str -> ldr
  (define-values (succs preds)
    (build-region-dag (nodes-of '("str x3, [x0]" "str x4, [x0, #32]" "ldr x5, [x1]"))))
  (check-true (and (member 2 (vector-ref succs 1)) #t) "str [x0, #32] -> ldr [x1]")
  (check-true (and (member 2 (vector-ref succs 0)) #t) "str [x0] -> ldr [x1] (隔着一个 store)"))

;; ------------------------------------------------------------
;; U-CORR: 可能同址的两个 load 保持原序 (读-读一致性; relaxed 原子读依赖它)
;; ------------------------------------------------------------
(let ()
  (define st (let-values ([(n s) (parse-gnu-line/state ".asmp.function f export" 't 1 (make-gnu-state))]) s))
  (define (line->ins text)
    (define-values (items _s) (parse-gnu-line/state text 't 2 st))
    (findf ast-ins? items))
  (define (nodes-of lines)
    (for/vector ([t (in-list lines)] [i (in-naturals)])
      (define s (line->ins t))
      (define ud (stmt-use-def s (hash)))
      (sched-node i s (car ud) (cdr ud) (stmt-latency s) (ins-memory-class s) (ins-memory-order s))))
  (define (edge-of? . lines)
    (define-values (succs preds) (build-region-dag (nodes-of lines)))
    (and (member 1 (vector-ref succs 0)) #t))
  (check-true (edge-of? "ldr x5, [x0]" "ldr x6, [x0]") "同址 ldr / ldr")
  (check-true (edge-of? "ldr w5, [x0, #4]" "ldr x6, [x0]") "相交的 ldr w / ldr x")
  (check-true (edge-of? "ldr x5, [x0, x1]" "ldr x6, [x2]") "地址未知的 ldr / ldr")
  (check-true (edge-of? "ldr x5, [x0]" "ldr x6, [x1]") "异基址 ldr / ldr (可能同址)")
  (check-true (edge-of? "ld1 {v0.4s}, [x0]" "ldr q1, [x0]") "ld1 / ldr q 同址")
  (check-false (edge-of? "ldr x5, [x0]" "ldr x6, [x0, #8]") "同基址不相交 ldr / ldr")
  ;; 端到端: 修复前第二个 ldr (关键路径更长) 被提到第一个之前
  (define lines '("ldr x5, [x0]" "ldr x6, [x0]" "mul x6, x6, x6" "mul x6, x6, x6" "sub x0, x6, x5"))
  (define order (list-schedule-region (nodes-of lines) sched-cfg))
  (check-true (< (index-of order 0) (index-of order 1)) "调度后两个同址 ldr 保持原序"))

;; ------------------------------------------------------------
;; U-PURE: .call 的纯度看 .inline 的目标、跳出函数的分支与不认识的 directive
;; ------------------------------------------------------------
(let ()
  (define src #<<ASM
.function st_helper (in: x.p, x.v)
entry:
  str x.v, [x.p]
  .return
.end

.function via_inline (in: x.p, x.v)
entry:
  .inline st_helper (x.p=x.p, x.v=x.v)
  ret
.end

.function sq (inout: x.v)
entry:
  mul x.v, x.v, x.v
  ret
.end

.function sq_loop (inout: x.v, in: x.n)
entry:
  mul x.v, x.v, x.v
  subs x.n, x.n, #1
  b.ne entry
  ret
.end

.function via_inline_pure (inout: x.v)
entry:
  .inline sq (x.v=x.v)
  ret
.end

.function tail_b (in: x.p, x.v)
entry:
  b st_helper
.end

.function tail_cbz (in: x.p, x.v)
entry:
  cbz x.v, st_helper
  ret
.end

.function tail_br (in: x.p)
entry:
  br x.p
.end

ASM
    )
  (define items
    (for/list ([r (in-list (parse-results-items (parse-string src #:source 'pure-test #:syntax 'gnu)))]
               #:when (parse-result-ok? r))
      (parse-result-instruction r)))
  (define pure (compute-pure-callees (control-flow-graph-functions (build-cfg items))))
  (for ([c (list '(st_helper #f) '(via_inline #f) '(sq #t) '(sq_loop #t) '(via_inline_pure #t)
                 '(tail_b #f) '(tail_cbz #f) '(tail_br #f))])
    (check-equal? (hash-ref pure (car c) 'missing) (cadr c) (format "~a 纯?" (car c))))
  ;; 修复前 via_inline 算纯: 其 .call 不带内存类别, 后随的 ldr 可提到 bl 之前
  (define call (ast-directive 'call 'via_inline (hash) no-srcloc))
  (define ld (let-values ([(n s) (parse-gnu-line/state ".asmp.function f export" 't 1 (make-gnu-state))])
               (let-values ([(items _s) (parse-gnu-line/state "ldr x2, [x0]" 't 2 s)])
                 (findf ast-ins? items))))
  (define nodes (vector (sched-node 0 call '() '() 12 (stmt-mem-class call pure) 'none)
                        (sched-node 1 ld '() '() 4 (ins-memory-class ld) 'none)))
  (define-values (succs preds) (build-region-dag nodes))
  (check-true (and (member 1 (vector-ref succs 0)) #t) ".call via_inline -> 后随 ldr"))

;; ------------------------------------------------------------
;; U-FFR: SVE 首错寄存器 FFR 按编码读写: setffr/wrffr 写, rdffr/rdffrs 读,
;; 首错/不错加载 (ldff1*/ldnf1*) 读且写
;; ------------------------------------------------------------
(let ()
  (define st (let-values ([(n s) (parse-gnu-line/state ".asmp.function f export" 't 1 (make-gnu-state))]) s))
  (define (line->ins text)
    (define-values (items _s) (parse-gnu-line/state text 't 2 st))
    (findf ast-ins? items))
  (define (nodes-of lines)
    (for/vector ([t (in-list lines)] [i (in-naturals)])
      (define s (line->ins t))
      (define ud (stmt-use-def s (hash)))
      (sched-node i s (car ud) (cdr ud) (stmt-latency s) (ins-memory-class s) (ins-memory-order s))))
  (define FF (reg-id 'ffr 0 'ffr #f))
  ;; (读 写)
  (define (ffr t)
    (define ud (stmt-use-def (line->ins t) (hash)))
    (list (and (member FF (car ud)) #t) (and (member FF (cdr ud)) #t)))
  (for ([c (list '("setffr" (#f #t)) '("wrffr p1.b" (#f #t))
                 '("rdffr p1.b" (#t #f)) '("rdffr p1.b, p0/z" (#t #f)) '("rdffrs p1.b, p0/z" (#t #f))
                 '("ldff1b {z0.b}, p0/z, [x0]" (#t #t)) '("ldff1d {z0.d}, p0/z, [x0, z1.d]" (#t #t))
                 '("ldnf1w {z0.s}, p0/z, [x0]" (#t #t))
                 '("ld1b {z0.b}, p0/z, [x0]" (#f #f)) '("ld1d {z0.d}, p0/z, [x0, z1.d]" (#f #f))
                 '("ptrue p1.b" (#f #f)))])
    (check-equal? (ffr (car c)) (cadr c) (car c)))
  (define (edge-of? . lines)
    (define-values (succs preds) (build-region-dag (nodes-of lines)))
    (and (member 1 (vector-ref succs 0)) #t))
  (check-true (edge-of? "setffr" "rdffr p1.b") "setffr -> rdffr")
  (check-true (edge-of? "ldff1b {z0.b}, p0/z, [x0]" "rdffr p1.b") "ldff1b -> rdffr")
  (check-true (edge-of? "setffr" "ldff1b {z0.b}, p0/z, [x0]") "setffr -> ldff1b")
  (check-true (edge-of? "rdffr p1.b" "wrffr p2.b") "rdffr -> wrffr (WAR)")
  ;; 端到端 (review-r2/ffr.asm): 修复前 rdffr 被提到 setffr 与 ldff1b 之前
  (define lines '("setffr" "mul x0, x0, x0" "mul x0, x0, x0" "mul x0, x0, x0"
                  "ldff1b {z0.b}, p0/z, [x0]" "rdffr p1.b" "str p1, [x1]"))
  (define order (list-schedule-region (nodes-of lines) sched-cfg))
  (check-true (< (index-of order 0) (index-of order 4) (index-of order 5))
              "调度后 setffr、ldff1b、rdffr 保持原序"))

;; ------------------------------------------------------------
;; U-ADJ: movprfx 与其后指令、MOPS 的序言/主体/尾声各合成一个节点, 调度后仍紧邻
;; ------------------------------------------------------------
(let ()
  (define st (let-values ([(n s) (parse-gnu-line/state ".asmp.function f export" 't 1 (make-gnu-state))]) s))
  (define (line->ins text)
    (define-values (items _s) (parse-gnu-line/state text 't 2 st))
    (findf ast-ins? items))
  ;; 节点划分
  (define (node-sizes lines)
    (for/list ([nd (in-vector (region-nodes (list->vector (map line->ins lines)) (hash) (hash)))])
      (define s (sched-node-stmt nd))
      (if (pair? s) (length s) 1)))
  (check-equal? (node-sizes '("movprfx z0, z1" "fmla z0.s, p0/m, z2.s, z3.s" "add x6, x6, #1"))
                '(2 1) "movprfx + fmla 一个节点")
  (check-equal? (node-sizes '("cpyfp [x0]!, [x1]!, x2!" "cpyfm [x0]!, [x1]!, x2!" "cpyfe [x0]!, [x1]!, x2!"
                              "add x6, x6, #1"))
                '(3 1) "cpyfp/cpyfm/cpyfe 一个节点, 尾声之后不并")
  (check-equal? (node-sizes '("mov z0.d, z1.d" "fmla z0.s, p0/m, z2.s, z3.s")) '(1 1) "mov 不是前缀")
  (define g (vector-ref (region-nodes (list->vector (map line->ins '("setp [x0]!, x1!, x2" "setm [x0]!, x1!, x2"
                                                                     "sete [x0]!, x1!, x2")))
                                      (hash) (hash))
                        0))
  (check-equal? (sched-node-mem g) 'store "setp/setm/sete 节点为 store")
  (check-true (and (member (reg-id 'gpr 64 0 #f) (sched-node-defs g)) #t) "组节点的 defs 是成员的并集")

  ;; 端到端: 前后各一条独立的 add 链, 修复前 (review-r2/adj.asm) 链上的 add 被排进组内
  (define (scheduled-mnemonics lines)
    (define src (string-append ".function adj export ()\nentry:\n"
                               (string-append* (for/list ([l (in-list lines)]) (string-append "  " l "\n")))
                               "  ret\n.end\n"))
    (define items
      (for/list ([r (in-list (parse-results-items (parse-string src #:source 'adj-test #:syntax 'gnu)))]
                 #:when (parse-result-ok? r))
        (parse-result-instruction r)))
    (define fn (schedule-function (cfg-get-function-by-name (build-cfg items) 'adj) (hash)))
    (define out '())
    (fn-for-each-block fn (lambda (b) (for ([s (in-pvector (basic-block-instructions b))] #:when (ast-ins? s))
                                        (set! out (cons (ast-ins-mnemonic s) out)))))
    (reverse out))
  (define (adjacent? out group)
    (define ms (for/list ([l (in-list group)]) (string->symbol (car (string-split l)))))
    (define i (index-of out (car ms)))
    (and i (equal? (take (drop out i) (min (length ms) (- (length out) i))) ms)))
  (define (chain r n) (for/list ([_ (in-range n)]) (format "add ~a, ~a, #1" r r)))
  (define groups
    (list '("movprfx z0, z1" "fmla z0.s, p0/m, z2.s, z3.s")
          '("movprfx z0.s, p0/m, z1.s" "add z0.s, p0/m, z0.s, z2.s")
          '("cpyfp [x0]!, [x1]!, x2!" "cpyfm [x0]!, [x1]!, x2!" "cpyfe [x0]!, [x1]!, x2!")
          '("cpyp [x0]!, [x1]!, x2!" "cpym [x0]!, [x1]!, x2!" "cpye [x0]!, [x1]!, x2!")
          '("setp [x0]!, x1!, x2" "setm [x0]!, x1!, x2" "sete [x0]!, x1!, x2")
          '("setgp [x0]!, x1!, x2" "setgm [x0]!, x1!, x2" "setge [x0]!, x1!, x2")
          '("setgop [x0]!, x1!" "setgom [x0]!, x1!" "setgoe [x0]!, x1!")))
  ;; 组在两条链之间, 或在两条链之前
  (for* ([grp (in-list groups)]
         [lines (in-list (list (append (chain "x6" 5) grp (chain "x7" 6))
                               (append grp (chain "x6" 5) (chain "x7" 6))))])
    (define out (scheduled-mnemonics lines))
    (check-true (adjacent? out grp) (format "~a 调度后紧邻: ~a" (car grp) out)))
  ;; 两对互不相关的 movprfx (修复前两条 movprfx 同一周期发射, 排在一起)
  (define pair2 '("movprfx z4, z5" "fmla z4.s, p0/m, z6.s, z7.s"))
  (define out2 (scheduled-mnemonics (append (list-ref groups 0) pair2)))
  (check-equal? out2 '(movprfx fmla movprfx fmla ret) "两对 movprfx 各自紧邻")
  ;; review-r2/adj.asm 原样
  (define adj (append (list-ref groups 0) (chain "x6" 5) (list-ref groups 2) (chain "x7" 6)))
  (define out (scheduled-mnemonics adj))
  (check-true (and (adjacent? out (list-ref groups 0)) (adjacent? out (list-ref groups 2))) (format "adj.asm: ~a" out)))

;; ------------------------------------------------------------
;; U-MOPS-NZCV: MOPS 序言写 NZCV (算法选项), 主体与尾声读 NZCV
;; ------------------------------------------------------------
(let ()
  (define st (let-values ([(n s) (parse-gnu-line/state ".asmp.function f export" 't 1 (make-gnu-state))]) s))
  (define (line->ins text)
    (define-values (items _s) (parse-gnu-line/state text 't 2 st))
    (findf ast-ins? items))
  (define NZ (reg-id 'nzcv 0 'nzcv #f))
  ;; (读 写)
  (define (flags t)
    (define ud (stmt-use-def (line->ins t) (hash)))
    (list (and (member NZ (car ud)) #t) (and (member NZ (cdr ud)) #t)))
  (for ([c (list '("cpyfp [x0]!, [x1]!, x2!" (#f #t)) '("cpyfm [x0]!, [x1]!, x2!" (#t #f))
                 '("cpyfe [x0]!, [x1]!, x2!" (#t #f)) '("cpypwt [x0]!, [x1]!, x2!" (#f #t))
                 '("setp [x0]!, x1!, x2" (#f #t)) '("setm [x0]!, x1!, x2" (#t #f))
                 '("sete [x0]!, x1!, x2" (#t #f)) '("setgop [x0]!, x1!" (#f #t))
                 '("setgoe [x0]!, x1!" (#t #f)))])
    (check-equal? (flags (car c)) (cadr c) (car c)))
  ;; 端到端: 修复前组节点不碰 NZCV, cset 可被排到组后、cmp 可被排到组前
  (define (scheduled-mnemonics lines)
    (define src (string-append ".function mf export ()\nentry:\n"
                               (string-append* (for/list ([l (in-list lines)]) (string-append "  " l "\n")))
                               "  b.eq done\ndone:\n  ret\n.end\n"))
    (define items
      (for/list ([r (in-list (parse-results-items (parse-string src #:source 'mops-test #:syntax 'gnu)))]
                 #:when (parse-result-ok? r))
        (parse-result-instruction r)))
    (define fn (schedule-function (cfg-get-function-by-name (build-cfg items) 'mf) (hash)))
    (define out '())
    (fn-for-each-block fn (lambda (b) (for ([s (in-pvector (basic-block-instructions b))] #:when (ast-ins? s))
                                        (set! out (cons (ast-ins-mnemonic s) out)))))
    (reverse out))
  (define mops '("cpyfp [x0]!, [x1]!, x2!" "cpyfm [x0]!, [x1]!, x2!" "cpyfe [x0]!, [x1]!, x2!"))
  (define (mul r n) (for/list ([_ (in-range n)]) (format "mul ~a, ~a, ~a" r r r)))
  (define o1 (scheduled-mnemonics (append '("cmp x3, #0" "cset x4, eq") (mul "x4" 4) mops)))
  (check-true (< (index-of o1 'cset) (index-of o1 'cpyfp)) (format "cset 在 cpyfp 之前: ~a" o1))
  (define o2 (scheduled-mnemonics (append (mul "x2" 3) mops '("cmp x3, #0"))))
  (check-true (> (index-of o2 'cmp) (index-of o2 'cpyfe)) (format "cmp 在 cpyfe 之后 (b.eq 读它): ~a" o2)))

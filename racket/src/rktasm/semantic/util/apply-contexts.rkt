#lang racket

;; ============================================================
;; semantic/util/apply-contexts.rkt - .context 替换 pass (M1 保守版)
;; ============================================================
;;
;; 消费解析阶段产出的扁平 item 列表, 完成三件事:
;;
;;   1. 收集所有 `.context NAME field=reg ...` 声明成 registry
;;      (NAME -> {field -> phys-reg})。
;;   2. 对每个 import 了上下文的 `.function`(attrs 'contexts 非空), 把函数体
;;      指令里 id 为已声明字段的**虚拟寄存器** (kind=x/w) 替换成对应物理寄存器,
;;      保持 w/x 视图 (w.acc0 且 acc0=x14 -> w14)。未声明字段保持虚拟。
;;   3. 一致性/冲突校验 (消除"隐式 ABI 静默失效"):
;;      (a) 同一字段名在多个 import 的上下文里映射到不同物理寄存器 -> 报错;
;;      (b) 两个不同字段映射到同一物理寄存器 (字段别名) -> 报错;
;;          函数体里**手写的物理寄存器**与某上下文字段占用同一物理寄存器 -> 报错;
;;      (c) import 了未声明的上下文名 -> 报错。
;;
;; 该 pass 在 parse 之后、CFG/regalloc 之前运行 (cli/as.rkt)。它把 'context
;; directive 从 item 流剥离, 使 CFG/emit 永不见到。
;;
;; 设计动机与语义见 docs/context-register-sets-design.md (里程碑 M1)。
;;
;; import 了上下文的 .function 的属性里另记 'context-regs: 它的字段占用的 GPR 编号 (升序)。
;; 字段换成物理寄存器之后, 后面的阶段分不出哪些物理寄存器是字段; 调用与返回处对字段的
;; 隐式读 (assembler/util/stages.rkt, docs/abi-contract.md §6) 靠这一项。
;; 另记 'context-fields: ((编号 . 字段名) ...), 报错时说出字段名用。
;; 文件里声明了上下文字段时, 每个 .function (不论 import 与否) 另记 'file-context-regs: 全部
;; 上下文的字段占用的 GPR 编号 (升序)。没有 import 上下文的函数按物理名字写字段寄存器时
;; (族内的 .asmp.function), 它读写的字段按这一项算 (stages.rkt; 复审 r14 R9)。
;;
;; 函数之间的字段检查 (pipeline/util/regalloc/context-flow.rkt) 用的三项:
;;   'context-owners       ((编号 . 上下文名) ...), import 了上下文的函数;
;;   'library-saved        它的字段里 callee-saved 且来自 scope=library 上下文的编号;
;;   'file-library-saved   文件里全部上下文的这种编号, 每个函数都有。
;;
;; 字段名的替换除了指令的操作数, 还有 .call / .inline 绑定的实参与 .save / .restore 的
;; 寄存器表 (复审 r15 B2: 原先只换指令, 绑定里的字段名仍是虚拟寄存器, 结果不进字段)。
;; 函数自己签名的形参 (in: / out: / inout:) 与它 import 的上下文的字段同名时报错: 形参是
;; 虚拟寄存器 (入口、返回处与参数槽之间搬移), 字段是固定的物理寄存器, 同一个名字指不了两者。

(require "../../parser/util/ast.rkt"
         racket/match)

(provide apply-contexts)

;; ------------------------------------------------------------
;; 工具
;; ------------------------------------------------------------

;; 物理寄存器按寄存器堆比较 (register-kind-file): x/w 同一个, b/h/s/d/q/v/z 同一个 (v8 是 z8 的
;; 低 128 位), p/pn 同一个 (评审 2 S-7: 原先 z 单列为 'sve-z, 字段 v8 与 z8、手写 z8 与字段 v8
;; 不报占用冲突)

(define (loc->string loc)
  (match loc
    [(srcloc src line _ _ _)
     (define src-str
       (cond
         [(not src) "<unknown>"]
         [(path? src) (path->string src)]
         [(symbol? src) (symbol->string src)]
         [else (format "~a" src)]))
     (if line (format "~a:~a" src-str line) src-str)]
    [_ "<unknown>"]))

;; ------------------------------------------------------------
;; registry: 收集 .context 声明
;; ------------------------------------------------------------

;; 返回 (values registry scope-registry errors)
;;   registry       : hash[NAME -> hash[field -> phys-ast-reg]]
;;   scope-registry : hash[NAME -> scope-symbol]  (library|process|signal)
(define (collect-contexts items)
  (for/fold ([registry (hash)]
             [scope-registry (hash)]
             [errors '()]
             #:result (values registry scope-registry (reverse errors)))
            ([item (in-list items)]
             #:when (and (ast-directive? item)
                         (eq? (ast-directive-kind item) 'context)))
    (define name (ast-directive-name item))
    ;; args = (list scope field-map-assoc); scope ∈ {library,process,signal}
    (define parts (ast-directive-args item))
    (define scope (if (pair? parts) (first parts) 'library))
    (define fields (if (and (pair? parts) (pair? (cdr parts))) (second parts) '()))
    (define loc-str (loc->string (ast-directive-loc item)))
    (cond
      [(hash-has-key? registry name)
       (values registry scope-registry
               (cons (format "~a: 上下文 '~a' 重复声明" loc-str name) errors))]
      [else
       ;; 字段表 + 字段级校验 (字段重名 / 两字段共享同一物理寄存器)
       (define-values (field-map local-errs)
         (for/fold ([fm (hash)] [errs '()])
                   ([kv (in-list fields)])
           (define field (car kv))
           (define reg (cdr kv))
           (cond
             [(hash-has-key? fm field)
              (values fm (cons (format "~a: 上下文 '~a' 字段 '~a' 重复声明"
                                       loc-str name field) errs))]
             ;; 替换、隐式读写与各项检查都只有通用寄存器 (docs/abi-contract.md 第 6 节): 原先接受
             ;; f=d5 而函数体里的 d.f 仍是各函数自己的虚拟寄存器, 值没有传过去
             [(not (gpr-kind? (ast-reg-kind reg)))
              (values fm (cons (format "~a: 上下文 '~a' 字段 '~a' 绑到 ~a: 上下文字段只支持通用寄存器 (x、w)。浮点、向量、谓词的值用函数签名 (in:/out:) 或经内存传"
                                       loc-str name field (ast->string reg)) errs))]
             [else
              ;; 别名检测: 该物理寄存器是否已被本上下文另一字段占用
              (define key (cons (register-kind-file (ast-reg-kind reg))
                                (ast-reg-id reg)))
              (define clash
                (for/first ([(f r) (in-hash fm)]
                            #:when (equal? key
                                           (cons (register-kind-file (ast-reg-kind r))
                                                 (ast-reg-id r))))
                  f))
              (if clash
                  (values fm
                          (cons (format "~a: 上下文 '~a' 字段 '~a' 与 '~a' 映射到同一物理寄存器"
                                        loc-str name field clash) errs))
                  (values (hash-set fm field reg) errs))])))
       (values (hash-set registry name field-map)
               (hash-set scope-registry name scope)
               (append (reverse local-errs) errors))])))

;; ------------------------------------------------------------
;; 为一个函数构造有效字段表 (union 其 import 的上下文)
;; ------------------------------------------------------------

;; 返回 (values field-map errors)
;;   field-map : hash[field -> phys-ast-reg]
(define (build-function-field-map context-names registry fn-name loc-str)
  (for/fold ([field-map (hash)]
             [errors '()]
             #:result (values field-map (reverse errors)))
            ([ctx-name (in-list context-names)])
    (cond
      [(not (hash-has-key? registry ctx-name))
       (values field-map
               (cons (format "~a: 函数 '~a' import 了未声明的上下文 '~a'"
                             loc-str fn-name ctx-name) errors))]
      [else
       (define ctx (hash-ref registry ctx-name))
       (for/fold ([fm field-map] [errs errors] #:result (values fm errs))
                 ([(field reg) (in-hash ctx)])
         (cond
           [(and (hash-has-key? fm field)
                 (not (same-phys-reg? (hash-ref fm field) reg)))
            (values fm
                    (cons (format "~a: 函数 '~a' 的字段 '~a' 在多个上下文里映射冲突"
                                  loc-str fn-name field) errs))]
           [(for/first ([(f r) (in-hash fm)] #:when (and (not (eq? f field)) (same-phys-reg? r reg))) f)
            => (lambda (other)
                 (values fm
                         (cons (format "~a: 函数 '~a' import 的上下文里, 字段 '~a' 与 '~a' 是同一个物理寄存器 ~a"
                                       loc-str fn-name field other (ast->string reg)) errs)))]
           [else (values (hash-set fm field reg) errs)]))])))

(define (same-phys-reg? a b)
  (and (equal? (register-kind-file (ast-reg-kind a)) (register-kind-file (ast-reg-kind b)))
       (equal? (ast-reg-id a) (ast-reg-id b))))

;; ------------------------------------------------------------
;; 操作数替换
;; ------------------------------------------------------------

;; 若 r 是 id 为已声明字段的虚拟寄存器 (kind=x/w) -> 换成物理寄存器,
;; 保持引用视图 (kind) 与其它修饰 (element/index 等), 只替换 id 数字。
(define (subst-reg r field-map)
  (match r
    [(ast-reg kind id _ _ _ _ _)
     (if (and (symbol? id)
              (gpr-kind? kind)
              (hash-has-key? field-map id))
         (struct-copy ast-reg r [id (ast-reg-id (hash-ref field-map id))])
         r)]
    [_ r]))

(define (subst-operand op field-map)
  (match op
    [(? ast-reg?) (subst-reg op field-map)]
    [(ast-mem base offset index-mode shift extend loc)
     (ast-mem (subst-reg base field-map)
              (if (ast-reg? offset) (subst-reg offset field-map) offset)
              index-mode shift extend loc)]
    [(ast-reglist regs loc)
     (ast-reglist (for/list ([g (in-list regs)]) (subst-operand g field-map)) loc)]
    [_ op]))

;; .call / .inline 的绑定表 ((形参 实参) ...): 实参里的字段名换成物理寄存器。形参是被调方
;; 签名里的名字, 不换
(define (subst-bindings bindings field-map)
  (for/list ([b (in-list bindings)])
    (match b
      [(list formal (? ast-reg? actual)) (list formal (subst-reg actual field-map))]
      [_ b])))

;; .call 的参数: 绑定表, 或带选项的 hash ('bindings 一项是绑定表)
(define (subst-call-args args field-map)
  (cond
    [(hash? args) (hash-set args 'bindings (subst-bindings (hash-ref args 'bindings '()) field-map))]
    [(list? args) (subst-bindings args field-map)]
    [else args]))

(define (bindings-actuals args)
  (for/list ([b (in-list (cond [(hash? args) (hash-ref args 'bindings '())] [(list? args) args] [else '()]))]
             #:when (and (pair? b) (pair? (cdr b)) (ast-reg? (cadr b))))
    (cadr b)))

;; .save / .restore 的参数 (寄存器表或 'all, 大小): 表里的字段名换成物理寄存器
(define (subst-save-args args field-map)
  (match args
    [(cons (? list? regs) more)
     (cons (for/list ([r (in-list regs)]) (if (ast-reg? r) (subst-reg r field-map) r)) more)]
    [_ args]))

;; 遍历指令操作数, 收集**手写物理寄存器** (id 为数字) 的 (class . id) 集合。
;; 用于检测手写物理寄存器与上下文字段的占用冲突。
(define (collect-phys-regs-in-operand op acc)
  (match op
    [(ast-reg kind id _ _ _ _ _)
     (if (number? id)
         (set-add acc (cons (register-kind-file kind) id))
         acc)]
    [(ast-mem base offset _ _ _ _)
     (define a1 (collect-phys-regs-in-operand base acc))
     (if (ast-reg? offset) (collect-phys-regs-in-operand offset a1) a1)]
    [(ast-reglist regs _)
     (for/fold ([a acc]) ([g (in-list regs)]) (collect-phys-regs-in-operand g a))]
    [(ast-form pieces _)
     (for/fold ([a acc]) ([g (in-list pieces)] #:when (ast-reg? g)) (collect-phys-regs-in-operand g a))]
    [_ acc]))

;; 上下文字段占用的 (class . id) 集合
(define (field-map->phys-set field-map)
  (for/set ([(field reg) (in-hash field-map)])
    (cons (register-kind-file (ast-reg-kind reg)) (ast-reg-id reg))))

;; ------------------------------------------------------------
;; L1 (库层级): callee-saved 上下文字段的边界保存校验
;; ------------------------------------------------------------

;; 落在 AAPCS64 callee-saved GPR (x19-x28)、且来自 scope=library 上下文的字段。
;; 返回 hash[(class . id) -> field-name]。这些字段被 export 函数使用时必须保存
;; (.save all 或显式 .save), 否则静默违反 AAPCS64 —— L1 要在汇编期报错。
(define (callee-saved-lib-regmap ctx-names registry scope-registry)
  (for*/hash ([ctx-name (in-list ctx-names)]
              #:when (and (hash-has-key? registry ctx-name)
                          (eq? (hash-ref scope-registry ctx-name 'library) 'library))
              [(field reg) (in-hash (hash-ref registry ctx-name))]
              #:when (and (eq? (register-kind-file (ast-reg-kind reg)) 'gpr)
                          (number? (ast-reg-id reg))
                          (<= 19 (ast-reg-id reg) 28)))
    (values (cons 'gpr (ast-reg-id reg)) field)))

;; 从 .save/.load directive (kind 'save!/'load!) 提取覆盖集:
;;   'all             -> 覆盖所有用到的 callee-saved
;;   (setof (class.id)) -> 覆盖列出的物理寄存器
(define (save-directive-coverage item)
  (define args (ast-directive-args item))
  (define spec (and (pair? args) (car args)))
  (cond
    [(eq? spec 'all) 'all]
    [(list? spec)
     (for/set ([r (in-list spec)] #:when (ast-reg? r))
       (cons (register-kind-file (ast-reg-kind r)) (ast-reg-id r)))]
    [else (set)]))

;; 合并两个覆盖 ('all 吸收一切)
(define (merge-coverage a b)
  (cond [(or (eq? a 'all) (eq? b 'all)) 'all]
        [else (set-union a b)]))

;; ------------------------------------------------------------
;; 主入口
;; ------------------------------------------------------------

;; apply-contexts : (listof ast) -> (values (listof ast) (listof string))
;;   返回 (values 变换后的 items, 错误消息列表)。
;;   items 中的 'context directive 被剥离; import 上下文的函数体指令完成替换。
(define (apply-contexts items)
  (define-values (registry scope-registry reg-errors) (collect-contexts items))

  ;; 逐 item 走一遍, 跟踪当前函数的字段表; 替换函数体指令 + L1 校验。
  ;; active state (在 import 上下文的函数里):
  ;;   (list field-map phys-set fn-name loc-str cs-lib is-export used-box saved-box)
  ;;   cs-lib   : hash[(class.id) -> field]  callee-saved library 字段
  ;;   used-box : box[setof (class.id)]      实际用到的 cs-lib 寄存器
  ;;   saved-box: box['all | setof (class.id)]  .save 覆盖
  (define errors-box (box (reverse reg-errors)))
  ;; 文件里全部上下文的字段占用的 GPR 编号 (升序)
  (define file-context-regs
    (sort (remove-duplicates
           (for*/list ([(_name fm) (in-hash registry)]
                       [(_field reg) (in-hash fm)]
                       #:when (and (eq? (register-kind-file (ast-reg-kind reg)) 'gpr)
                                   (exact-integer? (ast-reg-id reg))))
             (ast-reg-id reg)))
          <))
  (define (library-saved names)
    (sort (map cdr (hash-keys (callee-saved-lib-regmap names registry scope-registry))) <))
  (define file-library-saved (library-saved (hash-keys registry)))
  (define (add-error! msg) (set-box! errors-box (cons msg (unbox errors-box))))

  ;; L1 校验: export 函数用了 callee-saved library 上下文字段却没保存 -> 报错
  (define (l1-check! active)
    (match-define (list _fm _ps fn-name loc-str cs-lib is-export used-box saved-box) active)
    (when is-export
      (define saved (unbox saved-box))
      (for ([u (in-set (unbox used-box))]
            #:unless (or (eq? saved 'all) (set-member? saved u)))
        (add-error!
         (format "~a: 上下文字段 '~a' 落在 callee-saved 寄存器 ~a, 但 export 函数 '~a' 未保存它 (需 .save all 或 .save ~a)"
                 loc-str (hash-ref cs-lib u) (phys->string u) fn-name (phys->string u))))))

  (define out
    (let loop ([items items]
               [active #f]
               [acc '()])
      (match items
        ['() (reverse acc)]
        [(cons item rest)
         (cond
           ;; 剥离 .context 声明
           [(and (ast-directive? item) (eq? (ast-directive-kind item) 'context))
            (loop rest active acc)]

           ;; 函数开始: 若 import 上下文, 建立字段表 + L1 状态
           [(and (ast-directive? item) (eq? (ast-directive-kind item) 'function))
            (define attrs (ast-directive-args item))
            (define ctx-names (and (hash? attrs) (hash-ref attrs 'contexts '())))
            (define is-export (and (hash? attrs) (hash-ref attrs 'export #f) #t))
            (define fn-name (ast-directive-name item))
            (define loc-str (loc->string (ast-directive-loc item)))
            (define next-active
              (cond
                [(or (not ctx-names) (null? ctx-names)) #f]
                [else
                 (define-values (field-map errs)
                   (build-function-field-map ctx-names registry fn-name loc-str))
                 (for ([e (in-list errs)]) (add-error! e))
                 (list field-map (field-map->phys-set field-map) fn-name loc-str
                       (callee-saved-lib-regmap ctx-names registry scope-registry)
                       is-export (box (set)) (box (set)))]))
            ;; 形参与字段同名 (复审 r15 B2: E1 的 out: x.r 与字段 r=x9, 函数体写的是 x9, 返回处
            ;; 搬的是没有定义的虚拟寄存器 r; E2 的 in: x.a 与字段 a=x1, 第一个参数没有被读)
            (when next-active
              (define field-map (car next-active))
              (for ([param (in-list (let ([ps (hash-ref attrs 'function-params '())]) (if (list? ps) ps '())))])
                (match param
                  [(list mode (? ast-reg? formal))
                   (define id (ast-reg-id formal))
                   (when (and (symbol? id) (hash-has-key? field-map id))
                     (define ctx
                       (for/first ([c (in-list ctx-names)]
                                   #:when (hash-has-key? (hash-ref registry c (hash)) id))
                         c))
                     (add-error!
                      (format "~a: 函数 '~a' 的形参 ~a (~a:) 与它 import 的上下文 '~a' 的字段 '~a' (~a) 同名; 形参是虚拟寄存器, 字段是固定的物理寄存器, 把形参或字段改名"
                              loc-str fn-name (ast->string formal) mode ctx id
                              (ast->string (hash-ref field-map id)))))]
                  [_ (void)])))
            (define item*
              (let* ([attrs1
                      (if next-active
                          (hash-set* attrs
                                     'context-regs
                                     (sort (for/list ([p (in-set (cadr next-active))]
                                                      #:when (and (eq? (car p) 'gpr) (exact-integer? (cdr p))))
                                             (cdr p))
                                           <)
                                     'context-fields
                                     (sort (for/list ([(field reg) (in-hash (car next-active))]
                                                      #:when (and (eq? (register-kind-file (ast-reg-kind reg)) 'gpr)
                                                                  (exact-integer? (ast-reg-id reg))))
                                             (cons (ast-reg-id reg) field))
                                           < #:key car)
                                     'context-owners
                                     (for*/list ([c (in-list ctx-names)]
                                                 [reg (in-list (hash-values (hash-ref registry c (hash))))])
                                       (cons (ast-reg-id reg) c))
                                     'library-saved (library-saved ctx-names))
                          attrs)]
                     [attrs2 (if (and (hash? attrs1) (pair? file-context-regs))
                                 (hash-set* attrs1 'file-context-regs file-context-regs
                                            'file-library-saved file-library-saved)
                                 attrs1)])
                (if (eq? attrs2 attrs) item (struct-copy ast-directive item [args attrs2]))))
            (loop rest next-active (cons item* acc))]

           ;; 函数结束: L1 校验后清空 active
           [(and (ast-directive? item) (eq? (ast-directive-kind item) 'end-function))
            (when active (l1-check! active))
            (loop rest #f (cons item acc))]

           ;; 函数体的 .save/.load directive: 表里的字段名换成物理寄存器, 累积覆盖集
           [(and active (ast-directive? item)
                 (memq (ast-directive-kind item) '(save! load!)))
            (match-define (list field-map _ps _fn _loc _cs _ex _used saved-box) active)
            (define item*
              (struct-copy ast-directive item
                           [args (subst-save-args (ast-directive-args item) field-map)]))
            (set-box! saved-box (merge-coverage (unbox saved-box)
                                                (save-directive-coverage item*)))
            (loop rest active (cons item* acc))]

           ;; .call / .inline: 绑定的实参里的字段名换成物理寄存器; 用到的 callee-saved 字段记进 L1
           [(and active (ast-directive? item)
                 (memq (ast-directive-kind item) '(call inline)))
            (match-define (list field-map _ps _fn _loc cs-lib _ex used-box _sv) active)
            (define args* (subst-call-args (ast-directive-args item) field-map))
            (for ([r (in-list (bindings-actuals args*))])
              (define p (cons (register-kind-file (ast-reg-kind r)) (ast-reg-id r)))
              (when (hash-has-key? cs-lib p)
                (set-box! used-box (set-add (unbox used-box) p))))
            (loop rest active (cons (struct-copy ast-directive item [args args*]) acc))]

           ;; 函数体指令: 替换 + 冲突检测 + L1 used 追踪
           [(and active (ast-ins? item))
            (match-define (list field-map phys-set fn-name loc-str cs-lib _ex used-box _sv) active)
            ;; (b) 手写物理寄存器与上下文字段占用冲突
            (define hand-phys (collect-phys-regs-in-operand-list
                               (ast-ins-operands item)))
            (for ([p (in-set hand-phys)] #:when (set-member? phys-set p))
              (add-error!
               (format "~a: 函数 '~a' 手写物理寄存器 ~a 与上下文字段占用同一物理寄存器"
                       (loc->string (ast-ins-loc item)) fn-name
                       (phys->string p))))
            (define new-ins
              (struct-copy ast-ins item
                           [operands (for/list ([op (in-list (ast-ins-operands item))])
                                       (subst-operand op field-map))]))
            ;; L1: 记录该指令用到的 callee-saved library 上下文寄存器
            (for ([p (in-set (collect-phys-regs-in-operand-list
                              (ast-ins-operands new-ins)))]
                  #:when (hash-has-key? cs-lib p))
              (set-box! used-box (set-add (unbox used-box) p)))
            (loop rest active (cons new-ins acc))]

           [else (loop rest active (cons item acc))])])))

  (values out (reverse (unbox errors-box))))

(define (collect-phys-regs-in-operand-list ops)
  (for/fold ([acc (set)]) ([op (in-list ops)])
    (collect-phys-regs-in-operand op acc)))

;; (寄存器堆 . 编号) -> x8 / v8 / p8 (ast.rkt register-file-prefix; 原先按旧的类名 vec、
;; sve-z、sve-p 分派, 改按寄存器堆之后 v8 打成 fpr8)
(define (phys->string p)
  (match-define (cons file id) p)
  (format "~a~a" (register-file-prefix file) id))

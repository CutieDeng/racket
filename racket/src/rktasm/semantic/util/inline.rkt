#lang racket

;; ============================================================
;; semantic/util/inline.rkt - (: inline foo) 展开
;; ============================================================
;;
;; 语义:
;;   (: inline callee) 在当前函数体内展开 callee 的函数体
;;   - callee 的 ret 会被改写为跳转到内联出口标签
;;   - callee 的局部标签会重命名，避免冲突
;;   - callee 的虚拟寄存器会重命名，避免与 caller 冲突

(require "../../parser/util/ast.rkt"
         "control-flow.rkt"
         "entry-labels.rkt"
         (only-in "use-def.rkt" extract-use-def use-def-flat-defs reg-ref-kind reg-ref-id)
         (only-in "frame-pointer.rkt" frame-record-push? frame-pointer-mov? frame-directive?)
         (only-in "branch-info.rkt" indirect-jump? call-instruction? return-instruction?
                  function-return? tail-call-target extract-branch-target target-info
                  target-info-value)
         "managed-reg-kinds.rkt"
         "call-bindings.rkt"
         "origin-loc.rkt"
         (only-in "symbol-refs.rkt" statement-symbol-refs)
         "../../pipeline/util/regalloc/abi.rkt"
         "../../pipeline/util/regalloc/abi-config.rkt"
         racket/intmap
         racket/pvector
         racket/set
         racket/string)

(provide expand-inline-items
         expand-inline-cfg
         cfg->items
         collect-function-attrs
         ;; 形参的物理槽 (regalloc 的 ABI 隐式读: ret 读 out 槽, 调用读 in 槽)
         function-param-slots
         param-slot-input
         param-slot-output)

;; 格式化 srcloc: file:line:col
(define (format-loc loc)
  (match loc
    [(srcloc src line col _ _)
     (define src-str
       (cond
         [(path? src) (path->string src)]
         [(symbol? src) (symbol->string src)]
         [src (~a src)]
         [else "<unknown>"]))
     (format "~a:~a:~a"
             src-str
             (or line 0)
             (or col 0))]
    [_ "<unknown>"]))

(define (raise-inline-error loc fmt . args)
  (error 'inline
         (format "~a: ~a"
                 (format-loc loc)
                 (apply format fmt args))))

(define (sanitize-symbol-name s)
  (regexp-replace* #rx"[^A-Za-z0-9_]" (symbol->string s) "_"))

;; 收集每个函数体（不含 function/end-function 自身）
(define (collect-function-bodies items)
  (define bodies (make-hash))
  (define in-fn? #f)
  (define fn-name #f)
  (define body-rev '())

  (for ([item (in-list items)])
    (match item
      [(ast-directive 'function name _ loc)
       (when in-fn?
         (raise-inline-error loc "发现嵌套 function 指令: ~a" name))
       (set! in-fn? #t)
       (set! fn-name name)
       (set! body-rev '())]
      [(ast-directive 'end-function _ _ loc)
       (unless in-fn?
         (raise-inline-error loc "发现多余的 end-function"))
       (hash-set! bodies fn-name (reverse body-rev))
       (set! in-fn? #f)
       (set! fn-name #f)
       (set! body-rev '())]
      [_
       (when in-fn?
         (set! body-rev (cons item body-rev)))]))

  (when in-fn?
    (raise-inline-error no-srcloc "函数 ~a 缺少 end-function" fn-name))

  bodies)

(define (collect-function-attrs items)
  (for/hash ([item (in-list items)]
             #:when (and (ast-directive? item)
                         (eq? (ast-directive-kind item) 'function)))
    (values (ast-directive-name item)
            (let ([args (ast-directive-args item)])
              (if (hash? args) args (hash))))))

(define (collect-local-label-map body rename-symbol)
  (for/hash ([item (in-list body)]
             #:when (and (ast-directive? item)
                         (eq? (ast-directive-kind item) 'label)
                         (symbol? (ast-directive-name item))))
    (define old (ast-directive-name item))
    (values old (rename-symbol old))))

;; 实参按形参的视图: 编号取实参的, 种类 (w/x、s/d/q/v/z、p/pn) 取形参的。两者须在同一寄存器堆
;; (validate-named-bindings 查)。原先只有 GPR 这样做, FPR 与谓词取实参的种类: s.o=d8 写出
;; fmov d8, s0, 汇编器不收
(define (adapt-bound-reg template actual)
  (struct-copy ast-reg template
               [id (ast-reg-id actual)]))

(define (inline-binding-map bindings)
  (for/hash ([binding (in-list bindings)])
    (match binding
      [(list (? ast-reg? formal) (? ast-reg? actual))
       (values (ast-reg-id formal) actual)]
      [_ (values #f #f)])))

(define (validate-inline-bindings target params bindings loc)
  (validate-named-bindings 'inline target params bindings loc))

(define (validate-named-bindings form target params bindings loc)
  (define param-keys
    (for/list ([param (in-list params)])
      (match param
        [(list _ (? ast-reg? reg)) (formal-key reg)]
        [_ (raise-inline-error loc "~a ~a 的参数签名非法: ~a" form target param)])))
  (define param-set (list->set param-keys))
  (define seen (mutable-set))
  (for ([binding (in-list bindings)])
    (match binding
      [(list (? ast-reg? formal) (? ast-reg? actual))
       (define key (formal-key formal))
       (unless (set-member? param-set key)
         (raise-inline-error loc "~a ~a 绑定了未声明参数: ~a"
                             form
                             target
                             (ast->string formal)))
       (when (set-member? seen key)
         (raise-inline-error loc "~a ~a 重复绑定参数: ~a"
                             form
                             target
                             (ast->string formal)))
       (unless (eq? (register-kind-file (ast-reg-kind formal))
                    (register-kind-file (ast-reg-kind actual)))
         (raise-inline-error loc "~a ~a 的形参 ~a 与实参 ~a 不是同一类寄存器 (通用、浮点/向量、谓词): 先用 fmov 一类指令搬到同类的寄存器再绑定"
                             form
                             target
                             (ast->string formal)
                             (ast->string actual)))
       (set-add! seen key)]
      [_ (raise-inline-error loc "~a ~a 绑定格式非法: ~a" form target binding)]))
  (for ([param (in-list params)]
        [key (in-list param-keys)])
    (unless (set-member? seen key)
      (match param
        [(list _ (? ast-reg? reg))
         (raise-inline-error loc "~a ~a 缺少参数绑定: ~a"
                             form
                             target
                             (ast->string reg))]))))

(define (resolve-managed-call-abi attrs loc)
  (define abi-name0
    (or (and (hash? attrs) (hash-ref attrs 'abi #f))
        (default-abi-name)))
  (define abi-name
    (cond
      [(eq? abi-name0 'auto) 'aapcs64]
      [else abi-name0]))
  (cond
    [abi-name
     (define abi
       (or (get-abi-by-name abi-name)
           (and (eq? abi-name 'aapcs64) arm64-abi)))
     (unless abi
       (raise-inline-error loc "managed call ABI is not defined: ~a" abi-name))
     abi]
    [else arm64-abi]))

(define (param-reg-class formal loc)
  (define kind (ast-reg-kind formal))
  (when (ast-reg-group-size formal)
    (raise-inline-error loc ".call parameter register groups are not supported yet: ~a"
                        (ast->string formal)))
  (when (ast-reg-index formal)
    (raise-inline-error loc ".call parameter lane/index views are not supported yet: ~a"
                        (ast->string formal)))
  (when (ast-reg-pred-mode formal)
    (raise-inline-error loc ".call parameter predicate modes are not supported yet: ~a"
                        (ast->string formal)))
  (cond
    [(gpr-kind? kind) 'gpr]
    [(or (fixed-fpr-kind? kind) (sve-fpr-kind? kind)) 'fpr]
    [(predicate-kind? kind) 'predicate]
    [else
     (raise-inline-error loc ".call parameter register class is not supported yet: ~a"
                         (ast->string formal))]))

(define (slot-regs-for-class abi class)
  (case class
    [(gpr) (abi-get-arg-regs abi 'gpr)]
    [(fpr) (abi-get-arg-regs abi 'fpr)]
    [(predicate) (abi-get-arg-regs abi 'predicate)]
    [else '()]))

(define (return-regs-for-class abi class)
  (case class
    [(gpr) (abi-get-return-regs abi 'gpr)]
    [(fpr) (abi-get-return-regs abi 'fpr)]
    [(predicate) (abi-get-return-regs abi 'predicate)]
    [else '()]))

(define (next-slot-index! counters class)
  (define current (hash-ref counters class 0))
  (hash-set! counters class (add1 current))
  current)

(define (slot-reg-for formal class phys-reg)
  (define kind (ast-reg-kind formal))
  (ast-reg kind
           phys-reg
           #f
           #f
           (ast-reg-element formal)
           #f
           (ast-reg-loc formal)))

(define (param-slot mode formal input-slot output-slot)
  (list mode formal input-slot output-slot))

(define (param-slot-mode slot) (first slot))
(define (param-slot-formal slot) (second slot))
(define (param-slot-input slot) (third slot))
(define (param-slot-output slot) (fourth slot))

(define (mode-needs-input? mode)
  (memq mode '(in inout)))

(define (mode-needs-output? mode)
  (memq mode '(out inout)))

(define (c-like-public-profile? attrs)
  (define export? (hash-ref attrs 'export #f))
  (define profile
    (or (hash-ref attrs 'public-abi-profile #f)
        (hash-ref attrs 'profile #f)
        (hash-ref attrs 'export-profile #f)
        (and export? 'c-aapcs64)))
  (and export?
       (if (memq profile '(c-aapcs64 apple-c-arm64)) #t #f)))

(define (allocate-param-reg formal class regs counters loc slot-kind)
  (define slot-index (next-slot-index! counters class))
  (when (>= slot-index (length regs))
    (raise-inline-error loc
                        ".call ABI has no ~a ~a for parameter ~a (needed index ~a)"
                        class
                        slot-kind
                        (ast->string formal)
                        slot-index))
  (slot-reg-for formal class (list-ref regs slot-index)))

(define (function-param-slots/internal params loc abi)
  (define counters (make-hash))
  (for/list ([param (in-list params)])
    (match param
      [(list mode (? ast-reg? formal))
       (define class (param-reg-class formal loc))
       (define slot
         (allocate-param-reg formal
                             class
                             (slot-regs-for-class abi class)
                             counters
                             loc
                             "slot"))
       (param-slot mode
                   formal
                   (and (mode-needs-input? mode) slot)
                   (and (mode-needs-output? mode) slot))]
      [_ (raise-inline-error loc "函数参数签名非法: ~a" param)])))

(define (function-param-slots/c-public params loc abi)
  (define input-counters (make-hash))
  (define output-counters (make-hash))
  (for/list ([param (in-list params)])
    (match param
      [(list mode (? ast-reg? formal))
       (define class (param-reg-class formal loc))
       (define input-slot
         (and (mode-needs-input? mode)
              (allocate-param-reg formal
                                  class
                                  (slot-regs-for-class abi class)
                                  input-counters
                                  loc
                                  "argument slot")))
       (define output-slot
         (and (mode-needs-output? mode)
              (allocate-param-reg formal
                                  class
                                  (return-regs-for-class abi class)
                                  output-counters
                                  loc
                                  "return slot")))
       (param-slot mode formal input-slot output-slot)]
      [_ (raise-inline-error loc "函数参数签名非法: ~a" param)])))

(define (function-param-slots params loc attrs)
  (define abi (resolve-managed-call-abi attrs loc))
  (if (c-like-public-profile? attrs)
      (function-param-slots/c-public params loc abi)
      (function-param-slots/internal params loc abi)))

(define (vector-copy-view reg)
  (ast-reg 'v
           (ast-reg-id reg)
           #f
           #f
           '16b
           #f
           (ast-reg-loc reg)))

(define (sve-copy-view reg)
  (ast-reg 'z
           (ast-reg-id reg)
           #f
           #f
           'd
           #f
           (ast-reg-loc reg)))

(define (predicate-copy-view reg)
  (ast-reg 'p
           (ast-reg-id reg)
           #f
           #f
           'b
           #f
           (ast-reg-loc reg)))

(define (mov-ins dst src loc)
  (define dst-kind (and (ast-reg? dst) (ast-reg-kind dst)))
  (define src-kind (and (ast-reg? src) (ast-reg-kind src)))
  (cond
    [(and (scalar-fpr-kind? dst-kind)
          (scalar-fpr-kind? src-kind))
     (ast-ins 'fmov #f (list dst src) loc)]
    [(and (vector-fpr-kind? dst-kind)
          (vector-fpr-kind? src-kind))
     (ast-ins 'mov #f
              (list (vector-copy-view dst)
                    (vector-copy-view src))
              loc)]
    [(and (sve-fpr-kind? dst-kind)
          (sve-fpr-kind? src-kind))
     (ast-ins 'orr #f
              (list (sve-copy-view dst)
                    (sve-copy-view src)
                    (sve-copy-view src))
              loc)]
    [(and (predicate-kind? dst-kind)
          (predicate-kind? src-kind))
     (ast-ins 'mov #f
              (list (predicate-copy-view dst)
                    (predicate-copy-view src))
              loc)]
    [else
     (ast-ins 'mov #f (list dst src) loc)]))

(define (same-reg-location? a b)
  (and (ast-reg? a)
       (ast-reg? b)
       (eq? (ast-reg-kind a) (ast-reg-kind b))
       (equal? (ast-reg-id a) (ast-reg-id b))))

(define (maybe-mov-ins dst src loc)
  (and (not (same-reg-location? dst src))
       (mov-ins dst src loc)))

(define (label-ins target loc)
  (ast-label target #f 0 loc))

(define (copy-location-class reg)
  (define kind (ast-reg-kind reg))
  (cond
    [(gpr-kind? kind) 'gpr]
    [(or (fixed-fpr-kind? kind) (sve-fpr-kind? kind)) 'fpr]
    [(predicate-kind? kind) 'predicate]
    [else kind]))

(define (copy-location-key reg)
  (and (ast-reg? reg)
       (list (copy-location-class reg)
             (ast-reg-id reg)
             (ast-reg-index reg))))

(define (copy-location=? a b)
  (equal? (copy-location-key a)
          (copy-location-key b)))

(define (copy-temp-like reg prefix index loc)
  (struct-copy ast-reg reg
               [id (string->symbol (format "~a~a" prefix index))]
               [loc loc]))

(define (adapt-temp-view temp source)
  (struct-copy ast-reg source
               [id (ast-reg-id temp)]
               [loc (ast-reg-loc temp)]))

;; copies: ((目的 源) ...), 同时发生。同一个目的有几条时最后一条有效 (多个出参绑同一个实参);
;; 去重在删空复制之前: 原先先删, 最后一条恰是空复制 (实参就是那个出参的返回槽) 时, 前面的
;; 复制把它盖掉
(define (parallel-copy-moves copies temp-prefix loc)
  (define effective
    (for/fold ([acc '()] [seen '()] #:result acc)
              ([copy (in-list (reverse copies))])
      (define key (copy-location-key (first copy)))
      (if (member key seen)
          (values acc seen)
          (values (cons copy acc) (cons key seen)))))
  (define pending0
    (filter (lambda (copy)
              (not (same-reg-location? (first copy) (second copy))))
            effective))
  (let loop ([pending pending0] [temp-index 0])
    (cond
      [(null? pending) '()]
      [else
       (define source-keys
         (for/list ([copy (in-list pending)])
           (copy-location-key (second copy))))
       (define movable
         (for/first ([copy (in-list pending)]
                     #:unless (member (copy-location-key (first copy))
                                      source-keys))
           copy))
       (cond
         [movable
          (cons (mov-ins (first movable) (second movable) loc)
                (loop (remove movable pending) temp-index))]
         [else
          (define cycle-copy (first pending))
          (define cycle-src (second cycle-copy))
          (define temp (copy-temp-like cycle-src temp-prefix temp-index loc))
          (define cycle-src-key (copy-location-key cycle-src))
          (cons
           (mov-ins temp cycle-src loc)
           (loop
            (for/list ([copy (in-list pending)])
              (define dst (first copy))
              (define src (second copy))
              (if (equal? (copy-location-key src) cycle-src-key)
                  (list dst (adapt-temp-view temp src))
                  copy))
            (add1 temp-index)))])])))

(define (explicit-interference-constraint left right loc)
  (ast-directive 'reg-interfere #f (list left right) loc))

(define (slot-bundle-constraints value/slot-pairs loc)
  (apply append
         (for/list ([pair (in-list value/slot-pairs)])
           (define value (first pair))
           (define own-slot (second pair))
           (for/list ([other-pair (in-list value/slot-pairs)]
                      #:unless (or (same-reg-location? own-slot
                                                       (second other-pair))
                                    (same-reg-location? value
                                                       (second other-pair))))
             (explicit-interference-constraint value (second other-pair) loc)))))

(define (call-slot-inputs slots bindings loc)
  (define copies
    (for/list ([slot (in-list slots)]
               #:when (mode-needs-input? (param-slot-mode slot)))
      (define formal (param-slot-formal slot))
      (define actual (lookup-binding bindings formal))
      (define actual* (adapt-bound-reg formal actual))
      (list (param-slot-input slot) actual*)))
  (define constraints
    (slot-bundle-constraints
     (for/list ([copy (in-list copies)])
       (list (second copy) (first copy)))
     loc))
  (append constraints
          (parallel-copy-moves copies (string-append synthetic-prefix "call_in$") loc)))

(define (call-slot-outputs slots bindings loc)
  (define copies
    (for/list ([slot (in-list slots)]
               #:when (mode-needs-output? (param-slot-mode slot)))
      (define formal (param-slot-formal slot))
      (define actual (lookup-binding bindings formal))
      (define actual* (adapt-bound-reg formal actual))
      (list actual* (param-slot-output slot))))
  (define constraints
    (slot-bundle-constraints copies loc))
  (append constraints
          (parallel-copy-moves copies (string-append synthetic-prefix "call_out$") loc)))

(define (function-entry-livein-constraints slots loc)
  (define input-slots
    (for/list ([slot (in-list slots)]
               #:when (mode-needs-input? (param-slot-mode slot)))
      slot))
  (apply append
         (for/list ([slot (in-list input-slots)]
                    [index (in-naturals)])
             (define formal (param-slot-formal slot))
             (for/list ([other-slot (in-list (drop input-slots (add1 index)))])
             (explicit-interference-constraint formal
                                               (param-slot-input other-slot)
                                               loc)))))

(define (function-entry-moves-from-slots slots loc)
  (append
   (function-entry-livein-constraints slots loc)
   (filter values
           (for/list ([slot (in-list slots)]
                      #:when (mode-needs-input? (param-slot-mode slot)))
             (maybe-mov-ins (param-slot-formal slot)
                            (param-slot-input slot)
                            loc)))))

(define (function-return-moves-from-slots slots loc)
  (define copies
    (for/list ([slot (in-list slots)]
               #:when (mode-needs-output? (param-slot-mode slot)))
      (list (param-slot-output slot)
            (param-slot-formal slot))))
  (define constraints
    (slot-bundle-constraints
     (for/list ([copy (in-list copies)])
       (list (second copy) (first copy)))
     loc))
  (append constraints
          (parallel-copy-moves copies (string-append synthetic-prefix "return$") loc)))

(define (function-entry-moves params attrs loc)
  (function-entry-moves-from-slots
   (function-param-slots params loc attrs)
   loc))

(define (function-return-moves params attrs loc)
  (function-return-moves-from-slots
   (function-param-slots params loc attrs)
   loc))

(define (insert-after-leading-labels body inserted)
  (let loop ([rest body] [labels '()])
    (match rest
      [(cons (ast-directive 'label _ _ _) tail)
       (loop tail (cons (car rest) labels))]
      [_ (append (reverse labels) inserted rest)])))

;; 入口前缀: 标签、.save、stp x29, x30, [sp, #-N]!、建帧 (mov x29, sp 或 .frame, 同
;; frame-pointer.rkt 的判定; 评审 2 S-7: 原先不认 .frame, 形参的入口 move 插在 .frame 之前,
;; 形参多时 .frame 被挤出入口建帧的 16 条窗口)
(define (entry-prefix-directive? item)
  (or (and (ast-directive? item)
           (memq (ast-directive-kind item) '(label save!)))
      (frame-record-push? item)
      (frame-pointer-mov? item)
      (frame-directive? item)))

;; 函数副本 (调用约定、特化) 在源码里的名字: 副本的函数体仍用它作标号与跳转目标。源码里写的
;; variant-of 版本是另一个函数, 不算
(define (source-function-names attrs)
  (define version (hash-ref attrs 'function-version #f))
  (remove-duplicates
   (append (if (and (function-version? version)
                    (not (function-version-canonical? version))
                    (not (eq? (function-version-version-kind version) 'source-variant)))
               (list (function-version-logical-name version))
               '())
           (cond [(hash-ref attrs 'ipa-callconv-origin #f) => list] [else '()]))))

;; 在入口前缀之后插入形参的搬移。前缀末尾的标号里被函数体跳回的放到搬移之后 (entry-labels.rkt):
;; 原先都在搬移之前, 跳回时形参变回入口时的值。同一位置的标号没有先后 (function->items 按名字排)。
;; source: 展开 .inline/.call 之前的函数体; slot-write?: 语句是否可能手写入参槽
(define (insert-after-entry-prefix body inserted source fn-names taken slot-write? loc)
  ;; 报错写源码里的名字
  (define fn-name (last fn-names))
  (define fn-text (if (eq? fn-name (first fn-names)) (~a fn-name) (format "~a (调用约定副本 ~a)" fn-name (first fn-names))))
  (define-values (prefix rest) (splitf-at body entry-prefix-directive?))
  (define (label? item) (and (ast-directive? item) (eq? (ast-directive-kind item) 'label)))
  (define-values (setup end-labels) (splitf-at-right prefix label?))
  (define-values (jumped both)
    (if (ormap ast-ins? inserted)
        (classify-entry-labels body (map ast-directive-name (filter label? prefix)) fn-names taken)
        (values '() '())))
  (define (jumped? item) (memq (ast-directive-name item) jumped))
  (define remedy "在它与循环标号之间放一条指令 (如 nop), 跳到后一个标号")
  (for ([l (in-list setup)] #:when (and (label? l) (jumped? l)))
    (raise-inline-error loc "函数 ~a 跳回入口标号 ~a, 它在 .save 或建帧之前: 每次跳回都重新保存现场、重新从入参槽取形参。循环: 把标号放到 .save 与建帧之后; 重新调用本函数: 改用 b ~a"
                        fn-text (ast-directive-name l) fn-name))
  (when (pair? both)
    (raise-inline-error loc "函数 ~a 的入口标号 ~a 既被跳转进入又可能被调用进入 (bl, 或取了地址): 调用要从入参槽取形参, 跳转 (循环) 不取。取本函数的地址用函数名 ~a; 循环另用一个标号: ~a"
                        fn-text (car both) fn-name remedy))
  (define source-labels
    (for/list ([i (in-list source)] #:when (and (label? i) (jumped? i))) (ast-directive-name i)))
  (match (and (pair? source-labels) (slot-write-before-jump source source-labels fn-names taken slot-write?))
    [(cons jump write)
     (raise-inline-error (ast-ins-loc jump)
                         "~a: 函数 ~a 跳回入口标号, 而之前 ~a 处的 ~a 可能改了入参槽: 分不出是循环 (形参保持当前的值) 还是重新调用本函数 (从入参槽取形参)。重新调用: 改用 b ~a; 循环: ~a"
                         (ast->string jump) fn-text (format-loc (ast-srcloc write))
                         (if (ast-ins? write)
                             (ast->string write)
                             (format ".~a ~a" (ast-directive-kind write) (or (ast-directive-name write) "")))
                         fn-name remedy)]
    [_ (void)])
  (define-values (loop-labels other-labels) (partition jumped? end-labels))
  (append setup other-labels inserted loop-labels rest))

;; 语句是否可能手写 slots (入参槽) 里的寄存器: 指令按物理名字写它, 手写的 bl/blr 与 svc 一类 (改写
;; 参数寄存器), .call/.inline 的 out:、inout: 实参是它, 或被内联的函数体里有这样的语句。.call 自己
;; 的搬移不算
(define ((slot-writer slots function-bodies function-attrs) item)
  ;; 选了 variant 的 .call 不查签名, 实参都算
  (define (input-only? target args formal)
    (and (not (call-directive-option args 'variant-id #f))
         (not (call-directive-option args 'target-feature #f))
         (for/or ([param (in-list (or (inline-target-params (hash-ref function-attrs target (hash))) '()))])
           (match param
             [(list 'in (? ast-reg? r)) (equal? (formal-key r) (formal-key formal))]
             [_ #f]))))
  (define (slot? file id)
    (for/or ([s (in-list slots)])
      (and (eq? file (register-kind-file (ast-reg-kind s))) (equal? id (ast-reg-id s)))))
  (define (slot-reg? r) (and (ast-reg? r) (exact-integer? (ast-reg-id r))
                             (slot? (register-kind-file (ast-reg-kind r)) (ast-reg-id r))))
  (let writes? ([item item] [stack '()])
    (match item
      [(? ast-ins?)
       (or (call-instruction? item)
           (memq (ast-ins-mnemonic item) '(svc hvc smc))
           (for/or ([r (in-list (use-def-flat-defs (extract-use-def item)))])
             (and (exact-integer? (reg-ref-id r))
                  (slot? (register-kind-file (reg-ref-kind r)) (reg-ref-id r)))))]
      [(ast-directive (and kind (or 'call 'inline)) target args _)
       (or (for/or ([b (in-list (call-directive-bindings args))])
             (and (pair? b) (pair? (cdr b)) (slot-reg? (cadr b)) (not (input-only? target args (car b)))))
           (and (eq? kind 'inline) (not (memq target stack))
                (for/or ([i (in-list (hash-ref function-bodies target '()))])
                  (writes? i (cons target stack)))))]
      [(ast-directive 'weak-mov _ (list dst _ ...) _) (slot-reg? dst)]
      [_ #f])))

(define (load-directive? item)
  (and (ast-directive? item)
       (eq? (ast-directive-kind item) 'load!)))

;; 一条返回之前的返回 move。返回指令读的寄存器 (ret Xn 的返回地址, retaasppcr Xn 的修饰值) 是
;; 出参槽时报错: move 先写它
(define (return-moves-before ret slots)
  (define loc (ast-ins-loc ret))
  (define moves (function-return-moves-from-slots slots loc))
  (define reads
    (cons (target-info-value (extract-branch-target ret))
          (filter ast-reg? (ast-ins-operands ret))))
  (for* ([slot (in-list slots)]
         [out (in-value (param-slot-output slot))]
         #:when out
         [r (in-list reads)]
         #:when (copy-location=? out r))
    (raise-inline-error loc "~a 读 ~a, 而它是出参 ~a 的返回槽, 返回之前已写成出参的值: 换别的寄存器"
                        (ast->string ret) (ast->string r)
                        (ast->string (param-slot-formal slot))))
  moves)

;; 返回 = 分支表里回到调用方的指令 (function-return?)。原先只认 ret: 用 retaa / retab 返回的函数
;; 不搬出参, 调用方从返回槽读到别的值
(define (insert-return-moves body slots)
  (define (return? item) (and (ast-ins? item) (function-return? item)))
  (let loop ([rest body])
    (match rest
      ['() '()]
      [(cons item tail)
       (cond
         [(load-directive? item)
          (define-values (loads after-loads)
            (let collect ([xs rest] [loads-rev '()])
              (match xs
                [(cons load-item more)
                 #:when (load-directive? load-item)
                 (collect more (cons load-item loads-rev))]
                [_ (values (reverse loads-rev) xs)])))
          (match after-loads
            [(cons (? return? ret) more)
             (append (return-moves-before ret slots)
                     loads
                     (list ret)
                     (loop more))]
            [_ (cons item (loop tail))])]
         [(return? item)
          (append (return-moves-before item slots)
                  (list item)
                  (loop tail))]
         [else (cons item (loop tail))])])))

;; 带签名的函数体里的函数内子程序: 返回 move 插在每个 ret 之前, 子程序的 ret 也在其中,
;; 子程序的返回值被函数的出参覆盖 (独立复审 r11 F6)。分不出哪个 ret 属于子程序, 所以拒绝。
;; 认两种写法: bl 到本函数的标号; 取本函数标号的地址 (adr、adrp、ldr =) 而函数里又有间接
;; 调用 (blr 一族; 复审 r12 6-A)。没有返回 move 可插 (签名没有出参) 时不检查; 不带签名的
;; 函数不插返回 move, 不受影响
(define (check-no-local-subroutine body loc)
  (define labels
    (for/list ([item (in-list body)]
               #:when (and (ast-directive? item) (eq? (ast-directive-kind item) 'label)))
      (ast-directive-name item)))
  (define (local-label-operand ins)
    (for/first ([op (in-list (ast-ins-operands ins))]
                #:when (let ([l (cond [(ast-label? op) op]
                                      [(and (ast-pool? op) (ast-label? (ast-pool-value op))) (ast-pool-value op)]
                                      [else #f])])
                         (and l (memq (ast-label-name l) labels))))
      (if (ast-label? op) (ast-label-name op) (ast-label-name (ast-pool-value op)))))
  (define indirect-call
    (for/first ([item (in-list body)]
                #:when (and (ast-ins? item)
                            (regexp-match? #rx"^blr" (symbol->string (ast-ins-mnemonic item)))))
      item))
  (for ([item (in-list body)] #:when (ast-ins? item))
    (define name (local-label-operand item))
    (define m (ast-ins-mnemonic item))
    (cond
      [(and name (eq? m 'bl))
       (raise-inline-error (or (ast-ins-loc item) loc)
                           "带签名 (in:/out:) 的函数里不支持调用本函数内的标号 (bl ~a): 返回值的传送会插在子程序的 ret 之前。把子程序写成单独的 .function, 或去掉签名"
                           name)]
      [(and name indirect-call (memq m '(adr adrp ldr)))
       (raise-inline-error (or (ast-ins-loc item) loc)
                           "带签名 (in:/out:) 的函数里取本函数标号 ~a 的地址而又有间接调用 (~a): 不支持函数内子程序, 返回值的传送会插在子程序的 ret 之前。把子程序写成单独的 .function, 或去掉签名"
                           name (ast-ins-mnemonic indirect-call))]
      [else (void)])))

;; source: body 展开 .inline/.call 之前的样子
(define (apply-function-boundary body attrs loc fn-name source function-bodies function-attrs)
  (define params (hash-ref attrs 'function-params #f))
  (if (not params)
      body
      (let* ([slots (function-param-slots params loc attrs)]
             [entry-moves (function-entry-moves-from-slots slots loc)]
             [_ (when (pair? (function-return-moves-from-slots slots loc))
                  (check-no-local-subroutine body loc))]
             [body-with-return-moves (insert-return-moves body slots)])
        (define moved-slots
          (for/list ([slot (in-list slots)]
                     #:when (and (mode-needs-input? (param-slot-mode slot))
                                 (not (same-reg-location? (param-slot-formal slot) (param-slot-input slot)))))
            (param-slot-input slot)))
        (insert-after-entry-prefix body-with-return-moves entry-moves source
                                   (cons fn-name (source-function-names attrs))
                                   (hash-ref attrs 'address-taken-labels '())
                                   (slot-writer moved-slots function-bodies function-attrs)
                                   loc))))

(define (lower-call target attrs bindings loc)
  (when (hash-ref attrs 'inline-only #f)
    (raise-inline-error loc ".call target is inline-only; use .inline: ~a" target))
  (define params (hash-ref attrs 'function-params #f))
  (unless params
    (raise-inline-error loc ".call target has no .function signature: ~a" target))
  (validate-named-bindings 'call target params bindings loc)
  (define slots (function-param-slots params loc attrs))
  ;; 生成的指令带这一次展开的来历 (origin-loc.rkt): 出参绑到的物理 GPR
  (define outs
    (for*/list ([slot (in-list slots)]
                #:when (mode-needs-output? (param-slot-mode slot))
                [actual (in-value (lookup-binding bindings (param-slot-formal slot)))]
                #:when (and (ast-reg? actual) (exact-integer? (ast-reg-id actual))
                            (eq? (register-kind-file (ast-reg-kind actual)) 'gpr)))
      (ast-reg-id actual)))
  (define site-loc (loc-with-call-site loc (call-site (remove-duplicates outs))))
  (append
   (call-slot-inputs slots bindings site-loc)
   (list (ast-ins 'bl #f (list (label-ins target site-loc)) site-loc))
   (call-slot-outputs slots bindings site-loc)))

(define (build-source-variant-index function-attrs)
  (for/fold ([index (hash)])
            ([(name attrs) (in-hash function-attrs)]
             #:when (hash-ref attrs 'variant-of #f))
    (define logical-name (hash-ref attrs 'variant-of))
    (hash-set index
              logical-name
              (cons name (hash-ref index logical-name '())))))

(define (source-variant-matches? attrs variant-id target-feature)
  (and (or (not variant-id)
           (equal? (hash-ref attrs 'version-id #f) variant-id))
       (or (not target-feature)
           (equal? (hash-ref attrs 'target-feature #f) target-feature))))

(define (source-variant-request-text variant-id target-feature)
  (string-join
   (filter values
           (list (and variant-id (format "variant=~a" variant-id))
                 (and target-feature (format "feature=~a" target-feature))))
   " "))

(define (resolve-call-target-variant target args function-attrs variant-index loc)
  (define variant-id (call-directive-option args 'variant-id #f))
  (define target-feature (call-directive-option args 'target-feature #f))
  (if (or variant-id target-feature)
      (let* ([candidates (hash-ref variant-index target '())]
             [matches
              (filter
               (lambda (candidate)
                 (source-variant-matches?
                  (hash-ref function-attrs candidate (hash))
                  variant-id
                  target-feature))
               candidates)])
        (match matches
          ['()
           (raise-inline-error
            loc
            ".call ~a has no source variant matching ~a"
            target
            (source-variant-request-text variant-id target-feature))]
          [(list selected) selected]
          [_
           (raise-inline-error
            loc
            ".call ~a source variant selection is ambiguous for ~a: ~a"
            target
            (source-variant-request-text variant-id target-feature)
            (string-join (map symbol->string matches) ", "))]))
      target))

(define (inline-target-params attrs)
  (or (hash-ref attrs 'inline-params #f)
      (hash-ref attrs 'function-params #f)))

(define (rewrite-reg reg rename-symbol [bindings (hash)])
  (define rid (ast-reg-id reg))
  (cond
    ;; 局部槽属于声明它的函数的帧, 内联到调用方之后指的是调用方的帧 (docs/frame-ir-design.md 4.7)
    [(local-ref? reg)
     (raise-inline-error (ast-reg-loc reg) "被内联的函数体里不能用局部槽 (local、local.名字)")]
    [(not (symbol? rid)) reg]
    ;; sp 与零寄存器的编号也是符号, 不是虚拟寄存器 (原先被改名成虚拟寄存器, 内联体里的
    ;; mov x9, sp 成了读一个没有定义的值)
    [(memq rid '(sp zr)) reg]
    [(hash-ref bindings rid #f)
     => (lambda (actual) (adapt-bound-reg reg actual))]
    [else
     (struct-copy ast-reg reg [id (rename-symbol rid)])]))

(define (rewrite-operand op label-map rename-symbol [bindings (hash)])
  (match op
    [(? ast-reg? r)
     (rewrite-reg r rename-symbol bindings)]
    [(ast-label name reloc addend loc)
     (ast-label (hash-ref label-map name name) reloc addend loc)]
    [(ast-pool (? ast-label? l) loc)
     (ast-pool (rewrite-operand l label-map rename-symbol bindings) loc)]
    [(ast-mem base offset index-mode shift extend loc)
     (ast-mem (rewrite-operand base label-map rename-symbol bindings)
              (and offset (rewrite-operand offset label-map rename-symbol bindings))
              index-mode
              shift
              extend
              loc)]
    [(ast-reglist regs loc)
     (ast-reglist
      (map (lambda (r) (rewrite-operand r label-map rename-symbol bindings)) regs)
      loc)]
    [_ op]))

(define (rewrite-save-load-directive d rename-symbol [bindings (hash)])
  (define kind (ast-directive-kind d))
  (define name (ast-directive-name d))
  (define args (ast-directive-args d))
  (define loc (ast-directive-loc d))

  (match args
    [(list regs size-spec)
     (define regs*
       (if (eq? regs 'all)
           'all
           (for/list ([r (in-list regs)])
             (if (ast-reg? r)
                 (rewrite-reg r rename-symbol bindings)
                 r))))
     (ast-directive kind name (list regs* size-spec) loc)]
    [_ d]))

(define (with-inline-entry-loc items inline-loc)
  (let loop ([rest items] [prefix '()])
    (match rest
      ['() (reverse prefix)]
      [(cons (? ast-ins? ins) tail)
       (append (reverse prefix)
               (cons (struct-copy ast-ins ins [loc (loc-with-origin-of inline-loc (ast-ins-loc ins))]) tail))]
      [(cons item tail)
       (loop tail (cons item prefix))])))

;; 内联体的结构限制。内联把被调方的 ret 换成到出口的跳转, 出参在出口复制回实参; 绕过出口
;; 离开展开体的写法没有出口可走, 拒绝 (改用 .call):
;;   - 到展开体之外的分支 (尾调用 b g、条件分支到外部名字): 出参复制不执行;
;;   - bl 到被调方自己的标号 (函数内子程序): 子程序的 ret 也成了到出口的跳转;
;;   - .save / .restore: 保存恢复属于被调方的帧, 展开后属于调用方;
;;   - eret 与带认证的返回 (retaa、retab): 不是普通返回。
;; 间接跳转与取地址的标号在 check-inline-targets 里拒绝。
(define (check-inline-body target body label-map)
  (define (local? name) (hash-has-key? label-map name))
  (for ([item (in-list body)])
    (match item
      [(ast-directive (or 'save! 'load!) _ _ loc)
       (raise-inline-error loc "被内联的函数 ~a 里有 .save / .restore: 内联体没有自己的帧。改用 .call ~a (…)" target target)]
      [(? ast-ins? ins)
       (define loc (ast-ins-loc ins))
       (define m (ast-ins-mnemonic ins))
       (cond
         [(eq? m 'ret) (void)]
         [(return-instruction? ins)
          (raise-inline-error loc "~a 不能用于被内联的函数 ~a 的函数体。改用 .call ~a (…)" m target target)]
         [(tail-call-target ins local?)
          => (lambda (name)
               (raise-inline-error loc "被内联的函数 ~a 里有到函数之外的跳转 (~a ~a): 出参复制不执行。改用 .call ~a (…)"
                                   target m name target))]
         [(and (call-instruction? ins)
               (match (extract-branch-target ins)
                 [(target-info 'label name) (local? name)]
                 [_ #f]))
          (raise-inline-error loc "被内联的函数 ~a 里调用它自己的标号 ~a: 内联不支持函数内子程序。改用 .call ~a (…)"
                              target (ast->string ins) target)]
         [else (void)])]
      [_ (void)])))

;; 将一次 inline 实例化。语义与 .call 相同 (按值传入、按值传出):
;; - 被调方的虚拟寄存器 (含形参) 一律改名成这次展开的寄存器, 展开体里不出现调用方的实参名;
;; - 入口: in: / inout: 形参 <- 实参 (视图按形参, 与 .call 的入口复制同一规则 adapt-bound-reg);
;; - 出口: 被调方的 ret 跳到出口标号, 出口处 out: / inout: 的实参 <- 形参, 按形参的声明顺序
;;   (多个出参绑同一实参时后写的留下, 与 .call 相同);
;; - 被调方定义的标号改名, 没有定义的符号原样保留。
;; 复制由分配器的合并消去: 两端在函数里只按传送的宽度使用时传送是值复制 (regalloc/value-copy.rkt),
;; 两端不干涉就合并、分配后同一寄存器就删除; 干涉时传送是语义需要的。
;; 原先把形参按名换成实参, 再逐条检测换名不等价的情形改做副本 (别名、视图宽度、物理寄存器、
;; 被写的 in: 形参、隐式写 ...), 三轮评审每轮都查出检测之外的错码 (reviews/alpha-m-replan-2026-12-07.md §3)。
;; context-regs / context-owners: 被调方 import 的上下文的字段寄存器与 ((编号 . 上下文名) ...),
;; 记进展开体的指令的来历 (origin-loc.rkt)
(define (instantiate-inline caller target body inline-loc fresh-id params bindings
                            #:context-regs [context-regs '()]
                            #:context-owners [context-owners '()])
  (define origin (inline-origin target context-regs context-owners))
  (define prefix
    (format "inl_~a_~a_~a"
            (sanitize-symbol-name caller)
            (sanitize-symbol-name target)
            fresh-id))
  (define (rename-symbol sym)
    (string->symbol (format "~a__~a" prefix (symbol->string sym))))
  (define exit-label (string->symbol (format "~a__exit" prefix)))

  (define label-map (collect-local-label-map body rename-symbol))
  (check-inline-body target body label-map)

  ;; 形参在展开体里的寄存器: 虚拟的改名, 物理的 (含 .context 换成的字段寄存器) 不变
  (define (local-formal formal) (rewrite-reg formal rename-symbol))
  (define (param-copies modes direction)
    (remove-duplicates
     (for*/list ([param (in-list (or params '()))]
                 #:when (and (pair? param) (memq (first param) modes)
                             (pair? (cdr param)) (ast-reg? (second param)))
                 [formal (in-value (second param))]
                 [actual (in-value (lookup-binding bindings formal))]
                 #:when (ast-reg? actual))
       (define actual* (adapt-bound-reg formal actual))
       (if (eq? direction 'in)
           (list (local-formal formal) actual*)
           (list actual* (local-formal formal))))))
  (define entry-copies
    (parallel-copy-moves (param-copies '(in inout) 'in)
                         (string-append synthetic-prefix "inline_in$")
                         inline-loc))
  (define exit-copies
    (parallel-copy-moves (param-copies '(out inout) 'out)
                         (string-append synthetic-prefix "inline_out$")
                         inline-loc))

  (define rewritten
    (for/fold ([out '()]) ([item (in-list body)])
      (define transformed
        (match item
          [(ast-ins 'ret _ _ loc)
           (list (ast-ins 'b #f (list (ast-label exit-label #f 0 loc)) (loc-with-inline-origin loc origin)))]
          [(ast-ins mnem suffix operands loc)
           (list (ast-ins mnem
                          suffix
                          (map (lambda (op) (rewrite-operand op label-map rename-symbol))
                               operands)
                          (loc-with-inline-origin loc origin)))]
          [(ast-directive 'label name args loc)
           (list (ast-directive 'label (hash-ref label-map name name) args loc))]
          [(ast-directive 'weak-mov name args loc)
           (match args
             [(list dst src)
              (list (ast-directive 'weak-mov name
                                   (list (rewrite-reg dst rename-symbol)
                                         (rewrite-reg src rename-symbol))
                                   loc))]
             [_ (list item)])]
          [(ast-directive 'reg-interfere name args loc)
           (list (ast-directive 'reg-interfere name
                                (for/list ([a (in-list args)])
                                  (if (ast-reg? a) (rewrite-reg a rename-symbol) a))
                                loc))]
          [(ast-directive 'inline _ _ loc)
           (raise-inline-error loc "inline 展开阶段不应保留 inline 指令")]
          [_ (list item)]))
      (append out transformed)))

  ;; 统一追加出口标签，供被改写的 ret 跳转。是否省略落到下一块的
  ;; 末端跳转由 emit 阶段根据最终 CFG 块顺序决定，避免 inline 展开时
  ;; 过早删除分支后又被块重排改变语义。
  ;; 入口复制带 .inline 的位置; 展开体的第一条指令也带它: 复制与形参合并而删掉时, 调试器在
  ;; .inline 那一行仍有指令可停
  (append entry-copies
          (with-inline-entry-loc
           (append rewritten
                   (list (ast-directive 'label exit-label '() inline-loc))
                   exit-copies)
           inline-loc)))

;; 内联进来的函数体里的上下文字段归入调用方 (评审 2026-12-04 M2): 展开体是调用方的代码,
;; 字段的寄存器不分给调用方的虚拟寄存器、不作溢出的临时寄存器, x16/x17 字段的跳板检查对展开体
;; 照常进行。记在 'inlined-context-regs / 'inlined-context-fields, 不并进调用方自己的
;; 'context-regs: 后者另让显式 .save 列表的漏存检查不要求列出字段 (callee-saved.rkt
;; fn-own-field-regs), 并进去时调用方自己对那个寄存器的写也不再报 (评审 m12 第 2 轮 A)。原先调用方没有 import 上下文时这些
;; 都不看展开体: 字段在 x16、展开体 bl 到文件之外而之后读字段, 不报。
;; 同一编号已有字段时保留调用方自己的。header: 调用方的 .function 指示
(define (with-inlined-context-fields header inlined)
  (define attrs (ast-directive-args header))
  (cond
    [(or (null? inlined) (not (hash? attrs))) header]
    [else
     (define own-fields (hash-ref attrs 'context-fields '()))
     (define own-regs (hash-ref attrs 'context-regs '()))
     (define fields
       (for*/fold ([acc '()] #:result (reverse acc))
                  ([a (in-list inlined)]
                   [p (in-list (hash-ref a 'context-fields '()))]
                   #:unless (or (assv (car p) own-fields) (assv (car p) acc)))
         (cons p acc)))
     (define regs
       (sort (remove-duplicates
              (for*/list ([a (in-list inlined)]
                          [n (in-list (hash-ref a 'context-regs '()))]
                          #:unless (memv n own-regs))
                n))
             <))
     (if (and (null? fields) (null? regs))
         header
         (struct-copy ast-directive header
                      [args (hash-set* attrs 'inlined-context-fields fields
                                       'inlined-context-regs regs)]))]))

;; .call 的目标、.inline 展开体里没有定义的符号都指函数之外的定义, 而标号的解析 (控制流图、输出)
;; 先查函数里的标号: body 里有同名标号时它们会变成指向这个标号, 所以报错。expanded: 一条 .call /
;; .inline 换成的语句; body: 它所在的函数体 (展开之前)。嵌套内联时逐层查, 外层模板的标号同样会
;; 抓住内层的符号。标号名就是函数名 own-name 时指的是函数自己, 不冲突。手写的分支与取地址不查:
;; 标号在本函数内可见是规定 (docs/gnu-frontend-syntax.md)
(define (check-symbol-capture item expanded body fn-name own-name)
  (define (label-name i)
    (and (ast-directive? i) (eq? (ast-directive-kind i) 'label) (ast-directive-name i)))
  (define labels (for/list ([i (in-list body)] #:when (label-name i)) (label-name i)))
  (unless (null? labels)
    (define defined (for/list ([i (in-list expanded)] #:when (label-name i)) (label-name i)))
    (for* ([st (in-list expanded)]
           [name (in-list (statement-symbol-refs st))]
           #:when (and (memq name labels)
                       (not (memq name defined))
                       (not (eq? name own-name))))
      (raise-inline-error
       (ast-srcloc item)
       "~a: ~a '~a' 指函数之外的定义, 而函数 ~a 里有同名的标号, 会变成指向这个标号。把标号改名"
       (format ".~a ~a" (ast-directive-kind item) (ast-directive-name item))
       (if (eq? (ast-directive-kind item) 'call) "调用的目标" "展开体里的符号")
       name fn-name))))

(define (with-managed-call header managed-call?)
  (define attrs (ast-directive-args header))
  (if managed-call?
      (struct-copy ast-directive header
                   [args (hash-set (if (hash? attrs) attrs (hash)) 'managed-call #t)])
      header))

;; 展开所有 (: inline target)
(define (expand-inline-items items)
  (define function-bodies (collect-function-bodies items))
  (define function-attrs (collect-function-attrs items))
  (define source-variant-index (build-source-variant-index function-attrs))
  (define inline-counter 0)

  (define (next-inline-id)
    (set! inline-counter (add1 inline-counter))
    inline-counter)

  ;; 正在展开的函数内联进来的被调方 (含嵌套内联) 的属性: 上下文字段归入调用方 (见下)
  (define inlined-attrs '())
  ;; 正在展开的函数 (含内联进来的函数体) 里有没有 .call: 记在函数信息 'managed-call, 供返回地址的
  ;; 检查用 (pipeline/util/regalloc/return-address.rkt)
  (define managed-call? #f)

  (define (expand-body caller body stack)
    (for/fold ([out '()]) ([item (in-list body)])
      (define expanded
        (match item
          [(ast-directive 'inline target bindings loc)
           (unless (symbol? target)
             (raise-inline-error loc "inline 目标必须是函数名符号"))
           (when (member target stack)
             (raise-inline-error
              loc
              "检测到递归 inline: ~a -> ~a"
              (string-join (map symbol->string (reverse stack)) " -> ")
              target))
           (define target-body (hash-ref function-bodies target #f))
           (unless target-body
             (raise-inline-error loc "inline 目标函数不存在: ~a" target))
           (define target-attrs (hash-ref function-attrs target (hash)))
           (set! inlined-attrs (cons target-attrs inlined-attrs))
           (define target-params (inline-target-params target-attrs))
           (when target-params
             (validate-inline-bindings target target-params bindings loc))
           ;; 没有签名的目标 (.asmp.function、不写参数表的 .function) 没有形参可绑: 原先绑定
           ;; 不经检查也不生成任何传送, 被丢掉 (.inline leaf (x.r=x.q) 之后 x.q 没有被写)
           (when (and (not target-params) (pair? bindings))
             (raise-inline-error loc "inline ~a 的目标没有签名 (没有参数表), 不能带绑定" target))
           (define expanded-target
             (expand-body target target-body (cons target stack)))
           (instantiate-inline caller target expanded-target loc (next-inline-id)
                               target-params bindings
                               #:context-regs (hash-ref target-attrs 'context-regs '())
                               #:context-owners (hash-ref target-attrs 'context-owners '()))]
          [(ast-directive 'call target args loc)
           (unless (symbol? target)
             (raise-inline-error loc ".call 目标必须是函数名符号"))
           (define selected-target
             (resolve-call-target-variant
              target
              args
              function-attrs
              source-variant-index
              loc))
           (define target-attrs (hash-ref function-attrs selected-target #f))
           (unless target-attrs
             (raise-inline-error loc ".call 目标函数不存在: ~a" selected-target))
           (set! managed-call? #t)
           (lower-call selected-target target-attrs (call-directive-bindings args) loc)]
          [_ (list item)]))
      (when (and (ast-directive? item) (memq (ast-directive-kind item) '(call inline)))
        (check-symbol-capture item expanded body (car stack) (and (null? (cdr stack)) caller)))
      (append out expanded)))

  ;; 第二遍：按原顺序重建程序，并对函数体做 inline 展开
  (define out-rev '())
  (define in-fn? #f)
  (define fn-name #f)
  (define fn-loc no-srcloc)
  (define body-rev '())

  (for ([item (in-list items)])
    (cond
      [(not in-fn?)
       (match item
         [(ast-directive 'function name attrs loc)
          (set! in-fn? #t)
          (set! fn-name name)
          (set! fn-loc loc)
          (set! body-rev '())
          (define item*
            (if (and (hash? attrs) (hash-has-key? attrs 'function-params))
                (struct-copy ast-directive item
                             [args (hash-remove attrs 'function-params)])
                item))
          (set! out-rev (cons item* out-rev))]
         [_
          (set! out-rev (cons item out-rev))])]
      [else
       (match item
         [(ast-directive 'end-function _ _ loc)
          (set! inlined-attrs '())
          (set! managed-call? #f)
          (define expanded (expand-body fn-name (reverse body-rev) (list fn-name)))
          (set! out-rev (cons (with-managed-call
                               (with-inlined-context-fields (car out-rev) (reverse inlined-attrs))
                               managed-call?)
                              (cdr out-rev)))
          (define fn-attrs (hash-ref function-attrs fn-name (hash)))
          (define expanded/boundary
            (if (hash-ref fn-attrs 'inline-only #f)
                expanded
                (apply-function-boundary expanded fn-attrs fn-loc fn-name (reverse body-rev) function-bodies function-attrs)))
          ;; reversed 视图中顺序应为: end, reverse(expanded), function, ...
          (set! out-rev (cons item (append (reverse expanded/boundary) out-rev)))
          (set! in-fn? #f)
          (set! fn-name #f)
          (set! fn-loc no-srcloc)
          (set! body-rev '())]
         [_
          (set! body-rev (cons item body-rev))])]))

  (when in-fn?
    (raise-inline-error no-srcloc "函数 ~a 缺少 end-function" fn-name))

  (reverse out-rev))

;; ============================================================
;; CFG 级展开
;; ============================================================

(define (cfg-has-inline? cfg)
  (for/or ([i (in-range (cfg-function-count cfg))])
    (define fn (cfg-get-function cfg i))
    (or (fn-get-info fn 'function-params #f)
        (for/or ([kv (in-intmap-pairs (asm-function-blocks fn))])
          (define block (cdr kv))
          (for/or ([ins (in-pvector (basic-block-instructions block))])
            (and (ast-directive? ins)
                 (memq (ast-directive-kind ins) '(inline call))))))))

;; end-fallthrough: 由函数体算出, 重建时重算 (展开之后末尾的 .inline/.call 已是指令)
(define internal-fn-info-keys '(max-internal-align function-loc end-fallthrough))

(define (fn-info->attr-hash fn)
  (for/fold ([h (hash)])
            ([kv (in-hash-pairs (asm-function-info fn))])
    (define k (car kv))
    (define v (cdr kv))
    (if (memq k internal-fn-info-keys)
        h
        (hash-set h k v))))

(define (function->items fn)
  (define fn-loc (fn-get-info fn 'function-loc no-srcloc))
  (define header
    (ast-directive 'function
                   (asm-function-name fn)
                   (fn-info->attr-hash fn)
                   fn-loc))
  (define (labels-for-block block)
    (define bbid (basic-block-id block))
    (sort
     (for/list ([kv (in-hash-pairs (asm-function-label->id fn))]
                #:when (equal? (cdr kv) bbid))
       (car kv))
     (lambda (a b)
       (string<? (symbol->string a) (symbol->string b)))))
  (define body
    (apply append
           (for/list ([kv (in-intmap-pairs (asm-function-blocks fn))])
             (define block (cdr kv))
             (append
              (for/list ([label (in-list (labels-for-block block))])
                (ast-directive 'label label '() no-srcloc))
              (for/list ([ins (in-pvector (basic-block-instructions block))])
                ins)))))
  (define footer (ast-directive 'end-function #f '() no-srcloc))
  (append (list header) body (list footer)))

(define (extern-items-from-cfg cfg)
  (define extern-syms (cfg-get-info cfg 'extern-symbols #f))
  (define extern-vars (cfg-get-info cfg 'extern-vars #f))
  (if (not extern-syms)
      '()
      (for/list ([sym (in-set extern-syms)])
        (if (and extern-vars (set-member? extern-vars sym))
            (ast-directive 'extern sym '(var) no-srcloc)
            (ast-directive 'extern sym '(func) no-srcloc)))))

(define (cfg->items cfg)
  (append
   (extern-items-from-cfg cfg)
   (apply append
          (for/list ([i (in-range (cfg-function-count cfg))])
            (function->items (cfg-get-function cfg i))))))

;; 有取地址的标号或间接跳转的函数不能内联 (复审 r19 G4、G5): 内联副本里的标号改了名, 数据里
;; 的 .quad La, Lb 仍指原来的名字, 副本的 br 没有后继; 副本里的分支表 Ltab: b La; b Lb 的表项
;; 被当成到不了的块删掉 (t3(1,1) 得 1, 应为 23)。原先两种都不报错
(define (check-inline-targets cfg)
  (for* ([i (in-range (cfg-function-count cfg))]
         [fn (in-value (cfg-get-function cfg i))]
         #:when fn
         [kv (in-intmap-pairs (asm-function-blocks fn))]
         [st (in-pvector (basic-block-instructions (cdr kv)))]
         #:when (and (ast-directive? st) (eq? (ast-directive-kind st) 'inline)))
    (define target (ast-directive-name st))
    (define tf (and (symbol? target) (cfg-get-function-by-name cfg target)))
    (when tf
      (define taken (fn-get-info tf 'address-taken-labels '()))
      (define jump
        (for*/first ([kv (in-intmap-pairs (asm-function-blocks tf))]
                     [ins (in-pvector (basic-block-instructions (cdr kv)))]
                     #:when (and (ast-ins? ins) (indirect-jump? ins)))
          ins))
      (when (or (pair? taken) jump)
        (raise-inline-error
         (ast-directive-loc st)
         "函数 ~a 不能内联 (.inline): 它~a。跳转表与取地址的标号按函数的块的位置工作, 内联副本里标号改名、块重排, 表对不上。改用 .call ~a (…)"
         target
         (cond
           [(and (pair? taken) jump)
            (format "有取地址的标号 (~a) 和间接跳转 (~a)" (car taken) (ast-ins-mnemonic jump))]
           [(pair? taken) (format "有取地址的标号 (~a)" (car taken))]
           [else (format "有间接跳转 (~a)" (ast-ins-mnemonic jump))])
         target)))))

(define (expand-inline-cfg cfg)
  (check-inline-targets cfg)
  (if (not (cfg-has-inline? cfg))
      cfg
      (let* ([items (cfg->items cfg)]
             [expanded-items (expand-inline-items items)]
             ;; 重建看到的只有函数体 (cfg->items 不带模块级的项); 取地址的标号要看全部数据
             ;; 指示, 把原 cfg 的模块项交给 build-cfg 的同一个判定 (复审 r17 P1: 原先重建之后
             ;; .quad L1, L2 引用的标号不再是取地址的标号, br 没有函数内的后继, 跨 br 活着的
             ;; 两个值分到同一个寄存器, u3(1,1) 得地址值, 应为 23)
             [new-cfg (build-cfg expanded-items (control-flow-graph-source cfg)
                                 #:data-items (cfg-get-info cfg 'module-items '()))])
        ;; 保留原 CFG 的调试/扩展信息
        (struct-copy control-flow-graph new-cfg
                     [debug (control-flow-graph-debug cfg)]
                     [info (control-flow-graph-info cfg)]))))

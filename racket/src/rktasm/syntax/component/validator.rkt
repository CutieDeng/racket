#lang racket

(require "../util/validator.rkt")   ; 纯定义 (P2b)

;; ============================================================
;; syntax/validator.rkt - 三层指令验证器 (规范化设计)
;; ============================================================
;;
;; 别名作为一等公民存在于 Layer1/2 索引中
;; Layer3 使用别名转换表进行编码查找

(require "../../parser/util/ast.rkt"
         "../util/spec.rkt"
         "../util/operand-type.rkt"
         "../util/constraint.rkt"
         "../util/class.rkt"
         "../util/bitfield-alias.rkt"
         "../util/mov-alias.rkt"
         "../util/memory-operand.rkt"
         "../util/operand-check.rkt"
         "../../grammar/util/normalize.rkt"
         "../../grammar/util/print.rkt"
         "../../grammar/util/validate.rkt"
         "../../grammar/util/store.rkt"
         "../../system/util/config.rkt")

(provide
  ;; 主验证函数 (validate-instruction、validate-instruction/mrs、mrs-accepts-line? 是
  ;; 接口的转发函数, 经当前系统)
  validate-instruction
  validate-instruction/mrs
  mrs-accepts-line?
  make-syntax-validator-implementation
  current-validation-disagreement

  ;; 验证结果
  (struct-out validation-result)
  (struct-out validation-hint)
  validation-ok?
  validation-error?

  ;; 格式化
  format-validation-result
  format-hint)

;; ============================================================
;; 别名转换表 (从缓存加载)
;; ============================================================

(define current-validation-disagreement
  (make-parameter
   (lambda (text legacy mrs)
     (eprintf "validator: ~a: legacy=~a mrs=~a\n" text
              (if (validation-ok? legacy) "ok" (validation-result-error-message legacy))
              (match mrs
                [(list 'ok _ ...) "ok"]
                [(list 'no-syntax) "无 MRS 语法"]
                [(list 'invalid msg _ ...) msg])))))

;; 接口的实现 (docs/system-design.md §2.2; driver/wiring.rkt 组装): 校验模式与三份数据文件来自
;; 节配置, 装载的表每个实例一份
(define (make-syntax-validator-implementation cfg)
  (define alias-transform-path (syntax-validator-config-alias-transform-file cfg))
  (define pred-qualifier-path (syntax-validator-config-instruction-spec-file cfg))
  (define custom-aliases-path (syntax-validator-config-custom-aliases-file cfg))
  ;; 'mrs | 'legacy | 'compare (syntax/util/validator.rkt 的说明)
  (define mode (syntax-validator-config-mode cfg))

  (define alias-transform-index #f)

  (define (get-alias-transform-index)
    (unless alias-transform-index
      (set! alias-transform-index (load-alias-transform-index)))
    alias-transform-index)

  (define (load-alias-transform-index)
    (if (file-exists? alias-transform-path)
        (with-input-from-file alias-transform-path
          (lambda ()
            (let loop ([h (make-hash)])
              (define datum (read))
              (if (eof-object? datum)
                  h
                  (begin
                    (hash-set! h (first datum) (second datum))
                    (loop h))))))
        (make-hash)))

  ;; 查找别名转换规则
  ;; 返回: (cons target-mnem transform-rule) 或 #f
  (define (lookup-alias-transform mnem class sig)
    (define index (get-alias-transform-index))
    (hash-ref index (list mnem class sig) #f))

  ;; ============================================================
  ;; 主验证函数
  ;; ============================================================

  (define (validate-instruction ins)
    (match ins
      [(ast-ins mnem _ source-operands _)
       ;; 前/后变址的内存操作数按模板拆开 (memory-operand.rkt)
       (define operands (template-operands source-operands))
       ;; 提取实际信息 (使用缓存计算)
       (define actual-sig (map classify-ast-operand operands))
       (define actual-class (layer2->layer1/cached actual-sig))
       ;; 记录“语法可解析但语义非法”的寄存器写法（延后到验证阶段报错）
       (define bad-reg-element (find-invalid-reg-element operands))

       ;; === 阶段 1: 检查助记符 ===
       (define l1-classes (lookup-layer1-classes mnem))
       (cond
         [(null? l1-classes)
          (make-error 'mnemonic mnem actual-class actual-sig
                      (format "未知指令助记符: ~a" mnem)
                      (find-similar-mnemonics-hints mnem))]

         ;; === 阶段 2: 检查 Layer1 ===
         [(not (member actual-class l1-classes))
          (define actual-count (get-pre-count actual-class))
          (define actual-mem? (has-memory? actual-class))
          (define allowed-counts (remove-duplicates (map get-pre-count l1-classes)))
          (define any-allowed-mem? (ormap has-memory? l1-classes))
          (define msg
            (cond
              ;; 情况1: pre-count 相同但缺少内存操作数
              [(and (not actual-mem?) any-allowed-mem?
                    (member actual-count allowed-counts))
               (format "~a 缺少内存操作数 [...]" mnem)]
              ;; 情况2: pre-count 相同但不应有内存操作数
              [(and actual-mem? (not any-allowed-mem?)
                    (member actual-count allowed-counts))
               (format "~a 不需要内存操作数" mnem)]
              ;; 情况3: 常规数量不匹配
              [else
               (format "~a 有 ~a 个操作数，但支持: ~a 个"
                       mnem actual-count
                       (string-join (map number->string (sort allowed-counts <)) "/"))]))
          (define smart-hint (generate-smart-suggestion mnem operands actual-sig))
          (make-error 'layer1 mnem actual-class actual-sig
                      msg
                      (if smart-hint
                          (cons smart-hint (layer1-hints mnem actual-class l1-classes))
                          (layer1-hints mnem actual-class l1-classes)))]

         [else
          ;; === 阶段 3: 检查 Layer2 ===
          (define l2-sigs (lookup-layer2-sigs mnem actual-class))
          ;; 一个操作数可匹配多种模板类型 (标识符 dsb ish 既匹配屏障选项, 也按
          ;; 标号匹配立即数): 所有匹配的签名都参与后续阶段
          (define matching-sigs
            (for/list ([sig (in-list l2-sigs)]
                       #:when (signature-matches? actual-sig sig))
              sig))
          (define matching-sig (and (pair? matching-sigs) (car matching-sigs)))

          (cond
            [(not matching-sig)
             (if bad-reg-element
                 (make-invalid-reg-element-error mnem actual-class actual-sig bad-reg-element)
                 (make-error 'layer2 mnem actual-class actual-sig
                             (format "~a 操作数类型不匹配" mnem)
                             (layer2-hints mnem operands actual-sig actual-class l2-sigs)))]

            [bad-reg-element
             (make-invalid-reg-element-error mnem actual-class actual-sig bad-reg-element)]

            [else
             ;; === 阶段 4: 查找编码 (支持别名) ===
             (define-values (target-mnem transformed-ops candidate-encodings alias-error)
               (lookup-encodings-with-alias ins mnem actual-class matching-sigs operands))

             ;; === 阶段 4.5: 谓词限定符 (/m /z) 按编码筛选 ===
             ;; 同一签名下 /m 与 /z 是不同编码 (cpy Zd, Pg/Z|M, #imm), 逐个核对
             (define pred-checks
               (for/list ([enc (in-list candidate-encodings)])
                 (cons enc (validate-pred-quals-against-operands
                            (extract-pred-qualifiers-from-template (cadr enc))
                            transformed-ops))))
             (define encodings
               (for/list ([p (in-list pred-checks)] #:when (null? (cdr p))) (car p)))
             (define pred-errors
               (if (and (null? encodings) (pair? pred-checks)) (cdar pred-checks) '()))

             (cond
               [alias-error
                (make-error 'layer3 mnem actual-class actual-sig alias-error '())]

               [(pair? pred-errors)
                (make-error 'layer2 mnem actual-class actual-sig
                            (car pred-errors)  ; 第一个错误消息
                            (map (lambda (e) (hint:pred-qualifier (list-ref e 0) (list-ref e 1) (list-ref e 2)))
                                 (cdr pred-errors)))]  ; 其余作为提示

               [(null? encodings)
                (make-error 'layer3 mnem actual-class actual-sig
                            "未找到匹配的编码" '())]

               [else
                ;; === 阶段 5: 检查 Layer3 约束 ===
                ;; === 阶段 5: 检查 Layer3 约束 (字段、操作数位置、操作数间关系) ===
                (define operand-values (extract-immediate-values transformed-ops))
                (define violations
                  (for/list ([enc (in-list encodings)])
                    (cons enc (encoding-violations enc operand-values transformed-ops))))
                (define valid-encodings
                  (for/list ([v (in-list violations)] #:when (null? (cdr v))) (car v)))

                (cond
                  [(null? valid-encodings)
                   (define first-violations
                     (for/first ([v (in-list violations)] #:when (pair? (cdr v))) (cdr v)))
                   (define smart-hint (generate-smart-suggestion mnem operands actual-sig))
                   (make-error 'layer3 mnem actual-class actual-sig
                               (if first-violations
                                   (format-violation (car first-violations))
                                   "操作数值不满足编码约束")
                               (append (if smart-hint (list smart-hint) '())
                                       (violation-hints (append-map cdr violations))))]

                  [else
                   (validation-result #t #f mnem actual-class actual-sig
                                     valid-encodings #f '())])])])])]

      [_ (validation-result #f 'mnemonic #f 'c0 '() '()
                           "无效的指令结构" '())]))

  ;; 解析器读不了的源行能否按 MRS 语法通过 (报错时区分 "写法不支持" 与 "不合法")
  (define (mrs-accepts-line? text)
    (and (not (eq? mode 'legacy))
         (let ([t (instruction-text text)])
           (and t (eq? (car (validate-text (current-grammar) t)) 'ok)))))

  ;; 按 mode 校验一条指令。MRS 语法匹配的文本由 grammar/util/print.rkt
  ;; 从 AST 印出 (与 use-def、names.rkt 同一个翻译: 虚拟寄存器的代号、hs/lo、组写法
  ;; zN*k.T、元素下标、重定位), GNU 与 S 表达式输入一样
  (define (validate-instruction/mrs ins)
    (cond
      [(eq? mode 'legacy) (validate-instruction ins)]
      [else
       (define-values (normalized _spans) (instruction->text ins))
       (define mrs (validate-text (current-grammar) normalized))
       (define no-syntax? (eq? (car mrs) 'no-syntax))
       (define extension? (and no-syntax? (assembler-extension? ins)))
       (define legacy
         (and (or (eq? mode 'compare) extension?)
              (validate-instruction ins)))
       ;; 没有编码在语法上匹配: 只有所列的汇编器扩展写法取旧实现的判定, 其余报错
       (define result
         (if (and no-syntax? (not extension?))
             (validation-result #f 'layer1 (ast-ins-mnemonic ins) #f '() '()
                                "没有 MRS 编码在语法上匹配这条指令" '())
             (mrs->validation-result ins mrs legacy)))
       ;; compare: 判定不一致, 以及只经 'legacy 收下的 (MRS 语法外的写法)
       (when (and legacy (eq? mode 'compare)
                  (if (eq? (car mrs) 'no-syntax)
                      (validation-ok? legacy)
                      (not (eq? (validation-ok? legacy) (validation-ok? result)))))
         ((current-validation-disagreement) normalized legacy mrs))
       result]))

  ;; MRS 语法之外、clang 与 GNU as 都收的汇编器写法, 由旧实现判定; 只有两类:
  ;;   - custom-aliases.rktd 的键 (助记符、操作数类别、签名): bic 立即数、
  ;;     uxtb/uxth/uxtw Xd, Wn 等 (MRS 的别名, 如位域别名、mov 立即数, MRS 自己匹配,
  ;;     到不了这里)
  ;;   - memory-spec.rkt 的扩展: MRS 只列 [Xn, Xm] 的寄存器偏移也收 [Xn, Xm, LSL #0]
  ;;     (SVE 字节访存一类)
  ;; 原先任何没有 MRS 编码匹配的指令都取旧实现的判定 (fcmp s0, #1.0、
  ;; fcmeq v0.4s, v1.4s, #1 收下并输出)

  (define custom-alias-keys #f)

  (define (get-custom-alias-keys)
    (unless custom-alias-keys
      (set! custom-alias-keys
            (for/set ([d (in-list (file->list custom-aliases-path))])
              (match-define (list mnem (list class sig) _ _) d)
              (list mnem class sig))))
    custom-alias-keys)

  (define (assembler-extension? ins)
    (define sig (map classify-ast-operand (template-operands (ast-ins-operands ins))))
    (or (set-member? (get-custom-alias-keys)
                     (list (ast-ins-mnemonic ins) (layer2->layer1/cached sig) sig))
        (for/or ([op (in-list (ast-ins-operands ins))])
          (match op
            [(ast-mem _ (ast-reg 'x _ _ _ _ _ _) _ (ast-shift 'lsl 0 _) #f _) #t]
            [_ #f]))))

  (define (mrs->validation-result ins mrs legacy)
    (define operands (template-operands (ast-ins-operands ins)))
    (define sig (map classify-ast-operand operands))
    (define class (layer2->layer1/cached sig))
    (match mrs
      [(list 'no-syntax) legacy]
      [(list 'ok _ ...)
       (validation-result #t #f (ast-ins-mnemonic ins) class sig '() #f '())]
      [(list 'invalid msg _ ...)
       (validation-result #f 'layer3 (ast-ins-mnemonic ins) class sig '() msg '())]))

  ;; ============================================================
  ;; 带别名支持的编码查找
  ;; ============================================================

  ;; 查找编码，支持别名转换
  ;; sigs: 与操作数匹配的全部 Layer2 签名
  ;; 返回: (values target-mnem transformed-operands encodings alias-error)
  ;; alias-error: 别名自身操作数非法时的消息 (位域别名的移位量/lsb/width), 否则 #f
  (define (lookup-encodings-with-alias ins mnem class sigs operands)
    ;; 首先检查是否有别名转换 (按签名顺序取第一个)
    (define transform
      (for/or ([sig (in-list sigs)]) (lookup-alias-transform mnem class sig)))

    (cond
      [(and transform (member (cdr transform) '((bitfield) (movimm))))
       ;; 位域别名: immr/imms 与跨操作数范围由 bitfield-alias.rkt 计算;
       ;; mov 立即数: 可编码性由 mov-alias.rkt 判定
       (match (if (equal? (cdr transform) '(bitfield))
                  (bitfield-alias-rewrite mnem operands)
                  (mov-imm-rewrite (car transform) operands))
         [(list 'ok target-mnem transformed-ops)
          (values target-mnem transformed-ops
                  (lookup-transformed-encodings target-mnem transformed-ops) #f)]
         [(list 'error msg)
          (values mnem operands '() msg)]
         [#f
          (values mnem operands '() #f)])]

      [transform
       ;; 是别名，应用转换
       (define target-mnem (car transform))
       (define transformed-ops (apply-transform (cdr transform) operands ins))
       (values target-mnem transformed-ops
               (lookup-transformed-encodings target-mnem transformed-ops) #f)]

      [else
       ;; 不是别名，直接查找: 各匹配签名的编码之并
       (define encodings
         (remove-duplicates (append-map (lambda (sig) (lookup-encodings mnem class sig)) sigs)))
       (values mnem operands encodings #f)]))

  ;; 按转换后的操作数查找目标指令的编码
  ;; (负数立即数按 immediate 查编码, 取值交给 Layer3)
  (define (lookup-transformed-encodings target-mnem transformed-ops)
    (define transformed-sig
      (for/list ([op (in-list transformed-ops)])
        (define t (classify-ast-operand op))
        (if (eq? t 'negimm) 'immediate t)))
    (define transformed-class (layer2->layer1/cached transformed-sig))
    (lookup-encodings target-mnem transformed-class transformed-sig))

  ;; ============================================================
  ;; 谓词限定符验证
  ;; ============================================================

  ;; 谓词限定符缓存 (从编码规范加载)
  (define pred-qualifier-cache #f)

  (define (get-pred-qualifier-cache)
    (unless pred-qualifier-cache
      (set! pred-qualifier-cache (load-pred-qualifier-data)))
    pred-qualifier-cache)

  ;; 从 instruction-spec.rktd 提取谓词限定符要求
  (define (load-pred-qualifier-data)
    (if (file-exists? pred-qualifier-path)
        (with-input-from-file pred-qualifier-path
          (lambda ()
            (let loop ([h (make-hash)])
              (define datum (read))
              (if (eof-object? datum)
                  h
                  (let* ([enc-id (first datum)]
                         [mnem (second datum)]
                         [template (third datum)]
                         [quals (extract-pred-qualifiers-from-template template)])
                    (when (pair? quals)
                      (hash-set! h (list mnem template) quals))
                    (loop h))))))
        (make-hash)))

  ;; ============================================================
  ;; Layer3: 编码约束
  ;; ============================================================
  ;; 一个编码的约束有三类: 按编码字段 (constraint-db, 寄存器编号等), 按操作数
  ;; 位置 (spec 操作数表的 operands, 立即数), 操作数间关系 (操作数表的
  ;; relations)。依赖元素大小的约束由操作数列表代入 (operand-check.rkt)。

  ;; 编码的全部违规, 按出现顺序:
  ;;   (list 'value 名称 值 约束)               字段或位置约束 (约束已代入)
  ;;   (list 'tied 位置0起 字段名 regs-info)    绑定操作数
  ;;   (list 'message 文本)                      其他关系
  (define (encoding-violations enc field-values operands)
    (define enc-id (car enc))
    (define constraints (hash-ref (get-constraint-db) enc-id (hash)))
    (define table (hash-ref (get-operand-table-db) enc-id #f))
    (define positional (if table (car table) (hash)))
    (define relations (if table (cdr table) '()))
    (append
     (for*/list ([pair (in-list field-values)]
                 [c (in-value (value-constraint constraints positional (car pair) operands))]
                 #:when (and c (not (validate-constraint c (cdr pair)))))
       (list 'value (car pair) (cdr pair) c))
     (filter identity
             (for/list ([r (in-list relations)]) (relation-violation r operands)))))

  ;; 从整合表提取指令的 ARM 模板，转为 DSL 正例
  (define (get-usage-examples mnem)
    (define table (get-integrated-table))
    (define entry (hash-ref table mnem #f))
    (cond
      [(not entry) '()]
      [(pair? entry)
       ;; 文件加载格式: (mnem (l1 ((sig) enc ...) ...) ...)
       (define templates
         (for*/list ([l1-entry (in-list (cdr entry))]
                     #:when (pair? l1-entry)
                     [sig-entry (in-list (cdr l1-entry))]
                     #:when (and (pair? sig-entry) (pair? (cdr sig-entry)))
                     [enc (in-value (cadr sig-entry))]  ; 取第一个编码
                     #:when (and (list? enc) (>= (length enc) 2)))
           (cadr enc)))  ; 模板是编码的第2个元素
       (remove-duplicates
        (map (λ (t) (template->dsl-example mnem t)) templates))]
      [(hash? entry)
       ;; 运行时构建格式: hash[l1 -> hash[l2-key -> (listof enc)]]
       (define templates
         (for*/list ([(l1 l2-table) (in-hash entry)]
                     [(l2-key encs) (in-hash l2-table)]
                     #:when (pair? encs)
                     [enc (in-value (car encs))]  ; 取第一个编码
                     #:when (and (list? enc) (>= (length enc) 2)))
           (cadr enc)))
       (remove-duplicates
        (map (λ (t) (template->dsl-example mnem t)) templates))]
      [else '()]))

  ;; 生成 Layer1 提示
  (define (layer1-hints mnem actual allowed)
    (define actual-count (get-pre-count actual))
    (define allowed-counts (map get-pre-count allowed))
    (define base-hints
      (cond
        [(andmap (λ (c) (> c actual-count)) allowed-counts)
         (list (hint:operand-count 'too-few))]
        [(andmap (λ (c) (< c actual-count)) allowed-counts)
         (list (hint:operand-count 'too-many))]
        [(and (not (has-memory? actual)) (ormap has-memory? allowed))
         (list (validation-hint 'memory-required #t))]
        [(and (has-memory? actual) (not (ormap has-memory? allowed)))
         (list (validation-hint 'memory-not-allowed #t))]
        [else '()]))
    ;; 追加正例提示
    (define examples (get-usage-examples mnem))
    (if (pair? examples)
        (append base-hints (list (validation-hint 'usage-example examples)))
        base-hints))

  ;; 生成 Layer2 提示
  (define (layer2-hints mnem operands actual-sig actual-class l2-sigs)
    (define result '())

    ;; 首先检查智能建议（最有用）
    (define smart-hint (generate-smart-suggestion mnem operands actual-sig))
    (when smart-hint
      (set! result (cons smart-hint result)))

    ;; 检查添加 lsl 0 后是否可行
    (define suffix-hint (check-suffix-hint mnem actual-sig actual-class))
    (when suffix-hint
      (set! result (cons suffix-hint result)))

    ;; 类型不匹配提示 - 只取第一个匹配长度的签名
    (define same-len-sigs
      (filter (lambda (s) (= (length s) (length actual-sig))) l2-sigs))
    (when (pair? same-len-sigs)
      (define best-sig (select-best-signature actual-sig same-len-sigs))
      (for ([i (in-naturals)]
            [act (in-list actual-sig)]
            [exp (in-list best-sig)]
            #:unless (operand-type-compatible? act exp))
        (set! result (cons (hint:type-mismatch (add1 i) exp act) result))))

    ;; 追加正例提示
    (define examples (get-usage-examples mnem))
    (when (pair? examples)
      (set! result (cons (validation-hint 'usage-example examples) result)))

    (reverse result))

  ;; 检查添加 lsl 0 后缀是否能匹配
  (define (check-suffix-hint mnem actual-sig actual-class)
    ;; 构造带 lsl 0 的签名
    (define extended-sig (append actual-sig '(keyword immediate)))
    (define extended-class (layer2->layer1/cached extended-sig))

    (define l1-classes (lookup-layer1-classes mnem))
    (cond
      [(not (member extended-class l1-classes)) #f]
      [else
       (define l2-sigs (lookup-layer2-sigs mnem extended-class))
       (define matching-sig
         (for/first ([sig (in-list l2-sigs)]
                     #:when (signature-matches? extended-sig sig))
           sig))
       (if matching-sig
           (hint:suffix '(lsl 0))
           #f)]))

  ;; ============================================================
  ;; 相似助记符查找
  ;; ============================================================

  (define (find-similar-mnemonics-hints mnem)
    (define mnem-str (string-downcase (symbol->string mnem)))
    (define all-mnems-set (list->set (hash-keys (get-layer1-index))))

    (define valid-conds '("eq" "ne" "cs" "hs" "cc" "lo" "mi" "pl" "vs" "vc" "hi" "ls" "ge" "lt" "gt" "le" "al" "nv"))

    ;; 条件码建议
    (define cond-suggestions
      (let ([dot-pos (string-index-of mnem-str ".")])
        (if dot-pos
            (let* ([base (substring mnem-str 0 dot-pos)]
                   [suffix (substring mnem-str (add1 dot-pos))])
              (if (set-member? all-mnems-set (string->symbol base))
                  (for/list ([cond (in-list valid-conds)]
                             #:when (or (string-prefix? cond suffix)
                                        (string-prefix? suffix cond)
                                        (<= (string-edit-distance suffix cond) 1)))
                    (string->symbol (string-append base "." cond)))
                  '()))
            '())))

    ;; 拼写变体
    (define variants (generate-typo-variants mnem-str))
    (define matches
      (remove-duplicates
       (for/list ([v (in-list variants)]
                  #:when (set-member? all-mnems-set (string->symbol v)))
         (string->symbol v))))

    ;; 前缀匹配
    (define prefix-matches
      (for/list ([m (in-set all-mnems-set)]
                 #:when (let ([s (symbol->string m)])
                          (and (not (member m matches))
                               (or (string-prefix? s mnem-str)
                                   (and (> (string-length mnem-str) 2)
                                        (string-prefix? mnem-str s))))))
        m))

    (define all-suggestions
      (append cond-suggestions
              matches
              (take prefix-matches (min 3 (length prefix-matches)))))

    (if (pair? all-suggestions)
        (list (hint:similar-mnemonic (take all-suggestions (min 5 (length all-suggestions)))))
        '()))

  (syntax-validator-impl mrs-accepts-line? validate-instruction validate-instruction/mrs))

#lang racket

;; ============================================================
;; syntax/component/validator.rkt - 三层指令验证器 (规范化设计)
;; ============================================================
;;
;; 别名作为一等公民存在于 Layer1/2 索引中
;; Layer3 使用别名转换表进行编码查找

(require "../util/validator.rkt")   ; 纯定义 (P2b)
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
         (only-in "../util/sysreg.rkt" retired-sysreg-name?)
         "../../grammar/util/name-case.rkt"
         "../../grammar/util/literal-pool.rkt"
         "../../grammar/util/validate.rkt"
         "../../grammar/util/store.rkt"
         "../../grammar/util/syntax-text.rkt"
         "../../system/util/config.rkt")

(provide
  ;; 主验证函数 (validate-instruction、validate-instruction/text、mrs-accepts-line? 是
  ;; 接口的转发函数, 经当前系统)
  validate-instruction
  validate-instruction/text
  mrs-accepts-line?
  make-syntax-validator-implementation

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

;; 'compare 模式下判定不一致时的报告
(define (report-validation-disagreement text legacy mrs)
  (eprintf "validator: ~a: legacy=~a mrs=~a\n" text
           (if (validation-ok? legacy) "ok" (validation-result-error-message legacy))
           (match mrs
             [(list 'ok _ ...) "ok"]
             [(list 'no-syntax) "无 MRS 语法"]
             [(list 'invalid msg _ ...) msg])))

;; 接口的实现 (docs/system-design.md §2.2; driver/wiring.rkt 组装): 校验模式与三份数据文件来自
;; 节配置, 装载的表每个实例一份
(define (make-syntax-validator-implementation cfg)
  (define alias-transform-path (syntax-validator-config-alias-transform-file cfg))
  (define pred-qualifier-path (syntax-validator-config-instruction-spec-file cfg))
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

  ;; text: 指令所在的源行 (.for 展开后); #f 或不是本指令的文本时用 'legacy
  (define (validate-instruction/text ins text)
    (define normalized
      (and text (not (eq? mode 'legacy))
           (let ([t (instruction-text text)])
             (and t (regexp-match? (pregexp (string-append "^" (regexp-quote (symbol->string (ast-ins-mnemonic ins)))))
                                   t)
                  t))))
    (cond
      [(not normalized) (validate-instruction ins)]
      [else
       ;; 虚拟寄存器的替代编号从 0 起不成 (成对、对齐) 时, 试其他起点 (normalize.rkt)
       (define mrs0
         (let ([first (validate-text (current-grammar) normalized)])
           (if (or (eq? (car first) 'ok) (not (regexp-match? #px"(?<![a-z0-9_.])[xwbhsdqvzp]\\.[a-z_]" (string-downcase text))))
               first
               (or (for*/first ([b (in-list (cdr virtual-register-bases))]
                                [t (in-value (instruction-text text #:base b))]
                                [r (in-value (and t (validate-text (current-grammar) t)))]
                                #:when (and r (eq? (car r) 'ok)))
                     r)
                   first))))
       ;; 寄存器组 (GNU 输入的 z0*2.h、z.a*2.h): 源行改写不翻组写法 (原先报无 MRS 语法), 按 AST
       ;; 印出的文本 (grammar/util/print.rkt, 组写成列表, 虚拟组按组宽对齐取号) 再匹配一次。
       ;; 虚拟寄存器组在语义检查报不支持 (semantic/util/validate.rkt check-virtual-groups)
       (define mrs
         (if (and (eq? (car mrs0) 'no-syntax)
                  (for/or ([op (in-list (ast-ins-operands ins))])
                    (and (ast-reg? op) (ast-reg-group-size op) (> (ast-reg-group-size op) 1))))
             (let-values ([(printed _spans) (instruction->text ins)])
               (validate-text (current-grammar) printed))
             mrs0))
       (define legacy
         (and (or (eq? mode 'compare) (eq? (car mrs) 'no-syntax))
              (validate-instruction ins)))
       (define list-case (register-list-case-mismatch text))
       (define clang-spelling
         (let ([parts (source-instruction text)])
           (and parts (clang-rejected-immediate-spelling (car parts) (cdr parts)))))
       ;; 退役的系统寄存器名 (评审 3 V-12): 语法数据里仍是 <systemreg> 的候选
       (define retired-sysreg
         (let ([parts (source-instruction text)])
           (and parts (member (car parts) '("mrs" "msr" "mrrs" "msrr"))
                (for/first ([w (in-list (regexp-match* #px"[A-Za-z][A-Za-z0-9_]*" (cdr parts)))]
                            #:when (retired-sysreg-name? w))
                  w))))
       (define pool-error
         (match (let ([parts (source-instruction text)])
                  (and parts (literal-pool-operands (car parts) (string-downcase (cdr parts)))))
           [(cons 'error msg) msg]
           [_ #f]))
       (define name-case
         (let ([parts (source-instruction text)]
               [ops (ast-ins-operands ins)])
           (and parts
                (operand-name-case-mismatch (car parts) (cdr parts)
                                            (and (pair? ops) (ast-label? (last ops)))))))
       ;; 'mrs: 没有 MRS 编码在语法上匹配的行不收 (评审 1 R1-3/R3-3/R5-10: 原先回退旧实现,
       ;; 旧实现误收 fadd z0.s, p0/m, z0.s, #2.0、ptrue p0.s, #32、chkfeat x0 一类; 语料
       ;; crypto/asm 与 example 没有一条要靠回退)。'compare 仍回退, 供对照
       (define result
         (cond
           [list-case
            (validation-result #f 'layer3 (ast-ins-mnemonic ins) #f '() '()
                               (format "寄存器列表里元素后缀的大小写不一致 (clang 拒): ~a" list-case) '())]
           [pool-error
            (validation-result #f 'layer3 (ast-ins-mnemonic ins) #f '() '() pool-error '())]
           [clang-spelling
            (validation-result #f 'layer3 (ast-ins-mnemonic ins) #f '() '() clang-spelling '())]
           [retired-sysreg
            (validation-result #f 'layer3 (ast-ins-mnemonic ins) #f '() '()
                               (format "~a 是已退役的系统寄存器名 (LLVM 标为 retired; clang 与 GNU as 都拒)" retired-sysreg)
                               '())]
           [name-case
            (validation-result #f 'layer3 (ast-ins-mnemonic ins) #f '() '()
                               (format "~a 大小写混写 (GNU as 只收全小写或全大写)" name-case) '())]
           [(and (eq? (car mrs) 'no-syntax)
                 (or (eq? mode 'mrs) (ormap ast-form? (ast-ins-operands ins))))
            (validation-result #f 'layer1 (ast-ins-mnemonic ins) #f '() '()
                               (no-syntax-message normalized text) '())]
           [else (mrs->validation-result ins mrs legacy)]))
       ;; compare: 判定不一致, 以及只经 'legacy 收下的 (MRS 语法外的写法)
       (when (and legacy (eq? mode 'compare)
                  (if (eq? (car mrs) 'no-syntax)
                      (validation-ok? legacy)
                      (not (eq? (validation-ok? legacy) (validation-ok? result)))))
         (report-validation-disagreement normalized legacy mrs))
       result]))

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


  (syntax-validator-impl mrs-accepts-line? validate-instruction validate-instruction/text))

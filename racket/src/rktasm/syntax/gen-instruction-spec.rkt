#!/usr/bin/env racket
#lang racket

;; ============================================================
;; gen-instruction-spec.rkt
;; 从 MRS JSON 提取指令规范 - 唯一的核心数据生成器
;; ============================================================
;;
;; 生成: data/generated/instruction-spec.rktd

(require "extract/loader.rkt"
         "extract/syntax-variant.rkt"
         "constraint.rkt")

(provide extract-instruction-spec
         save-instruction-spec)

;; ============================================================
;; 提取指令规范
;; ============================================================

;; 指令规范条目: (encoding-id mnemonic template constraints)
(define (extract-instruction-spec json-path)
  (define json-data (read-instructions-json json-path))
  (define rules (get-assembly-rules json-data))
  (define a64 (get-a64-instruction-set json-data))

  (define specs '())

  (define (walk node)
    (match (hash-ref node '_type #f)
      ["Instruction.InstructionSet"
       (for-each walk (hash-ref node 'children '()))]
      ["Instruction.InstructionGroup"
       (for-each walk (hash-ref node 'children '()))]
      ["Instruction.Instruction"
       (define spec (process-instruction rules node))
       (when spec
         (set! specs (cons spec specs)))]
      [_ (void)]))

  (walk a64)
  (reverse specs))

;; 处理单条指令
(define (process-instruction rules node)
  (define encoding-id (hash-ref node 'name #f))
  (define assembly (hash-ref node 'assembly #f))
  (define encoding (hash-ref node 'encoding (hash)))

  (and encoding-id assembly (hash? assembly)
       (let ([mnemonic (extract-mnemonic* rules assembly)])
         (and mnemonic
              (let-values ([(operand-names syntax-class template)
                            (analyze-assembly* rules assembly)])
                (let* ([operand-fields (extract-operand-fields* assembly)]
                       [constraints (sve-bitmask-constraints
                                     (bitmask-constraints
                                      (narrow-32bit-constraints
                                       (extract-constraints* encoding) encoding)
                                      operand-fields)
                                     template)])
                  (list encoding-id mnemonic template
                        (append constraints
                                (operand-constraints rules node encoding constraints
                                                     template mnemonic)
                                (tied-constraints rules node))
                        operand-fields)))))))

;; ------------------------------------------------------------
;; 按操作数位置的立即数约束 ("@N", N 与 validator 的 immN 同号)
;; ------------------------------------------------------------
;; 只对两类编码生成: 带 ≥2 个 imm* 字段的 (否则 validator 按名字前缀取其中
;; 一个字段的范围去校验整个操作数), 以及立即数移位 (immh:immb, tsz*:imm*;
;; 移位量范围取决于元素大小)。操作数与字段的对应取自 MRS _meta.encoded_in;
;; 操作数位置按汇编符号的顶层逗号计数, 并核对模板该位置确是立即数。
(define left-shift-mnemonics
  '(shl sli sqshl uqshl sqshlu sshll ushll sshll2 ushll2
    lsl sshllb sshllt ushllb ushllt))

(define (operand-constraints rules node encoding constraints template mnemonic)
  (define field-widths (encoding-field-widths encoding))
  (define encoded-in (hash-ref (hash-ref node '_meta (hash)) 'encoded_in (hash)))
  (define imm-field-count
    (for/sum ([c (in-list constraints)]) (if (regexp-match? #rx"^imm" (car c)) 1 0)))
  (define positions (symbol-positions rules (hash-ref node 'assembly (hash))))
  (define parts (template-parts template))
  (define entries
    (for*/list ([(sym fields-json) (in-hash encoded-in)]
                [display (in-value (symbol->string sym))]
                [pos (in-value (hash-ref positions display #f))]
                #:when (and pos (<= pos (length parts))
                            (regexp-match? #rx"^[US]Integer" (list-ref parts (sub1 pos))))
                [fields (in-value (for/list ([f (in-list fields-json)])
                                    (hash-ref f 'value #f)))]
                #:when (andmap string? fields))
      (list pos display fields
            (regexp-match? #rx"^SInteger" (list-ref parts (sub1 pos))))))
  (define shift-encoding?
    (for/or ([e (in-list entries)])
      (shift-fields? (third e))))
  (if (or (>= imm-field-count 2) shift-encoding?)
      (for/list ([e (in-list entries)])
        (match-define (list pos display fields signed?) e)
        (list (format "@~a" pos)
              (operand-constraint mnemonic display fields signed?
                                  field-widths constraints)))
      '()))

(define (shift-fields? fields)
  (or (member "immh" fields)
      (and (ormap (lambda (f) (member f '("tszh" "tszl" "tsz" "tsize"))) fields)
           (ormap (lambda (f) (regexp-match? #rx"^imm" f)) fields))))

(define (operand-constraint mnemonic display fields signed? field-widths constraints)
  (define width (for/sum ([f (in-list fields)]) (hash-ref field-widths f 0)))
  (cond
    [(shift-fields? fields)
     `(shift-imm ,(if (memq mnemonic left-shift-mnemonics) 'left 'right))]
    ;; ADDG/SUBG #uimm6: 字段 imm6 是 offset/16
    [(and (memq mnemonic '(addg subg)) (equal? display "<uimm6>"))
     '(imm-range 0 1008 16)]
    [signed?
     `(imm-range ,(- (expt 2 (sub1 width))) ,(sub1 (expt 2 (sub1 width))) 1)]
    ;; 单字段: 沿用该字段的约束 (含 32 位位域的收窄)
    [(and (= (length fields) 1) (assoc (car fields) constraints))
     => cadr]
    [else `(imm-range 0 ,(sub1 (expt 2 width)) 1)]))

(define (encoding-field-widths encoding)
  (for*/hash ([field (in-list (hash-ref encoding 'values '()))]
              [name (in-value (hash-ref field 'name #f))]
              #:when name)
    (values name (hash-ref (hash-ref field 'range (hash)) 'width 0))))

;; 汇编符号的出现: (list 位置 display) 按出现顺序。位置 1 起: SPACE 之后第一个
;; 操作数, 括号外的每个 COMMA 进一位 ({Zn1, Zn2} 与 [Xn, #imm] 在 AST 里各是
;; 一个操作数)
(define (symbol-occurrences rules assembly)
  (define-values (acc _pos _depth)
    (for/fold ([acc '()] [pos 0] [depth 0])
              ([sym (in-list (hash-ref assembly 'symbols '()))])
      (define type (hash-ref sym '_type #f))
      (define rid (and (equal? type "Instruction.Symbols.RuleReference")
                       (hash-ref sym 'rule_id #f)))
      (define lit (and (equal? type "Instruction.Symbols.Literal")
                       (hash-ref sym 'value #f)))
      (cond
        [(string? lit)
         (values acc pos (+ depth
                            (length (regexp-match* #rx"[[{]" lit))
                            (- (length (regexp-match* #rx"[]}]" lit)))))]
        [(not rid) (values acc pos depth)]
        [(equal? rid "SPACE") (values acc 1 depth)]
        [(equal? rid "COMMA") (values acc (if (zero? depth) (add1 pos) pos) depth)]
        [(and (> pos 0) (rule-display rules rid))
         => (lambda (d) (values (cons (list pos d) acc) pos depth))]
        [else (values acc pos depth)])))
  (reverse acc))

;; display -> 第一次出现的操作数位置
(define (symbol-positions rules assembly)
  (for/fold ([h (hash)]) ([occ (in-list (symbol-occurrences rules assembly))])
    (if (hash-has-key? h (second occ)) h (hash-set h (second occ) (first occ)))))

;; ------------------------------------------------------------
;; 绑定操作数 ("=tied")
;; ------------------------------------------------------------
;; 破坏性操作 (and Zdn.T, Zdn.T, #imm; fadda <V><dn>, Pg, <V><dn>, Zm.T) 的两个
;; 操作数位置是同一个汇编符号且编码在同一个寄存器字段。按 MRS _meta.encoded_in
;; 判断; 汇编规则名相等不能作依据: <V><d>, <V><n> 两处都以类型前缀规则开头,
;; 寄存器号在 Rd/Rn
(define (register-field? f)
  (regexp-match? #rx"^[RVZP][a-z][a-z0-9]*$" f))

(define (tied-constraints rules node)
  (define encoded-in (hash-ref (hash-ref node '_meta (hash)) 'encoded_in (hash)))
  (define pos->field
    (for/fold ([h (hash)])
              ([occ (in-list (symbol-occurrences rules (hash-ref node 'assembly (hash))))])
      (match-define (list pos display) occ)
      (define fields
        (for/list ([f (in-list (hash-ref encoded-in (string->symbol display) '()))])
          (hash-ref f 'value #f)))
      (define reg (findf (lambda (f) (and (string? f) (register-field? f))) fields))
      ;; 键为 (字段 . 符号): <Ws>, <W(s+1)> 同在 Rs 但不是同一寄存器
      (if (and reg (not (hash-has-key? h pos))) (hash-set h pos (cons reg display)) h)))
  (define groups
    (for*/list ([key (in-list (sort (remove-duplicates (hash-values pos->field))
                                    string<? #:key (lambda (k) (string-append (car k) (cdr k)))))]
                [poss (in-value (sort (for/list ([(p k) (in-hash pos->field)]
                                                 #:when (equal? k key))
                                        p)
                                      <))]
                #:when (> (length poss) 1))
      (cons (car key) poss)))
  (if (null? groups)
      '()
      (list (list "=tied" `(tied ,@groups)))))

(define (rule-display rules rid)
  (define r (hash-ref rules (string->symbol rid) #f))
  (and (hash? r)
       (let ([d (hash-ref r 'display #f)])
         (and (string? d) d))))

(define (template-parts template)
  (if (and (string? template) (not (string=? (string-trim template) "")))
      (map string-trim (string-split template ","))
      '()))

;; 32 位位域/提取 (sf='0', N='0': UBFM/SBFM/BFM/EXTR 的 W 形式): ARM ARM 规定
;; immr<5>/imms<5> 须为 0, MRS 的 immr 字段值仍写作 'xxxxxx'; 收窄为 [0, 31]
(define (narrow-32bit-constraints constraints encoding)
  (define fixed
    (for/hash ([field (in-list (hash-ref encoding 'values '()))]
               #:when (hash-ref field 'name #f))
      (values (hash-ref field 'name)
              (hash-ref (hash-ref field 'value (hash)) 'value ""))))
  (if (and (equal? (hash-ref fixed "sf" #f) "'0'")
           (equal? (hash-ref fixed "N" #f) "'0'"))
      (for/list ([c (in-list constraints)])
        (if (member (car c) '("immr" "imms"))
            (list (car c) '(imm-range 0 31 1))
            c))
      constraints))

;; SVE 逻辑立即数 (AND/ORR/EOR/DUPM 的 imm13 = N:immr:imms): 位宽是 Zd 的元素大小
(define (sve-bitmask-constraints constraints template)
  (if (and (string? template) (regexp-match? #rx"^ZUInteger" template))
      (for/list ([c (in-list constraints)])
        (if (equal? (car c) "imm13")
            (list "imm13" '(bitmask-imm elem))
            c))
      constraints))

;; 逻辑立即数 (imm__bitmask_x / imm__bitmask_w 操作数): 汇编操作数是整个位掩码,
;; N:immr:imms 是它的编码而非取值范围; 用一条 bitmask-imm 约束替换 immr/imms
(define (bitmask-constraints constraints operand-fields)
  (define width
    (for/or ([f (in-list operand-fields)])
      (match (regexp-match #rx"^imm__bitmask_([xw])" f)
        [(list _ "x") 64]
        [(list _ "w") 32]
        [_ #f])))
  (if width
      (append (filter (lambda (c) (not (member (car c) '("immr" "imms")))) constraints)
              (list (list "imm__bitmask" `(bitmask-imm ,width))))
      constraints))

;; 提取约束
(define (extract-constraints* encoding)
  (define values (hash-ref encoding 'values '()))
  (for*/list ([field (in-list values)]
              [name (in-value (hash-ref field 'name #f))]
              #:when name
              [range (in-value (hash-ref field 'range (hash)))]
              [width (in-value (hash-ref range 'width #f))]
              #:when width
              [value-node (in-value (hash-ref field 'value (hash)))]
              [value-str (in-value (hash-ref value-node 'value ""))]
              #:when (variable-field? value-str)
              [constraint (in-value (field->constraint name width))]
              #:when constraint)
    (list name constraint)))

(define (variable-field? value-str)
  (and (string? value-str) (regexp-match? #rx"x" value-str)))

;; 字段到约束的映射
(define gpr-fields '("Rd" "Rn" "Rm" "Rt" "Rt2" "Rs" "Ra" "Rdn"))
(define simd-fields '("Vd" "Vn" "Vm" "Vt" "Vt2" "Va"))
(define sve-z-fields '("Zd" "Zn" "Zm" "Zt" "Za" "Zda" "Zdn" "Zdn1" "Zdn2" "Zt1" "Zt2"))
(define sve-p-fields '("Pd" "Pn" "Pm" "Pg" "Pt" "Pdm"))
(define sve-pn-fields '("PNg" "PNn" "PNd"))

(define (field->constraint name width)
  (define max-val (sub1 (expt 2 width)))
  (cond
    [(member name gpr-fields) `(reg-range 0 ,max-val)]
    [(member name simd-fields) `(reg-range 0 ,max-val)]
    [(member name sve-z-fields) `(reg-range 0 ,max-val)]
    [(member name sve-p-fields) `(reg-range 0 ,max-val)]
    [(member name sve-pn-fields) `(reg-range 0 ,max-val)]
    [(regexp-match? #rx"^imm" name) `(imm-range 0 ,max-val 1)]
    [(regexp-match? #rx"^off" name) `(imm-range 0 ,max-val 1)]
    [(string=? name "size") `(element-size B H S D)]
    [(string=? name "shift") `(imm-range 0 ,max-val 1)]
    [else #f]))

;; 提取操作数字段名序列 (用于检测绑定操作数)
;; 返回: (listof string) - 按操作数顺序的字段名
;; 例如: ("Zdn" "Pg" "Zdn" "Zm") - Zdn 出现两次表示绑定
(define (extract-operand-fields* assembly)
  (define symbols (get-symbol-list* assembly))
  (define fields '())
  (define after-space? #f)

  (for ([sym (in-list symbols)])
    (match (hash-ref sym '_type #f)
      ["Instruction.Symbols.RuleReference"
       (define rule-id (hash-ref sym 'rule_id #f))
       (when rule-id
         (cond
           [(equal? rule-id "SPACE")
            (set! after-space? #t)]
           [(and after-space?
                 (not (member rule-id '("COMMA" "OPT_SPACE" "hash")))
                 (operand-field? rule-id))
            (set! fields (cons rule-id fields))]))]
      [_ (void)]))

  (reverse fields))

;; 判断是否为操作数字段 (寄存器或立即数相关)
(define (operand-field? rule-id)
  (or (regexp-match? #rx"^[XWZBHSDQVP]" rule-id)  ; 寄存器
      (regexp-match? #rx"^imm" rule-id)            ; 立即数
      (regexp-match? #rx"^off" rule-id)            ; 偏移
      (regexp-match? #rx"^shift" rule-id)          ; 移位
      (member rule-id '("Rm" "Rn" "Rd" "Rt" "Rs" "Ra"))))

;; 从 syntax-variant.rkt 借用的辅助函数
(define (extract-mnemonic* rules assembly)
  (define symbols (get-symbol-list* assembly))
  (and (pair? symbols)
       (let ([first-sym (car symbols)])
         (match (hash-ref first-sym '_type #f)
           ["Instruction.Symbols.Literal"
            (string->symbol (string-downcase (hash-ref first-sym 'value "")))]
           [_ #f]))))

(define (get-symbol-list* assembly)
  (define symbols (hash-ref assembly 'symbols #f))
  (cond
    [(list? symbols) symbols]
    [(and (hash? symbols) (hash-ref symbols 'symbols #f)) => identity]
    [else '()]))

(define (analyze-assembly* rules assembly)
  (define db (build-syntax-variant-db rules
               (hash '_type "Instruction.InstructionSet"
                     'children (list (hash '_type "Instruction.Instruction"
                                          'name "temp"
                                          'assembly assembly)))))
  (define mnem (extract-mnemonic* rules assembly))
  (define variants (hash-ref db mnem '()))
  (if (pair? variants)
      (let ([v (car variants)])
        (values (extract-syntax-variant-operand-names v)
                (extract-syntax-variant-syntax-class v)
                (extract-syntax-variant-template v)))
      (values '() 'c0 "")))

;; ============================================================
;; 保存指令规范
;; ============================================================

(define (save-instruction-spec specs output-path)
  (call-with-output-file output-path
    (lambda (out)
      (fprintf out ";; ============================================================\n")
      (fprintf out ";; instruction-spec.rktd - 指令规范 (核心数据)\n")
      (fprintf out ";; ============================================================\n")
      (fprintf out ";;\n")
      (fprintf out ";; 格式: (encoding-id mnemonic template ((field constraint) ...) (operand-fields ...))\n")
      (fprintf out ";;\n")
      (fprintf out ";; operand-fields: 按操作数顺序的字段名列表\n")
      (fprintf out ";;   - 同一字段名出现多次表示绑定操作数 (必须使用同一寄存器)\n")
      (fprintf out ";;   - 例如 (\"Zdn\" \"Pg\" \"Zdn\" \"Zm\") 中 Zdn 出现两次，表示操作数 0 和 2 绑定\n")
      (fprintf out ";;\n")
      (fprintf out ";; 这是唯一的核心数据文件，其他数据可从此计算:\n")
      (fprintf out ";;   - Layer2 签名: 从 template 通过 parse-template-signature 计算\n")
      (fprintf out ";;   - Layer1 类别: 从 Layer2 签名通过 layer2->layer1 计算\n")
      (fprintf out ";;\n")
      (fprintf out ";; 生成命令:\n")
      (fprintf out ";;   racket syntax/gen-instruction-spec.rkt\n")
      (fprintf out ";;\n")
      (fprintf out ";; 总条目数: ~a\n" (length specs))
      (fprintf out ";; ============================================================\n\n")

      (for ([spec (in-list specs)])
        (fprintf out "~s\n" spec)))
    #:exists 'replace)

  (printf "已保存: ~a (~a 条记录)\n" output-path (length specs)))

;; ============================================================
;; 主程序
;; ============================================================

(module+ main
  (require racket/cmdline)

  (define json-path
    (make-parameter "AARCHMRS_OPENSOURCE_A_profile_FAT-2025-12/Instructions.json"))
  (define output-path
    (make-parameter "syntax/data/generated/instruction-spec.rktd"))

  (command-line
   #:program "gen-instruction-spec"
   #:once-each
   [("-j" "--json") path "Path to Instructions.json" (json-path path)]
   [("-o" "--output") path "Output file path" (output-path path)]
   #:args ()

   ;; 确保输出目录存在
   (define dir (path-only (output-path)))
   (when dir (make-directory* dir))

   (printf "从 ~a 提取指令规范...\n" (json-path))
   (define specs (extract-instruction-spec (json-path)))
   (save-instruction-spec specs (output-path))

   ;; 统计
   (printf "\n=== 统计 ===\n")
   (define mnemonics (remove-duplicates (map cadr specs)))
   (printf "总编码数: ~a\n" (length specs))
   (printf "助记符数: ~a\n" (length mnemonics))))

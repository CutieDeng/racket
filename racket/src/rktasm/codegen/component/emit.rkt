#lang racket

;; ============================================================
;; codegen/component/emit.rkt - 汇编文件生成 (高性能 printf 模式)
;; ============================================================
;;
;; 将内部 AST 转换为标准 ARM64 汇编格式 (.s 文件)
;;
;; 性能优化:
;;   - 直接写入端口，避免中间字符串分配
;;   - 缓存常用字符串
;;   - 使用 display/write-string 代替 format

(require "../util/emit.rkt")   ; 纯定义 (P2b)
(require "../../parser/util/ast.rkt"
         (only-in "../../parser/util/frontend.rkt" format-srcloc)
         "../../parser/util/comments.rkt"
         "../../semantic/util/control-flow.rkt"
         "../../semantic/util/branch-info.rkt"
         "../../syntax/util/operand-type.rkt"
         "../../syntax/util/sysreg.rkt"
         "../../pipeline/util/pipeline.rkt"
         "../../pipeline/util/regalloc/allocator.rkt"
         "../../pipeline/util/regalloc/abi.rkt"
         racket/pvector
         (only-in racket/intmap in-intmap-pairs)
         "../../pipeline/util/regalloc/types.rkt")

(provide
  ;; 配置
  (struct-out emit-config)
  default-emit-config
  apple-emit-config
  current-emit-config  ; 参数化配置
  make-debug-file-state
  current-debug-file-state
  call-with-fresh-debug-file-state
  emit-debug-text-begin
  emit-debug-text-end
  emit-debug-dwarf-footer

  ;; 单元素输出 (返回字符串，兼容旧 API)
  emit-reg            ; ast-reg → string
  emit-operand        ; ast-node → string
  emit-instruction    ; ast-ins → string
  emit-directive      ; ast-directive → string

  ;; 函数输出
  emit-function       ; asm-function → string
  emit-function/result ; pipeline-result → string

  ;; 高性能端口输出 (直接写入，无中间字符串)
  emit-function/port       ; asm-function port → void
  emit-module/port         ; cfg port → void

  ;; 完整文件输出
  emit-module         ; cfg → string
  emit-to-file        ; cfg path → void
  emit-to-port        ; cfg port → void

  ;; 工具
  format-label        ; symbol → string (根据配置添加前缀)
  indent-line)

(define (debug-reg-id->name r)
  (define prefix
    (case (reg-id-class r)
      [(gpr) (if (<= (reg-id-width r) 32) "w" "x")]
      [(fpr) (case (reg-id-width r)
               [(8) "b"]
               [(16) "h"]
               [(32) "s"]
               [(64) "d"]
               [else "q"])]
      [(predicate) "p"]
      [else "?"]))
  (if (reg-id-virtual? r)
      (format "~a.~a" prefix (reg-id-id r))
      (format "~a~a" prefix (reg-id-id r))))

(define (debug-internal-reg-id? r)
  (and (reg-id-virtual? r)
       (symbol? (reg-id-id r))
       (regexp-match? #rx"^__asmp_" (symbol->string (reg-id-id r)))))

(define (debug-alloc-record-empty? record)
  (define alloc (hash-ref record 'allocation #f))
  (or (not alloc)
      (and (reg-om-empty? (alloc-result-assignment alloc))
           (reg-om-empty? (alloc-result-coalesced alloc))
           (= (pvector-length (alloc-result-spilled alloc)) 0))))

(define (debug-allocation-records fn)
  (define records (fn-get-info fn 'debug-reg-maps '()))
  (define non-empty
    (filter (lambda (record) (not (debug-alloc-record-empty? record)))
            records))
  (if (null? non-empty) records non-empty))

(define (debug-resolve-coalesced reg coalesced)
  (let loop ([r reg] [seen (set)])
    (cond
      [(set-member? seen r) r]
      [(reg-om-ref coalesced r #f)
       => (lambda (next) (loop next (set-add seen r)))]
      [else r])))

(define (debug-register-byte-size reg)
  (case (reg-id-class reg)
    [(gpr) (if (<= (reg-id-width reg) 32) 4 8)]
    [(fpr) (case (reg-id-width reg)
             [(8) 1]
             [(16) 2]
             [(32) 4]
             [(64) 8]
             [else 16])]
    [else #f]))

(define (debug-dwarf-reg-number reg phys)
  (case (reg-id-class reg)
    [(gpr) phys]
    [(fpr) (+ 64 phys)]
    [else #f]))

(define (debug-record-view-specs record)
  (for/list ([view (in-list (hash-ref record 'views '()))]
             #:unless (debug-internal-reg-id? (hash-ref view 'reg)))
    (debug-variable-spec (hash-ref view 'reg)
                         (hash-ref view 'name)
                         (hash-ref view 'byte-size))))

(define (debug-fallback-variable-specs alloc)
  (define assignment (alloc-result-assignment alloc))
  (define coalesced (alloc-result-coalesced alloc))
  (define assigned-regs
    (for/list ([kv (in-reg-om assignment)]
               #:when (reg-id-virtual? (car kv)))
      (car kv)))
  (define coalesced-regs
    (for/list ([kv (in-reg-om coalesced)]
               #:when (reg-id-virtual? (car kv)))
      (car kv)))
  (define candidate-regs
    (filter (lambda (reg) (not (debug-internal-reg-id? reg)))
            (remove-duplicates (append assigned-regs coalesced-regs))))
  (for/list ([reg (in-list candidate-regs)])
    (debug-variable-spec reg
                         (debug-reg-id->name reg)
                         (or (debug-register-byte-size reg) 8))))

(define (debug-variable-specs record alloc)
  (define view-specs (debug-record-view-specs record))
  (define view-names
    (for/set ([spec (in-list view-specs)])
      (debug-variable-spec-name spec)))
  (define view-regs
    (for/set ([spec (in-list view-specs)])
      (debug-variable-spec-reg spec)))
  (append
   view-specs
   (for/list ([spec (in-list (debug-fallback-variable-specs alloc))]
              #:unless (or (set-member? view-regs (debug-variable-spec-reg spec))
                            (set-member? view-names (debug-variable-spec-name spec))))
     spec)))

(define (debug-record->variables record)
  (define alloc (hash-ref record 'allocation #f))
  (define abi (hash-ref record 'effective-abi #f))
  (if (and alloc abi)
      (let* ([assignment (alloc-result-assignment alloc)]
             [coalesced (alloc-result-coalesced alloc)]
             [specs (debug-variable-specs record alloc)])
        (filter
         values
         (for/list ([spec (in-list specs)])
           (define reg (debug-variable-spec-reg spec))
           (define resolved (debug-resolve-coalesced reg coalesced))
           (define color
             (cond
               [(reg-id-physical? resolved)
                (abi-reg->color abi (reg-id-class resolved) (reg-id-id resolved))]
               [else
                (reg-om-ref assignment resolved #f)]))
           (define phys
             (and color
                  (abi-color->reg abi (reg-id-class resolved) color)))
           (define dwarf-reg
             (and phys (debug-dwarf-reg-number reg phys)))
           (and dwarf-reg
                (debug-variable (debug-variable-spec-name spec)
                                (debug-variable-spec-byte-size spec)
                                dwarf-reg)))))
      '()))

(define (debug-register-function!/port fn low-label high-label port)
  (define state (current-debug-file-state))
  (when (and state
             (emit-config-emit-debug-info? (current-emit-config)))
    (define new-vars
      (append-map debug-record->variables
                  (debug-allocation-records fn)))
    (define deduped
      (for/fold ([vars '()]
                 [names (set)]
                 #:result (reverse vars))
                ([var (in-list new-vars)])
        (define name (debug-variable-name var))
        (if (set-member? names name)
            (values vars names)
             (values (cons var vars) (set-add names name)))))
    (set-debug-file-state-functions!
     state
     (append (debug-file-state-functions state)
             (list (debug-function (fn-debug-display-name fn)
                                   low-label
                                   high-label
                                   deduped))))))

;; 直接写入端口版本
(define (emit-instruction/port ins port)
  (match-define (ast-ins mnem suffix operands ins-loc) ins)
  (define config (current-emit-config))
  (when (eq? (emit-config-syntax config) 'apple)
    (define bad (apple-relocation-violation mnem operands))
    (when bad (error 'emit "~a: ~a" (format-srcloc ins-loc) bad)))

  ;; 缩进
  (port-write-string port (emit-config-indent config))

  ;; 助记符
  (port-display port mnem)
  (when suffix
    (port-write-string port ".")
    (port-display port suffix))

  ;; 操作数
  ;; 注意: shift/extend 操作数后面的 amount 用空格分隔，不用逗号
  (unless (null? operands)
    (port-write-string port " ")
    (for ([op (in-list operands)]
          [prev (in-list (cons #f operands))]  ; 前一个操作数
          [i (in-naturals)])
      ;; 在操作数之间加逗号，但 shift/extend 后面只加空格
      (when (> i 0)
        (if (or (ast-shift? prev) (ast-extend? prev))
            (port-write-string port " ")    ; 空格: LSL #16
            (port-write-string port ", "))) ; 逗号: w1, #123
      ;; 立即数位置的 GNU 重定位后面跟移位时写 # (add x0, x0, #:lo12:sym, lsl #12; 不写 #
      ;; clang 报 invalid operand)
      (when (and (ast-label? op) (ast-label-reloc op)
                 (eq? (emit-config-syntax config) 'gnu)
                 (ormap ast-shift? operands))
        (port-write-string port "#"))
      (if (sysreg-operand? mnem op operands)
          ;; 具名系统寄存器发射时翻成结构式 Sx_x_Cx_Cx_x(下游汇编器都认,
          ;; 不依赖它是否认识新名字如 CNTVCTSS_EL0);结构式/未知名原样输出
          (let ([nm (operand-name op)])
            (port-write-string port
                               (or (sysreg->structural nm)
                                   (if (symbol? nm) (symbol->string nm) (format "~a" nm)))))
          (emit-operand/port op port))))

  ;; 源尾注释透传（侧表非空时按 loc 反查；见 parser/comments.rkt）
  (let ([comment (and (srcloc? ins-loc)
                      (source-comment-ref (srcloc-source ins-loc)
                                          (srcloc-line ins-loc)))])
    (when comment
      (port-write-string port "    ")
      (port-write-string port (emit-comment-prefix config))
      (port-write-string port " ")
      (port-write-string port comment))))

;; 返回字符串版本 (兼容)
(define (emit-instruction ins)
  (define out (open-output-string))
  (emit-instruction/port ins out)
  (get-output-string out))

;; ============================================================
;; 函数输出 (高性能端口版本)
;; ============================================================

(define (emit-function/port fn port)
  (if (current-debug-file-state)
      (emit-function/port* fn port)
      (call-with-fresh-debug-file-state
       (lambda () (emit-function/port* fn port)))))

(define (emit-function/port* fn port)
  (define config (current-emit-config))
  (define prefix (emit-config-label-prefix config))
  (define fn-name (asm-function-name fn))
  (define merge-labels? (emit-config-merge-colocated-labels? config))
  (define debug-low-label (asm-symbol-token fn-name prefix))
  (define debug-high-label (debug-function-end-label fn-name))
  (debug-register-function!/port fn debug-low-label debug-high-label port)

  ;; 收集函数内的所有局部标签
  (define local-labels
    (for/set ([kv (in-hash-pairs (asm-function-label->id fn))])
      (car kv)))

  ;; Map every known label to the primary label printed for its basic block.
  (define label-aliases
    (for/hash ([kv (in-hash-pairs (asm-function-label->id fn))])
      (define label (car kv))
      (define bbid (cdr kv))
      (values label (or (fn-get-label fn bbid) label))))

  ;; 计算需要合并的标签 (入口块的局部标签，且不等于函数名)
  (define entry-id (asm-function-entry fn))
  (define entry-label
    (and entry-id (fn-get-label fn entry-id)))
  (define labels-to-merge
    (if (and merge-labels? entry-label (not (eq? entry-label fn-name)))
        (set entry-label)
        (set)))

  ;; 预计算所有标签的唯一映射 (处理转换后可能重名的情况)
  (define-values (label-id-map _used)
    (for/fold ([ids (hash)]
               [used-names (set)])
              ([label (in-set local-labels)])
      (define sanitized (sanitize-symbol label))
      (define unique-name
        (if (set-member? used-names sanitized)
            ;; 需要添加后缀
            (let loop ([i 1])
              (define candidate (format "~a_~a" sanitized i))
              (if (set-member? used-names candidate)
                  (loop (add1 i))
                  candidate))
            sanitized))
      (values (hash-set ids label unique-name)
              (set-add used-names unique-name))))

  ;; 设置当前函数上下文
  (parameterize ([current-function-name fn-name]
                 [current-function-labels local-labels]
                 [current-function-label-aliases label-aliases]
                 [merged-labels labels-to-merge]
                 [local-label-ids label-id-map]
                 [current-cfi-state (make-cfi-state)])

    ;; 获取函数对齐属性
    ;; = max(用户指定的对齐, 函数内部最大对齐)
    (define user-align (fn-get-info fn 'align 2))
    (define internal-align (fn-get-info fn 'max-internal-align 2))
    (define fn-align (max user-align internal-align))

    ;; 函数头 - 仅在有 (export) 属性时输出 .globl
    (define is-export? (fn-get-info fn 'export #f))
    (define visibility (fn-get-info fn 'visibility #f))
    (define binding (fn-get-info fn 'binding #f))
    (when (and is-export? (not (eq? visibility 'local)))
      (emit-symbol-binding/port fn-name binding port prefix config)
      (emit-symbol-visibility/port fn-name visibility port prefix config))

    ;; 对齐指令 (使用函数属性或默认值)
    (port-write-string port ".p2align ")
    (port-display port fn-align)
    (port-newline port)

    (emit-asm-symbol/port fn-name port prefix)
    (port-write-string port ":")
    (port-newline port)

    (when (emit-config-emit-cfi? config)
      (port-write-string port ".cfi_startproc")
      (port-newline port)
      (emit-cfi-def-cfa/port 'sp 0 port))

    ;; 按基本块顺序输出
    (define visited (make-hash))

    (define (ins-branch-info ins)
      (and (ast-ins? ins)
           (let ([info (branch-instruction? ins)])
             (and (branch-info? info) info))))

    (define (ins-return? ins)
      (define info (ins-branch-info ins))
      (and info (branch-info-is-return? info)))

    (define (ins-unconditional-branch? ins)
      (define info (ins-branch-info ins))
      (and info (eq? (branch-info-branch-type info) 'unconditional)))

    (define (ins-conditional-branch? ins)
      (define info (ins-branch-info ins))
      (and info (eq? (branch-info-branch-type info) 'conditional)))

    (define (branch-target-label ins)
      (and (ins-branch-info ins)
           (let ([target (extract-branch-target ins)])
             (and target
                  (eq? (target-info-kind target) 'label)
                  (target-info-value target)))))

    (define (skip-terminal-branch? block succs)
      (and (= (length succs) 1)
           (not (hash-has-key? visited (bb-id-val (car succs))))
           (let* ([instructions (basic-block-instructions block)]
                  [n (pvector-length instructions)])
             (and (> n 0)
                  (let* ([last-ins (pvector-ref instructions (sub1 n))]
                         [target (branch-target-label last-ins)]
                         [target-id (and target (fn-get-id fn target))])
                    (and target-id
                         (= (bb-id-val target-id)
                            (bb-id-val (car succs)))))))))

    (define (block-last-instruction block)
      (define instructions (basic-block-instructions block))
      (define n (pvector-length instructions))
      (and (> n 0) (pvector-ref instructions (sub1 n))))

    (define (conditional-fallthrough block succs)
      (define last-ins (block-last-instruction block))
      (and (ast-ins? last-ins)
           (ins-conditional-branch? last-ins)
           (let* ([target (branch-target-label last-ins)]
                  [target-id (and target (fn-get-id fn target))])
             (for/first ([succ (in-list succs)]
                         #:unless (and target-id
                                       (= (bb-id-val succ)
                                          (bb-id-val target-id))))
               succ))))

    (define (implicit-fallthrough block succs)
      (define last-ins (block-last-instruction block))
      (cond
        [(not (ast-ins? last-ins)) (and (= (length succs) 1) (car succs))]
        [(ins-return? last-ins) #f]
        [(ins-unconditional-branch? last-ins) #f]
        [(ins-conditional-branch? last-ins) (conditional-fallthrough block succs)]
        [else (and (= (length succs) 1) (car succs))]))

    (define (ordered-successors block succs)
      (define fallthrough (conditional-fallthrough block succs))
      (if fallthrough
          (cons fallthrough
                (filter (lambda (succ)
                          (not (= (bb-id-val succ) (bb-id-val fallthrough))))
                        succs))
          succs))

    (define (emit-synthetic-branch-to target-bbid)
      (define label (fn-get-label fn target-bbid))
      (when label
        (emit-instruction/port
         (ast-ins 'b #f (list (ast-label label #f 0 no-srcloc)) no-srcloc)
         port)
        (port-newline port)))

    ;; BFS 遍历基本块
    (define (emit-block bb-id)
      (unless (hash-has-key? visited (bb-id-val bb-id))
        (hash-set! visited (bb-id-val bb-id) #t)
        (define block (fn-get-block fn (bb-id-val bb-id)))
        (when block
          (define succs (fn-successors fn bb-id))
          (define skip-last-branch? (skip-terminal-branch? block succs))
          ;; 标签
          (define label (fn-get-label fn bb-id))
          (when label
            ;; 跳过: 函数名标签、被合并的标签
            (unless (or (eq? label fn-name)
                        (set-member? labels-to-merge label))
              ;; 输出局部标签 (L<func>$<label>:)
              (port-write-string port (make-local-label fn-name label))
              (port-write-string port ":")
              (port-newline port)))

          ;; 指令
          (define instructions (basic-block-instructions block))
          (for ([ins (in-pvector instructions)]
                [i (in-naturals)])
            (cond
              [(ast-ins? ins)
               ;; 检查是否跳过冗余指令
               (unless (or (and skip-last-branch?
                                (= i (sub1 (pvector-length instructions))))
                           (and (emit-config-skip-redundant-mov? config)
                                (redundant-instruction? ins)))
                 (emit-debug-loc/port ins port)
                 (emit-instruction/port ins port)
                 (port-newline port)
                 (emit-cfi-after-ins/port ins port))]
              [(ast-directive? ins)
               (when (emit-directive/port ins port)
                 (port-newline port))]))

          (define fallthrough (implicit-fallthrough block succs))
          (when (and fallthrough
                     (hash-has-key? visited (bb-id-val fallthrough)))
            (emit-synthetic-branch-to fallthrough))

          ;; 后继块
          (for ([succ (in-list (ordered-successors block succs))])
            (emit-block succ)))))

    ;; 只有非空函数才输出基本块
    (when entry-id
      (emit-block entry-id))
    ;; 控制流到不了、但标号被指令引用的块 (adrp/add :lo12:/adr/ldr 字面量取地址, 或别的
    ;; 块里的分支) 也输出, 按块号 (源码顺序); 原先只输出从入口可达的块, 引用它们的指令
    ;; 指向不存在的标号 (评审 2 期间发现: adrp x0, 1f 而 1: 被 b 1f+4 跳过)
    (define referenced-ids
      (sort (remove-duplicates
             (for*/list ([kv (in-intmap-pairs (asm-function-blocks fn))]
                         [ins (in-pvector (basic-block-instructions (cdr kv)))]
                         #:when (ast-ins? ins)
                         [l (in-list (instruction-label-operands ins))]
                         [id (in-value (fn-get-id fn (ast-label-name l)))]
                         #:when id)
               (bb-id-val id)))
            <))
    (for ([k (in-list referenced-ids)])
      (emit-block (bb-id k)))

    (when (emit-config-emit-cfi? config)
      (port-write-string port ".cfi_endproc")
      (port-newline port))
    (emit-debug-text-label/port debug-high-label port)))

;; 返回字符串版本 (兼容)
(define (emit-function fn)
  (define out (open-output-string))
  (emit-function/port fn out)
  ;; 移除末尾的换行符以保持与旧 API 兼容
  (define result (get-output-string out))
  (if (and (> (string-length result) 0)
           (char=? (string-ref result (sub1 (string-length result))) #\newline))
      (substring result 0 (sub1 (string-length result)))
      result))

;; 从 pipeline-result 输出
(define (emit-function/result result)
  (emit-function (pipeline-result-function result)))

;; ============================================================
;; 模块输出 (高性能端口版本)
;; ============================================================

(define (emit-module/port cfg port)
  (if (current-debug-file-state)
      (emit-module/port* cfg port)
      (call-with-fresh-debug-file-state
       (lambda () (emit-module/port* cfg port)))))

(define (emit-module/port* cfg port)
  (define config (current-emit-config))
  (define comment-prefix (emit-comment-prefix config))

  ;; 文件头
  (port-write-string port comment-prefix)
  (port-write-string port " Generated by asmp")
  (port-newline port)
  (port-write-string port comment-prefix)
  (port-write-string port " Syntax: ")
  (port-display port (emit-config-syntax config))
  (port-newline port)
  (port-newline port)
  (port-write-string port ".text")
  (port-newline port)
  (port-newline port)
  (emit-debug-text-begin/port port)

  ;; 所有函数
  (for ([i (in-range (cfg-function-count cfg))])
    (define fn (cfg-get-function cfg i))
    (when (and fn (not (fn-get-info fn 'inline-only #f)))
      (emit-function/port fn port)
      (port-newline port)))

  (emit-debug-text-end/port port)
  (emit-module-items/port (cfg-get-info cfg 'module-items '()) port)
  (emit-debug-dwarf-footer/port port)
  (when (eq? (emit-config-syntax config) 'apple)
    (port-write-string port ".subsections_via_symbols")
    (port-newline port)))

;; 返回字符串版本 (兼容)
(define (emit-module cfg)
  (define out (open-output-string))
  (emit-module/port cfg out)
  (get-output-string out))

;; 输出到文件 (使用高性能端口版本)
(define (emit-to-file cfg path #:config [config (current-emit-config)])
  (parameterize ([current-emit-config config])
    (call-with-output-file path
      (lambda (out)
        (emit-module/port cfg out))
      #:exists 'truncate/replace)))

;; 输出到端口 (使用高性能端口版本)
(define (emit-to-port cfg port #:config [config (current-emit-config)])
  (parameterize ([current-emit-config config])
    (emit-module/port cfg port)))

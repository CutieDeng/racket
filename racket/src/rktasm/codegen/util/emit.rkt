#lang racket

;; 由 codegen/component/emit.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出

(require "../../parser/util/ast.rkt"
         "../../parser/util/comments.rkt"
         (only-in "../../parser/util/sections.rkt" default-text-section?)
         "../../semantic/util/control-flow.rkt"
         "../../semantic/util/branch-info.rkt"
         (only-in "../../semantic/util/frame-pointer.rkt" fp-reg?)
         "../../syntax/util/operand-type.rkt"
         "../../syntax/util/sysreg.rkt"
         "../../pipeline/util/pipeline.rkt"
         racket/pvector
         "../../pipeline/util/regalloc/types.rkt")

(provide apple-relocation-violation
         instruction-label-operands
         (struct-out emit-config)
         default-emit-config
         apple-emit-config
         current-emit-config
         (struct-out debug-variable)
         (struct-out debug-variable-spec)
         (struct-out debug-function)
         (struct-out debug-file-state)
         make-debug-file-state
         current-debug-file-state
         call-with-fresh-debug-file-state
         make-cfi-state
         current-cfi-state
         emit-comment-prefix
         asm-symbol-token
         emit-asm-symbol/port
         emit-symbol-visibility/port
         emit-symbol-binding/port
         port-write-string
         port-newline
         port-display
         debug-function-end-label
         emit-debug-text-label/port
         emit-debug-text-begin/port
         emit-debug-text-end/port
         emit-debug-text-begin
         emit-debug-text-end
         emit-debug-dwarf-footer/port
         emit-debug-dwarf-footer
         emit-debug-loc/port
         emit-cfi-def-cfa/port
         emit-cfi-after-ins/port
         emit-reg
         emit-operand/port
         emit-operand
         redundant-instruction?
         sysreg-operand?
         operand-name
         emit-directive/port
         emit-directive
         current-function-name
         current-function-labels
         current-function-label-aliases
         merged-labels
         local-label-ids
         make-local-label
         emit-module-items/port
         format-label
         indent-line)
        ; string → string

;; ============================================================
;; 配置
;; ============================================================

(struct emit-config
  (syntax             ; 'gnu | 'apple - 汇编器语法
   indent             ; string - 指令缩进 (默认 "    ")
   label-prefix       ; string - 标签前缀 (Apple: "_", GNU: "")
   comment-char       ; char - 注释字符 (默认 #\;, Apple 也支持 //)
   emit-debug-info?   ; boolean - 是否输出调试信息
   emit-cfi?          ; boolean - 是否输出 CFI 指令
   align-operands?    ; boolean - 是否对齐操作数列
   skip-redundant-mov? ; boolean - 跳过冗余 mov (如 mov x0, x0)
   max-line-width     ; integer - 最大行宽 (用于注释换行)
   merge-colocated-labels?) ; boolean - 合并同位置的标签 (入口块局部标签合并到函数名)
  #:transparent)

(define default-emit-config
  (emit-config
   'gnu               ; GNU as 语法
   "    "             ; 4 空格缩进
   ""                 ; 无标签前缀
   #\;                ; 分号注释
   #f                 ; 不输出调试信息
   #f                 ; 不输出 CFI
   #f                 ; 不对齐操作数
   #f                 ; 不跳过冗余 mov (保留用户指令)
   80                 ; 80 列宽
   #f))               ; 不合并同位置标签

(define apple-emit-config
  (emit-config
   'apple             ; Apple as 语法
   "    "             ; 4 空格缩进
   "_"                ; 下划线前缀
   #\;                ; 分号注释
   #f                 ; 不输出调试信息
   #f                 ; 不输出 CFI
   #f                 ; 不对齐操作数
   #f                 ; 不跳过冗余 mov (保留用户指令)
   80                 ; 80 列宽
   #f))               ; 不合并同位置标签

;; 当前配置 (参数化)
(define current-emit-config (make-parameter default-emit-config))

;; .file/.loc emission state. A module should share one state so every source
;; file gets one stable numeric id across all emitted functions.
(struct debug-variable
  (name byte-size dwarf-reg)
  #:transparent)

(struct debug-variable-spec
  (reg name byte-size)
  #:transparent)

(struct debug-function
  (name low-label high-label variables)
  #:transparent)

(struct debug-file-state
  (source->id next-id last-loc functions
   other-ranges)   ; 默认 .text 之外的函数: (低标号 . 高标号), CU 的地址范围要列它们 (评审 3 F-14)
  #:mutable
  #:transparent)

(define (make-debug-file-state)
  (debug-file-state (make-hash) 1 #f '() '()))

(define current-debug-file-state (make-parameter #f))

(define (call-with-fresh-debug-file-state thunk)
  (parameterize ([current-debug-file-state (make-debug-file-state)])
    (thunk)))

;; sp = CFA + sp-offset + sp-vl·VL (字节与 VL 两部分, addvl 改后者);
;; CFA = cfa-reg + cfa-offset + cfa-vl·VL
(struct cfi-state
  (sp-offset cfa-reg cfa-offset sp-vl cfa-vl)
  #:mutable
  #:transparent)

(define (make-cfi-state)
  (cfi-state 0 #f 0 0 0))

(define current-cfi-state (make-parameter #f))

;; ============================================================
;; 缓存的字符串常量
;; ============================================================

(define *reg-prefix-cache*
  (hasheq 'x "x" 'w "w" 'z "z" 'v "v" 'p "p" 'pn "pn"
          'b "b" 'h "h" 's "s" 'd "d" 'q "q"))

(define (reg-kind->asm-prefix kind)
  (hash-ref *reg-prefix-cache* kind "?"))

(define (emit-comment-prefix config)
  (case (emit-config-syntax config)
    [(gnu) "//"]
    [else (string (emit-config-comment-char config))]))

(define register-like-name
  #px"^(?i:[xwbhsdqvzp][0-9]{1,2}|pn[0-9]{1,2}|xzr|wzr|sp|wsp|fp|lr|za|zt0|ffr)$")

(define (asm-symbol-token name [prefix ""])
  (define raw (string-append prefix (if (symbol? name) (symbol->string name) (~a name))))
  ;; 与寄存器同名的符号也加引号 (评审 2 F-10: bl "x0" 原先输出 bl x0, llvm-mc 拒)
  (if (and (regexp-match? #rx"^[A-Za-z_.$][A-Za-z0-9_.$]*$" raw)
           (not (regexp-match? register-like-name raw)))
      raw
      (let ([out (open-output-string)])
        (write raw out)
        (get-output-string out))))

(define (emit-asm-symbol/port name port [prefix ""])
  (port-write-string port (asm-symbol-token name prefix)))

(define (emit-symbol-visibility/port fn-name visibility port prefix config)
  (case visibility
    [(hidden)
     (case (emit-config-syntax config)
       [(apple)
        (port-write-string port ".private_extern ")
        (emit-asm-symbol/port fn-name port prefix)
        (port-newline port)]
       [else
        (port-write-string port ".hidden ")
        (emit-asm-symbol/port fn-name port prefix)
        (port-newline port)])]
    [else (void)]))

(define (emit-symbol-binding/port fn-name binding port prefix config)
  (case binding
    [(weak)
     (case (emit-config-syntax config)
       [(apple)
        (port-write-string port ".weak_definition ")
        (emit-asm-symbol/port fn-name port prefix)
        (port-newline port)
        (port-write-string port ".globl ")]
       [else
        (port-write-string port ".weak ")])
     (emit-asm-symbol/port fn-name port prefix)
     (port-newline port)]
    [else
     (port-write-string port ".globl ")
     (emit-asm-symbol/port fn-name port prefix)
     (port-newline port)]))

;; ============================================================
;; 端口输出辅助函数
;; ============================================================

(define-syntax-rule (port-write-string port str)
  (write-string str port))

(define-syntax-rule (port-newline port)
  (newline port))

(define-syntax-rule (port-display port v)
  (display v port))

(define (valid-debug-loc? loc)
  (and (srcloc? loc)
       (srcloc-source loc)
       (integer? (srcloc-line loc))
       (positive? (srcloc-line loc))))

(define (debug-source->string src)
  (cond
    [(path? src) (path->string src)]
    [(symbol? src) (symbol->string src)]
    [else (~a src)]))

(define (debug-loc-column loc)
  (define col (srcloc-column loc))
  (if (and (integer? col) (>= col 0)) col 0))

(define (debug-file-id/emit source port)
  (define state (current-debug-file-state))
  (unless state
    (error 'emit-debug-loc "debug file state is not initialized"))
  (define source-key (debug-source->string source))
  (hash-ref
   (debug-file-state-source->id state)
   source-key
   (lambda ()
     (define id (debug-file-state-next-id state))
     (hash-set! (debug-file-state-source->id state) source-key id)
     (set-debug-file-state-next-id! state (add1 id))
     (port-write-string port ".file ")
     (port-display port id)
     (port-write-string port " ")
     (write source-key port)
     (port-newline port)
     id)))

(define (debug-state-has-files? state)
  (and state
       (not (zero? (hash-count (debug-file-state-source->id state))))))

(define (debug-primary-source state)
  (define pairs (hash->list (debug-file-state-source->id state)))
  (car (car (sort pairs < #:key cdr))))

(define (debug-current-comp-dir)
  (path->string (simplify-path (current-directory))))

(define (debug-label-base)
  (case (emit-config-syntax (current-emit-config))
    [(gnu) ".Lasmp_debug"]
    [else "Lasmp_debug"]))

(define (debug-text-begin-label)
  (string-append (debug-label-base) "_text_begin"))

(define (debug-text-end-label)
  (string-append (debug-label-base) "_text_end"))

(define (debug-function-end-label fn-name)
  (format "~a_func_~a_end" (debug-label-base) (sanitize-symbol fn-name)))

(define (debug-info-start-label)
  (string-append (debug-label-base) "_info_start"))

(define (debug-info-end-label)
  (string-append (debug-label-base) "_info_end"))

(define (debug-info-section-label)
  (string-append (debug-label-base) "_info_section"))

(define (debug-u64-type-label)
  (string-append (debug-label-base) "_type_u64"))

(define (debug-u32-type-label)
  (string-append (debug-label-base) "_type_u32"))

(define (emit-debug-section/port name port)
  (case (emit-config-syntax (current-emit-config))
    [(apple)
     (port-write-string port ".section __DWARF,__")
     (port-write-string port name)
     (port-write-string port ",regular,debug")]
    [else
     (port-write-string port ".section .")
     (port-write-string port name)])
  (port-newline port))

(define (emit-asm-directive/port directive value port)
  (port-write-string port directive)
  (port-write-string port " ")
  (port-display port value)
  (port-newline port))

(define (emit-asm-string-directive/port directive value port)
  (port-write-string port directive)
  (port-write-string port " ")
  (write value port)
  (port-newline port))

(define (emit-asm-label/port label port)
  (port-write-string port label)
  (port-write-string port ":")
  (port-newline port))

(define (emit-dwarf-attr/port attr form port)
  (emit-asm-directive/port ".byte" attr port)
  (emit-asm-directive/port ".byte" form port))

(define (emit-dwarf-abbrev/port code tag children? attrs port)
  (emit-asm-directive/port ".byte" code port)
  (emit-asm-directive/port ".byte" tag port)
  (emit-asm-directive/port ".byte" (if children? 1 0) port)
  (for ([attr (in-list attrs)])
    (emit-dwarf-attr/port (car attr) (cdr attr) port))
  (emit-asm-directive/port ".byte" 0 port)
  (emit-asm-directive/port ".byte" 0 port))

(define (emit-debug-ref4/port target-label port)
  (port-write-string port ".long ")
  (port-write-string port target-label)
  (port-write-string port "-")
  (port-write-string port (debug-info-section-label))
  (port-newline port))

(define (emit-debug-exprloc-reg/port dwarf-reg port)
  (cond
    [(<= 0 dwarf-reg 31)
     (emit-asm-directive/port ".byte" 1 port)
     (emit-asm-directive/port ".byte" (+ #x50 dwarf-reg) port)]
    [else
     (emit-asm-directive/port ".byte" 2 port)
     (emit-asm-directive/port ".byte" #x90 port)
     (emit-asm-directive/port ".uleb128" dwarf-reg port)]))

(define (debug-variable-type-label var)
  (if (<= (debug-variable-byte-size var) 4)
      (debug-u32-type-label)
      (debug-u64-type-label)))

(define (emit-debug-text-label/port label port)
  (when (emit-config-emit-debug-info? (current-emit-config))
    (port-write-string port label)
    (port-write-string port ":")
    (port-newline port)))

(define (emit-debug-text-begin/port port)
  (emit-debug-text-label/port (debug-text-begin-label) port))

(define (emit-debug-text-end/port port)
  (emit-debug-text-label/port (debug-text-end-label) port))

(define (emit-debug-text-begin)
  (define out (open-output-string))
  (emit-debug-text-begin/port out)
  (get-output-string out))

(define (emit-debug-text-end)
  (define out (open-output-string))
  (emit-debug-text-end/port out)
  (get-output-string out))

(define (emit-debug-dwarf-footer/port port)
  (define config (current-emit-config))
  (define state (current-debug-file-state))
  (when (and (emit-config-emit-debug-info? config)
             (debug-state-has-files? state))
    (define primary-source (debug-primary-source state))
    (define comp-dir (debug-current-comp-dir))
    (define info-start (debug-info-start-label))
    (define info-end (debug-info-end-label))
    (define text-begin (debug-text-begin-label))
    (define text-end (debug-text-end-label))

    ;; Minimal DWARF v4 compile unit. The assembler emits .debug_line from
    ;; .file/.loc; this CU gives debuggers a DIE that points at that line table.
    ;; Virtual registers with stable physical-register assignments are exported
    ;; as whole-text DW_TAG_variable entries. This is intentionally coarse; it
    ;; makes the current mapping inspectable without pretending to have precise
    ;; per-instruction location lists.
    (define info-section (debug-info-section-label))
    (define u64-type (debug-u64-type-label))
    (define u32-type (debug-u32-type-label))
    (define functions
      (let ([registered (debug-file-state-functions state)])
        (if (null? registered)
            (list (debug-function "asmp_text" text-begin text-end '()))
            registered)))

    ;; 有函数在别的代码段 (.text.hot 一类) 时, CU 的地址不是一段: DW_AT_low_pc 0 + DW_AT_ranges,
    ;; .debug_ranges 列 .text 与那些函数 (DWARF 4 §2.17.3; 评审 3 F-14)
    (define other-ranges (reverse (debug-file-state-other-ranges state)))
    (define ranges-label (string-append (debug-label-base) "_ranges"))
    (port-newline port)
    (emit-debug-section/port "debug_abbrev" port)
    (emit-dwarf-abbrev/port
     1 17 #t
     (append
      (list (cons 37 8)    ; DW_AT_producer, DW_FORM_string
            (cons 19 5)    ; DW_AT_language, DW_FORM_data2
            (cons 3 8)     ; DW_AT_name, DW_FORM_string
            (cons 27 8)    ; DW_AT_comp_dir, DW_FORM_string
            (cons 16 23)   ; DW_AT_stmt_list, DW_FORM_sec_offset
            (cons 17 1))   ; DW_AT_low_pc, DW_FORM_addr
      (if (null? other-ranges)
          (list (cons 18 1))     ; DW_AT_high_pc, DW_FORM_addr
          (list (cons 85 23))))  ; DW_AT_ranges, DW_FORM_sec_offset
     port)
    (emit-dwarf-abbrev/port
     2 36 #f
     (list (cons 3 8)     ; DW_AT_name, DW_FORM_string
           (cons 62 11)   ; DW_AT_encoding, DW_FORM_data1
           (cons 11 11))  ; DW_AT_byte_size, DW_FORM_data1
     port)
    (emit-dwarf-abbrev/port
     3 46 #t
     (list (cons 3 8)     ; DW_AT_name, DW_FORM_string
           (cons 17 1)    ; DW_AT_low_pc, DW_FORM_addr
           (cons 18 1)    ; DW_AT_high_pc, DW_FORM_addr
           (cons 64 24))  ; DW_AT_frame_base, DW_FORM_exprloc
     port)
    (emit-dwarf-abbrev/port
     4 52 #f
     (list (cons 3 8)     ; DW_AT_name, DW_FORM_string
           (cons 73 19)   ; DW_AT_type, DW_FORM_ref4
           (cons 2 24))   ; DW_AT_location, DW_FORM_exprloc
     port)
    (emit-asm-directive/port ".byte" 0 port)

    (emit-debug-section/port "debug_info" port)
    (emit-asm-label/port info-section port)
    (port-write-string port ".long ")
    (port-write-string port info-end)
    (port-write-string port "-")
    (port-write-string port info-start)
    (port-newline port)
    (emit-asm-label/port info-start port)
    (emit-asm-directive/port ".short" 4 port)
    (emit-asm-directive/port ".long" 0 port)
    (emit-asm-directive/port ".byte" 8 port)
    (emit-asm-directive/port ".byte" 1 port)
    (emit-asm-string-directive/port ".asciz" "asmp" port)
    ;; LLDB treats DW_LANG_Mips_Assembler as line-only assembly and does not
    ;; surface local variables. C11 keeps source line support while allowing
    ;; register-backed asmp virtual variables to show up in `frame variable`.
    (emit-asm-directive/port ".short" 29 port)
    (emit-asm-string-directive/port ".asciz" primary-source port)
    (emit-asm-string-directive/port ".asciz" comp-dir port)
    (emit-asm-directive/port ".long" 0 port)
    (cond
      [(null? other-ranges)
       (emit-asm-directive/port ".quad" text-begin port)
       (emit-asm-directive/port ".quad" text-end port)]
      [else
       (emit-asm-directive/port ".quad" 0 port)
       (port-write-string port ".long ")
       (port-write-string port ranges-label)
       (port-newline port)])

    (emit-asm-label/port u64-type port)
    (emit-asm-directive/port ".byte" 2 port)
    (emit-asm-string-directive/port ".asciz" "asmp_u64" port)
    (emit-asm-directive/port ".byte" 7 port)
    (emit-asm-directive/port ".byte" 8 port)

    (emit-asm-label/port u32-type port)
    (emit-asm-directive/port ".byte" 2 port)
    (emit-asm-string-directive/port ".asciz" "asmp_u32" port)
    (emit-asm-directive/port ".byte" 7 port)
    (emit-asm-directive/port ".byte" 4 port)

    (for ([fn (in-list functions)])
      (emit-asm-directive/port ".byte" 3 port)
      (emit-asm-string-directive/port ".asciz" (debug-function-name fn) port)
      (emit-asm-directive/port ".quad" (debug-function-low-label fn) port)
      (emit-asm-directive/port ".quad" (debug-function-high-label fn) port)
      (emit-asm-directive/port ".byte" 1 port)
      (emit-asm-directive/port ".byte" #x9c port)
      (for ([var (in-list (debug-function-variables fn))])
        (emit-asm-directive/port ".byte" 4 port)
        (emit-asm-string-directive/port ".asciz" (debug-variable-name var) port)
        (emit-debug-ref4/port (debug-variable-type-label var) port)
        (emit-debug-exprloc-reg/port (debug-variable-dwarf-reg var) port))
      (emit-asm-directive/port ".byte" 0 port))
    (emit-asm-directive/port ".byte" 0 port)
    (emit-asm-label/port info-end port)
    (unless (null? other-ranges)
      (emit-debug-section/port "debug_ranges" port)
      (emit-asm-label/port ranges-label port)
      ;; .text 里没有函数时不列 .text: 空段的 (0, 0) 在目标文件里与表尾记号相同, 读的人截断列表
      (define text-has-functions?
        (> (length (debug-file-state-functions state)) (length other-ranges)))
      (for ([r (in-list (if text-has-functions?
                            (cons (cons text-begin text-end) other-ranges)
                            other-ranges))])
        (emit-asm-directive/port ".quad" (car r) port)
        (emit-asm-directive/port ".quad" (cdr r) port))
      (emit-asm-directive/port ".quad" 0 port)
      (emit-asm-directive/port ".quad" 0 port))))

(define (emit-debug-dwarf-footer)
  (define out (open-output-string))
  (emit-debug-dwarf-footer/port out)
  (get-output-string out))

(define (emit-debug-loc/port node port)
  (define config (current-emit-config))
  (when (emit-config-emit-debug-info? config)
    (define loc (ast-srcloc node))
    (when (valid-debug-loc? loc)
      (define file-id (debug-file-id/emit (srcloc-source loc) port))
      (define line (srcloc-line loc))
      (define column (debug-loc-column loc))
      (define loc-key (list file-id line column))
      (define state (current-debug-file-state))
      (unless (equal? loc-key (debug-file-state-last-loc state))
        (set-debug-file-state-last-loc! state loc-key)
        (port-write-string port ".loc ")
        (port-display port file-id)
        (port-write-string port " ")
        (port-display port line)
        (port-write-string port " ")
        (port-display port column)
        (port-newline port)))))

(define (gpr-reg-num r)
  (and (ast-reg? r)
       (gpr-kind? (ast-reg-kind r))
       (number? (ast-reg-id r))
       (ast-reg-id r)))

(define (sp-reg? r)
  (and (ast-reg? r)
       (eq? (ast-reg-kind r) 'x)
       (eq? (ast-reg-id r) 'sp)))

(define (cfi-reg-name reg)
  (match reg
    ['sp "sp"]
    [(? number? n) (if (< n 32) (format "w~a" n) (number->string n))]))

(define (emit-cfi-directive/port port directive . args)
  (port-write-string port ".")
  (port-write-string port directive)
  (for ([arg (in-list args)]
        [i (in-naturals)])
    (if (= i 0)
        (port-write-string port " ")
        (port-write-string port ", "))
    (port-display port arg))
  (port-newline port))

;; ------------------------------------------------------------
;; 可伸缩的帧 (addvl sp, sp, #k; 评审 3 F-5/R-11): CFA 或保存位置带 k·VL 时, .cfi_def_cfa /
;; .cfi_offset 表示不了, 写 DWARF 表达式 (.cfi_escape), VL = 8·VG, VG 是 DWARF 寄存器 46 (AAPCS64
;; DWARF; 与 LLVM 对 SVE 帧的写法同)。原先 addvl 不认: .save fp, lr, z8 之后写 .cfi_def_cfa w29, 16,
;; 实际 CFA = x29 + 16 + VL, 异常穿过时段错误 (lan-150)
(define (sleb128 n)
  (let loop ([n n] [acc '()])
    (define b (bitwise-and n #x7f))
    (define rest (arithmetic-shift n -7))
    (if (or (and (zero? rest) (zero? (bitwise-and b #x40)))
            (and (= rest -1) (not (zero? (bitwise-and b #x40)))))
        (reverse (cons b acc))
        (loop rest (cons (bitwise-ior b #x80) acc)))))

(define (uleb128 n)
  (let loop ([n n] [acc '()])
    (define b (bitwise-and n #x7f))
    (define rest (arithmetic-shift n -7))
    (if (zero? rest)
        (reverse (cons b acc))
        (loop rest (cons (bitwise-ior b #x80) acc)))))

;; 栈上加 vl·VL 字节: DW_OP_consts 8·vl; DW_OP_bregx 46 0 (VG); DW_OP_mul; DW_OP_plus
(define (vl-term-bytes vl)
  (append (list #x11) (sleb128 (* 8 vl)) (list #x92 46 0 #x1e #x22)))

(define (dwarf-reg-number reg)
  (match reg ['sp 31] [(? number? n) n]))

(define (emit-cfi-escape/port port bytes)
  (port-write-string port ".cfi_escape ")
  (port-write-string port (string-join (for/list ([b (in-list bytes)]) (format "0x~a" (number->string b 16))) ", "))
  (port-newline port))

;; CFA = reg + offset + vl·VL
(define (emit-cfa-rule/port reg offset vl port)
  (if (zero? vl)
      (emit-cfi-directive/port port "cfi_def_cfa" (cfi-reg-name reg) offset)
      (let ([expr (append (list (+ #x70 (dwarf-reg-number reg))) (sleb128 offset) (vl-term-bytes vl))])
        ;; DW_CFA_def_cfa_expression
        (emit-cfi-escape/port port (append (list #x0f) (uleb128 (length expr)) expr)))))

(define (emit-cfi-def-cfa/port reg offset port [vl 0])
  (define state (current-cfi-state))
  (when (and state
             (not (and (equal? reg (cfi-state-cfa-reg state))
                       (= offset (cfi-state-cfa-offset state))
                       (= vl (cfi-state-cfa-vl state)))))
    (set-cfi-state-cfa-reg! state reg)
    (set-cfi-state-cfa-offset! state offset)
    (set-cfi-state-cfa-vl! state vl)
    (emit-cfa-rule/port reg offset vl port)))

;; sp 动了 (字节或 VL), CFA 按 sp 算时重写规则; 不带 VL 时用短的 .cfi_def_cfa_offset
(define (emit-cfi-def-cfa-offset/port offset port [vl 0])
  (define state (current-cfi-state))
  (when (and state
             (eq? (cfi-state-cfa-reg state) 'sp)
             (not (and (= offset (cfi-state-cfa-offset state)) (= vl (cfi-state-cfa-vl state)))))
    (define was-vl (cfi-state-cfa-vl state))
    (set-cfi-state-cfa-offset! state offset)
    (set-cfi-state-cfa-vl! state vl)
    (if (and (zero? vl) (zero? was-vl))
        (emit-cfi-directive/port port "cfi_def_cfa_offset" offset)
        (emit-cfa-rule/port 'sp offset vl port))))

;; reg 存在 CFA + offset + vl·VL
(define (emit-cfi-offset/port reg offset port [vl 0])
  (if (zero? vl)
      (emit-cfi-directive/port port "cfi_offset" (cfi-reg-name reg) offset)
      (let ([expr (append (list #x11) (sleb128 offset) (list #x22) (vl-term-bytes vl))])
        ;; DW_CFA_expression reg: 表达式求值时栈上先有 CFA
        (emit-cfi-escape/port port (append (list #x10) (uleb128 (dwarf-reg-number reg)) (uleb128 (length expr)) expr)))))

(define (emit-cfi-restore/port reg port)
  (emit-cfi-directive/port port "cfi_restore" (cfi-reg-name reg)))

(define (imm-int op)
  (and (ast-imm? op) (ast-imm-value op)))

(define (sp-mem-offset mem)
  (and (ast-mem? mem)
       (sp-reg? (ast-mem-base mem))
       (imm-int (ast-mem-offset mem))))

(define (cfi-update-sp-offset!/port delta port [delta-vl 0])
  (define state (current-cfi-state))
  (when state
    (define new-offset (+ (cfi-state-sp-offset state) delta))
    (define new-vl (+ (cfi-state-sp-vl state) delta-vl))
    (set-cfi-state-sp-offset! state new-offset)
    (set-cfi-state-sp-vl! state new-vl)
    (emit-cfi-def-cfa-offset/port (- new-offset) port (- new-vl))))

(define (cfi-current-stack-slot-offset slot-offset)
  (define state (current-cfi-state))
  (+ (cfi-state-sp-offset state) slot-offset))

;; 存到栈上能出规则的寄存器的 DWARF 号: x 是 0-30; d/q 是 64 + n (AAPCS64 DWARF 的 v 寄存器
;; 只描述低 64 位, 展开器从槽的头 8 个字节恢复, q 槽低位在前)。w/s 只存了一半, 不出规则
;; (原先 stp w19, w20 也出 .cfi_offset w19/w20, 第二个槽还按 +8 算)。评审 3 F-16: 原先只认
;; x/w, .save 存的 d8-d15 没有规则, 异常展开后调用方的 d8-d15 是被调方写的值
(define (cfi-dwarf-reg r)
  (and (ast-reg? r)
       (number? (ast-reg-id r))
       (let ([bytes (register-kind-bytes (ast-reg-kind r))])
         (and bytes
              (>= bytes 8)
              (case (register-kind-file (ast-reg-kind r))
                [(gpr) (ast-reg-id r)]
                [(fpr) (+ 64 (ast-reg-id r))]
                [else #f])))))

;; stp/ldp 两个槽的间距 = 寄存器的字节数
(define (pair-slot-size r)
  (or (and (ast-reg? r) (register-kind-bytes (ast-reg-kind r))) 8))

(define (z-reg? r)
  (and (ast-reg? r) (eq? (ast-reg-kind r) 'z) (number? (ast-reg-id r))))

(define (emit-cfi-saved-gpr/port reg slot-offset port)
  (define n (cfi-dwarf-reg reg))
  (when n
    (emit-cfi-offset/port n (cfi-current-stack-slot-offset slot-offset) port (cfi-state-sp-vl (current-cfi-state)))))

(define (emit-cfi-restore-gpr/port reg port)
  (define n (cfi-dwarf-reg reg))
  (when n
    (define state (current-cfi-state))
    (when (and state (equal? n (cfi-state-cfa-reg state)))
      (emit-cfi-def-cfa/port 'sp (- (cfi-state-sp-offset state)) port (- (cfi-state-sp-vl state))))
    (emit-cfi-restore/port n port)))

(define (emit-cfi-after-ins/port ins port)
  (define config (current-emit-config))
  (when (and (emit-config-emit-cfi? config)
             (current-cfi-state)
             (ast-ins? ins))
    (match ins
      [(ast-ins 'sub #f (list (? sp-reg?) (? sp-reg?) imm) _)
       (define n (imm-int imm))
       (when n (cfi-update-sp-offset!/port (- n) port))]
      [(ast-ins 'add #f (list (? sp-reg?) (? sp-reg?) imm) _)
       (define n (imm-int imm))
       (when n (cfi-update-sp-offset!/port n port))]
      ;; 建帧: mov x29, sp 或 add x29, sp, #n (.frame 展开成 add x29, sp, #0), CFA 改按 x29 算。
      ;; 别的 mov xN, sp 只是取 sp 的值, 不动 CFA (评审 2 S-7: 原先任何 mov xN, sp 都把 CFA
      ;; 改成 xN, mov x1, sp 之后调用改写 x1, 回溯读错; .frame 的 add 不认, .alloca 之后
      ;; CFA 仍按 sp 算)
      [(ast-ins 'mov #f (list (? fp-reg?) (? sp-reg?)) _)
       (emit-cfi-def-cfa/port 29 (- (cfi-state-sp-offset (current-cfi-state))) port
                              (- (cfi-state-sp-vl (current-cfi-state))))]
      [(ast-ins 'add #f (list (? fp-reg?) (? sp-reg?) imm) _)
       (define n (imm-int imm))
       (when n
         (emit-cfi-def-cfa/port 29 (- (+ (cfi-state-sp-offset (current-cfi-state)) n)) port
                                (- (cfi-state-sp-vl (current-cfi-state)))))]
      ;; addvl sp, sp, #k: sp 动 k 个 VL
      [(ast-ins 'addvl #f (list (? sp-reg?) (? sp-reg?) imm) _)
       (define k (imm-int imm))
       (when k (cfi-update-sp-offset!/port 0 port k))]
      [(ast-ins 'stp #f (list r1 r2 mem) _)
       (define off (sp-mem-offset mem))
       (define size (pair-slot-size r1))
       (when off
         (case (ast-mem-index-mode mem)
           [(pre)
            (cfi-update-sp-offset!/port off port)
            (emit-cfi-saved-gpr/port r1 0 port)
            (emit-cfi-saved-gpr/port r2 size port)]
           [(offset)
            (emit-cfi-saved-gpr/port r1 off port)
            (emit-cfi-saved-gpr/port r2 (+ off size) port)]
           [else (void)]))]
      [(ast-ins 'str #f (list r mem) _)
       (define off (sp-mem-offset mem))
       (when off
         (case (ast-mem-index-mode mem)
           [(offset) (emit-cfi-saved-gpr/port r off port)]
           ;; str z8, [sp, #k, mul vl]: d8 是 z8 的低 64 位, 在槽的头 8 个字节, 位置 sp + k·VL
           [(sve-vl)
            (when (z-reg? r)
              (define st (current-cfi-state))
              (emit-cfi-offset/port (+ 64 (ast-reg-id r)) (cfi-state-sp-offset st) port
                                    (+ (cfi-state-sp-vl st) off)))]
           [else (void)]))]
      [(ast-ins 'ldp #f (list r1 r2 mem) _)
       (define off (sp-mem-offset mem))
       (when off
         (case (ast-mem-index-mode mem)
           [(post)
            (cfi-update-sp-offset!/port off port)
            (emit-cfi-restore-gpr/port r1 port)
            (emit-cfi-restore-gpr/port r2 port)]
           [(offset)
            (emit-cfi-restore-gpr/port r1 port)
            (emit-cfi-restore-gpr/port r2 port)]
           [else (void)]))]
      [(ast-ins 'ldr #f (list r mem) _)
       (define off (sp-mem-offset mem))
       (when off
         (case (ast-mem-index-mode mem)
           [(offset) (emit-cfi-restore-gpr/port r port)]
           [(sve-vl) (when (z-reg? r) (emit-cfi-restore/port (+ 64 (ast-reg-id r)) port))]
           [else (void)]))]
      [_ (void)])))

;; ============================================================
;; 寄存器输出
;; ============================================================

;; 直接写入端口版本
(define (emit-reg/port reg0 port)
  (define reg (ast-reg-group-member reg0))
  (match-define (ast-reg kind id group-size index element pred-mode _) reg)

  ;; 基础寄存器名
  (match* (kind id)
    ;; 特殊寄存器
    [('x 'sp) (port-write-string port "sp")]
    [('w 'sp) (port-write-string port "wsp")]
    [('x 'zr) (port-write-string port "xzr")]
    [('w 'zr) (port-write-string port "wzr")]
    ;; 物理寄存器
    [(_ (? number? n))
     (port-write-string port (reg-kind->asm-prefix kind))
     (port-display port n)]
    ;; 虚拟寄存器 (应该已经被分配，这里是错误情况)
    [(_ (? symbol? name))
     (error 'emit-reg "未分配的虚拟寄存器: ~a.~a" kind name)])

  ;; 添加元素大小/排列 (SVE/NEON)
  (when element
    (port-write-string port ".")
    (port-display port element))

  ;; 添加 lane index (SIMD 元素访问，无 group-size 时)
  (when (and index (not group-size))
    (port-write-string port "[")
    (port-display port index)
    (port-write-string port "]"))

  ;; 添加谓词模式
  (case pred-mode
    [(m) (port-write-string port "/m")]
    [(z) (port-write-string port "/z")]
    [else (void)]))

;; 返回字符串版本 (兼容)
(define (emit-reg reg)
  (define out (open-output-string))
  (emit-reg/port reg out)
  (get-output-string out))

;; ============================================================
;; 操作数输出
;; ============================================================

(define (reloc->gnu-prefix reloc) (gnu-relocation-prefix reloc))

;; Apple (Mach-O) 输出里重定位的位置与加数: clang 21 汇编且 ld 链接都过的, 逐个对拍定的 (数据
;; test/data/relocation-oracle-apple.tsv)。grammar/util/check.rkt relocation-positions 按 ELF
;; (clang 与 GNU as 都收) 定, Mach-O 更窄 (评审 2 F-8, 原先只查加数, 位置不查):
;;   @PAGE、@GOTPAGE  只用于 ADRP (ELF 的 :got: 还可写在字面量 LDR、CBZ、TBZ: Mach-O clang 拒)
;;   @PAGEOFF         ADD 只限 64 位且不带 lsl #12; LDR/STR 各宽度; PRFM 不行 (ld 拒)
;;   @GOTPAGEOFF      只用于 LDR Xt (ld 改写 GOT 装载时只认它: ldr d0 报 "non-LDR instruction")
;; 加数 (评审 2 F-4: 原先负数照收, clang 汇编得过而 ld 全拒; ≥2^23 clang 报 addend too big):
;;   @PAGE+N、@PAGEOFF+N 与 b/bl sym+N 的 N 在 [1, 2^23-1]; LDR/STR 的 @PAGEOFF+N 还要是访问
;;   字节数的倍数 (ld: fixup error arm64_lo12_addend); @GOTPAGE、@GOTPAGEOFF 与其他位置不带加数。
;; 返回报错文本或 #f
(define apple-max-addend (sub1 (expt 2 23)))

(define (apple-relocation-violation mnem operands)
  (define (labels-of op)
    (cond [(ast-label? op) (list op)]
          [(ast-mem? op) (filter ast-label? (list (ast-mem-offset op)))]
          [else '()]))
  (define first-reg (and (pair? operands) (ast-reg? (car operands)) (car operands)))
  (define (kind) (and first-reg (ast-reg-kind first-reg)))
  (define mem? (ormap ast-mem? operands))
  (define (access-bytes)
    (case mnem
      [(ldrb strb ldrsb) 1]
      [(ldrh strh ldrsh) 2]
      [(ldrsw) 4]
      [else (and (kind) (register-kind-bytes (kind)))]))
  (define (position-violation reloc)
    (case reloc
      [(PAGE GOTPAGE)
       (and (not (eq? mnem 'adrp))
            (format "Mach-O 的 @~a 只能用于 adrp" reloc))]
      [(PAGEOFF)
       (cond [(eq? mnem 'add)
              (and (or (not (eq? (kind) 'x)) (ormap ast-shift? operands))
                   "Mach-O 的 @PAGEOFF 用于 add 时只能是 64 位且不带 lsl")]
             [(eq? mnem 'prfm) "Mach-O 的 @PAGEOFF 不能用于 prfm (ld 拒)"]
             [else #f])]
      [(GOTPAGEOFF)
       (and (not (and (eq? mnem 'ldr) mem? (eq? (kind) 'x)))
            "Mach-O 的 @GOTPAGEOFF 只能用于 ldr Xt (ld 改写 GOT 装载时只认它)")]
      [else #f]))
  (define (addend-violation l)
    (define n (ast-label-addend l))
    (define reloc (ast-label-reloc l))
    (cond
      [(zero? n) #f]
      [(not (or (memq reloc '(PAGE PAGEOFF)) (and (not reloc) (memq mnem '(b bl)))))
       (format "Mach-O 不收 ~a 的 ~a (带加数的符号只有 @PAGE、@PAGEOFF 与 b/bl 可用)"
               mnem (ast->string l))]
      [(not (<= 1 n apple-max-addend))
       (format "Mach-O 的符号加数须在 1 到 ~a 之间 (负数 clang 汇编得过而 ld 拒), 实际 ~a"
               apple-max-addend n)]
      [(and (eq? reloc 'PAGEOFF) mem? (access-bytes)
            (not (zero? (modulo n (access-bytes)))))
       (format "Mach-O 的 @PAGEOFF+~a 用于 ~a 字节访问, 加数须是 ~a 的倍数" n (access-bytes) (access-bytes))]
      [else #f]))
  (or
   ;; 字面量池里的符号是代码段里的绝对地址: Mach-O 的 ld 拒 ("Found illegal text-relocations";
   ;; 2026-11-11 实测), 常量不受影响
   (for/first ([op (in-list operands)]
               #:when (and (ast-pool? op) (ast-label? (ast-pool-value op))))
     (format "Mach-O 的 ld 拒代码段里的绝对地址 (text relocation): ~a; 符号地址改用 adrp + add"
             (ast->string op)))
   (for*/first ([op (in-list operands)]
                [l (in-list (labels-of op))]
                [bad (in-value
                      (let ([reloc (ast-label-reloc l)])
                        (if (memq reloc elf-only-relocations)
                            (format "Mach-O 没有 :~a: 的对应重定位 (只有 ELF 有); 这一行只能输出 GNU/ELF 写法" reloc)
                            (or (position-violation reloc) (addend-violation l)))))]
                #:when bad)
     bad)))

;; Mach-O 的条件分支 (b.cond、bc.cond、CB<cc>)、cbz/cbnz、tbz/tbnz、adr 与字面量 ldr/ldrsw/prfm 没有
;; 指向别的符号的重定位: 目标只能在本函数里 (本函数的标号或函数名本身, 同一个 atom)。clang 拒:
;; "conditional branch requires assembler-local label" (b.eq ext、cbz x0, ext、本文件另一个函数 g)、
;; "unknown AArch64 fixup kind" (adr x0, ext、ldr x0, ext、数据段的 msg)。评审 3 F-12: 原先不查,
;; Apple 输出交 clang 才报。返回报错文本或 #f
(define (apple-local-target-violation mnem suffix operands)
  (define local-only?
    (or (and (memq mnem '(b bc)) suffix)
        (memq mnem '(cbz cbnz tbz tbnz adr))
        (regexp-match? #px"^cb[bh]?(eq|ne|gt|ge|lt|le|hi|hs|lo|ls)$" (symbol->string mnem))
        (memq mnem '(ldr ldrsw prfm))))
  (and local-only?
       (for/first ([l (in-list operands)]
                   #:when (and (ast-label? l) (not (ast-label-reloc l)))
                   #:unless (let* ([name (ast-label-name l)]
                                   [canonical (hash-ref (current-function-label-aliases) name name)])
                              (or (set-member? (current-function-labels) name)
                                  (set-member? (merged-labels) canonical)
                                  (eq? name (current-function-name))
                                  (eq? canonical (current-function-name)))))
         (format "Mach-O 的 ~a~a 只能指向本函数里的位置 (没有指向别的符号的重定位, clang 拒); ~a 在本函数之外, 改用 b、bl 或 adrp + add"
                 mnem (if suffix (format ".~a" suffix) "") (ast->string l)))))

;; Mach-O 没有对应写法的 (:abs_g0:、:tprel_lo12: ... 只有 ELF 有) 报错
(define (reloc->apple-suffix reloc)
  (or (apple-relocation-suffix reloc)
      (error 'emit "Mach-O 没有 :~a: 的对应重定位 (只有 ELF 有); 这一行只能输出 GNU/ELF 写法" reloc)))

;; 模块级数据 (函数外的段、函数中途提出来的表) 里引用的函数局部标号 -> 所在函数; 两个函数都有
;; 这个标号时为 'ambiguous (emit-module/port* 设)。评审 3 F-10: .quad L1 引用函数里的 L1:,
;; 原先原样写 L1, 而函数里的标号输出成 Lf$L1, 链接报 undefined reference
(define current-data-label-owners (make-parameter (hash)))

;; 输出的函数 fns 里被取地址的局部标号 (control-flow.rkt 记在 'address-taken-labels) -> 所在函数;
;; 模块级自己定义的标号不算。输出模块级数据时设成 current-data-label-owners
(define (data-label-owners fns module-items)
  (define module-labels
    (for/set ([item (in-list module-items)]
              #:when (and (ast-directive? item) (eq? (ast-directive-kind item) 'label)))
      (ast-directive-name item)))
  (for*/fold ([h (hash)])
             ([fn (in-list fns)]
              [n (in-list (fn-get-info fn 'address-taken-labels '()))]
              #:unless (set-member? module-labels n))
    (hash-set h n (if (hash-ref h n #f) 'ambiguous fn))))

(define (emit-data-value/port value port)
  (cond
    [(integer? value) (port-display port value)]
    [(bytes? value) (emit-gnu-bytes-literal/port value port)]
    [(string? value) (emit-gnu-bytes-literal/port (string->bytes/utf-8 value) port)]
    [(ast-label? value)
     (define owner (and (not (current-function-name))
                        (hash-ref (current-data-label-owners) (ast-label-name value) #f)))
     (cond
       [(eq? owner 'ambiguous)
        (error 'emit "数据引用的标号 ~a 在两个函数里都有定义, 定不下是哪一个" (ast-label-name value))]
       [owner (call-with-function-label-context owner (lambda () (emit-operand/port value port)))]
       [else (emit-operand/port value port)])]
    [else (port-display port value)]))

;; 字节串写成两个汇编器都按同样字节读的字符串字面量 (gnu-parser.rkt parse-string-literal):
;; 可打印的 ASCII 原样 (" 与 \ 转义), \b \f \n \r \t, 其余 3 位八进制 (评审 3 F-3: 原先按 Racket
;; 的 write 写, U+0001 写成 "\u0001")
(define (emit-gnu-bytes-literal/port bs port)
  (port-write-string port "\"")
  (for ([b (in-bytes bs)])
    (port-write-string
     port
     (case b
       [(34) "\\\""]
       [(92) "\\\\"]
       [(8) "\\b"] [(12) "\\f"] [(10) "\\n"] [(13) "\\r"] [(9) "\\t"]
       [else (if (<= 32 b 126)
                 (string (integer->char b))
                 (string-append "\\" (let ([o (number->string b 8)])
                                       (string-append (make-string (- 3 (string-length o)) #\0) o))))])))
  (port-write-string port "\""))

(define (emit-data-values/port values port)
  (for ([value (in-list values)]
        [i (in-naturals)])
    (when (> i 0)
      (port-write-string port ", "))
    (emit-data-value/port value port)))

(define (sized-data-directive->asm kind)
  (case kind
    [(byte) ".byte"]
    [(byte2) ".2byte"]
    [(byte4) ".4byte"]
    [(byte8) ".8byte"]
    [(byte16 byte32) ".octa"]
    [else #f]))

(define (sized-data-width kind)
  (case kind
    [(byte) 1]
    [(byte2) 2]
    [(byte4) 4]
    [(byte8) 8]
    [(byte16) 16]
    [(byte32) 32]
    [else (error 'emit-directive "未知数据宽度 directive: ~a" kind)]))

(define (integer-in-sized-data-range? kind n)
  (define bits (* 8 (sized-data-width kind)))
  (<= (- (expt 2 (sub1 bits))) n (sub1 (expt 2 bits))))

(define (integer->unsigned-sized-data kind n)
  (define bits (* 8 (sized-data-width kind)))
  (define modulus (expt 2 bits))
  (if (negative? n) (+ modulus n) n))

(define (byte32-octa-parts n)
  (define unit (expt 2 128))
  (define u (integer->unsigned-sized-data 'byte32 n))
  (values (modulo u unit) (quotient u unit)))

(define (emit-sized-data-values/port kind values port)
  (case kind
    [(byte32)
     (for ([value (in-list values)]
           [i (in-naturals)])
       (unless (integer? value)
         (error 'emit-directive ".byte32 supports integer values only"))
       (unless (integer-in-sized-data-range? kind value)
         (error 'emit-directive ".byte32 integer out of range: ~a" value))
       (define-values (low high) (byte32-octa-parts value))
       (when (> i 0)
         (port-write-string port ", "))
       (port-display port low)
       (port-write-string port ", ")
       (port-display port high))]
    [else
     (for ([value (in-list values)])
       (when (integer? value)
         (unless (integer-in-sized-data-range? kind value)
           (error 'emit-directive ".~a integer out of range: ~a" kind value)))
       (when (and (> (sized-data-width kind) 8)
                  (not (integer? value)))
         (error 'emit-directive ".~a supports integer values only" kind)))
     (emit-data-values/port values port)]))

;; Apple 输出的段名: ELF 写法 (. 开头) 按名字的族换成 Mach-O 的段 (.rodata.cst16 与 .rodata 同为
;; __TEXT,__const, 标志与类型不要); 不认识的 ELF 段名报错 (评审 3 F-12: 原先原样写出
;; .section .rodata.cst16,"aM",@progbits,16, clang 拒 "unknown section type")。Mach-O 写法原样
(define (section-name-for-config name config)
  (define raw (format "~a" name))
  (case (emit-config-syntax config)
    [(apple)
     (cond
       [(not (string-prefix? raw ".")) raw]
       [else
        (define base (string-trim (car (string-split raw ","))))
        (match (regexp-match #px"^\\.(text|rodata|data|bss)(?:\\.[^\\s]*)?$" base)
          [(list _ "text") "__TEXT,__text"]
          [(list _ "rodata") "__TEXT,__const"]
          [(list _ "data") "__DATA,__data"]
          [(list _ "bss") "__DATA,__bss"]
          [_ (error 'emit "Apple (Mach-O) 输出不认 ELF 段名 ~a; 写 Mach-O 的段名 (__TEXT,__const、__DATA,__data 一类)" raw)])])]
    [else raw]))

(define (emit-label-name/port name port)
  (define fn-name (current-function-name))
  (define local-labels (current-function-labels))
  (define label-aliases (current-function-label-aliases))
  (define canonical-name (hash-ref label-aliases name name))
  ;; 输出基础标签名
  (cond
    ;; 被合并的标签 -> 输出函数名; 函数名本身 (普通标号写法 .globl g / g: 的函数体里 bl g、
    ;; adr x0, g、=g) 同样是函数符号 (评审 3 V-2: 原先当局部标号写成 Lg$g, 而 Lg$g: 从不输出)
    [(or (set-member? (merged-labels) canonical-name)
         (and fn-name (or (eq? name fn-name) (eq? canonical-name fn-name))))
     (define prefix (emit-config-label-prefix (current-emit-config)))
     (emit-asm-symbol/port fn-name port prefix)]
    ;; 函数内的局部标签
    [(and fn-name (set-member? local-labels name))
     (port-write-string port (make-local-label fn-name canonical-name))]
    ;; 外部引用 (函数名等)
    [else
     (define prefix (emit-config-label-prefix (current-emit-config)))
     (emit-asm-symbol/port name port prefix)]))

;; 寄存器组 (物理) 的区间写法, 不含大括号: z0.B - z3.B; 组宽 1 时只写首个。
;; 虚拟寄存器组在分配前由 semantic/util/validate.rkt 拒掉, 到这里不会出现
(define (emit-group-body/port reg port)
  (match-define (ast-reg kind id group-size _ element _ _) reg)
  (unless (number? id)
    (error 'emit "未分配的虚拟寄存器组: ~a.~a*~a" kind id group-size))
  (emit-reg/port (struct-copy ast-reg reg [group-size #f]) port)
  (when (> group-size 1)
    (port-write-string port " - ")
    (emit-reg/port (struct-copy ast-reg reg [id (+ id group-size -1)] [group-size #f] [pred-mode #f]) port)))

;; 直接写入端口版本
(define (emit-operand/port op port)
  (match op
    ;; 寄存器 - 带 group-size 但无 index 的作为寄存器列表输出
    ;; 有 index 的表示从组中选择单个寄存器，按普通寄存器输出
    [(ast-reg kind id group-size index element _ _)
     #:when (and group-size (>= group-size 1) (not index))
     (port-write-string port "{ ")
     (emit-group-body/port op port)
     (port-write-string port " }")]

    ;; 普通寄存器 (包括带 index 的)
    [(ast-reg _ _ _ _ _ _ _)
     (emit-reg/port op port)]

    ;; 立即数
    [(ast-imm v _)
     (port-write-string port "#")
     (port-display port v)]

    ;; 标签引用
    [(ast-label name reloc addend _)
     (case (emit-config-syntax (current-emit-config))
       [(gnu)
        (when reloc
          (port-write-string port (reloc->gnu-prefix reloc)))
        (emit-label-name/port name port)]
       [(apple)
        (emit-label-name/port name port)
        (when reloc
          (port-write-string port (reloc->apple-suffix reloc)))]
       [else
        (emit-label-name/port name port)
        (when reloc
          (port-write-string port "@")
          (port-display port reloc))])
     (port-write-string port (addend-suffix addend))]

    ;; 字面量池 =<值>: 标号照常 (改名、Apple 前缀); 是数据重定位, 不受指令重定位的位置与加数限制
    [(ast-pool v _)
     (port-write-string port "=")
     (if (ast-label? v) (emit-operand/port v port) (port-display port v))]

    ;; 架构名 (屏障选项、预取操作 ...): 原样
    [(ast-name name _)
     (port-display port name)]

    ;; 没有专门结构的操作数 (ZA、ZT0、x2! ...): 文本原样, 寄存器照常
    [(ast-form pieces _)
     (for ([x (in-list pieces)])
       (if (string? x) (port-write-string port x) (emit-reg/port x port)))]

    ;; 移位
    [(ast-shift kind amount _)
     (port-write-string port (string-upcase (symbol->string kind)))
     (when amount
       (port-write-string port " #")
       (port-display port amount))]

    ;; 扩展
    [(ast-extend kind amount _)
     (port-write-string port (string-upcase (symbol->string kind)))
     (when amount
       (port-write-string port " #")
       (port-display port amount))]

    ;; 条件码
    [(ast-cond code _)
     (port-write-string port (string-upcase (symbol->string code)))]

    ;; 内存寻址
    [(ast-mem base offset index-mode shift extend _)
     (emit-memory/port base offset index-mode shift extend port)]

    ;; 寄存器列表; 元素下标写在列表后 ({ v0.s, v1.s }[1]: clang 与 GNU as 都不收
    ;; 列表里的下标)
    [(ast-reglist regs _)
     (define idx (and (pair? regs) (ast-reg-index (car regs))
                      (not (ast-reg-group-size (car regs)))
                      (for/and ([r (in-list regs)]) (equal? (ast-reg-index r) (ast-reg-index (car regs))))
                      (ast-reg-index (car regs))))
     (port-write-string port "{ ")
     (for ([r (in-list regs)]
           [i (in-naturals)])
       (when (> i 0) (port-write-string port ", "))
       ;; 列表里的寄存器组 ({z0*2.d}) 写成区间 (原先丢了组宽, 输出 { z0.d }; 评审 1 R3-9)
       (if (and (ast-reg-group-size r) (not (ast-reg-index r)))
           (emit-group-body/port r port)
           (emit-reg/port (if idx (struct-copy ast-reg r [index #f]) r) port)))
     (port-write-string port " }")
     (when idx
       (port-write-string port "[")
       (port-display port idx)
       (port-write-string port "]"))]

    ;; 其他 (fallback)
    [_ (port-display port op)]))

;; 返回字符串版本 (兼容)
(define (emit-operand op)
  (define out (open-output-string))
  (emit-operand/port op out)
  (get-output-string out))

;; 内存寻址输出
(define (emit-memory/port base offset index-mode shift extend port)
  (case index-mode
    [(offset)
     (port-write-string port "[")
     (emit-reg/port base port)
     (when offset
       (port-write-string port ", ")
       (emit-operand/port offset port))
     (when shift
       (port-write-string port ", ")
       (emit-operand/port shift port))
     (when extend
       (port-write-string port ", ")
       (emit-operand/port extend port))
     (port-write-string port "]")]

    [(pre)
     (port-write-string port "[")
     (emit-reg/port base port)
     (when offset
       (port-write-string port ", ")
       (emit-operand/port offset port))
     (when shift
       (port-write-string port ", ")
       (emit-operand/port shift port))
     (when extend
       (port-write-string port ", ")
       (emit-operand/port extend port))
     (port-write-string port "]!")]

    [(post)
     (port-write-string port "[")
     (emit-reg/port base port)
     (port-write-string port "]")
     (when offset
       (port-write-string port ", ")
       (emit-operand/port offset port))]

    ;; SVE: [base, #imm, mul vl]
    [(sve-vl)
     (port-write-string port "[")
     (emit-reg/port base port)
     (when offset
       (port-write-string port ", ")
       (emit-operand/port offset port)
       (port-write-string port ", mul vl"))
     (port-write-string port "]")]))

;; ============================================================
;; 指令输出
;; ============================================================

;; 检测冗余指令: 同一寄存器到自身、且不改变它任何一位的传送。只认三种:
;;   mov xN, xN                      64 位 GPR 整个寄存器
;;   mov vN.16b, vN.16b              128 位向量整个寄存器
;;   mov zN.T, zN.T / orr zN.d, zN.d, zN.d   不带谓词、不带下标的整个 z
;; 函数里用到 z/p 寄存器 (scalable? 为真) 时 mov vN.16b, vN.16b 也不删: 写 V 寄存器把它所在
;; z 寄存器 128 位以上清零 (复审 r12 1-A)。
;; 其余同编号的写法都有作用, 不能删 (独立复审 r11 F1; 原先只比种类与编号):
;;   mov wN, wN 清高 32 位; fmov dN, dN / fmov sN, sN 清高位; mov vN.8b, vN.8b 清高 64 位;
;;   mov vN.d[1], vN.d[0] 是元素间复制 (INS); mov zN.s, zN.s[1] 是广播一个元素 (DUP)
(define (whole-register-self-move? dst src [scalable? #f])
  (and (ast-reg? dst) (ast-reg? src)
       (eq? (ast-reg-kind dst) (ast-reg-kind src))
       (equal? (ast-reg-id dst) (ast-reg-id src))
       (not (ast-reg-group-size dst)) (not (ast-reg-group-size src))
       (not (ast-reg-index dst)) (not (ast-reg-index src))
       (not (ast-reg-pred-mode dst)) (not (ast-reg-pred-mode src))
       (let ([de (ast-reg-element dst)] [se (ast-reg-element src)])
         (define (element-name e) (and e (string-downcase (format "~a" e))))
         (define kind (ast-reg-kind dst))
         (or (and (eq? kind 'x) (not de) (not se))
             (and (eq? kind 'v) (not scalable?)
                  (equal? (element-name de) "16b") (equal? (element-name se) "16b"))
             (and (eq? kind 'z) de (equal? (element-name de) (element-name se)))))))

(define (redundant-instruction? ins [scalable? #f])
  (match ins
    [(ast-ins 'mov #f (list dst src) _)
     (whole-register-self-move? dst src scalable?)]
    [(ast-ins 'orr #f (list dst src1 src2) _)
     (and (ast-reg? dst) (eq? (ast-reg-kind dst) 'z)
          (whole-register-self-move? dst src1)
          (whole-register-self-move? dst src2))]
    [_ #f]))

;; mrs/msr 的系统寄存器操作数应按原名输出，不参与 Apple 符号前缀规则。
;; MSR 的立即数形式 (msr pan, #1) 的操作数是 PSTATE 字段, 不是系统寄存器: 不算
;; (原先按名字查到 PAN 的寄存器编码, 输出 msr S3_0_C4_C2_3, #1, clang 拒)
(define (sysreg-operand? mnem op operands)
  (and (memq mnem '(mrs msr))
       (not (and (eq? mnem 'msr) (pair? operands) (not (ast-reg? (last operands)))))
       (or (and (ast-label? op) (not (ast-label-reloc op)))
           (ast-name? op))
       (label-looks-like-system-reg? (operand-name op))))

(define (operand-name op)
  (if (ast-name? op) (ast-name-name op) (ast-label-name op)))

;; ============================================================
;; Directive 输出
;; ============================================================

;; 直接写入端口版本，返回是否输出了内容
(define (emit-directive/port dir port)
  (match-define (ast-directive kind name args _) dir)
  (define config (current-emit-config))
  (define prefix (emit-config-label-prefix config))

  (case kind
    ;; 函数开始 (旧兼容路径 - 不输出 .globl，由 emit-function/port 根据 export 属性处理)
    [(function)
     (when (eq? (emit-config-syntax config) 'apple)
       (port-write-string port ".p2align 2")
       (port-newline port))
     (emit-asm-symbol/port name port prefix)
     (port-write-string port ":")
     #t]

    ;; 函数结束
    [(end-function)
     (when (emit-config-emit-cfi? config)
       (port-write-string port ".cfi_endproc")
       #t)
     #f]

    ;; 标签
    [(label)
     (port-write-string port prefix)
     (port-display port name)
     (port-write-string port ":")
     #t]

    ;; 节
    [(section)
     (port-write-string port ".section ")
     (port-display port (section-name-for-config name config))
     #t]

    ;; 对齐 (在代码段中使用 nop 填充)
    [(align)
     (port-write-string port (emit-config-indent config))
     (port-write-string port ".p2align ")
     (port-display port (car args))
     ;; 填充值与最大跳过量 (gnu-parser; 评审 3 F-8): .p2align 3,255 / .p2align 4,,2
     (when (pair? (cdr args))
       (port-write-string port ",")
       (when (cadr args) (port-display port (cadr args)))
       (when (caddr args)
         (port-write-string port ",")
         (port-display port (caddr args))))
     ;; ARM64 nop = 0xd503201f，汇编器在代码段默认会用 nop 填充
     #t]

    ;; 全局符号
    [(global)
     (port-write-string port ".globl ")
     (emit-asm-symbol/port name port prefix)
     #t]

    ;; 数据
    [(ascii asciz)
     (port-write-string port ".")
     (port-display port kind)
     (port-write-string port " ")
     (emit-data-values/port args port)
     #t]

    [(byte byte2 byte4 byte8 byte16 byte32)
     (port-write-string port (sized-data-directive->asm kind))
     (port-write-string port " ")
     (emit-sized-data-values/port kind args port)
     #t]

    ;; 只有数的数据/填充指示 (.zero/.space/.skip/.fill/.inst), 原样 (gnu-parser)
    [(raw)
     (port-write-string port (car args))
     #t]

    ;; save!/load!/weak-mov/reg-interfere - 不直接输出 (由寄存器分配器处理)
    [(save! load! weak-mov reg-interfere) #f]

    ;; 其他
    [else
     (port-write-string port (emit-comment-prefix config))
     (port-write-string port " unknown directive: ")
     (port-display port kind)
     #t]))

;; 返回字符串版本 (兼容)
(define (emit-directive dir)
  (define out (open-output-string))
  (if (emit-directive/port dir out)
      (get-output-string out)
      ""))

;; ============================================================
;; 局部标签名称生成
;; ============================================================

;; 当前函数名 (用于生成局部标签)
(define current-function-name (make-parameter #f))

;; 当前函数的局部标签集合 (用于区分局部/外部引用)
(define current-function-labels (make-parameter (set)))

;; Same-position labels are represented as aliases of the one label emitted
;; for a block. This keeps inline-expanded call-site labels branchable.
(define current-function-label-aliases (make-parameter (hash)))

;; 引用时输出函数符号的标签集合: 入口块主标签为函数名时即它, merge-colocated-labels?
;; 启用时为入口块主标签 (function-label-context)
(define merged-labels (make-parameter (set)))

;; 局部标签名到唯一 ID 的映射 (用于处理转换后可能重名的情况)
(define local-label-ids (make-parameter (hash)))

;; 生成局部标签名: L<func>$<label>
;; 使用 L 前缀使其成为局部标签（不导出到符号表）
;; 自动转换不合法的字符，并确保唯一性
(define (make-local-label fn-name label-name)
  (define sanitized-fn (sanitize-symbol fn-name))
  (define ids (local-label-ids))
  ;; 从预计算的映射中获取唯一标签名
  (define unique-label (hash-ref ids label-name (sanitize-symbol label-name)))
;; ELF 的汇编器局部标号以 .L 开头 (L 开头的是普通局部符号, 进符号表, objdump/perf 按它把函数
  ;; 切成多段; 评审 3 F-20); Mach-O 的是 L
  (format "~aL~a$~a" (if (eq? (emit-config-syntax (current-emit-config)) 'apple) "" ".")
          sanitized-fn unique-label))

;; 指令操作数里的标号 (含内存操作数的偏移)
(define (instruction-label-operands ins)
  (for*/list ([op (in-list (ast-ins-operands ins))]
              [l (in-value (cond [(ast-label? op) op]
                                 [(and (ast-mem? op) (ast-label? (ast-mem-offset op))) (ast-mem-offset op)]
                                 [(and (ast-pool? op) (ast-label? (ast-pool-value op))) (ast-pool-value op)]
                                 [else #f]))]
              #:when l)
    l))

(define (emit-module-items/port items port)
  (when (pair? items)
    (port-newline port)
    (for ([item (in-list items)])
      (define rendered (emit-directive item))
      (unless (string=? rendered "")
        (port-write-string port rendered)
        (port-newline port)))))

;; ============================================================
;; 工具函数
;; ============================================================

(define (format-label name)
  (define config (current-emit-config))
  (define prefix (emit-config-label-prefix config))
  (asm-symbol-token name prefix))

(define (indent-line line)
  (define config (current-emit-config))
  (string-append (emit-config-indent config) line))

;; ------------------------------------------------------------
;; 以下由 codegen/component/emit.rkt 移来的纯定义 (评审 2 S-5)
(require (only-in "debug-reg-map.rkt" debug-reg-id->name debug-internal-reg-id? debug-alloc-record-empty?))   ; 一份 (v9.3-dev 320f125c65)
(require (only-in "../../parser/util/frontend.rkt" format-srcloc)
         "../../pipeline/util/regalloc/allocator.rkt"
         "../../pipeline/util/regalloc/abi.rkt"
         (only-in racket/intmap in-intmap-pairs))
(provide debug-reg-id->name
         debug-internal-reg-id?
         debug-alloc-record-empty?
         debug-allocation-records
         debug-resolve-coalesced
         debug-register-byte-size
         debug-dwarf-reg-number
         debug-record-view-specs
         debug-fallback-variable-specs
         debug-variable-specs
         debug-record->variables
         debug-register-function!/port
         emit-instruction/port
         emit-instruction
         emit-function/port
         emit-function/port*
         emit-function
         emit-function/result
         emit-module/port
         emit-module/port*
         emit-module
         emit-to-port
         current-data-label-owners
         data-label-owners)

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

;; 规范宽度的字节数 (gpr 8、fpr 16; 谓词没有 DWARF 基本类型)
(define (debug-register-byte-size reg)
  (case (reg-id-class reg)
    [(gpr fpr) (quotient (reg-id-width reg) 8)]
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
    (define bad (or (apple-relocation-violation mnem operands)
                    (apple-local-target-violation mnem suffix operands)))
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

(define (emit-function/port fn port)
  (if (current-debug-file-state)
      (emit-function/port* fn port)
      (call-with-fresh-debug-file-state
       (lambda () (emit-function/port* fn port)))))

;; 函数的标号上下文: 局部标号集合、标号到所在块的主标号的别名、并进函数名的入口标号、局部标号到
;; 唯一输出名的映射。输出函数体时设成当前上下文; 数据里引用函数的局部标号时同样用它
;; (call-with-function-label-context), 两处写出同一个名字
(define (function-label-context fn)
  (define config (current-emit-config))
  (define fn-name (asm-function-name fn))
  (define merge-labels? (emit-config-merge-colocated-labels? config))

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

  ;; 由函数符号代表的入口块主标签: 不输出 L<func>$<label>, 引用时输出函数符号。
  ;; 主标签就是函数名时总是如此 (函数头已输出函数符号; 如 `b.ne a` 写在函数 a 里),
  ;; 其它主标签仅在 --merge-labels 时合并
  (define entry-id (asm-function-entry fn))
  (define entry-label
    (and entry-id (fn-get-label fn entry-id)))
  (define labels-to-merge
    (if (and entry-label (or merge-labels? (eq? entry-label fn-name)))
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
  (values local-labels label-aliases labels-to-merge label-id-map))

(define (call-with-function-label-context fn thunk)
  (define-values (local-labels label-aliases labels-to-merge label-id-map) (function-label-context fn))
  (parameterize ([current-function-name (asm-function-name fn)]
                 [current-function-labels local-labels]
                 [current-function-label-aliases label-aliases]
                 [merged-labels labels-to-merge]
                 [local-label-ids label-id-map])
    (thunk)))

(define (emit-function/port* fn port)
  (define config (current-emit-config))
  (define prefix (emit-config-label-prefix config))
  (define fn-name (asm-function-name fn))
  (define merge-labels? (emit-config-merge-colocated-labels? config))
  (define debug-low-label (asm-symbol-token fn-name prefix))
  (define debug-high-label (debug-function-end-label fn-name))
  (debug-register-function!/port fn debug-low-label debug-high-label port)

  (define entry-id (asm-function-entry fn))
  (define-values (local-labels label-aliases labels-to-merge label-id-map)
    (function-label-context fn))
  ;; 有间接跳转又有取地址的块: 按源码顺序输出全部块, 不删末尾到下一块的 b (control-flow.rkt;
  ;; 评审 3 U-2: 分支表 Ltab: b Lc0; b Lc1 按 Ltab + 4k 取到, 原先各项按控制流重排或删掉)
  (define layout? (fn-get-info fn 'layout-preserving #f))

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

    ;; 函数在默认 .text 之外的代码段 (.text.hot 一类): ELF 在函数前换段, 函数后切回 .text。Apple 的
    ;; .text.* 都是 __TEXT,__text (section-name-for-config), 不换 (评审 3 F-14: 原先函数总在 .text)
    (define fn-section (fn-get-info fn 'section #f))
    (define own-section?
      (and fn-section (not (eq? (emit-config-syntax config) 'apple)) (not (default-text-section? fn-section))))
    (when own-section?
      (port-write-string port ".section ")
      (port-write-string port (section-name-for-config fn-section config))
      (port-newline port))

    ;; 对齐指令 (使用函数属性或默认值)
    (port-write-string port ".p2align ")
    (port-display port fn-align)
    (port-newline port)

    ;; ELF: 函数符号的类型与大小 (评审 3 F-20: 原先没有, f 是 NOTYPE、大小 0, 调试器与 perf 拿不到
    ;; 函数边界)。Mach-O 没有 .type/.size
    (define elf? (not (eq? (emit-config-syntax config) 'apple)))
    (when elf?
      (port-write-string port ".type ")
      (emit-asm-symbol/port fn-name port prefix)
      (port-write-string port ", %function")
      (port-newline port))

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

    ;; 调用 (bl、blr*) 不算: 返回之后落到后继。原先算, 调用是块的最后一条、后继排在别处时不补 b,
    ;; 返回后执行排在后面的代码 (下一个函数); bl L 紧跟 L: 时这条 bl 被当成到下一块的跳转删掉
    (define (ins-unconditional-branch? ins)
      (define info (ins-branch-info ins))
      (and info (eq? (branch-info-branch-type info) 'unconditional) (not (call-instruction? ins))))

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
      (and (not layout?)
           (= (length succs) 1)
           (not (hash-has-key? visited (bb-id-val (car succs))))
           (let* ([instructions (basic-block-instructions block)]
                  [n (pvector-length instructions)])
             (and (> n 0)
                  (let* ([last-ins (pvector-ref instructions (sub1 n))]
                         [target (and (ast-ins? last-ins) (not (call-instruction? last-ins))
                                      (branch-target-label last-ins))]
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
             (or (for/first ([succ (in-list succs)]
                             #:unless (and target-id
                                           (= (bb-id-val succ)
                                              (bb-id-val target-id))))
                   succ)
                 ;; 分支目标就是落空的后继 (tbnz x, #n, T 紧跟 T:): 两条边指向同一块, 后继表里
                 ;; 只有它。落空的后继仍是它; 原先这里得 #f, 这一块排在函数末尾时条件不成立
                 ;; 就越过函数尾 (独立复审 r11 F5)
                 ;; 只在目标是源码顺序里紧跟的那一块时成立。函数的最后一块以条件分支结束
                 ;; (由标号起头的函数落入下一个函数; b.ne loop 之后没有指令) 时后继表里也只有
                 ;; 分支目标, 而它不是落空的后继: 原先认作落空, 补出 b loop, 条件不成立时跳回
                 ;; 循环而不是落出函数 (评审 R1)
                 (and target-id
                      (pair? succs)
                      (null? (cdr succs))
                      (= (bb-id-val (car succs)) (bb-id-val target-id))
                      (let ([cur (bb-id-val (basic-block-id block))])
                        (eqv? (bb-id-val target-id)
                              (for/fold ([next #f]) ([kv (in-intmap-pairs (asm-function-blocks fn))])
                                (define k (car kv))
                                (if (and (> k cur) (or (not next) (< k next))) k next))))
                      (car succs))))))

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

    ;; 函数里有没有 z、p 寄存器 (删冗余传送时用, 见 whole-register-self-move?)
    (define fn-scalable?
      (delay
        (let ()
          (define (scalable-operand? op)
            (match op
              [(ast-reg kind _ _ _ _ _ _) (and (memq kind '(z p pn)) #t)]
              [(ast-mem base offset _ _ _ _) (or (scalable-operand? base) (scalable-operand? offset))]
              [(ast-reglist regs _) (ormap scalable-operand? regs)]
              [(ast-form pieces _) (ormap scalable-operand? pieces)]
              [_ #f]))
          (for*/or ([kv (in-intmap-pairs (asm-function-blocks fn))]
                    [ins (in-pvector (basic-block-instructions (cdr kv)))])
            (and (ast-ins? ins) (ormap scalable-operand? (ast-ins-operands ins)))))))

    ;; 一个块的标号与指令 (后继另行处理); 返回块与后继, 块不存在时 #f
    (define (emit-block-body bb-id)
      (hash-set! visited (bb-id-val bb-id) #t)
      (define block (fn-get-block fn (bb-id-val bb-id)))
      (cond
        [(not block) (values #f '())]
        [else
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

          ;; 出口块 (ret、尾调用、跳出本函数): 尾声改了 CFA 与恢复的寄存器, 之后按布局排在它后面的块
          ;; 仍在帧里。--cfi 时进块前 .cfi_remember_state、出块后 .cfi_restore_state, 本模块记的 CFA
          ;; 状态同样存回 (评审 3 F-4: 原先线性跟踪, 循环体排在 ret 之后时 bl g 处 CFA = sp, C++
          ;; 异常穿过时 ELF 挂住、Apple 段错误)
          (define exit-block? (and (emit-config-emit-cfi? config) (current-cfi-state) (null? succs)))
          (define saved-cfi (and exit-block? (struct-copy cfi-state (current-cfi-state))))
          (when exit-block? (emit-cfi-directive/port port "cfi_remember_state"))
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
                                (redundant-instruction? ins (force fn-scalable?))))
                 (emit-debug-loc/port ins port)
                 (emit-instruction/port ins port)
                 (port-newline port)
                 (emit-cfi-after-ins/port ins port))]
              [(ast-directive? ins)
               (when (emit-directive/port ins port)
                 (port-newline port))]))
          (when exit-block?
            (emit-cfi-directive/port port "cfi_restore_state")
            (define st (current-cfi-state))
            (set-cfi-state-sp-offset! st (cfi-state-sp-offset saved-cfi))
            (set-cfi-state-cfa-reg! st (cfi-state-cfa-reg saved-cfi))
            (set-cfi-state-cfa-offset! st (cfi-state-cfa-offset saved-cfi))
            (set-cfi-state-sp-vl! st (cfi-state-sp-vl saved-cfi))
            (set-cfi-state-cfa-vl! st (cfi-state-cfa-vl saved-cfi)))
          (values block succs)]))

    ;; 按控制流 (深度优先, 落空的后继先) 输出
    (define (emit-block bb-id)
      (unless (hash-has-key? visited (bb-id-val bb-id))
        (define-values (block succs) (emit-block-body bb-id))
        (when block
          (define fallthrough (implicit-fallthrough block succs))
          (when (and fallthrough
                     (hash-has-key? visited (bb-id-val fallthrough)))
            (emit-synthetic-branch-to fallthrough))

          ;; 后继块
          (for ([succ (in-list (ordered-successors block succs))])
            (emit-block succ)))))

    (cond
      [(not entry-id) (void)]   ; 只有非空函数才输出基本块
      [layout?
       ;; 按块号 (源码顺序) 输出全部块, 入口在前; 落空的后继不是下一块时补一条 b
       (define ids
         (let ([all (sort (for/list ([kv (in-intmap-pairs (asm-function-blocks fn))]) (car kv)) <)])
           (cons (bb-id-val entry-id) (remove (bb-id-val entry-id) all))))
       (for ([k (in-list ids)] [next (in-sequences (in-list (cdr ids)) (in-value #f))])
         (define-values (block succs) (emit-block-body (bb-id k)))
         (define fallthrough (and block (implicit-fallthrough block succs)))
         (when (and fallthrough (not (eqv? (bb-id-val fallthrough) next)))
           (emit-synthetic-branch-to fallthrough)))]
      [else
       (emit-block entry-id)
       ;; 控制流到不了、但标号被指令或数据引用的块 (adrp/add :lo12:/adr/ldr 字面量取地址、
       ;; 别的块里的分支、.quad L1) 也输出, 按块号 (源码顺序); 原先只输出从入口可达的块, 引用
       ;; 它们的指令指向不存在的标号 (评审 2 期间发现: adrp x0, 1f 而 1: 被 b 1f+4 跳过); 数据
       ;; 引用的原先不算 (评审 3 F-10)
       (define referenced-ids
         (sort (remove-duplicates
                (append
                 (for*/list ([kv (in-intmap-pairs (asm-function-blocks fn))]
                             [ins (in-pvector (basic-block-instructions (cdr kv)))]
                             #:when (ast-ins? ins)
                             [l (in-list (instruction-label-operands ins))]
                             [id (in-value (fn-get-id fn (ast-label-name l)))]
                             #:when id)
                   (bb-id-val id))
                 (for*/list ([n (in-list (fn-get-info fn 'address-taken-labels '()))]
                             [id (in-value (fn-get-id fn n))]
                             #:when id)
                   (bb-id-val id))))
               <))
       (for ([k (in-list referenced-ids)])
         (emit-block (bb-id k)))])

    ;; Apple: 字面量池 (ldr x0, =imm) 放在本函数之后、下一个符号之前 (.ltorg), 归本函数的
    ;; atom。不写时汇编器把池放在段尾, 有 .subsections_via_symbols 时归最后一个函数的 atom,
    ;; ld -dead_strip、-order_file 把它与本函数分开, 装载的是别处的字节 (评审 3 F-6)
    (when (and (eq? (emit-config-syntax config) 'apple) (fn-uses-literal-pool? fn))
      (port-write-string port "    .ltorg")
      (port-newline port))

    (when (emit-config-emit-cfi? config)
      (port-write-string port ".cfi_endproc")
      (port-newline port))
    (when elf?
      (port-write-string port ".size ")
      (emit-asm-symbol/port fn-name port prefix)
      (port-write-string port ", .-")
      (emit-asm-symbol/port fn-name port prefix)
      (port-newline port))
    (emit-debug-text-label/port debug-high-label port)
    (when own-section?
      (define state (current-debug-file-state))
      (when (and state (emit-config-emit-debug-info? config))
        (set-debug-file-state-other-ranges! state (cons (cons debug-low-label debug-high-label)
                                                        (debug-file-state-other-ranges state))))
      (port-write-string port ".text")
      (port-newline port))))

;; 函数里有没有字面量池操作数 (=imm、=sym)
(define (fn-uses-literal-pool? fn)
  (for*/or ([kv (in-intmap-pairs (asm-function-blocks fn))]
            [ins (in-pvector (basic-block-instructions (cdr kv)))]
            #:when (ast-ins? ins)
            [op (in-list (ast-ins-operands ins))])
    (ast-pool? op)))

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
  (define module-items (cfg-get-info cfg 'module-items '()))
  (parameterize ([current-data-label-owners
                  (data-label-owners (for*/list ([i (in-range (cfg-function-count cfg))]
                                                 [fn (in-value (cfg-get-function cfg i))]
                                                 #:when (and fn (not (fn-get-info fn 'inline-only #f))))
                                       fn)
                                     module-items)])
    (emit-module-items/port module-items port))
  (emit-debug-dwarf-footer/port port)
  (when (eq? (emit-config-syntax config) 'apple)
    (port-write-string port ".subsections_via_symbols")
    (port-newline port)))

;; 返回字符串版本 (兼容)
(define (emit-module cfg)
  (define out (open-output-string))
  (emit-module/port cfg out)
  (get-output-string out))

;; 输出到端口 (使用高性能端口版本)
(define (emit-to-port cfg port #:config [config (current-emit-config)])
  (parameterize ([current-emit-config config])
    (emit-module/port cfg port)))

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
  current-data-label-owners  ; 模块级数据里引用的函数局部标号 -> 函数 (评审 3 F-10)
  data-label-owners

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

;; ============================================================
;; 函数输出 (高性能端口版本)
;; ============================================================

;; ============================================================
;; 模块输出 (高性能端口版本)
;; ============================================================

;; 输出到文件 (使用高性能端口版本)
(define (emit-to-file cfg path #:config [config (current-emit-config)])
  (parameterize ([current-emit-config config])
    (call-with-output-file path
      (lambda (out)
        (emit-module/port cfg out))
      #:exists 'truncate/replace)))


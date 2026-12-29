#lang racket/base
(require "wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; ============================================================
;; driver/gen-assembly-grammar.rkt - 生成汇编语法数据
;; ============================================================
;;
;; 读 MRS Instructions.json, 经 grammar/util/compile.rkt 写出
;; syntax/data/generated/assembly-grammar.rktd (grammar/component/store.rkt 读)。
;; 具名系统寄存器取自 syntax/data/generated/sysreg-table.rktd (MRS Registers.json,
;; 由 driver/gen-sysreg-table.rkt 生成)。
;;
;;   racket driver/gen-assembly-grammar.rkt -j <Instructions.json> [-s <sysreg-table>] [-o <输出>]

(require racket/cmdline
         racket/pretty
         json
         "../grammar/util/compile.rkt")

(module+ main
  (define json-path
    (make-parameter "data/aarchmrs/cache/AARCHMRS_OPENSOURCE_A_profile_FAT-2025-12/Instructions.json"))
  (define sysreg-path
    (make-parameter "syntax/data/generated/sysreg-table.rktd"))
  (define output-path
    (make-parameter "syntax/data/generated/assembly-grammar.rktd"))
  (command-line
   #:program "gen-assembly-grammar"
   #:once-each
   [("-j" "--json") path "Instructions.json" (json-path path)]
   [("-s" "--sysreg") path "sysreg-table.rktd" (sysreg-path path)]
   [("-o" "--output") path "输出文件" (output-path path)]
   #:args ()
   (define system-registers
     (call-with-input-file (sysreg-path)
       (lambda (in)
         (for/list ([d (in-port read in)] #:when (pair? d))
           (symbol->string (car d))))))
   ;; 名字 -> 访问 (sysreg-access.rktd, 与 sysreg-table 同目录)
   (define access-path (regexp-replace #rx"sysreg-table" (sysreg-path) "sysreg-access"))
   (define access
     (call-with-input-file access-path
       (lambda (in)
         (for/hash ([d (in-port read in)] #:when (pair? d))
           (values (string-upcase (symbol->string (car d))) (cdr d))))))
   (define grammar (compile-grammar (call-with-input-file (json-path) read-json)
                                    #:system-registers system-registers
                                    #:system-register-access access))
   (call-with-output-file (output-path)
     (lambda (out)
       (fprintf out ";; assembly-grammar.rktd - MRS 汇编语法 (A64 指令与别名)\n")
       (fprintf out ";; 生成: racket driver/gen-assembly-grammar.rkt; 格式见 grammar/util/compile.rkt\n")
       (write grammar out)
       (newline out))
     #:exists 'replace)
   (printf "已保存 ~a: 规则 ~a 条, 编码 ~a 个\n" (output-path)
           (length (cdr (assq 'rules (cdr grammar))))
           (length (cdr (assq 'encodings (cdr grammar)))))))

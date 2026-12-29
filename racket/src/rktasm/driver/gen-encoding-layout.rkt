#lang racket/base

;; ============================================================
;; driver/gen-encoding-layout.rkt - 生成 syntax/data/generated/encoding-layout.rktd (生成时)
;; ============================================================
;;
;; racket driver/gen-encoding-layout.rkt [Instructions.json] [输出]
;; 默认读 data/aarchmrs/cache/<版本>/Instructions.json (data/aarchmrs/prepare-aarchmrs.sh 解压)。
;; 每行 (名字 固定值 掩码 ((字段名 起始位 宽度) ...)), 按名字排序; 布局见 grammar/util/layout.rkt。
;; 编码器 (grammar/util/encode.rkt) 读它, 给两个参考汇编器都不认识的指令输出 .inst (评审 2 V-11)。

(require json
         racket/cmdline
         racket/runtime-path
         "../grammar/util/layout.rkt")

(define-runtime-path default-json
  "../data/aarchmrs/cache/AARCHMRS_OPENSOURCE_A_profile_FAT-2025-12/Instructions.json")
(define-runtime-path default-out "../syntax/data/generated/encoding-layout.rktd")

(module+ main
  (define-values (in out)
    (command-line
     #:args ([in (path->string default-json)] [out (path->string default-out)])
     (values in out)))
  (define layouts
    (sort (instruction-layouts (call-with-input-file in read-json))
          string<? #:key layout-name))
  (call-with-output-file out #:exists 'truncate/replace
    (lambda (o)
      (displayln ";; 生成: driver/gen-encoding-layout.rkt (MRS AARCHMRS_OPENSOURCE_A_profile_FAT-2025-12)" o)
      (displayln ";; (名字 固定值 掩码 ((字段名 起始位 宽度) ...))" o)
      (for ([l (in-list layouts)])
        (write (list (layout-name l) (layout-value l) (layout-mask l) (layout-fields l)) o)
        (newline o))))
  (printf "~a: ~a 个编码\n" out (length layouts)))

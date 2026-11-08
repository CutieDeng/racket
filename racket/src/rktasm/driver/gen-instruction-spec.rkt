#!/usr/bin/env racket
#lang racket
(require "wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; ============================================================
;; gen-instruction-spec.rkt
;; 从 MRS JSON 提取指令规范 - 唯一的核心数据生成器
;; ============================================================
;;
;; 生成: syntax/data/generated/instruction-spec.rktd
;; 本文件读 JSON、写 .rktd; 条目的推导在 syntax/util/extract/instruction-spec.rkt

(require "../syntax/component/extract/loader.rkt"
         "../syntax/util/extract/instruction-spec.rkt")

;; json-path -> 条目表
(define (extract-instruction-spec json-path)
  (json->instruction-spec (read-instructions-json json-path)))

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
      (fprintf out ";; 格式: (encoding-id mnemonic template constraints operand-fields operand-table)\n")
      (fprintf out ";;   见 syntax/util/spec-entry.rkt\n")
      (fprintf out ";;\n")
      (fprintf out ";; encoding-id: MRS 编码名; 变体加后缀:\n")
      (fprintf out ";;   /o<k>  可选组/候选展开的第 k 个形式 (模板构造只取第一个候选)\n")
      (fprintf out ";;   /X     W/X 二选一寄存器的 X 形式\n")
      (fprintf out ";;   <父编码>=<别名>  MRS 别名 (cmp/tst/mov ...)\n")
      (fprintf out ";; operand-table: 按操作数位置的约束与操作数间关系 (constraint.rkt)\n")
      (fprintf out ";;\n")
      (fprintf out ";; 这是唯一的核心数据文件，其他数据可从此计算:\n")
      (fprintf out ";;   - Layer2 签名: 从 template 通过 parse-template-signature 计算\n")
      (fprintf out ";;   - Layer1 类别: 从 Layer2 签名通过 layer2->layer1 计算\n")
      (fprintf out ";;\n")
      (fprintf out ";; 生成命令:\n")
      (fprintf out ";;   racket driver/gen-instruction-spec.rkt\n")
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

#lang racket/base

;; ============================================================
;; semantic/util/prefix.rkt - 须与下一条相邻的指令 (纯)
;; ============================================================
;;
;; MOVPRFX 与其后的破坏性指令是一对: 两条之间不能有别的指令 (ARM ARM CONSTRAINED
;; UNPREDICTABLE; clang 拒 "instruction is unpredictable when following a movprfx")。
;; 调度 (schedule.rkt split-regions)、溢出重写 (rewriter.rkt)、重载拆分 (remat-split.rkt)
;; 都不能在两条之间插入或挪动指令 (评审 1 R2-7, 评审 2 U-7)。

(require "../../parser/util/ast.rkt")

(provide prefix-instruction?)

(define (prefix-instruction? st)
  (and (ast-ins? st) (eq? (ast-ins-mnemonic st) 'movprfx)))

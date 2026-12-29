#lang racket/base

;; ============================================================
;; semantic/util/prefix.rkt - 须与下一条相邻的指令 (纯)
;; ============================================================
;;
;; MOVPRFX 与其后的破坏性指令是一对: 两条之间不能有别的指令 (ARM ARM CONSTRAINED
;; UNPREDICTABLE; clang 拒 "instruction is unpredictable when following a movprfx")。
;; MOPS 的序言 (CPY*P、SET*P ...) 与主体 (*M) 同样须与下一条相邻: 序言、主体、收尾是一组
;; (ARM ARM; 中断后按寄存器状态续做; 评审 2 U-14: 原先调度在三条之间插入无关指令)。
;; 调度 (schedule.rkt split-regions)、溢出重写 (rewriter.rkt)、重载拆分 (remat-split.rkt)
;; 都不能在相邻的指令之间插入或挪动指令 (评审 1 R2-7, 评审 2 U-7); 前缀可连成链 (MOPS 三条)。

(require "../../parser/util/ast.rkt")

(provide prefix-instruction?)

(define (prefix-instruction? st)
  (and (ast-ins? st)
       (or (eq? (ast-ins-mnemonic st) 'movprfx)
           (regexp-match? #rx"^(cpyf?|setg?o?)[pm]" (symbol->string (ast-ins-mnemonic st))))))

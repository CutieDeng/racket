#lang racket

(require "../../util/extract/loader.rkt")   ; 纯定义 (P2b)

(require json)

(provide read-instructions-json
         get-assembly-rules
         get-instructions
         get-a64-instruction-set)

;; ============================================================
;; JSON Loader for AARCHMRS Instructions.json
;; ============================================================

;; Read the full Instructions.json file
(define (read-instructions-json path)
  (call-with-input-file path read-json))

;; 接口的实现 (docs/design-structure.md §5; driver/wiring.rkt 装上)
(provide syntax-loader-implementation)
(define syntax-loader-implementation
  (syntax-loader-impl read-instructions-json))

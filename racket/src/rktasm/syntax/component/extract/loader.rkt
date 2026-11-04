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

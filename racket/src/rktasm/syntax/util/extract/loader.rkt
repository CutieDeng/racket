#lang racket

;; 由 syntax/component/extract/loader.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出

(require json)

(provide get-assembly-rules
         get-instructions
         get-a64-instruction-set)


;; Extract assembly_rules hash table
(define (get-assembly-rules json-data)
  (hash-ref json-data 'assembly_rules
            (lambda () (error 'get-assembly-rules "missing 'assembly_rules' key"))))

;; Extract instructions array
(define (get-instructions json-data)
  (hash-ref json-data 'instructions
            (lambda () (error 'get-instructions "missing 'instructions' key"))))

;; Extract the A64 instruction set (first element of instructions array)
(define (get-a64-instruction-set json-data)
  (match (get-instructions json-data)
    [(list a64 _ ...) a64]
    ['() (error 'get-a64-instruction-set "empty instructions array")]))

;; ------------------------------------------------------------
;; 接口 (docs/system-design.md §2): syntax/component/extract/loader.rkt 实现, driver/wiring.rkt 装进系统
;; ------------------------------------------------------------
(require "../../../system/util/interface.rkt")
(provide (struct-out syntax-loader-impl)
         read-instructions-json)
(define-interface syntax-loader
  (read-instructions-json path))

#lang racket/base

;; ============================================================
;; semantic/util/managed-reg-kinds.rkt - 托管调用 (.call/.inline) 形参的寄存器种类 (纯)
;; ============================================================
;;
;; 形参按种类分: GPR (x w)、定长 FPR (标量 s d、向量 v q)、SVE z、谓词 (p pn)。
;; inline.rkt 与 ipa-callconv.rkt 共用 (原先各写一份)。寄存器堆的归属见
;; parser/util/ast.rkt 的 register-kind-file。

(provide gpr-kind?
         scalar-fpr-kind?
         vector-fpr-kind?
         sve-fpr-kind?
         predicate-kind?
         fixed-fpr-kind?)

;; gpr-kind? 取 parser/util/ast.rkt 的 (评审 3 S-7(b))
(require (only-in "../../parser/util/ast.rkt" gpr-kind?))

(define (scalar-fpr-kind? k)
  (memq k '(s d)))

(define (vector-fpr-kind? k)
  (memq k '(v q)))

(define (sve-fpr-kind? k)
  (eq? k 'z))

(define (predicate-kind? k)
  (memq k '(p pn)))

(define (fixed-fpr-kind? k)
  (or (scalar-fpr-kind? k)
      (vector-fpr-kind? k)))

#lang racket/base

;; x86/util/regkey.rkt - what an operand reads or writes, as one symbol
;;
;; A key is a physical register's allocation base (rax, xmm3, k2 - every view of one register
;; has the same key: eax, al and ah all key rax; ymm3 and zmm3 key xmm3) or v:<name> for a
;; virtual register. rsp, rip and anything else with no allocation base have no key (#f).
;;
;; The allocator (x86/util/regalloc.rkt) names interference-graph nodes with these keys and the
;; scheduler (x86/util/schedule.rkt) names dependencies with them; both must agree on what "the
;; same register" means, so the definitions live here and not in either of them.

(require racket/match "spec.rkt")

(provide vreg-key vreg-key? vreg-key-name phys-base vreg-class operand-key)

(define (vreg-key name) (string->symbol (format "v:~a" name)))
(define (vreg-key? k) (regexp-match? #rx"^v:" (symbol->string k)))
(define (vreg-key-name k) (string->symbol (substring (symbol->string k) 2)))
(define (phys-base n)
  ;; any view name -> allocation base: gpr64 name, xmmN, kN; #f for rsp/rip/other
  (define i (reg-name-info n))
  (and i
       (case (car i)
         [(gpr) (let ([b (gpr-base-name n)]) (and (not (eq? b 'rsp)) b))]
         [(xmm ymm zmm) (string->symbol (format "xmm~a" (caddr i)))]
         [(k) n]
         [else #f])))
(define (vreg-class cls) (case cls [(gpr) 'gpr] [(xmm ymm zmm) 'vec] [(k) 'k]))
(define (operand-key u)
  (match u
    [(list* 'reg n _) (phys-base n)]
    [(list* 'vreg cls name _) (vreg-key name)]
    [_ #f]))

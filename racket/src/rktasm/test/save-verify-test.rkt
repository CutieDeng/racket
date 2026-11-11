#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

(require rackunit
         rackunit/text-ui
         "../parser/component/frontend.rkt"
         "../semantic/util/control-flow.rkt"
         "../semantic/component/save-verify.rkt")

;; 将源码字符串编译为首个函数并执行 save!/load! 验证
(define (verify-source source)
  (define parsed (parse-string source))
  (define items
    (for/list ([r (in-list (parse-results-items parsed))]
               #:when (parse-result-ok? r))
      (parse-result-instruction r)))
  (define cfg (build-cfg items 'test))
  (define fn (cfg-get-function cfg 0))
  (verify-save-load fn))

(define save-verify-tests
  (test-suite
   "save-verify 边界语义测试"

   (test-case "首 save! + 末 load! 通过（中间不强制配对）"
     (define info
       (verify-source
        "
(: function f)
(: label entry)
  (: save! x19)
  (mov x0 1)
  (: load! x19)
  (: load! x19)
  (ret)
(: end-function)
"))
     (check-equal? (length (save-load-errors info)) 0))

   (test-case "仅有 save! 报错"
     (define info
       (verify-source
        "
(: function f)
(: label entry)
  (: save! x19)
  (ret)
(: end-function)
"))
     (check-true (pair? (save-load-errors info)))
     (check-true
      (regexp-match?
       #rx"缺少结尾 load!"
       (car (save-load-errors info)))))

   (test-case "仅有 load! 报错"
     (define info
       (verify-source
        "
(: function f)
(: label entry)
  (: load! x19)
  (ret)
(: end-function)
"))
     (check-true (pair? (save-load-errors info)))
     (check-true
      (regexp-match?
       #rx"缺少开头 save!"
       (car (save-load-errors info)))))

   (test-case "首个是 load! 报错"
     (define info
       (verify-source
        "
(: function f)
(: label entry)
  (: load! x19)
  (: save! x19)
  (ret)
(: end-function)
"))
     (check-true (pair? (save-load-errors info)))
     (check-true
      (regexp-match?
       #rx"首个 save!/load! 指令应为 save!"
       (car (save-load-errors info)))))

   (test-case "末个是 save! 报错"
     (define info
       (verify-source
        "
(: function f)
(: label entry)
  (: save! x19)
  (: load! x19)
  (: save! x20)
  (ret)
(: end-function)
"))
     (check-true (pair? (save-load-errors info)))
     (check-true
      (ormap (lambda (msg)
               (regexp-match? #rx"末个 save!/load! 指令应为 load!" msg))
             (save-load-errors info))))

   ;; 评审 2 S-7: save-load 按寄存器堆存取 (.save w19 存 x19, .save d8 存 q8); 原先按种类比,
   ;; 报 "load! 寄存器 w19 未出现在任何 save! 中"
   (test-case "save!/load! 按寄存器堆配对: save! x19 d8 与 load! w19 v8 相同"
     (define info
       (verify-source
        "
(: function f)
(: label entry)
  (: save! x19 d8)
  (mov x19 x0)
  (: load! w19 v8)
  (ret)
(: end-function)
"))
     (check-equal? (save-load-errors info) '()))

   (test-case "load! 没保存过的寄存器仍报错"
     (define info
       (verify-source
        "
(: function f)
(: label entry)
  (: save! x19 d8)
  (: load! x20 d9)
  (ret)
(: end-function)
"))
     (check-equal? (length (filter (lambda (msg) (regexp-match? #rx"未出现在任何 save!" msg))
                                   (save-load-errors info)))
                   2))))

(module+ main
  (void (run-tests save-verify-tests)))

(module+ test
  (void (run-tests save-verify-tests)))

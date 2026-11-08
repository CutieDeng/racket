#lang racket/base
;; test/system-test.rkt — 同一进程里两个系统 (docs/system-design.md §3 规则 4)
;;
;; 系统 A 用默认配置 (调度模型 apple-m); 系统 B 只把调度组件的模型换成 flat (发射宽度 1、
;; 延迟全为 1)。同一输入按 A、B、A 的次序汇编 (全部函数调度): A 与 B 的输出不同,
;; 两次 A 的输出相同 (B 不影响 A 的缓存与设置); 两个系统的组件实例互不相同, 各自
;; 装载自己的数据。

(require rackunit
         racket/port
         racket/runtime-path
         "../driver/wiring.rkt"
         "../system/util/system.rkt"
         "../system/util/config.rkt"
         "../assembler/component/assemble.rkt"
         (only-in "../pipeline/util/sched-model.rkt" datum->sched-model sched-model-name)
         (only-in "../grammar/util/store.rkt" current-grammar))

(define-runtime-path input "../example/020-deflate-dynamic-litonly.asm")
(define-runtime-path abi-config-file "../config/abi.rktd")

(define flat-model
  (datum->sched-model '((name . flat) (issue-width . 1) (call-latency . 1) (default-latency . 1)
                        (default-port . int) (default-port-capacity . 4))
                      "system-test"))

(define (with-schedule-model cfg model)
  (struct-copy system-config cfg
               [pipeline-schedule (struct-copy pipeline-schedule-config
                                               (system-config-pipeline-schedule cfg)
                                               [model model])]))

(define system-a (make-system default-config))
(define system-b (make-system (with-schedule-model default-config flat-model)))

(define opts
  (struct-copy as-options default-as-options
               [input-syntax 'gnu]
               [asm-syntax 'apple]
               [default-abi 'aapcs64]
               [abi-config abi-config-file]
               [sp-write-policy 'allow]
               [scheduler-all? #t]))

;; 在系统 sys 里汇编 input, 返回 (cons 退出码 输出)
(define (assemble-in sys)
  (call-with-system
   sys
   (lambda ()
     (define rc #f)
     (define out (with-output-to-string (lambda () (set! rc (run-assembler (list input) opts)))))
     (cons rc out))))

(test-case "two systems in one process: different scheduler models, different outputs"
  (check-eq? (sched-model-name (pipeline-schedule-config-model (system-config-pipeline-schedule default-config)))
             'apple-m)
  (define a1 (assemble-in system-a))
  (define b (assemble-in system-b))
  (define a2 (assemble-in system-a))
  (check-equal? (car a1) 0)
  (check-equal? (car b) 0)
  (check-true (> (string-length (cdr a1)) 0))
  (check-not-equal? (cdr a1) (cdr b) "apple-m 与 flat 的调度结果应不同")
  (check-equal? (cdr a2) (cdr a1) "B 之后再用 A: 输出不变"))

(test-case "two systems hold separate component instances and caches"
  (for ([name (in-list '(grammar-store syntax-spec syntax-validator pipeline-schedule pipeline-abi-infer))])
    (check-false (eq? (system-ref system-a name) (system-ref system-b name)) (format "~a" name)))
  ;; 语法表各自装载 (同一份文件, 两个实例)
  (define ga (call-with-system system-a current-grammar))
  (define gb (call-with-system system-b current-grammar))
  (check-false (eq? ga gb))
  (check-eq? (call-with-system system-a current-grammar) ga))

(test-case "system-replace swaps one implementation and keeps the others"
  (define c (system-replace system-a 'pipeline-schedule (system-ref system-b 'pipeline-schedule)))
  (check-eq? (system-ref c 'pipeline-schedule) (system-ref system-b 'pipeline-schedule))
  (check-eq? (system-ref c 'syntax-spec) (system-ref system-a 'syntax-spec))
  (check-exn #rx"no interface" (lambda () (system-replace system-a 'no-such-interface #f))))

(test-case "a forwarder without a system names the interface"
  (check-exn #rx"grammar-store: no implementation in the current system"
             (lambda () (call-with-system #f current-grammar))))

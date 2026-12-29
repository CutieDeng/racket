#lang racket/base

;; x86 operation scheduler component: holds the section config (microarchitecture model,
;; priority, pressure limits, switches), reads the model file and implements the x86-schedule
;; interface. The pass itself is x86/util/schedule.rkt; driver/wiring-x86.rkt assembles this.
;;
;; The model file is read here and not in the wiring, for the same reason x86/component/spec.rkt
;; reads its own table: a component reads its data from the directory its config section gives
;; (docs/system-design.md §3 rule 2). It is read at most once per instance and only when a
;; function is actually scheduled, so a run that does not schedule never touches it.

(require racket/promise racket/string
         (only-in "../util/parse.rkt" instr-text)
         "../util/schedule.rkt"
         (only-in "../../pipeline/util/sched-model.rkt" sched-model-path datum->sched-model)
         "../../system/util/config.rkt"
         "../../system/util/interface.rkt")

(provide make-x86-schedule-implementation)

;; 接口的实现 (docs/system-design.md §2.2; driver/wiring-x86.rkt 组装)
(define (make-x86-schedule-implementation cfg)
  ;; 模型文件读一次: 第一次要调度 (或入口显式查模型) 时
  (define model (delay (read-model cfg)))
  (define report
    (if (x86-schedule-config-debug? cfg)
        (lambda (name n moved)
          (eprintf "[sched] ~a: region n=~a moved=~a\n" name n moved))
        void))
  ;; 屏障判定是「默认拒绝」的 (x86/util/spec.rkt 的 form-effects-beyond-model), 所以 debug 下
  ;; 把每条屏障与它成为屏障的理由打出来: 不然多出来的屏障无从复查
  (define report-barrier
    (if (x86-schedule-config-debug? cfg)
        (lambda (name x reasons)
          (eprintf "[sched] ~a: barrier ~a: ~a\n" name (instr-text x)
                   (string-join (for/list ([r reasons]) (format "~a" (car r))) ", ")))
        void))
  (x86-schedule-impl
   (lambda (fn) (schedule-fn fn cfg (force model) report report-barrier))
   (lambda () (force model))))

;; 模型文件读不了、定义非法时是配置错误, 不是 rktasm 的缺陷: setting 一栏是给出这个名字的
;; 设置 (--sched-model、ASMP_SCHED_MODEL 或默认的 x86-schedule.model), 由配置节带着
(define (read-model cfg)
  (define spec (x86-schedule-config-model cfg))
  (define setting (x86-schedule-config-model-setting cfg))
  (define (problem reason)
    (raise-config-error (list (config-problem setting spec reason))))
  (define path
    (with-handlers ([exn:fail? (lambda (e) (problem (exn-message e)))])
      (sched-model-path spec (x86-schedule-config-model-dir cfg))))
  (unless (file-exists? path) (problem (format "sched-model: model file not found: ~a" path)))
  (with-handlers ([exn:fail? (lambda (e) (problem (exn-message e)))])
    (datum->sched-model (with-input-from-file path read) path)))

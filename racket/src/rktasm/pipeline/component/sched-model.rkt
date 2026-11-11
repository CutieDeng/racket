#lang racket/base

;; ============================================================
;; pipeline/component/sched-model.rkt - 调度器微架构模型（延迟/端口表外置）
;; ============================================================
;;
;; 兑现 docs/operation-scheduler-spec.md 的承诺：延迟与端口模型不再硬编码
;; 在 schedule.rkt，而是可从 data/<name>.rktd 加载。内置 apple-m 模型与
;; 旧硬编码表逐值一致（默认行为 bit 等价）。
;;
;; 模型文件格式（datum，见 data/latency.rktd）：
;;   ((name . apple-m)
;;    (issue-width . 3)
;;    (call-latency . 12)
;;    (default-latency . 1)
;;    (default-port . int)
;;    (default-port-capacity . 4)
;;    (latencies  ((mul umulh ...) . 3) ...)
;;    (ports      ((aese ...) . crypto) ...)
;;    (port-capacities (crypto . 1) (ld . 3) ...))
;;
;; 选择顺序：--sched-model 旗标 > ASMP_SCHED_MODEL 环境变量 > 内置 apple-m。
;; 名字解析为 data/<name>.rktd；含路径分隔符或 .rktd 后缀则按路径读取。

(require "../util/sched-model.rkt")   ; 纯定义 (P2b)
(require racket/runtime-path
         racket/string)

(provide current-sched-model
         resolve-sched-model!
         sched-model-name
         sched-model-issue-width
         sched-model-call-latency
         model-latency
         model-port
         model-port-capacity)

(define-runtime-path data-dir "../../data")

(define (load-sched-model spec)
  (define path
    (cond
      [(or (string-contains? spec "/") (string-suffix? spec ".rktd"))
       (string->path spec)]
      [else (build-path data-dir (string-append spec ".rktd"))]))
  (unless (file-exists? path)
    (error 'sched-model "model file not found: ~a" path))
  (datum->sched-model (with-input-from-file path read) path))

;; CLI/env 入口：spec 为名字或路径
(define (resolve-sched-model! spec)
  (current-sched-model (load-sched-model spec)))

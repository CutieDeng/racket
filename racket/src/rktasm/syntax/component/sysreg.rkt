#lang racket

;; ============================================================
;; syntax/component/sysreg.rkt — 具名 AArch64 系统寄存器表(运行时消费端)
;;
;; 加载节配置给出的 sysreg-table.rktd(由 gen-sysreg-table.rkt 生成;默认
;; data/generated/sysreg-table.rktd,driver/wiring.rkt),首次查询时装载,每个实例一份,
;; 提供:
;;   (sysreg-name? s)        — s 是否为已知具名系统寄存器
;;   (sysreg->structural s)  — "CNTVCTSS_EL0" -> "S3_3_C14_C0_6"(#f 表示未知)
;;
;; 文本发射路径下,rktasm 只需把具名 sysreg 翻成结构式 Sx_x_Cx_Cx_x,
;; 下游任何汇编器(clang/as)都认——天然后向兼容,且不依赖 clang 是否
;; 认识新名字(如 CNTVCTSS_EL0)。
;;
;; 软断言:表缺失/为空/格式异常/锚点丢失都响亮失败,指引维护者重跑生成器。
;; ============================================================
(require "../util/sysreg.rkt")   ; 纯定义 (P2b): WHO、norm、retired-sysreg-name?、syntax-sysreg-impl
(require "../../system/util/config.rkt")
(provide make-syntax-sysreg-implementation)

;; name(string) -> (list op0 op1 CRn CRm op2)
(define (load-sysreg-table table-path)
  (let ([h (make-hash)])
    (unless (file-exists? table-path)
      (error WHO "缺少 ~a——请运行 racket driver/gen-sysreg-table.rkt 生成" table-path))
    (with-input-from-file table-path
      (lambda ()
        (let loop ()
          (define d (read))
          (unless (eof-object? d)
            (when (pair? d)                       ; 跳过潜在注释外的非表项
              (unless (and (symbol? (car d)) (= 5 (length (cdr d)))
                           (andmap exact-nonnegative-integer? (cdr d)))
                (error WHO "sysreg-table.rktd 条目格式异常: ~s(应为 (NAME op0 op1 CRn CRm op2))" d))
              ;; 退役的名字不收 (syntax/util/sysreg.rkt retired-sysreg-name?; 评审 3 V-12)
              (unless (retired-sysreg-name? (car d))
                (hash-set! h (symbol->string (car d)) (cdr d))))
            (loop)))))
    (when (zero? (hash-count h))
      (error WHO "sysreg-table.rktd 为空——生成器可能失败"))
    ;; 锚点:表若陈旧/损坏,此处即拦
    (unless (equal? (hash-ref h "CNTVCTSS_EL0" #f) '(3 3 14 0 6))
      (error WHO "锚点 CNTVCTSS_EL0 缺失或编码不符——sysreg-table.rktd 可能已陈旧,请重跑生成器"))
    h))

;; 接口的实现 (docs/system-design.md §2.2; driver/wiring.rkt 组装)
(define (make-syntax-sysreg-implementation cfg)
  (define table-path (syntax-sysreg-config-table-file cfg))
  ;; 第一次查询时装载; delay/sync: 多个线程同时第一次查也只装载一次 (评审 1 R4-2)
  (define table (delay/sync (load-sysreg-table table-path)))
  (define (the-table) (force table))

  (define (sysreg-name? s)
    (hash-has-key? (the-table) (norm s)))

  ;; 具名 -> 结构式;未知返回 #f(结构式/普通标签由调用方原样处理)
  (define (sysreg->structural s)
    (define e (hash-ref (the-table) (norm s) #f))
    (and e (match-let ([(list op0 op1 crn crm op2) e])
             (format "S~a_~a_C~a_C~a_~a" op0 op1 crn crm op2))))

  (syntax-sysreg-impl sysreg->structural sysreg-name?))

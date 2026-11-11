#lang racket

;; 由 pipeline/component/regalloc/abi-config.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出

(require "abi.rkt"
         racket/intbits
         racket/file
         racket/string)

(provide abi-config-path
         default-abi-name
         (struct-out abi-cache-state)
         normalize-config-path
         parse-abi-props
         abi-get-special-regs
         abi-get-special-reg)


;; ============================================================
;; 配置参数
;; ============================================================

(define abi-config-path (make-parameter "config/abi.rktd"))
(define default-abi-name (make-parameter #f))

(struct abi-cache-state
  (path       ; path-string - 规范化后的配置路径
   exists?    ; boolean
   mtime      ; integer|#f
   size       ; integer|#f
   configs)   ; hash[symbol -> abi-config]
  #:transparent)

(define (normalize-config-path path)
  (define p (if (path? path) path (string->path path)))
  (path->string (simplify-path (path->complete-path p))))

;; 解析 ABI 属性到 abi-config
;;
;; 新配置格式:
;;   (gpr (num-regs N) (banned BITS) (preserved BITS) (args 0 1 ...) (return 0)
;;        (fixed BITS) (saved-width 64|128|vl))   ; fixed = never-change (docs/abi-contract.md)
;;   (fpr ...)
;;   (pred ...)
;;   (extends parent-name)
;;   (special-regs (sp 31) (fp 29) ...)
;;
;; 旧配置格式（向后兼容）:
;;   (class num-regs banned preserved)
(define (parse-abi-props props parent-abi)
  (define class-configs (make-hash))  ; symbol -> reg-class-config

  (for ([p (in-list props)])
    (match p
      ;; 新格式: (class (key val) ...) - 列表格式配置
      [(list (== 'gpr) (list 'num-regs num) rest ...)
       (hash-set! class-configs 'gpr
                  (parse-class-config-new 'gpr num rest
                    (and parent-abi (abi-config-gpr parent-abi))))]
      [(list (== 'fpr) (list 'num-regs num) rest ...)
       (hash-set! class-configs 'fpr
                  (parse-class-config-new 'fpr num rest
                    (and parent-abi (abi-config-fpr parent-abi))))]
      [(list (== 'pred) (list 'num-regs num) rest ...)
       (hash-set! class-configs 'pred
                  (parse-class-config-new 'pred num rest
                    (and parent-abi (abi-config-pred parent-abi))))]

      ;; 旧格式: (class num-regs banned preserved) - 向后兼容
      [(list class-name num-regs banned preserved)
       #:when (memq class-name '(gpr fpr pred))
       (hash-set! class-configs class-name
                  (make-reg-class-config
                    #:num-regs num-regs
                    #:banned (integer->intbits banned)
                    #:preserved (integer->intbits preserved)))]

      ;; special-regs: (special-regs (sp 31) (fp 29) ...) - 记录但暂不使用
      [(list 'special-regs regs ...) (void)]

      ;; extends - 已在外层处理
      [(list 'extends _) (void)]

      ;; (key . value) - 忽略其他属性
      [(cons key value) (void)]
      [_ (void)]))

  ;; 构建结果
  (define gpr-cfg
    (hash-ref class-configs 'gpr
              (lambda ()
                (or (and parent-abi (abi-config-gpr parent-abi))
                    (make-reg-class-config #:num-regs 31)))))
  (define fpr-cfg
    (hash-ref class-configs 'fpr
              (lambda ()
                (or (and parent-abi (abi-config-fpr parent-abi))
                    (make-reg-class-config #:num-regs 32)))))
  (define pred-cfg
    (hash-ref class-configs 'pred
              (lambda ()
                (or (and parent-abi (abi-config-pred parent-abi))
                    (make-reg-class-config #:num-regs 16)))))

  ;; 返回标准 abi-config
  (abi-config gpr-cfg fpr-cfg pred-cfg))

;; 解析新格式的类配置
(define (parse-class-config-new class-name num-regs props parent-cfg)
  (define banned intbits-empty)
  (define preserved intbits-empty)
  (define arg-regs '())
  (define return-regs '())
  (define fixed intbits-empty)
  (define saved-width #f)

  (for ([p (in-list props)])
    (match p
      [(list 'banned val)
       (set! banned (integer->intbits val))]
      [(list 'preserved val)
       (set! preserved (integer->intbits val))]
      [(list 'args regs ...)
       (set! arg-regs regs)]
      [(list 'return regs ...)
       (set! return-regs regs)]
      ;; never-change (docs/abi-contract.md)
      [(list 'fixed val)
       (set! fixed (integer->intbits val))]
      ;; preserved 保住的位数: 64、128 或 vl
      [(list 'saved-width w)
       (set! saved-width w)]
      [_ (void)]))

  ;; 如果有父配置且未指定，从父配置继承 arg-regs、return-regs 与 saved-width
  (when parent-cfg
    (when (null? arg-regs)
      (set! arg-regs (reg-class-config-arg-regs parent-cfg)))
    (when (null? return-regs)
      (set! return-regs (reg-class-config-return-regs parent-cfg)))
    (unless saved-width
      (set! saved-width (reg-class-config-saved-width parent-cfg))))

  (make-reg-class-config
    #:num-regs num-regs
    #:banned banned
    #:preserved preserved
    #:arg-regs arg-regs
    #:return-regs return-regs
    #:fixed fixed
    #:saved-width (or saved-width 64)))

;; 整数位域 -> intbits
(define (integer->intbits n)
  (for/fold ([bs intbits-empty])
            ([i (in-range 64)]  ; 最多 64 位
             #:when (bitwise-bit-set? n i))
    (intbits-set bs i)))

;; 获取特殊寄存器映射表
(define (abi-get-special-regs abi)
  ;; special-regs 存储在 abi 的 extra 属性中
  ;; 由于 abi-config 是 transparent struct，我们使用 hash 来存储
  ;; 这里返回默认的特殊寄存器映射
  (hash 'sp 31 'fp 29 'lr 30 'platform 18))

;; 获取单个特殊寄存器编号
(define (abi-get-special-reg abi name [default #f])
  (define special-regs (abi-get-special-regs abi))
  (hash-ref special-regs name default))

;; ------------------------------------------------------------
;; 接口 (docs/design-structure.md §5): pipeline/component/regalloc/abi-config.rkt 的实现由 driver/wiring.rkt 装上
;; ------------------------------------------------------------
(provide (struct-out pipeline-abi-config-impl)
         current-pipeline-abi-config-impl
         get-abi-by-name
         load-abi-config)
(struct pipeline-abi-config-impl (get-abi-by-name load-abi-config))
(define current-pipeline-abi-config-impl (make-parameter #f))
(define (pipeline-abi-config-impl-of who)
  (or (current-pipeline-abi-config-impl)
      (error who "no implementation installed for ~a (require driver/wiring.rkt)"
             "pipeline/component/regalloc/abi-config.rkt")))
(define (get-abi-by-name a0)
  ((pipeline-abi-config-impl-get-abi-by-name
    (pipeline-abi-config-impl-of 'get-abi-by-name))
   a0))
(define (load-abi-config . args)
  (apply (pipeline-abi-config-impl-load-abi-config
          (pipeline-abi-config-impl-of 'load-abi-config))
         args))

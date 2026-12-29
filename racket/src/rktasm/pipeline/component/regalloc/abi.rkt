#lang racket

(require "../../util/regalloc/abi.rkt")   ; 纯定义 (P2b)

;; ============================================================
;; pipeline/component/regalloc/abi.rkt - ABI 寄存器配置
;; ============================================================

(require racket/intbits)

(provide
  ;; 寄存器类配置
  (struct-out reg-class-config)
  make-reg-class-config

  ;; 派生查询
  reg-allocatable
  reg-caller-saved
  reg-callee-saved
  reg-allocatable?
  reg-banned?
  reg-preserved?
  reg-num-allocatable
  reg-num-scratch
  reg-class-invariant-errors
  reg-class-well-formed?

  ;; 参数/返回寄存器查询 [新增]
  reg-arg-regs
  reg-return-regs
  reg-is-arg-reg?
  reg-is-return-reg?

  ;; ABI 配置
  (struct-out abi-config)
  (struct-out abi-effect)
  abi-scratch-only
  abi-invariant-errors
  abi-well-formed?
  abi->effect
  abi-effect<=?
  abi<=?
  abi-effect-meet
  abi-effect-join

  ;; 参数/返回寄存器查询 (ABI 级别) [新增]
  abi-get-arg-regs
  abi-get-return-regs
  abi-is-arg-reg?
  abi-is-return-reg?

  ;; 预定义 ABI
  arm64-abi
  arm64-gpr-config
  arm64-fpr-config
  arm64-pred-config

  ;; 颜色映射
  abi-get-class-config
  abi-color->reg
  abi-reg->color

  ;; 接口的实现 (abi->effect、abi<=?、abi-color->reg、abi-reg->color 是接口的转发函数)
  make-pipeline-abi-implementation)

;; 接口的实现 (docs/system-design.md §2.2; driver/wiring.rkt 组装): 两张缓存每个实例一份
(define (make-pipeline-abi-implementation)
  (define abi-effect-cache (make-weak-hasheq))

  (define (abi->effect abi)
    (hash-ref abi-effect-cache abi
              (lambda ()
                (define eff (compute-abi-effect abi))
                (hash-set! abi-effect-cache abi eff)
                eff)))

  (define (abi<=? a b)
    (abi-effect<=? (abi->effect a) (abi->effect b)))

  ;; key 使用 reg-class-config 对象身份（eq?），value 使用弱引用缓存
  ;; 同一 ABI/同一类在分配与重写阶段会高频复用，缓存可显著降低常数开销
  (define color-map-cache (make-weak-hasheq))

  (define (get-color-maps cfg)
    (hash-ref color-map-cache cfg
              (lambda ()
                (define maps (build-color-maps cfg))
                (hash-set! color-map-cache cfg maps)
                maps)))

  (define (abi-color->reg abi class color)
    (define cfg (abi-get-class-config abi class))
    (and cfg
         (let* ([maps (get-color-maps cfg)]
                [map (color-maps-color->reg maps)])
           (and (exact-nonnegative-integer? color)
                (< color (vector-length map))
                (vector-ref map color)))))

  (define (abi-reg->color abi class reg-num)
    (define cfg (abi-get-class-config abi class))
    (and cfg
         (let* ([maps (get-color-maps cfg)]
                [inv-map (color-maps-reg->color maps)])
           (and (exact-nonnegative-integer? reg-num)
                (< reg-num (vector-length inv-map))
                (vector-ref inv-map reg-num)))))

  (pipeline-abi-impl abi->effect abi-color->reg abi-reg->color abi<=?))

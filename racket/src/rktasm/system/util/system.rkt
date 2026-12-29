#lang racket/base

;; system/util/system.rkt - 系统: 接口名 → 实现 (docs/system-design.md §2.1)
;;
;; 系统是不可变表, 键是 define-interface 声明的接口名 (符号), 值是该接口的实现
;; (<名>-impl 结构)。接口的转发函数在每次调用时从 current-system 取实现。
;; current-system 的默认值只由 driver/wiring.rkt 设置 (进程的默认系统); 别处换系统
;; 只经 call-with-system。同一进程里可以有多个系统 (测试的替身组件、A/B 比较),
;; 各自的组件实例与缓存互不相干。

(provide system
         system?
         current-system
         system-ref
         call-with-system
         system-replace)

(struct system (impls))          ; impls: 不可变 hasheq, 接口名 → 实现

(define current-system (make-parameter #f))

;; 系统未装配或缺这个接口时报错, 报错指出接口名
(define (system-ref sys name)
  (or (and sys (hash-ref (system-impls sys) name #f))
      (error name "no implementation in the current system (system not assembled: require driver/wiring.rkt or use call-with-system)")))

(define (call-with-system sys thunk)
  (parameterize ([current-system sys]) (thunk)))

;; 函数式替换一个实现 (测试的替身、A/B); 只替换系统里已有的接口
(define (system-replace sys name impl)
  (unless (hash-has-key? (system-impls sys) name)
    (error 'system-replace "no interface ~a in the system" name))
  (struct-copy system sys [impls (hash-set (system-impls sys) name impl)]))

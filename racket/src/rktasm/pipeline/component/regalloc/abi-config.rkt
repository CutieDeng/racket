#lang racket

(require "../../util/regalloc/abi-config.rkt")   ; 纯定义 (P2b)

;; ============================================================
;; pipeline/component/regalloc/abi-config.rkt - ABI 配置加载
;; ============================================================
;;
;; 从配置文件加载 ABI 定义，支持命名 ABI
;; 支持新配置格式：
;;   - (args 0 1 2 ...) - 参数寄存器列表
;;   - (return 0 1 ...) - 返回寄存器列表
;;   - (extends parent) - 继承父 ABI
;;   - (special-regs ...) - 特殊寄存器映射

(require "../../util/regalloc/abi.rkt"
         (only-in "../../../system/util/config.rkt" pipeline-abi-config-config-file)
         racket/intbits
         racket/file
         racket/string)

(provide
  ;; 配置加载
  load-abi-config
  get-abi-by-name
  reload-abi-config                      ; [新增] 重新加载配置
  abi-config-file
  make-pipeline-abi-config-implementation

  ;; 参数
  abi-config-path
  default-abi-name

  ;; 验证
  ;; 特殊寄存器查询 [新增]
  abi-get-special-regs
  abi-get-special-reg)

;; ============================================================
;; 配置加载
;; ============================================================

(define (config-stamp path-str)
  (if (file-exists? path-str)
      (values #t
              (file-or-directory-modify-seconds path-str)
              (file-size path-str))
      (values #f #f #f)))

;; 加载配置文件
;; cache: 实例的缓存 (box: abi-cache-state | #f)
(define (load-abi-config/cache cache path)
  (define path* (normalize-config-path path))
  (define-values (exists? mtime size) (config-stamp path*))
  (define cached (unbox cache))

  (define cache-hit?
    (and (abi-cache-state? cached)
         (equal? path* (abi-cache-state-path cached))
         (equal? exists? (abi-cache-state-exists? cached))
         (equal? mtime (abi-cache-state-mtime cached))
         (equal? size (abi-cache-state-size cached))))

  (if cache-hit?
      (abi-cache-state-configs cached)
      (let ()
        (define raw-configs
          (if exists?
              (with-input-from-file path*
                (lambda ()
                  (let loop ([items '()])
                    (define datum (read))
                    (if (eof-object? datum)
                        (reverse items)
                        (loop (cons datum items))))))
              '()))

        ;; 第一遍：收集所有原始配置
        (define raw-hash (make-hash))
        (for ([cfg (in-list raw-configs)])
          (match cfg
            [(cons name props)
             (hash-set! raw-hash name props)]
            [_ (void)]))

        ;; 第二遍：解析配置（支持继承）
        (define parsed-hash (make-hash))
        (for ([(name props) (in-hash raw-hash)])
          (hash-set! parsed-hash name
                     (parse-abi-props-with-inherit name props raw-hash parsed-hash)))

        (set-box! cache
                  (abi-cache-state path* exists? mtime size parsed-hash))
        parsed-hash)))

;; ============================================================
;; 查询
;; ============================================================


;; 接口的实现 (docs/system-design.md §2.2; driver/wiring.rkt 组装): 已装载的配置按路径与
;; 文件戳缓存, 每个实例一份。本模块导出的 load-abi-config、get-abi-by-name、
;; reload-abi-config 是接口的转发函数 (经当前系统)。
;; 默认文件是节配置的 file (abi-config-path 为 #f 时用); driver/wiring.rkt 的 make-system 在
;; 组成系统后就装载它 (读不了或定义非法时报配置错误)。
(define (make-pipeline-abi-config-implementation section)
  (define default-file (pipeline-abi-config-config-file section))
  (define cache (box #f))
  (define (abi-config-file)
    (or (abi-config-path) default-file))
  (define (load-abi-config [path (abi-config-file)])
    (load-abi-config/cache cache path))
  ;; 清除缓存并重新加载; 默认走增量刷新: 文件未变化则直接复用缓存
  (define (reload-abi-config [path (abi-config-file)] #:force? [force? #f])
    (when force? (set-box! cache #f))
    (load-abi-config path))
  ;; 按名称获取 ABI
  (define (get-abi-by-name name)
    (hash-ref (load-abi-config) name #f))
  (pipeline-abi-config-impl get-abi-by-name load-abi-config reload-abi-config abi-config-file))

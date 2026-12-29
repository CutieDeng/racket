#lang racket/base

;; ============================================================
;; semantic/util/frame-locals.rkt - .local 局部槽的排布与 local 引用的解析 (纯)
;; ============================================================
;;
;; 设计见 docs/frame-ir-design.md 4.7。解析之后、建 CFG 之前, 对每个函数:
;;   - .local 名字, 字节数 [, 对齐] 按声明顺序由低到高排在 .frame 的局部区里, 中间按对齐补空;
;;     .frame N 的 N 字节匿名区排在具名槽之后 (对齐到 16)
;;   - .frame 的参数改成局部区的总字节数, .local 指示删掉
;;   - 操作数里的 local、local.名字 (frame-note 'local 名字) 换成槽在局部区里的字节偏移
;; 局部区在保存区之上 (save-load.rkt), 保存区多大要到分配之后才知道; 偏移换成 x29 的立即数在
;; pipeline/util/regalloc/frame-lower.rkt。
;;
;; (resolve-frame-locals items) -> (values items* 错误 (listof string))

(require racket/match
         racket/list
         "../../parser/util/ast.rkt")

(provide resolve-frame-locals)

(define (align-up n a) (* a (quotient (+ n a -1) a)))
(define (power-of-two? n) (and (positive? n) (zero? (bitwise-and n (sub1 n)))))

(define (where loc)
  (if (and (srcloc? loc) (srcloc-line loc))
      (format "~a:~a" (or (srcloc-source loc) "<unknown>") (srcloc-line loc))
      "<unknown>"))

;; 语句里的局部槽引用
(define (statement-local-refs st)
  (define (operand-refs op)
    (cond [(local-ref? op) (list op)]
          [(ast-mem? op) (append (operand-refs (ast-mem-base op)) (operand-refs (ast-mem-offset op)))]
          [(ast-reglist? op) (append-map operand-refs (ast-reglist-regs op))]
          [else '()]))
  (if (ast-ins? st) (append-map operand-refs (ast-ins-operands st)) '()))

;; 指示的参数里有没有局部槽引用 (.save local, …、.alloca local.a 一类: 寄存器位置上写了 local)
(define (directive-local-ref? st)
  (define (in? x)
    (cond [(local-ref? x) #t]
          [(pair? x) (or (in? (car x)) (in? (cdr x)))]
          [(ast-mem? x) (or (in? (ast-mem-base x)) (in? (ast-mem-offset x)))]
          [else #f]))
  (and (ast-directive? st) (in? (ast-directive-args st))))

(define (statement-loc st)
  (cond [(ast-ins? st) (ast-ins-loc st)] [(ast-directive? st) (ast-directive-loc st)] [else #f]))

;; 一个函数的语句 (不含 function / end-function 指示) -> (values 语句* 错误)
(define (resolve-function body)
  (define errors '())
  (define (err! loc fmt . args)
    (set! errors (cons (format "~a: ~a" (where loc) (apply format fmt args)) errors)))
  (define frames (filter (lambda (st) (and (ast-directive? st) (eq? (ast-directive-kind st) 'frame))) body))
  (define locals (filter (lambda (st) (and (ast-directive? st) (eq? (ast-directive-kind st) 'local))) body))
  (define refs (append-map statement-local-refs body))
  (define bad-directives (filter directive-local-ref? body))
  (for ([d (in-list bad-directives)])
    (err! (ast-directive-loc d) "local、local.名字 不能写在指示的寄存器位置上 (.~a)"
          (case (ast-directive-kind d) [(save!) 'save] [(load!) 'restore] [else (ast-directive-kind d)])))
  ;; 引用所在语句的位置 (操作数自己的位置在 GNU 前端里是空的)
  (define ref-loc
    (for*/hasheq ([st (in-list body)] [r (in-list (statement-local-refs st))])
      (values r (statement-loc st))))
  (cond
    [(and (null? locals) (null? refs)) (values body (reverse errors))]
    [else
     (when (null? frames)
       (define at (if (pair? locals) (ast-directive-loc (car locals)) (hash-ref ref-loc (car refs) #f)))
       (err! at "局部槽 (.local、local 引用) 需要函数里有 .frame (写在 .save 之后)"))
     ;; 具名槽: 名字 -> 偏移; 按声明顺序排
     (define-values (slots named-bytes)
       (for/fold ([slots (hasheq)] [off 0]) ([d (in-list locals)])
         (match-define (ast-directive _ name (list bytes align0) loc) d)
         (define align (or align0 (cond [(>= bytes 8) 8] [(>= bytes 4) 4] [(>= bytes 2) 2] [else 1])))
         (cond
           [(hash-has-key? slots name) (err! loc ".local ~a 重复声明" name) (values slots off)]
           [(not (positive? bytes)) (err! loc ".local ~a 的字节数须为正, 得 ~a" name bytes) (values slots off)]
           [(not (and (power-of-two? align) (<= align 16)))
            (err! loc ".local ~a 的对齐须为 1、2、4、8 或 16, 得 ~a" name align)
            (values slots off)]
           [else
            (define at (align-up off align))
            (values (hash-set slots name at) (+ at bytes))])))
     ;; 匿名区: .frame N 的 N 字节 (多个 .frame 取最大), 排在具名槽之后
     (define anon-bytes
       (for/fold ([n 0]) ([f (in-list frames)])
         (match (ast-directive-args f) [(list (? exact-integer? k)) (max n k)] [_ n])))
     (define anon-off (if (positive? anon-bytes) (align-up named-bytes 16) named-bytes))
     (define total (+ anon-off anon-bytes))
     (define (resolve-ref r)
       (define note (ast-reg-loc r))
       (define at (hash-ref ref-loc r note))
       (define slot (frame-note-depth note))
       (cond
         [(exact-integer? slot) r]
         [(not slot)
          (when (zero? anon-bytes)
            (err! at "local 指 .frame N 的匿名区, 而这个函数的 .frame 没有 N; 具名槽写 local.名字"))
          (make-local-ref anon-off note)]
         [(hash-ref slots slot #f) => (lambda (off) (make-local-ref off note))]
         [else (err! at "local.~a 没有声明 (.local ~a, 字节数)" slot slot) (make-local-ref 0 note)]))
     (define (resolve-operand op)
       (cond [(local-ref? op) (resolve-ref op)]
             [(ast-mem? op)
              (struct-copy ast-mem op
                           [base (resolve-operand (ast-mem-base op))]
                           [offset (resolve-operand (ast-mem-offset op))])]
             [(ast-reglist? op) (struct-copy ast-reglist op [regs (map resolve-operand (ast-reglist-regs op))])]
             [else op]))
     (define body*
       (for/list ([st (in-list body)]
                  #:unless (and (ast-directive? st) (eq? (ast-directive-kind st) 'local)))
         (cond [(and (ast-directive? st) (eq? (ast-directive-kind st) 'frame))
                (struct-copy ast-directive st [args (list total)])]
               [(and (ast-ins? st) (pair? (statement-local-refs st)))
                (struct-copy ast-ins st [operands (map resolve-operand (ast-ins-operands st))])]
               [else st])))
     (values body* (reverse errors))]))

(define (resolve-frame-locals items)
  (define (function-start? x) (and (ast-directive? x) (eq? (ast-directive-kind x) 'function)))
  (define (function-end? x) (and (ast-directive? x) (eq? (ast-directive-kind x) 'end-function)))
  (define (outside-errors st)
    (cond [(and (ast-directive? st) (eq? (ast-directive-kind st) 'local))
           (list (format "~a: .local 在函数之外" (where (ast-directive-loc st))))]
          [(directive-local-ref? st)
           (list (format "~a: local、local.名字 不能写在指示的寄存器位置上" (where (ast-directive-loc st))))]
          [else (for/list ([r (in-list (statement-local-refs st))])
                  (format "~a: local 引用在函数之外" (where (statement-loc st))))]))
  (let loop ([items items] [out '()] [errors '()])
    (cond
      [(null? items) (values (reverse out) errors)]
      [(function-start? (car items))
       (define-values (body rest) (splitf-at (cdr items) (lambda (x) (not (or (function-start? x) (function-end? x))))))
       (define-values (body* errs) (resolve-function body))
       (loop rest (append (reverse body*) (cons (car items) out)) (append errors errs))]
      [else (loop (cdr items) (cons (car items) out) (append errors (outside-errors (car items))))])))

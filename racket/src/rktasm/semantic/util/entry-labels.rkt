#lang racket/base

;; ============================================================
;; semantic/util/entry-labels.rkt - 带签名的函数的入口标号 (纯)
;; ============================================================
;;
;; 带签名的函数在入口前缀 (标号、.save、建帧) 之后插入形参 <- 入参槽的搬移 (inline.rkt
;; apply-function-boundary)。前缀里的标号 (entry:) 在搬移之前, 函数体又跳回它时, 搬移每次重新执行:
;; 形参变回入口时的值, cbnz x.n, entry 这样的循环不停。两种进入入口标号的方式:
;;   跳转 (b、条件分支): 是函数里的循环, 搬移须在标号之前, 只执行一次;
;;   调用 (bl) 与函数名自己的标号: 是重新调用本函数, 搬移须在标号之后。
;; 取了地址的标号 (指令 adr、adrp、ldr = 或数据引用) 不知道从哪里、怎样进入: 可以是本函数的跳转
;; 表, 也可以传给别的函数再调用进来。没有跳转时搬移留在标号之后; 又有跳转 (含函数里有 br) 时
;; 由 inline.rkt 报错。classify-entry-labels 分出要放到搬移之后的标号。
;;
;; 跳转也可以本来就是重新调用: 先手写入参槽 (sub x0, x.n, #1) 再 b entry, 靠搬移取新的参数。从
;; 指令分不出是哪一种, 所以跳转之前可能手写过入参槽的由 inline.rkt 报错 (slot-write-before-jump)。

(require racket/match
         "../../parser/util/ast.rkt"
         (only-in "branch-info.rkt"
                  branch-instruction? call-instruction? return-instruction? unconditional-branch?
                  indirect-jump? extract-branch-target target-info))

(provide classify-entry-labels
         slot-write-before-jump)

(define (label-item? item)
  (and (ast-directive? item) (eq? (ast-directive-kind item) 'label)))

(define (branch-label ins)
  (match (extract-branch-target ins)
    [(target-info 'label name) name]
    [_ #f]))

(define (jump? item)
  (and (ast-ins? item) (branch-instruction? item)
       (not (call-instruction? item)) (not (return-instruction? item))))

;; labels: 入口处的标号名; fn-names: 函数的符号名与源码里的名字 (调用约定副本的两者不同);
;; taken: 本函数取了地址的标号
;; -> (values 跳转进入的标号 既有跳转又可能有调用进入的标号), 函数名的标号不算: 跳到它是重新调用
(define (classify-entry-labels body labels fn-names taken)
  (define instructions (filter ast-ins? body))
  (define indirect-jumps? (ormap indirect-jump? instructions))
  (define (entered? pred? name)
    (for/or ([i (in-list instructions)]) (and (pred? i) (eq? (branch-label i) name))))
  (define jumped
    (for/list ([l (in-list labels)]
               #:unless (memq l fn-names)
               #:when (or (entered? jump? l) (and indirect-jumps? (memq l taken))))
      l))
  (values jumped
          (for/list ([l (in-list jumped)] #:when (or (memq l taken) (entered? call-instruction? l))) l)))

;; 从函数首经一条 writes? 的语句能走到的、跳到 labels 的跳转
;; -> (cons 跳转 那条语句) | #f。跳到函数名的标号是重新调用: 搬移读走入参槽, 路径到此为止
(define (slot-write-before-jump body labels fn-names taken writes?)
  (define items (list->vector body))
  (define n (vector-length items))
  (define position
    (for/hasheq ([item (in-vector items)] [i (in-naturals)] #:when (label-item? item))
      (values (ast-directive-name item) i)))
  (define (label-positions names)
    (for*/list ([name (in-list names)] [p (in-value (hash-ref position name #f))] #:when p) p))
  (define (successors i)
    (define item (vector-ref items i))
    (define next (if (< (add1 i) n) (list (add1 i)) '()))
    (cond
      [(not (ast-ins? item)) next]
      [(memq (ast-ins-mnemonic item) '(brk udf)) '()]
      [(return-instruction? item) '()]
      [(call-instruction? item) next]
      [(indirect-jump? item) (label-positions taken)]
      [(branch-instruction? item)
       (append (if (memq (branch-label item) fn-names) '() (label-positions (list (branch-label item))))
               (if (unconditional-branch? item) '() next))]
      [else next]))
  (define (reach starts next-of)
    (define seen (make-vector n #f))
    (let loop ([work starts])
      (unless (null? work)
        (define i (car work))
        (cond [(vector-ref seen i) (loop (cdr work))]
              [else (vector-set! seen i #t)
                    (loop (append (next-of i) (cdr work)))])))
    seen)
  (define (enters? item) (and (jump? item) (memq (branch-label item) labels)))
  (define jumps (for/list ([item (in-vector items)] [i (in-naturals)] #:when (enters? item)) i))
  (cond
    [(null? jumps) #f]
    [else
     (define predecessors (make-vector n '()))
     (for* ([i (in-range n)] [s (in-list (successors i))])
       (vector-set! predecessors s (cons i (vector-ref predecessors s))))
     (define live (reach '(0) successors))
     (define leads-to-jump (reach jumps (lambda (i) (vector-ref predecessors i))))
     (define write
       (for/first ([w (in-range n)]
                   #:when (and (vector-ref live w)
                               (for/or ([s (in-list (successors w))]) (vector-ref leads-to-jump s))
                               (writes? (vector-ref items w))))
         w))
     (and write
          (let ([after (reach (successors write) successors)])
            (for/first ([j (in-list jumps)] #:when (vector-ref after j))
              (cons (vector-ref items j) (vector-ref items write)))))]))

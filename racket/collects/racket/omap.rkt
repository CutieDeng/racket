#lang racket/base

;; racket/omap — 宏单态化有序映射模板 (2026-08-07 由 rktasm ds/omap.rkt 吸收进 core)
;;
;; 协议: 三值比较器为根 (#:key-compare 主形式), #:key<? 谓词只作构造糖
;; (见 crypto/ASM-ENHANCEMENT-PLAN.md comparator 协议规范增订)。
;;
;; (define-omap name #:key<? lt-expr) 在展开点生成一整套单态操作:
;;   name-empty (常量)  name-empty?  name?  name-count
;;   name-set  name-ref  name-has-key?  name-delete  name-min
;;   name->pairs (升序 kv 对列表)  in-name (升序遍历序列)
;;
;; 结构: 加权平衡树 (Adams 风格 WBT, delta=3/ratio=2, 单旋/双旋)。
;; 相等性与哈希: 按升序键值对序列判等与混入哈希，与插入顺序造成的树形无关，
;; 并通过 prop:equal+hash 的 recur 同时支持 equal? 与 equal-always?。

(require (for-syntax racket/base racket/syntax))

(provide define-omap)

;; Push left spine of a WBT node onto an explicit cursor stack
(define (push-left-spine node-pred node-l t stack)
  (let loop ([cur t] [stk stack])
    (if (node-pred cur)
        (loop (node-l cur) (cons cur stk))
        stk)))

(define (mix-hash acc h)
  (bitwise-and (+ (* acc 33) h #x9e3779b) #x1fffffff))

(define-syntax (define-omap stx)
  (syntax-case stx ()
    ;; #:key<? 便利形式: 由严格小于谓词派生三值比较器
    [(_ name #:key<? lt-expr)
     #'(define-omap name #:key-compare
         (let ([lt lt-expr])
           (lambda (a b)
             (cond [(lt a b) '<]
                   [(lt b a) '>]
                   [else '=]))))]
    ;; #:key-compare 主形式: 三值比较器 ('</'='/'>)
    [(_ name #:key-compare cmp-expr)
     (let ([fmt (lambda (f) (format-id #'name f #'name))]
           [pred-str (format "~a?" (syntax-e #'name))]
           [type-str (symbol->string (syntax-e #'name))])
       (with-syntax
           ([%base      (fmt "~a-base")]
            [%base?     (fmt "~a-base?")]
            [%empty-nd  (fmt "~a-empty-node")]
            [%empty-nd? (fmt "~a-empty-node?")]
            [nd         (fmt "~a-node")]
            [nd?        (fmt "~a-node?")]
            [nd-k       (fmt "~a-node-k")]
            [nd-v       (fmt "~a-node-v")]
            [nd-l       (fmt "~a-node-l")]
            [nd-r       (fmt "~a-node-r")]
            [nd-sz      (fmt "~a-node-sz")]
            [%empty     (fmt "~a-empty")]
            [%empty?    (fmt "~a-empty?")]
            [%?         (fmt "~a?")]
            [%count     (fmt "~a-count")]
            [%set       (fmt "~a-set")]
            [%ref       (fmt "~a-ref")]
            [%has-key?  (fmt "~a-has-key?")]
            [%delete    (fmt "~a-delete")]
            [%min       (fmt "~a-min")]
            [%->pairs   (fmt "~a->pairs")]
            [in-%       (format-id #'name "in-~a" #'name)]
            [pred-name  pred-str]
            [omap-label type-str])
         #'(begin
             (define type-tag (gensym 'name))

             (define (omap-equal-proc a b recur)
               (cond
                 [(eq? a b) #t]
                 [(%empty-nd? a) (%empty-nd? b)]
                 [(%empty-nd? b) #f]
                 [(not (= (nd-sz a) (nd-sz b))) #f]
                 [else
                  (let loop ([sa (push-left-spine nd? nd-l a null)]
                             [sb (push-left-spine nd? nd-l b null)])
                    (cond
                      [(null? sa) (null? sb)]
                      [(null? sb) #f]
                      [else
                       (define na (car sa))
                       (define nb (car sb))
                       (and (recur (nd-k na) (nd-k nb))
                            (recur (nd-v na) (nd-v nb))
                            (loop (push-left-spine nd? nd-l (nd-r na) (cdr sa))
                                  (push-left-spine nd? nd-l (nd-r nb) (cdr sb))))]))]))

             (define (omap-hash1-proc m recur)
               (let loop ([stk (push-left-spine nd? nd-l m null)]
                          [acc (bitwise-and (recur type-tag) #x1fffffff)])
                 (if (null? stk)
                     acc
                     (let* ([n (car stk)]
                            [kh (bitwise-and (recur (nd-k n)) #x1fffffff)]
                            [vh (bitwise-and (recur (nd-v n)) #x1fffffff)]
                            [acc* (mix-hash (mix-hash acc kh) vh)])
                       (loop (push-left-spine nd? nd-l (nd-r n) (cdr stk))
                             acc*)))))

             (define (omap-hash2-proc m recur)
               (let loop ([stk (push-left-spine nd? nd-l m null)]
                          [acc (bitwise-and (+ (recur type-tag) #x517cc1b) #x1fffffff)])
                 (if (null? stk)
                     (if (zero? acc) 1 acc)
                     (let* ([n (car stk)]
                            [kh (bitwise-and (recur (nd-k n)) #x1fffffff)]
                            [vh (bitwise-and (recur (nd-v n)) #x1fffffff)]
                            [acc* (bitwise-and (+ (* acc 131) (* kh 17) vh 7) #x1fffffff)])
                       (loop (push-left-spine nd? nd-l (nd-r n) (cdr stk))
                             acc*)))))

             (define (omap-write-proc m port mode)
               (write-string "#<" port)
               (write-string omap-label port)
               (let loop ([stk (push-left-spine nd? nd-l m null)])
                 (unless (null? stk)
                   (define n (car stk))
                   (write-string " (" port)
                   (case mode
                     [(#t) (write (nd-k n) port)]
                     [(#f) (display (nd-k n) port)]
                     [else (print (nd-k n) port mode)])
                   (write-string " . " port)
                   (case mode
                     [(#t) (write (nd-v n) port)]
                     [(#f) (display (nd-v n) port)]
                     [else (print (nd-v n) port mode)])
                   (write-string ")" port)
                   (loop (push-left-spine nd? nd-l (nd-r n) (cdr stk)))))
               (write-string ">" port))

             (struct %base ()
               #:authentic
               #:property prop:equal+hash
               (list omap-equal-proc omap-hash1-proc omap-hash2-proc)
               #:property prop:custom-write omap-write-proc)

             (struct %empty-nd %base () #:authentic)
             (struct nd %base (k v l r sz) #:authentic)

             (define %empty (%empty-nd))
             (define (%? t) (%base? t))

             (define (%empty? t)
               (unless (%base? t)
                 (raise-argument-error '%empty? pred-name t))
               (%empty-nd? t))

             (define (raw-count t)
               (if (nd? t) (nd-sz t) 0))

             (define (%count t)
               (unless (%base? t)
                 (raise-argument-error '%count pred-name t))
               (raw-count t))

             (define cmp
               (let ([c cmp-expr])
                 (unless (and (procedure? c) (procedure-arity-includes? c 2))
                   (raise-argument-error 'name "(procedure-arity-includes/c 2)" c))
                 c))

             (define (mk k v l r)
               (nd k v l r (+ 1 (raw-count l) (raw-count r))))

             ;; Adams WBT: size(heavy) > delta*size(light) 时旋转;
             ;; 内旋孙较重 (> ratio*兄弟) 时双旋
             (define (bal k v l r)
               (define ls (raw-count l))
               (define rs (raw-count r))
               (cond
                 [(<= (+ ls rs) 1) (mk k v l r)]
                 [(> rs (* 3 ls))
                  (define rl (nd-l r))
                  (define rr (nd-r r))
                  (if (< (raw-count rl) (* 2 (raw-count rr)))
                      (mk (nd-k r) (nd-v r) (mk k v l rl) rr)
                      (mk (nd-k rl) (nd-v rl)
                          (mk k v l (nd-l rl))
                          (mk (nd-k r) (nd-v r) (nd-r rl) rr)))]
                 [(> ls (* 3 rs))
                  (define ll (nd-l l))
                  (define lr (nd-r l))
                  (if (< (raw-count lr) (* 2 (raw-count ll)))
                      (mk (nd-k l) (nd-v l) ll (mk k v lr r))
                      (mk (nd-k lr) (nd-v lr)
                          (mk (nd-k l) (nd-v l) ll (nd-l lr))
                          (mk k v (nd-r lr) r)))]
                 [else (mk k v l r)]))

             (define (set-rec t k v)
               (if (%empty-nd? t)
                   (mk k v %empty %empty)
                   (case (cmp k (nd-k t))
                     [(<) (bal (nd-k t) (nd-v t) (set-rec (nd-l t) k v) (nd-r t))]
                     [(>) (bal (nd-k t) (nd-v t) (nd-l t) (set-rec (nd-r t) k v))]
                     [(=) (mk k v (nd-l t) (nd-r t))]
                     [else
                      (raise-result-error 'name "(or/c '< '= '>)" (cmp k (nd-k t)))])))

             (define (%set t k v)
               (unless (%base? t)
                 (raise-argument-error '%set pred-name 0 t k v))
               (set-rec t k v))

             (define (%ref t k [default #f])
               (unless (%base? t)
                 (raise-argument-error '%ref pred-name 0 t k))
               (let loop ([cur t])
                 (if (%empty-nd? cur)
                     (if (procedure? default) (default) default)
                     (case (cmp k (nd-k cur))
                       [(<) (loop (nd-l cur))]
                       [(>) (loop (nd-r cur))]
                       [(=) (nd-v cur)]
                       [else
                        (raise-result-error 'name "(or/c '< '= '>)" (cmp k (nd-k cur)))]))))

             (define (%has-key? t k)
               (unless (%base? t)
                 (raise-argument-error '%has-key? pred-name 0 t k))
               (let loop ([cur t])
                 (if (%empty-nd? cur)
                     #f
                     (case (cmp k (nd-k cur))
                       [(<) (loop (nd-l cur))]
                       [(>) (loop (nd-r cur))]
                       [(=) #t]
                       [else
                        (raise-result-error 'name "(or/c '< '= '>)" (cmp k (nd-k cur)))]))))

             (define (split-min t)
               (if (%empty-nd? (nd-l t))
                   (values (nd-k t) (nd-v t) (nd-r t))
                   (let-values ([(k v rest) (split-min (nd-l t))])
                     (values k v (bal (nd-k t) (nd-v t) rest (nd-r t))))))

             (define (delete-rec t k)
               (if (%empty-nd? t)
                   %empty
                   (case (cmp k (nd-k t))
                     [(<) (bal (nd-k t) (nd-v t) (delete-rec (nd-l t) k) (nd-r t))]
                     [(>) (bal (nd-k t) (nd-v t) (nd-l t) (delete-rec (nd-r t) k))]
                     [(=)
                      (cond
                        [(%empty-nd? (nd-l t)) (nd-r t)]
                        [(%empty-nd? (nd-r t)) (nd-l t)]
                        [else
                         (let-values ([(k2 v2 rest) (split-min (nd-r t))])
                           (bal k2 v2 (nd-l t) rest))])]
                     [else
                      (raise-result-error 'name "(or/c '< '= '>)" (cmp k (nd-k t)))])))

             (define (%delete t k)
               (unless (%base? t)
                 (raise-argument-error '%delete pred-name 0 t k))
               (delete-rec t k))

             (define (%min t)
               (unless (%base? t)
                 (raise-argument-error '%min pred-name t))
               (if (%empty-nd? t)
                   #f
                   (let loop ([cur t])
                     (if (%empty-nd? (nd-l cur))
                         (cons (nd-k cur) (nd-v cur))
                         (loop (nd-l cur))))))

             (define (%->pairs t)
               (unless (%base? t)
                 (raise-argument-error '%->pairs pred-name t))
               (let loop ([cur t] [acc null])
                 (if (%empty-nd? cur)
                     acc
                     (loop (nd-l cur)
                           (cons (cons (nd-k cur) (nd-v cur))
                                 (loop (nd-r cur) acc))))))

             (define (in-% t)
               (unless (%base? t)
                 (raise-argument-error 'in-% pred-name t))
               (make-do-sequence
                (lambda ()
                  (values
                   (lambda (stk)
                     (define n (car stk))
                     (cons (nd-k n) (nd-v n)))
                   (lambda (stk)
                     (define n (car stk))
                     (push-left-spine nd? nd-l (nd-r n) (cdr stk)))
                   (push-left-spine nd? nd-l t null)
                   pair?
                   #f
                   #f)))))))]))

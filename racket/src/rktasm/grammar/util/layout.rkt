#lang racket/base

;; ============================================================
;; grammar/util/layout.rkt - MRS 编码的 32 位布局 (纯)
;; ============================================================
;;
;; 编码器 (encode.rkt) 要知道每个编码的固定位与字段在 32 位里的位置。assembly-grammar.rktd
;; 只留了本层的字段宽度与固定位 (上层指令组的固定位、字段的位位置都没有); MRS 的叶子编码
;; (Instruction.Instruction 的 encoding) 本身带完整 32 位: 每段的起始位、宽度与取值 (0/1
;; 固定, x 可变)。
;;
;; instruction-layouts: Instructions.json 的 jsexpr -> (listof layout): 名字、固定值、掩码、
;;   字段 ((字段名 起始位 宽度) ...)
;;   固定值/掩码: 全部 0/1 位 (含具名字段里写死的位); 字段: 全部具名段 (含写死的, 别名按字段
;;   名代入固定位时要用)。取值里 0/1/x 之外的字符按 x 算。

(require racket/list
         racket/match
         racket/string)

(provide instruction-layouts
         (struct-out layout))

(struct layout (name value mask fields) #:transparent)

(define (instruction-layouts json)
  (match (hash-ref json 'instructions #f)
    [(cons a64 _) (walk a64)]
    [_ (error 'instruction-layouts "Instructions.json 里没有 instructions")]))

(define (walk node)
  (match (hash-ref node '_type #f)
    [(or "Instruction.InstructionSet" "Instruction.InstructionGroup")
     (append-map walk (or (hash-ref node 'children #f) '()))]
    ["Instruction.Instruction"
     (define enc (hash-ref node 'encoding #f))
     (if enc (list (leaf-layout (hash-ref node 'name) enc)) '())]
    [_ '()]))

;; 一个 Values.Value / 字符串取值 -> 去掉引号的位串, 拿不到时 #f
(define (pattern-of v)
  (match v
    [(? string? s) (string-trim s "'")]
    [(? hash? h)
     (define x (hash-ref h 'value #f))
     (and (string? x) (string-trim x "'"))]
    [_ #f]))

(define (leaf-layout name enc)
  (for/fold ([value 0] [mask 0] [fields '()]
             #:result (layout name value mask (reverse fields)))
            ([seg (in-list (hash-ref enc 'values '()))])
    (define r (hash-ref seg 'range (hash)))
    (define start (hash-ref r 'start 0))
    (define width (hash-ref r 'width 0))
    (define pat (pattern-of (hash-ref seg 'value #f)))
    (define-values (v m)
      (if (and pat (= (string-length pat) width))
          (for/fold ([v value] [m mask]) ([c (in-string pat)] [k (in-naturals)])
            (define bit (+ start (- width 1 k)))
            (case c
              [(#\0) (values v (bitwise-ior m (arithmetic-shift 1 bit)))]
              [(#\1) (values (bitwise-ior v (arithmetic-shift 1 bit)) (bitwise-ior m (arithmetic-shift 1 bit)))]
              [else (values v m)]))
          (values value mask)))
    (define seg-name (hash-ref seg 'name #f))
    (values v m (if (string? seg-name) (cons (list seg-name start width) fields) fields))))

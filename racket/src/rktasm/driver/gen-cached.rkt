#!/usr/bin/env racket
#lang racket
(require "wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; ============================================================
;; gen-cached.rkt
;; 从 instruction-spec.rktd 重建所有缓存文件
;; ============================================================
;;
;; 生成: syntax/data/cached/*.rktd
;;   - index-mnemonic.rktd
;;   - index-layer1.rktd
;;   - index-layer2.rktd
;;   - integrated-table.rktd
;;   - index-alias-transform.rktd

(require "../syntax/util/operand-type.rkt"
         "../syntax/util/class.rkt"
         "../syntax/util/spec-entry.rkt")

(provide rebuild-all-caches
         load-instruction-spec
         build-mnemonic-index
         build-layer1-index
         build-layer2-index
         build-integrated-table
         merge-alias-layer1
         merge-alias-layer2
         build-alias-transform-index)

;; ============================================================
;; 加载指令规范
;; ============================================================

(define (load-instruction-spec path)
  (with-input-from-file path
    (lambda ()
      (let loop ([specs '()])
        (define datum (read))
        (if (eof-object? datum)
            (reverse specs)
            (loop (cons datum specs)))))))

;; ============================================================
;; Layer 计算函数
;; ============================================================

;; 从模板计算 Layer2 签名
(define (template->layer2 template)
  (parse-template-signature template))

;; 从 Layer2 签名计算 Layer1 类
(define (layer2->layer1 signature)
  (define mem-idx
    (for/first ([i (in-naturals)]
                [t (in-list signature)]
                #:when (eq? t 'memory))
      i))
  (define has-mem? (and mem-idx #t))
  (define pre (or mem-idx (length signature)))
  (define post (if has-mem? (- (length signature) mem-idx 1) 0))
  (classify-operand-count pre has-mem? post))

;; ============================================================
;; 构建索引
;; ============================================================

;; 索引里的编码条目: (encoding-id template constraints operand-fields)
(define (spec-encoding spec)
  (list (spec-entry-id spec) (spec-entry-template spec)
        (spec-entry-constraints spec) (spec-entry-operand-fields spec)))

;; 按助记符索引: mnemonic -> (listof 编码条目)
(define (build-mnemonic-index specs)
  (define index (make-hash))
  (for ([spec (in-list specs)] #:when (spec-entry? spec))
    (hash-update! index (spec-entry-mnemonic spec)
                  (λ (lst) (cons (spec-encoding spec) lst))
                  '()))
  ;; Reverse to preserve order
  (for ([(k v) (in-hash index)])
    (hash-set! index k (reverse v)))
  index)

;; Layer1 索引: mnemonic -> (listof layer1-class)
(define (build-layer1-index specs)
  (define index (make-hash))
  (for ([spec (in-list specs)] #:when (spec-entry? spec))
    (define cls (layer2->layer1 (template->layer2 (spec-entry-template spec))))
    (hash-update! index (spec-entry-mnemonic spec) (λ (s) (set-add s cls)) (set)))
  ;; Convert sets to sorted lists
  (for/hash ([(k v) (in-hash index)])
    (values k (sort (set->list v) symbol<?))))

;; Layer2 索引: (mnemonic layer1-class) -> (listof layer2-signature)
(define (build-layer2-index specs)
  (define index (make-hash))
  (for ([spec (in-list specs)] #:when (spec-entry? spec))
    (define sig (template->layer2 (spec-entry-template spec)))
    (define key (list (spec-entry-mnemonic spec) (layer2->layer1 sig)))
    (hash-update! index key (λ (s) (set-add s sig)) (set)))
  ;; Convert sets to lists
  (for/hash ([(k v) (in-hash index)])
    (values k (set->list v))))

;; 完整整合表: mnemonic -> layer1 -> layer2 -> (listof 编码条目)
(define (build-integrated-table specs)
  (define table (make-hash))
  (for ([spec (in-list specs)] #:when (spec-entry? spec))
    (define sig (template->layer2 (spec-entry-template spec)))
    (define l1-table (hash-ref! table (spec-entry-mnemonic spec) make-hash))
    (define l2-table (hash-ref! l1-table (layer2->layer1 sig) make-hash))
    (hash-update! l2-table (format "~s" sig)
                  (λ (lst) (cons (spec-encoding spec) lst))
                  '()))
  table)

;; ============================================================
;; 别名处理
;; ============================================================

;; 加载自定义别名
;; 格式: (mnemonic (class signature) target-mnemonic transform)
;; 返回两个值: alias-sigs 和 alias-transforms 格式的列表
(define (load-custom-aliases path)
  (if (file-exists? path)
      (with-input-from-file path
        (lambda ()
          (define sigs-hash (make-hash))
          (define transforms-hash (make-hash))
          (let loop ()
            (define datum (read))
            (unless (eof-object? datum)
              (match datum
                [(list mnem (list cls sig) target-mnem transform)
                 ;; 添加到签名
                 (hash-update! sigs-hash mnem
                               (lambda (lst) (cons (list cls sig) lst))
                               '())
                 ;; 添加到转换
                 (hash-update! transforms-hash mnem
                               (lambda (lst) (cons (list (list cls sig) target-mnem transform) lst))
                               '())]
                [_ (void)])
              (loop)))
          ;; 转换为列表格式
          (values
           (for/list ([(mnem entries) (in-hash sigs-hash)])
             (list mnem entries))
           (for/list ([(mnem entries) (in-hash transforms-hash)])
             (cons mnem entries)))))
      (values '() '())))

;; 将别名签名合并到 Layer1 索引
;; alias-sigs: ((alias-mnem ((class sig) ...)) ...)
(define (merge-alias-layer1 l1-index alias-sigs)
  (define merged (hash-copy l1-index))
  (for ([alias-spec (in-list alias-sigs)])
    (match alias-spec
      [(list mnem entries)
       (define classes
         (remove-duplicates
          (for/list ([entry (in-list entries)])
            (car entry))))  ; (class sig) -> class
       (define existing (hash-ref merged mnem '()))
       (define new-classes
         (sort (remove-duplicates (append existing classes)) symbol<?))
       (hash-set! merged mnem new-classes)]
      [_ (void)]))
  merged)

;; 将别名签名合并到 Layer2 索引
(define (merge-alias-layer2 l2-index alias-sigs)
  (define merged (hash-copy l2-index))
  (for ([alias-spec (in-list alias-sigs)])
    (match alias-spec
      [(list mnem entries)
       (for ([entry (in-list entries)])
         (match entry
           [(list cls sig)
            (define key (list mnem cls))
            (define existing (hash-ref merged key '()))
            (unless (member sig existing)
              (hash-set! merged key (cons sig existing)))]
           [_ (void)]))]
      [_ (void)]))
  merged)

;; 构建别名转换索引
;; 格式: (alias-mnem class sig) -> (target-mnem . transform-rule)
(define (build-alias-transform-index alias-transforms)
  (define index (make-hash))
  (for ([transform-spec (in-list alias-transforms)])
    (match transform-spec
      [(list-rest mnem rules)
       (for ([rule (in-list rules)])
         (match rule
           [(list (list cls sig) target-mnem transform)
            (define key (list mnem cls sig))
            (when (hash-has-key? index key)
              (error 'build-alias-transform-index "custom-aliases.rktd 重复的键: ~s" key))
            (hash-set! index key (cons target-mnem transform))]
           [_ (void)]))]
      [_ (void)]))
  index)

;; 保存别名转换索引
(define (save-alias-transform-index index output-path)
  (call-with-output-file output-path
    (lambda (out)
      (fprintf out ";; 别名转换索引: (alias-mnem class sig) -> (target-mnem . transform)\n")
      (fprintf out ";; 生成命令: racket driver/gen-cached.rkt\n\n")
      (for ([(key val) (in-hash index)])
        (fprintf out "(~s ~s)\n" key val)))
    #:exists 'replace)
  (printf "  已保存: ~a\n" output-path))

;; ============================================================
;; 保存缓存文件
;; ============================================================

(define (save-mnemonic-index index output-path)
  (call-with-output-file output-path
    (lambda (out)
      (fprintf out ";; 助记符索引: mnemonic -> ((encoding-id template constraints) ...)\n")
      (fprintf out ";; 生成命令: racket driver/gen-cached.rkt\n\n")
      (for ([(mnem entries) (in-hash index)])
        (fprintf out "(~a\n" mnem)
        (for ([e (in-list entries)])
          (fprintf out "  ~s\n" e))
        (fprintf out ")\n\n")))
    #:exists 'replace)
  (printf "  已保存: ~a\n" output-path))

(define (save-layer1-index index output-path)
  (call-with-output-file output-path
    (lambda (out)
      (fprintf out ";; Layer1 索引: mnemonic -> (layer1-classes ...)\n")
      (fprintf out ";; 生成命令: racket driver/gen-cached.rkt\n\n")
      (for ([(mnem classes) (in-hash index)])
        (fprintf out "(~a ~a)\n" mnem classes)))
    #:exists 'replace)
  (printf "  已保存: ~a\n" output-path))

(define (save-layer2-index index output-path)
  (call-with-output-file output-path
    (lambda (out)
      (fprintf out ";; Layer2 索引: (mnemonic layer1-class) -> (signatures ...)\n")
      (fprintf out ";; 生成命令: racket driver/gen-cached.rkt\n\n")
      (for ([(key sigs) (in-hash index)])
        (fprintf out "(~s ~s)\n" key sigs)))
    #:exists 'replace)
  (printf "  已保存: ~a\n" output-path))

(define (save-integrated-table table output-path)
  (call-with-output-file output-path
    (lambda (out)
      (fprintf out ";; 整合表: mnemonic -> layer1 -> layer2 -> encodings\n")
      (fprintf out ";; 生成命令: racket driver/gen-cached.rkt\n\n")
      (for ([(mnem l1-table) (in-hash table)])
        (fprintf out "(~a\n" mnem)
        (for ([(cls l2-table) (in-hash l1-table)])
          (fprintf out "  (~a\n" cls)
          (for ([(sig-key entries) (in-hash l2-table)])
            (fprintf out "    (~a\n" sig-key)
            (for ([e (in-list (reverse entries))])
              (fprintf out "      ~s\n" e))
            (fprintf out "    )\n"))
          (fprintf out "  )\n"))
        (fprintf out ")\n\n")))
    #:exists 'replace)
  (printf "  已保存: ~a\n" output-path))

;; ============================================================
;; 重建所有缓存
;; ============================================================

(define (rebuild-all-caches spec-path cache-dir
                            #:custom-alias-path [custom-alias-path #f])
  (printf "加载指令规范: ~a\n" spec-path)
  (define specs (load-instruction-spec spec-path))
  (printf "已加载 ~a 条记录\n\n" (length specs))

  ;; 加载自定义别名
  (define-values (custom-sigs custom-transforms)
    (if custom-alias-path
        (begin
          (printf "加载自定义别名: ~a\n" custom-alias-path)
          (load-custom-aliases custom-alias-path))
        (values '() '())))

  ;; MRS 的别名已作为条目在 instruction-spec.rktd 里 (gen-instruction-spec.rkt);
  ;; 这里只有取值需要变换的别名 (位域、mov 立即数、按位取反立即数) 与 MRS 之外
  ;; 的汇编器写法
  (define alias-sigs custom-sigs)
  (define alias-transforms custom-transforms)

  (when (pair? alias-sigs)
    (printf "已加载 ~a 个别名定义\n\n" (length alias-sigs)))

  (printf "构建缓存文件...\n")

  ;; 构建各索引
  (define mnem-index (build-mnemonic-index specs))
  (define l1-index-base (build-layer1-index specs))
  (define l2-index-base (build-layer2-index specs))
  (define integrated (build-integrated-table specs))

  ;; 合并别名到索引
  (define l1-index (merge-alias-layer1 l1-index-base alias-sigs))
  (define l2-index (merge-alias-layer2 l2-index-base alias-sigs))
  (define alias-transform-index (build-alias-transform-index alias-transforms))

  ;; 保存
  (make-directory* cache-dir)
  (save-mnemonic-index mnem-index (build-path cache-dir "index-mnemonic.rktd"))
  (save-layer1-index l1-index (build-path cache-dir "index-layer1.rktd"))
  (save-layer2-index l2-index (build-path cache-dir "index-layer2.rktd"))
  (save-integrated-table integrated (build-path cache-dir "integrated-table.rktd"))
  (when (hash? alias-transform-index)
    (save-alias-transform-index alias-transform-index
                                (build-path cache-dir "index-alias-transform.rktd")))

  (printf "\n完成!\n"))

;; ============================================================
;; 主程序
;; ============================================================

(module+ main
  (require racket/cmdline)

  (define spec-path
    (make-parameter "syntax/data/generated/instruction-spec.rktd"))
  (define cache-dir
    (make-parameter "syntax/data/cached"))
  (define custom-alias-path
    (make-parameter "syntax/data/custom-aliases.rktd"))

  (command-line
   #:program "gen-cached"
   #:once-each
   [("-s" "--spec") path "Path to instruction-spec.rktd" (spec-path path)]
   [("-c" "--cache") dir "Cache output directory" (cache-dir dir)]
   [("--custom-alias") path "Path to custom-aliases.rktd" (custom-alias-path path)]
   #:args ()

   (rebuild-all-caches (spec-path) (cache-dir)
                       #:custom-alias-path (custom-alias-path))))

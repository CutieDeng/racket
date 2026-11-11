#lang racket/base

;; ============================================================
;; parser/component/gnu-writer.rkt - gnu-parser 的逆: AST → GNU 前端 .asm 文本
;; ============================================================
;;
;; 为内核发射器 (rktcrypto Phase F "生成器 asmp 化") 服务: 发射器用本模块的
;; 构造器直接构造 parser/ast.rkt 结构, 再确定性序列化为 .asm 文本。
;;
;; 两条硬约束:
;;  1. 确定性: 同一 AST → 字节稳定输出。本模块无任何 hash 遍历序依赖
;;     (.function attrs 按固定键序渲染, .context 字段按声明序渲染)。
;;  2. 自校验: write-gnu-program / gnu-program->string #:check? #t 在序列化后
;;     立即用 gnu-parser 回读, 与构造的 AST 逐条比对 (忽略 srcloc)。
;;     构造/渲染错误在发射点即报, 而不是等差分门禁。
;;
;; 渲染风格对齐 rktcrypto asm/ 语料: 小写助记符/移位/条件码, 指令缩进
;; 两空格 (可配), 导出内核用三行 .function 头, 上下文内核用单行头。
;; 序列化覆盖面 = 语料实际用到的指示 (.function/.end/.save/.restore/
;; .context/.frame/.alloca/标签); 未覆盖的 directive 一律 fail-fast 报错, 不静默吞掉。

(require "../util/gnu-writer.rkt")   ; 纯定义 (P2b)
(require racket/match
         racket/list
         racket/string
         "../util/ast.rkt"
         "../util/frontend.rkt")

(provide
 ;; 操作数构造器 (全部挂 no-srcloc)
 rx rw rv rq rd rs-reg
 xzr wzr rsp
 im lab sh ext cnd
 mem mem-pre mem-post
 regs

 ;; 行构造器
 ins
 lbl
 doc rem blank
 fn-begin fn-end
 save-all restore-all save-regs restore-regs
 ctx-decl

 ;; 序列化与输出
 gnu-program->string
 write-gnu-program
 gnu-line->lines

 ;; 解析/比较助手 (语料往返测试与 .asm 对拍共用)
 parse-gnu-file->items
 ast-strip-loc)

;; 回读校验: 序列化文本 → gnu-parser → 与构造的 AST 逐条比对 (忽略 srcloc)。
;; 纯文本行 (逃生舱 string) 也会被解析并计入回读侧, 因此构造侧无法预期它们;
;; 含 string 行的程序跳过逐条比对, 只做"可解析"校验。
(define (check-program lines text)
  (define results (parse-string text #:source 'gnu-writer #:syntax 'gnu))
  (when (parse-results-has-errors? results)
    (error 'gnu-writer
           "serialized program does not reparse:\n~a"
           (format-parse-errors-report results)))
  (define has-raw? (ormap string? lines))
  (unless has-raw?
    (define expected (map ast-strip-loc (program-ast-items lines)))
    (define got
      (map ast-strip-loc
           (filter values
                   (map parse-result-instruction
                        (parse-results-filter-ok results)))))
    (unless (= (length expected) (length got))
      (error 'gnu-writer
             "reparse item count mismatch: built ~a, reparsed ~a"
             (length expected) (length got)))
    (for ([e (in-list expected)]
          [g (in-list got)]
          [i (in-naturals)])
      (unless (equal? e g)
        (error 'gnu-writer
               "reparse mismatch at item ~a:\n  built:    ~a\n  reparsed: ~a"
               i (ast->string e) (ast->string g))))))

(define (gnu-program->string lines0
                             #:indent [indent "  "]
                             #:check? [check? #t])
  (define lines (flatten-lines lines0))
  (define text
    (string-append
     (string-join
      (append* (for/list ([l (in-list lines)]) (gnu-line->lines l indent)))
      "\n")
     "\n"))
  (when check?
    (check-program lines text))
  text)

(define (write-gnu-program path lines
                           #:indent [indent "  "]
                           #:check? [check? #t])
  (define text (gnu-program->string lines #:indent indent #:check? check?))
  (call-with-output-file path
    (lambda (out) (write-string text out))
    #:exists 'truncate/replace)
  (void))

;; ============================================================
;; 语料解析助手
;; ============================================================

;; 解析 .asm 文件为剥 loc 的 AST 条目列表; 解析错误即报。
;; 用途: 语料往返测试; 迁移期新旧 .asm 的 AST 级对拍。
(define (parse-gnu-file->items path)
  (define results (parse-file path #:syntax 'gnu))
  (when (parse-results-has-errors? results)
    (error 'gnu-writer "parse errors in ~a:\n~a"
           path (format-parse-errors-report results)))
  (map ast-strip-loc
       (filter values
               (map parse-result-instruction
                    (parse-results-filter-ok results)))))

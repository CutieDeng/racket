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
;; 没有签名的函数写成 .asmp.function (写成 .function NAME () 读回是空签名)。合成标号
;; (__asmp_ 开头: 解析时数字局部标号、.±N、标号±N 换成的) 写不回, 报错 (评审 2 F-12)。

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


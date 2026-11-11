#!/usr/bin/env racket
#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; benchmark/gen-asm.rkt - 从 DSL 生成 SHA1 汇编代码

(require "../parser/component/frontend.rkt"
         "../parser/util/ast.rkt"
         "../semantic/util/control-flow.rkt"
         "../semantic/util/inline.rkt"
         "../pipeline/component/pipeline.rkt"
         "../pipeline/util/regalloc/abi-config.rkt"
         "../codegen/component/emit.rkt")

(define (main args)
  (define use-apple-config?
    (or (member "--apple" args)
        (member "-a" args)))

  ;; 设置默认 ABI
  (default-abi-name 'aapcs64)

  (define source (file->string "../example/000-neon-sha1.d"))
  (define results (parse-string source))
  (define items
    (for/list ([r (parse-results-items results)]
               #:when (parse-result-ok? r))
      (parse-result-instruction r)))
  (define cfg (expand-inline-cfg (build-cfg items)))

  (parameterize ([current-emit-config
                  (if use-apple-config? apple-emit-config default-emit-config)])
    (for ([i (in-range (cfg-function-count cfg))])
      (define fn (cfg-get-function cfg i))
      (displayln (emit-function/result (run-pipeline fn default-pipeline-config)))
      (newline))))

(main (vector->list (current-command-line-arguments)))

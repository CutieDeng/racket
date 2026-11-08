#lang racket/base

;; driver/wiring.rkt - 组装层 (docs/system-design.md §2.3): 组件之间、util -> 组件的调用
;; 经接口 (system/util/interface.rkt) 的转发函数, 从当前系统取实现。本模块实例化时把
;; 各组件的实现组成系统, 设为 current-system 的值: 这是进程的默认系统 (在任何工作线程
;; 创建之前); 任何作用域可以用 call-with-system 换成别的系统。
;; 入口 (driver/*)、用到组件的测试与基准 require 本模块。

(require (only-in "../codegen/component/emit.rkt" codegen-emit-implementation)
         "../grammar/component/store.rkt"
         "../grammar/component/use-def.rkt"
         "../parser/component/frontend.rkt"
         "../parser/component/gnu-parser.rkt"
         "../parser/component/parser.rkt"
         (only-in "../pipeline/component/pipeline.rkt" pipeline-pipeline-implementation)
         "../pipeline/component/regalloc/abi-config.rkt"
         (only-in "../pipeline/component/regalloc/abi-infer.rkt" pipeline-abi-infer-implementation)
         "../pipeline/component/regalloc/abi.rkt"
         "../pipeline/component/regalloc/allocator.rkt"
         "../pipeline/component/regalloc/types.rkt"
         (only-in "../pipeline/component/schedule.rkt" pipeline-schedule-implementation)
         "../semantic/component/branch-info.rkt"
         (only-in "../semantic/component/save-verify.rkt" semantic-save-verify-implementation)
         "../semantic/component/use-def.rkt"
         "../syntax/component/extract/loader.rkt"
         "../syntax/component/spec.rkt"
         "../syntax/component/sysreg.rkt"
         "../syntax/component/validator.rkt"
         "../x86/component/spec.rkt")

(require "../system/util/system.rkt")

(current-system
 (system
  (hasheq
   'codegen-emit         codegen-emit-implementation
   'grammar-store        grammar-store-implementation
   'grammar-use-def      grammar-use-def-implementation
   'parser-frontend      parser-frontend-implementation
   'parser-gnu-parser    parser-gnu-parser-implementation
   'parser-parser        parser-parser-implementation
   'pipeline-pipeline    pipeline-pipeline-implementation
   'pipeline-abi-config  pipeline-abi-config-implementation
   'pipeline-abi-infer   pipeline-abi-infer-implementation
   'pipeline-abi         pipeline-abi-implementation
   'pipeline-allocator   pipeline-allocator-implementation
   'pipeline-types       pipeline-types-implementation
   'pipeline-schedule    pipeline-schedule-implementation
   'semantic-branch-info semantic-branch-info-implementation
   'semantic-save-verify semantic-save-verify-implementation
   'semantic-use-def     semantic-use-def-implementation
   'syntax-loader        syntax-loader-implementation
   'syntax-spec          syntax-spec-implementation
   'syntax-sysreg        syntax-sysreg-implementation
   'syntax-validator     syntax-validator-implementation
   'x86-spec             x86-spec-implementation)))

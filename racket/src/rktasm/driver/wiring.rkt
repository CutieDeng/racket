#lang racket/base

;; driver/wiring.rkt - 装配 (docs/design-structure.md §5): 组件之间、util -> 组件的调用
;; 经接口参数; 本模块实例化时把各组件的实现装上 (在任何工作线程创建之前)。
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

(require (only-in "../codegen/util/emit.rkt" current-codegen-emit-impl)
         (only-in "../grammar/util/store.rkt" current-grammar-store-impl)
         (only-in "../grammar/util/use-def.rkt" current-grammar-use-def-impl)
         (only-in "../parser/util/frontend.rkt" current-parser-frontend-impl)
         (only-in "../parser/util/gnu-parser.rkt" current-parser-gnu-parser-impl)
         (only-in "../parser/util/parser.rkt" current-parser-parser-impl)
         (only-in "../pipeline/util/pipeline.rkt" current-pipeline-pipeline-impl)
         (only-in "../pipeline/util/regalloc/abi-config.rkt" current-pipeline-abi-config-impl)
         (only-in "../pipeline/util/regalloc/abi-infer.rkt" current-pipeline-abi-infer-impl)
         (only-in "../pipeline/util/regalloc/abi.rkt" current-pipeline-abi-impl)
         (only-in "../pipeline/util/regalloc/allocator.rkt" current-pipeline-allocator-impl)
         (only-in "../pipeline/util/regalloc/types.rkt" current-pipeline-types-impl)
         (only-in "../pipeline/util/schedule.rkt" current-pipeline-schedule-impl)
         (only-in "../semantic/util/branch-info.rkt" current-semantic-branch-info-impl)
         (only-in "../semantic/util/save-verify.rkt" current-semantic-save-verify-impl)
         (only-in "../semantic/util/use-def.rkt" current-semantic-use-def-impl)
         (only-in "../syntax/util/extract/loader.rkt" current-syntax-loader-impl)
         (only-in "../syntax/util/spec.rkt" current-syntax-spec-impl)
         (only-in "../syntax/util/sysreg.rkt" current-syntax-sysreg-impl)
         (only-in "../syntax/util/validator.rkt" current-syntax-validator-impl)
         (only-in "../x86/util/spec.rkt" current-x86-spec-impl))

(current-codegen-emit-impl codegen-emit-implementation)
(current-grammar-store-impl grammar-store-implementation)
(current-grammar-use-def-impl grammar-use-def-implementation)
(current-parser-frontend-impl parser-frontend-implementation)
(current-parser-gnu-parser-impl parser-gnu-parser-implementation)
(current-parser-parser-impl parser-parser-implementation)
(current-pipeline-pipeline-impl pipeline-pipeline-implementation)
(current-pipeline-abi-config-impl pipeline-abi-config-implementation)
(current-pipeline-abi-infer-impl pipeline-abi-infer-implementation)
(current-pipeline-abi-impl pipeline-abi-implementation)
(current-pipeline-allocator-impl pipeline-allocator-implementation)
(current-pipeline-types-impl pipeline-types-implementation)
(current-pipeline-schedule-impl pipeline-schedule-implementation)
(current-semantic-branch-info-impl semantic-branch-info-implementation)
(current-semantic-save-verify-impl semantic-save-verify-implementation)
(current-semantic-use-def-impl semantic-use-def-implementation)
(current-syntax-loader-impl syntax-loader-implementation)
(current-syntax-spec-impl syntax-spec-implementation)
(current-syntax-sysreg-impl syntax-sysreg-implementation)
(current-syntax-validator-impl syntax-validator-implementation)
(current-x86-spec-impl x86-spec-implementation)

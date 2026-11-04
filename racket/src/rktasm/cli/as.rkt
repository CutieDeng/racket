#lang racket/base
;; 入口垫片 (docs/design-structure.md §0): crypto/asm/regen.sh、perf-check.sh 与 lib/ 的
;; 构建脚本以 cli/as.rkt 调用, regen.sh 把它写进 .S 的来历头; 实现在 driver/as.rkt
(require "../driver/as.rkt")
(provide (all-from-out "../driver/as.rkt"))
(module+ main (require (submod "../driver/as.rkt" main)))

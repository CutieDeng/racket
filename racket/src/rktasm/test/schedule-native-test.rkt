#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

(require rackunit
         rackunit/text-ui
         racket/file
         racket/runtime-path)

(require (only-in "../driver/as.rkt" assemble))   ; in-process 汇编

(define-runtime-path abi-config-source "../config/abi.rktd")

;; ============================================================
;; 调度器 native 测试: 每个用例的函数不调度与 ASMP_SCHED=1 各汇编一次, 与 C 驱动
;; 链接后运行, 两种产物都须给出 C 驱动期望的结果 (单线程语义不变)。用例来自
;; docs/merge-review-2026-11-08.md §2–§3 的复现。
;; ============================================================

;; (名字 汇编源 C 驱动): C 驱动不符时返回非 0
(define cases
  (list
   ;; A2: `.call; cmp; cset` 被排成 `cmp; bl; cset`, cset 读到被调方 adds 的标志
   (list "nzcv-call-cmp-cset"
         #<<ASM
.function fl (
  inout: x.v
)
entry:
  adds x.v, x.v, #1
  ret
.end

.function app export ()
entry:
  .save all
  .call fl (
    x.v=x0
  )
  cmp x1, #0
  cset x2, eq
  mul x2, x2, x2
  mul x2, x2, x2
  mul x2, x2, x2
  mul x2, x2, x2
  str x2, [x3]
  .restore all
  ret
.end

ASM
         #<<C
#include <stdint.h>
void app(uint64_t x0, uint64_t x1, uint64_t x2, uint64_t *x3);
int main(void) { uint64_t out = 7; app(5, 0, 0, &out); return out != 1; }

C
         )
   ;; A2: 区段末尾的 cmp 后随 nop (屏障) 再 b.eq; 修复前靠 live-out 特判, 只认紧随的 b.<cond>
   (list "nzcv-call-cmp-nop-beq"
         #<<ASM
.function fl (
  inout: x.v
)
entry:
  adds x.v, x.v, #1
  ret
.end

.function app export ()
entry:
  .save all
  mul x0, x0, x0
  mul x0, x0, x0
  .call fl (
    x.v=x0
  )
  cmp x1, #0
  nop
  b.eq done
  mov x0, #1
done:
  .restore all
  ret
.end

ASM
         #<<C
#include <stdint.h>
uint64_t app(uint64_t x0, uint64_t x1);
int main(void) { return app(3, 0) != 82; }

C
         )))

(define (native-macos-aarch64?)
  (and (eq? (system-type 'os) 'macosx)
       (eq? (system-type 'arch) 'aarch64)))

(define (write-text path content)
  (call-with-output-file path #:exists 'truncate/replace
    (lambda (out) (display content out))))

(define (assemble-to src out sched?)
  (define env (environment-variables-copy (current-environment-variables)))
  (when sched? (environment-variables-set! env #"ASMP_SCHED" #"1"))
  (parameterize ([current-environment-variables env])
    (assemble src #:input-syntax 'gnu #:asm-syntax 'apple #:output out
              #:abi-config abi-config-source #:default-abi 'aapcs64)))

;; 运行可执行文件, 10 秒内退出码 0 为真 (产物错时可能死循环)
(define (run-ok? exe)
  (define-values (sp out in err) (subprocess (current-output-port) #f (current-error-port) exe))
  (close-output-port in)
  (cond [(sync/timeout 10 sp) (zero? (subprocess-status sp))]
        [else (subprocess-kill sp #t) #f]))

(define (call-with-temp-dir proc)
  (define dir (make-temporary-file "asmp-schedule-native-~a" 'directory))
  (dynamic-wind void (lambda () (proc dir)) (lambda () (delete-directory/files dir))))

(define schedule-native-tests
  (test-suite
   "native 调度"
   (for ([c (in-list cases)])
     (match-define (list name asm-text c-text) c)
     (test-case name
       (cond
         [(not (and (native-macos-aarch64?) (find-executable-path "clang")))
          (printf "skip native schedule test ~a\n" name)
          (check-true #t)]
         [else
          (call-with-temp-dir
           (lambda (dir)
             (define src (build-path dir "t.asm"))
             (define harness (build-path dir "t.c"))
             (write-text src asm-text)
             (write-text harness c-text)
             (for ([sched? '(#f #t)])
               (define asm (build-path dir (if sched? "t-sched.s" "t.s")))
               (define exe (build-path dir (if sched? "t-sched" "t")))
               (check-equal? (assemble-to src asm sched?) 0 (format "~a: assemble sched=~a" name sched?))
               (check-true (system* (find-executable-path "clang") "-O1" harness asm "-o" exe)
                           (format "~a: link sched=~a" name sched?))
               (check-true (run-ok? exe) (format "~a: run sched=~a" name sched?)))))])))))

(module+ main
  (void (run-tests schedule-native-tests)))

(module+ test
  (void (run-tests schedule-native-tests)))

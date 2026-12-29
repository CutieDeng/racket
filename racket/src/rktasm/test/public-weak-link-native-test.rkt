#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)
(require "support/native.rkt")   ; 本机测试的共用辅助 (评审 3 S-10)

(require rackunit
         rackunit/text-ui
         racket/file
         racket/runtime-path)

(require (only-in "../assembler/component/assemble.rkt" assemble))   ; in-process 汇编

(define weak-source
  #<<ASM
.function asmp_weak_probe export weak profile=c-aapcs64 (
  out: x.value
)
entry:
  mov x.value, #11
  ret
.end
ASM
  )

(define strong-source
  #<<ASM
.function asmp_weak_probe export profile=c-aapcs64 (
  out: x.value
)
entry:
  mov x.value, #29
  ret
.end
ASM
  )

(define (harness-source expected)
  (format #<<C
#include <stdint.h>
#include <stdio.h>

extern uint64_t asmp_weak_probe(void);

int main(void) {
  uint64_t value = asmp_weak_probe();
  if (value != ~aull) {
    fprintf(stderr, "asmp_weak_probe returned %llu, expected ~a\n",
            (unsigned long long)value);
    return 1;
  }
  return 0;
}
C
          expected
          expected))




(define (compile-asmp source-path asm-path)
  (let ([code (assemble source-path
                        #:input-syntax 'gnu #:asm-syntax native-asm-syntax #:output asm-path)])
    (unless (zero? code) (error 'public-weak-link "assemble failed: ~a" code))))

(define (link-and-run dir expected asm-paths)
  (define harness-path (build-path dir (format "harness-~a.c" expected)))
  (define exe-path (build-path dir (format "probe-~a" expected)))
  (write-text harness-path (harness-source expected))
  (apply run-command
         (find-executable-path "clang")
         "-O2"
         harness-path
         "-o"
         exe-path
         asm-paths)
  (run-command exe-path))


(define public-weak-link-native-tests
  (test-suite
   "native public weak link behavior"

   (test-case "weak exported function links standalone and can be overridden by a strong definition"
     (cond
       [(not (native-aarch64?))
        (skip-native (format "native public weak link test on ~a/~a"
                (system-type 'os)
                (system-type 'arch)))]
       [(not (find-executable-path "clang"))
        (skip-native (format "native public weak link test: clang not found"))]
       [else
        (call-with-temp-dir
         (lambda (dir)
           (define weak-src-path (build-path dir "weak.asm"))
           (define strong-src-path (build-path dir "strong.asm"))
           (define weak-asm-path (build-path dir "weak.s"))
           (define strong-asm-path (build-path dir "strong.s"))
           (write-text weak-src-path weak-source)
           (write-text strong-src-path strong-source)
           (compile-asmp weak-src-path weak-asm-path)
           (compile-asmp strong-src-path strong-asm-path)

           (define weak-asm (file->string weak-asm-path))
           ;; 弱定义的写法随目标文件格式: Mach-O 是 .globl + .weak_definition (并要
           ;; .subsections_via_symbols), ELF 是 .weak (不再写 .globl) + .type
           (cond
             [(eq? native-asm-syntax 'apple)
              (check-not-false
               (regexp-match? #rx"\\.weak_definition _asmp_weak_probe" weak-asm))
              (check-not-false
               (regexp-match? #rx"\\.globl _asmp_weak_probe" weak-asm))
              (check-not-false
               (regexp-match? #rx"\\.subsections_via_symbols" weak-asm))]
             [else
              (check-not-false
               (regexp-match? #rx"(?m:^\\.weak asmp_weak_probe$)" weak-asm))
              (check-not-false
               (regexp-match? #rx"(?m:^\\.type asmp_weak_probe, %function$)" weak-asm))
              (check-false
               (regexp-match? #rx"weak_definition|subsections_via_symbols" weak-asm))])

           (check-true (link-and-run dir 11 (list weak-asm-path)))
           (check-true (link-and-run dir 29 (list weak-asm-path strong-asm-path)))
           (check-true (link-and-run dir 29 (list strong-asm-path weak-asm-path)))))]))))

(module+ main
  (void (run-tests public-weak-link-native-tests)))

(module+ test
  (void (run-tests public-weak-link-native-tests)))

#lang racket/base
;; Programs with pipes for standard input, output and error.

(require "../util/interface.rkt")

(provide spawn-with-pipes)

;; program: full path; arguments: byte strings, without the zeroth; env: list of (cons name value) byte strings
;; The program and what it starts in its process group end with the current custodian.
(define (spawn-with-pipes path arguments env #:directory [directory #f])
  (define vars (make-environment-variables))
  (for ([e env]) (environment-variables-set! vars (car e) (cdr e)))
  (define-values (sp out in err)
    (parameterize ([current-environment-variables vars] [current-directory (or directory (current-directory))]
                   [subprocess-group-enabled #t] [current-subprocess-custodian-mode 'kill])
      (apply subprocess #f #f #f path arguments)))
  (file-stream-buffer-mode in 'none)
  (program in out err
           (lambda () (subprocess-wait sp) (subprocess-status sp))
           void
           (lambda (n) (with-handlers ([exn:fail? void]) (subprocess-signal sp n)))))

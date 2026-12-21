#lang racket/base
;; A running program, in a pseudo-terminal or with pipes, for the session that serves it.

(provide (struct-out program)
         signal-numbers
         signal-name)

;; in: its standard input (an output port); out, err: its output (input ports); err is #f in a terminal
;; wait: -> exit status, or (cons 'signal number); with pipes, a signal shows as the status 128 + number. It may be called by any number of threads
;; resize!: pty-spec -> void; signal!: number -> void, to the program's process group
(struct program (in out err wait resize! signal!))

;; the names that SSH has (RFC 4254 §6.10); USR1 and USR2 are not the same everywhere
(define (signal-numbers os)
  (append '(("HUP" . 1) ("INT" . 2) ("QUIT" . 3) ("ILL" . 4) ("ABRT" . 6) ("FPE" . 8) ("KILL" . 9) ("SEGV" . 11) ("PIPE" . 13) ("ALRM" . 14) ("TERM" . 15))
          (if (eq? os 'macosx) '(("USR1" . 30) ("USR2" . 31)) '(("USR1" . 10) ("USR2" . 12)))))
(define (signal-name os n) (for/or ([p (signal-numbers os)]) (and (= n (cdr p)) (car p))))

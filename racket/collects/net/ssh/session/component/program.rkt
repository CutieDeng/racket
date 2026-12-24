#lang racket/base
;; A session that runs programs, as a login shell does: a command or an interactive shell, in a terminal when
;; the client asked for one.

(require "server.rkt"
         "../../program/util/interface.rkt"
         "../../term/util/modes.rkt")

(provide make-program-session)

;; spawn: (or/c pty-spec #f) path arguments env -> program; arguments without the zeroth
;; shell: path of a program that takes "-c command" and, without arguments, reads commands
;; environment: ssh-session -> list of (cons name value) byte strings; the client's (accept-env) and TERM come on top
;; subsystems: name -> #f or (ssh-session -> exit status)
;; command: ssh-session -> the command to run whatever the client asked for, or #f for the client's own
;; os: for the numbers of signals
;; terminal-linger: seconds. A program that others in the background outlive leaves its terminal open; the session ends when
;; nothing has come from it for so long
(define (make-program-session #:spawn spawn #:shell shell #:environment environment #:os os
                              #:subsystems [subsystems (lambda (name) #f)] #:command [forced (lambda (s) #f)]
                              #:terminal-linger [terminal-linger 0.2])
  (lambda (s)
    (define asked (ssh-session-command s))
    (define command (forced s))
    (define subsystem (and (not command) (pair? asked) (eq? 'subsystem (car asked)) (subsystems (cadr asked))))
    (cond
      [subsystem (subsystem s)]
      [(and (not command) (pair? asked) (eq? 'subsystem (car asked)))
       (write-string "no such subsystem\n" (ssh-session-err s)) 1]
      [else
       (define line (or command (and (pair? asked) (cadr asked))))
       (define pty (ssh-session-pty s))
       (define original (and command (pair? asked) (let ([c (cadr asked)]) (if (string? c) (string->bytes/utf-8 c) c))))
       (define env
         (merge (environment s)
                (for/list ([e (ssh-session-env s)]) (cons (string->bytes/utf-8 (car e)) (cdr e)))
                (if pty (list (cons #"TERM" (string->bytes/utf-8 (pty-spec-term pty)))) '())
                (if original (list (cons #"SSH_ORIGINAL_COMMAND" original)) '())))
       (run s (spawn pty shell (if line (list #"-c" line) '()) env) os terminal-linger)])))

;; later entries win; names and values that no environment can hold are left out
(define (merge . lists)
  (for/list ([(k v) (in-hash (for*/hash ([l lists] [e l] #:unless (or (equal? #"" (car e)) (regexp-match? #rx#"[=\0]" (car e)) (regexp-match? #rx#"\0" (cdr e)))) (values (car e) (cdr e))))])
    (cons k v)))

(define (run s p os terminal-linger)
  ;; the client's size may have changed since it was read
  (set-ssh-session-on-resize! s (program-resize! p))
  (set-ssh-session-on-signal! s (lambda (name) (define n (assoc name (signal-numbers os))) (when n ((program-signal! p) (cdr n)))))
  (when (ssh-session-pty s) ((program-resize! p) (ssh-session-pty s)))
  (define ended (make-semaphore 0))     ; posted when the program has ended
  ;; stop-evt: from when it is ready, this ends after terminal-linger seconds in which nothing came
  (define (copy in out [stop-evt never-evt])
    (define stop (wrap-evt stop-evt (lambda (_) #f)))
    (thread (lambda ()
              (define buf (make-bytes 65536))
              ;; when the client takes no more, closing our end tells the program
              (with-handlers ([exn:fail? void])
                ;; waited?: whether the time is over. It may have passed while this process did not run, or the client did not
                ;; read, so what is there is always taken first
                (let loop ([waited? #f])
                  (define n (read-bytes-avail!* buf in))
                  (cond [(eof-object? n) (void)]
                        [(positive? n) (write-bytes buf out 0 n) (flush-output out) (loop #f)]
                        [waited? (void)]
                        [else (loop (not (or (sync in stop) (sync/timeout terminal-linger in))))])))
              (close-input-port in))))
  (define input
    (thread (lambda ()
              (with-handlers ([exn:fail? void])
                (define buf (make-bytes 65536))
                (let loop ()
                  (define n (read-bytes-avail! buf (ssh-session-in s)))
                  (unless (eof-object? n) (write-bytes buf (program-in p) 0 n) (flush-output (program-in p)) (loop))))
              ;; a terminal has no end of input; closing it would hang up on the program. The client can send ^D
              (when (program-err p) (with-handlers ([exn:fail? void]) (close-output-port (program-in p)))))))
  (define (hang-up)
    (kill-thread input)                 ; it may be waiting for the program to read
    (with-handlers ([exn:fail? void]) (close-input-port (program-out p)))
    (with-handlers ([exn:fail? void]) (close-output-port (program-in p))))
  ;; when the client has closed the session, that is what is meant
  (define watcher (thread (lambda () (unless (program-err p) (sync (ssh-session-closed-evt s)) (hang-up)))))
  ;; with pipes: until all that hold them are done, like sshd
  (define outputs
    (if (program-err p)
        (list (copy (program-out p) (ssh-session-out s)) (copy (program-err p) (ssh-session-err s)))
        (list (copy (program-out p) (ssh-session-out s) (semaphore-peek-evt ended)))))
  (define status ((program-wait p)))
  (semaphore-post ended)
  (for-each sync outputs)
  (kill-thread watcher)
  (hang-up)
  (cond [(pair? status)
         (define name (signal-name os (cdr status)))
         (if name (exit-status-signal name #f "") (+ 128 (cdr status)))]
        [else status]))

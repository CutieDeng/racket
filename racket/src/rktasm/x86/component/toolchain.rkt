#lang racket/base
;; Reads the programs the round trip of the x86-64 back end runs from their data file
;; (config/x86-toolchains.rktd), finds them on this machine, and runs them;
;; x86/util/toolchain.rkt has the structure, the check and the pure computation.
;;
;; Everything that touches the outside is here: PATH, `--version` and `-dumpmachine` probes,
;; temporary files, the subprocesses themselves. Every program is run with an upper bound on its
;; running time (the entry's `timeout`, which the driver may override) and is cut off when it
;; passes it, so a program that hangs ends the check with a reason instead of the run. The bound
;; covers the reading of the program's output as well, and for the reason run-bounded gives.
(require racket/file racket/path racket/port racket/string racket/list
         "../util/toolchain.rkt")
(provide load-x86-toolchain-table
         select-x86-assembler select-x86-disassembler
         x86-assemble-and-read)

;; path: the data file -> the checked entries, in the order written (the order is the default
;; preference; the driver takes the first usable one of each kind)
(define (load-x86-toolchain-table path)
  (define data (call-with-input-file path (lambda (p) (let loop () (let ([d (read p)]) (if (eof-object? d) '() (cons d (loop))))))))
  (x86-tool-table-check (map datum->x86-tool data) path))

;; ---------------------------------------------------------------- running a program
;; -> (values status stdout stderr), status an exit code, or #f when the program did not finish
;; within `seconds` and was cut off. Both pipes are drained while the program runs, so a program
;; that writes more than a pipe holds does not deadlock against the wait.
;;
;; `seconds` bounds the whole call, not only the wait for the program itself. Killing the program
;; is not enough to end the call: the pipes are inherited, so they stay open as long as any
;; process the program started still holds the write end, and gcc is exactly such a driver - it
;; starts `as` and `cc1` as processes of their own. Waiting for the pipes to reach EOF would then
;; wait for those children and not for `seconds`, so the drain gets what is left of the same
;; budget and is stopped when it runs out.
;;
;; Stopping the drain early can only lose output, and losing output cannot turn a difference into
;; an agreement: the status is #f, which every caller reports as "not checked".
(define (run-bounded program args seconds)
  (define deadline (+ (current-inexact-milliseconds) (* 1000.0 seconds)))
  (define (left) (max 0.0 (/ (- deadline (current-inexact-milliseconds)) 1000.0)))
  (define-values (sp o i e) (apply subprocess #f #f #f program args))
  (close-output-port i)
  (define ob (open-output-string))
  (define eb (open-output-string))
  ;; the handler is for the port being closed under a copier that outlived its budget
  (define (drain in out) (thread (lambda () (with-handlers ([exn:fail? void]) (copy-port in out)))))
  (define to (drain o ob))
  (define te (drain e eb))
  (define finished (sync/timeout (left) sp))
  (unless finished
    (subprocess-kill sp #t)
    (sync/timeout (left) sp))
  (define drained? (and (sync/timeout (left) (thread-dead-evt to))
                        (sync/timeout (left) (thread-dead-evt te))
                        #t))
  (unless drained?
    (kill-thread to)
    (kill-thread te))
  (close-input-port o)
  (close-input-port e)
  (values (and finished drained? (subprocess-status sp)) (get-output-string ob) (get-output-string eb)))

;; ---------------------------------------------------------------- choosing a program
;; Each candidate of each entry in turn. A candidate is taken only when it is on PATH, its
;; `--version` says it is the program the entry describes, and - for an assembler whose target is
;; the program - its -dumpmachine names the CPU and the system of the variant's target.
;; -> (values chosen-tool-or-#f (list reason ...)), the reasons in the order they were found, so
;; a check that does not run can say what was looked for and what each candidate was.
(define (select-tool tools kind target only timeout-override)
  (define entries (for/list ([t tools] #:when (eq? (tool-kind t) kind) #:when (or (not only) (eq? (tool-name t) only))) t))
  (cond
    [(null? entries)
     (values #f (list (format "no ~a named ~a in the table (known: ~a)" kind only
                              (string-join (for/list ([t tools] #:when (eq? (tool-kind t) kind)) (symbol->string (tool-name t))) " "))))]
    [else
     (let loop ([es entries] [reasons '()])
       (cond
         [(null? es) (values #f (reverse reasons))]
         [else
          (define t (car es))
          (define seconds (or timeout-override (tool-timeout t)))
          (define-values (found rs)
            (let try ([names (tool-programs t)] [rs reasons])
              (cond
                [(null? names) (values #f rs)]
                [else
                 (define words (program-words (car names) target))
                 ;; the name as a program on this machine; on Windows the same name with .exe
                 (define p (and (pair? words)
                                (or (find-executable-path (car words))
                                    (find-executable-path (string-append (car words) ".exe")))))
                 (define lead (if (pair? words) (cdr words) '()))
                 (define shown (string-join (cons (if p (path->string p) (if (pair? words) (car words) (car names))) lead) " "))
                 (define (say fmt . as) (cons (format "~a ~a: ~a" kind (tool-name t) (apply format fmt as)) rs))
                 (cond
                   [(null? words) (try (cdr names) (say "~s names no program" (car names)))]
                   [(not p) (try (cdr names) (say "~a is not on PATH" (car words)))]
                   [else
                    (define-values (st out err) (run-bounded p (append lead (list "--version")) seconds))
                    (define banner (string-append out err))
                    (cond
                      [(not st) (try (cdr names) (say "~a did not answer --version within ~a s" shown seconds))]
                      [(not (regexp-match? (pregexp (tool-version-pattern t)) banner))
                       (try (cdr names) (say "~a is not it, --version says ~s" shown
                                             (let ([l (string-split banner "\n")]) (if (null? l) "" (string-trim (car l))))))]
                      [(and (assembler-tool? t) (eq? (assembler-tool-target t) 'program))
                       (define-values (dst dout derr) (run-bounded p (append lead (list "-dumpmachine")) seconds))
                       (define machine (let ([l (string-split dout "\n")]) (if (null? l) "" (string-trim (car l)))))
                       (cond
                         [(not dst) (try (cdr names) (say "~a did not answer -dumpmachine within ~a s" shown seconds))]
                         [(not (eqv? dst 0)) (try (cdr names) (say "~a -dumpmachine failed (exit ~a): ~a" shown dst (first-lines (string-append dout derr) 5)))]
                         [(triples-agree? machine target) (values (chosen-tool t p lead) rs)]
                         [else (try (cdr names) (say "~a assembles for ~a, the variant needs ~a" shown
                                                     (triple-describe machine) (triple-describe target)))])]
                      [else (values (chosen-tool t p lead) rs)])])])))
          (if found (values found (reverse rs)) (loop (cdr es) rs))]))]))

(define (select-x86-assembler tools target #:only [only #f] #:timeout [timeout #f])
  (select-tool tools 'assembler target only timeout))
(define (select-x86-disassembler tools target #:only [only #f] #:timeout [timeout #f])
  (select-tool tools 'disassembler target only timeout))

;; ---------------------------------------------------------------- one variant, end to end
;; Writes `text` to a temporary .S, assembles it for `target`, reads the object file back, and
;; removes both files.
;; -> (values outcome detail mnemonics)
;;   'ok                  mnemonics the sequence read back; detail "" when neither program said
;;                        anything, else what they printed while succeeding. A warning from the
;;                        assembler leaves its exit status 0 (GNU as and clang both warn and go
;;                        on), so it would be lost here if this answered #f: it is text about the
;;                        emitted code that an exit status does not carry, and the caller reports
;;                        it as code that may confuse a reader rather than as an error
;;   'unsupported-target  the assembler says it has no back end for the target (detail: stderr)
;;   'rejected            the assembler refused the emitted text (detail: stderr)
;;   'read-back-failed    the disassembler failed, was cut off, or showed no instruction at all
;;                        (detail: what happened); never reported as a difference, because
;;                        nothing was read back to compare
;;   'timeout             the assembler did not finish within its limit (detail: which program)
(define (x86-assemble-and-read asm dis target text #:timeout [timeout #f])
  (define at (chosen-tool-tool asm))
  (define dt (chosen-tool-tool dis))
  (define a-seconds (or timeout (tool-timeout at)))
  (define d-seconds (or timeout (tool-timeout dt)))
  (define tmp (make-temporary-file "rktasm-x86-~a.S"))
  (define obj (path-replace-extension tmp #".o"))
  (define (clean!)
    (when (file-exists? tmp) (delete-file tmp))
    (when (file-exists? obj) (delete-file obj)))
  (dynamic-wind
    void
    (lambda ()
      (call-with-output-file tmp #:exists 'truncate (lambda (o) (display text o)))
      (define-values (st aout aerr)
        (run-bounded (chosen-tool-program asm)
                     (append (chosen-tool-leading asm)
                             (assembler-command at #:target target #:in (path->string tmp) #:out (path->string obj)))
                     a-seconds))
      (define aall (string-append aout aerr))
      (cond
        [(not st) (values 'timeout (format "~a did not finish within ~a s" (chosen-tool-shown asm) a-seconds) '())]
        [(and (not (eqv? st 0)) (not (string=? (assembler-tool-unsupported-target at) ""))
              (regexp-match? (pregexp (assembler-tool-unsupported-target at)) aall))
         (values 'unsupported-target (first-lines aall 5) '())]
        [(not (eqv? st 0)) (values 'rejected aall '())]
        [(not (file-exists? obj)) (values 'rejected (format "~a exited 0 but wrote no object file~a" (chosen-tool-shown asm) (if (string=? aall "") "" (string-append ":\n" aall))) '())]
        [else
         (define-values (dst dout derr)
           (run-bounded (chosen-tool-program dis)
                        (append (chosen-tool-leading dis) (disassembler-command dt #:obj (path->string obj)))
                        d-seconds))
         (cond
           [(not dst) (values 'read-back-failed (format "~a did not finish within ~a s" (chosen-tool-shown dis) d-seconds) '())]
           [(not (eqv? dst 0)) (values 'read-back-failed (format "~a exited ~a: ~a" (chosen-tool-shown dis) dst (first-lines (string-append dout derr) 5)) '())]
           [else
            (define ms (disassembly-mnemonics dout dt))
            (if (null? ms)
                (values 'read-back-failed
                        (format "~a showed no instruction (its instruction-line pattern ~s matched no line of the ~a lines it printed)"
                                (chosen-tool-shown dis) (disassembler-tool-instruction-line dt) (length (string-split dout "\n")))
                        '())
                ;; the disassembly itself is on stdout, so only the disassembler's stderr is a note
                (values 'ok (string-append (program-notes (chosen-tool-shown asm) aall)
                                           (program-notes (chosen-tool-shown dis) derr))
                        ms))])]))
    clean!))

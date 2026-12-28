#lang racket/base
(require racket/fixnum
         (for-syntax racket/base))

(provide utf-8-encode!
         utf-8-encode-dispatch)

;; Returns (values chars-used bytes-written (or/c 'complete 'continues))
;; where 'continues is the result when the result byte string doesn't
;; have enough room
;;
;; `out-bstr` can be #f when no bytes result is needed, and `out-end` can
;; be #f when no limit is given. Checking them per character costs a
;; compare each in a loop that is only a few instructions long, so the
;; loop body is a macro that takes the two as compile-time modes, and the
;; loop is instantiated once per combination that this function can
;; select. The checks then happen once per call instead of once per
;; character.
(define (utf-8-encode! in-str in-start in-end
                       out-bstr out-start out-end)
  (cond
    [out-bstr
     ;; A byte string with no limit would be a write loop with nothing to
     ;; stop it, and this layer compiles `bytes-set!` to
     ;; `unsafe-bytes-set!`, so there is no such mode: the byte string's
     ;; own length stands in for a missing limit. A caller whose byte
     ;; string is long enough sees no difference, and one whose byte
     ;; string is too short gets 'continues instead of a write past the
     ;; end of the object.
     (utf-8-encode-write/bounded in-str in-start in-end
                                 out-bstr out-start
                                 (or out-end (bytes-length out-bstr)))]
    [out-end
     (utf-8-encode-measure/bounded in-str in-start in-end
                                   out-bstr out-start out-end)]
    [else
     (utf-8-encode-measure in-str in-start in-end
                           out-bstr out-start out-end)]))

;; Each of the two mode arguments has its own vocabulary --- `bstr-yes` /
;; `bstr-no` / `bstr-maybe` says whether `out-bstr` is known to be a byte
;; string, known to be #f, or has to be checked, and `bound-yes` /
;; `bound-no` / `bound-maybe` says the same for `out-end`. They are
;; separate so that a mode cannot reach the wrong axis: passing a bound
;; mode where a byte-string mode belongs, or swapping the two anywhere
;; they are forwarded, is a syntax error rather than a loop that writes
;; through #f. A loop whose modes disagree with its name is a syntax
;; error too, and so is a mode that writes paired with `bound-no`.
;;
;; `bound-maybe` is not rejected that way, and cannot be: it is half of
;; the one mode this file exports, and that mode has to accept whatever
;; the UTF-16 converter hands it. So a caller that gives a byte string to
;; write to and #f for the limit still gets no bound, as it did before
;; the loop was split. The one such caller passes
;; `(or (and dest-bstr dest-end-pos) (bytes-length use-dest-bstr))`
;; (`converter/main.rkt`), which is never #f.
(begin-for-syntax
  (define (encode-mode stx who axis ok)
    (define m (syntax-e stx))
    (cond
      [(memq m ok) m]
      [else (raise-syntax-error who (format "expected a ~a mode, one of ~a" axis ok) stx)]))
  (define (encode-bstr-mode stx who)
    (encode-mode stx who "byte string" '(bstr-yes bstr-no bstr-maybe)))
  (define (encode-bound-mode stx who)
    (encode-mode stx who "limit" '(bound-yes bound-no bound-maybe)))
  ;; `utf-8-encode!` selects a loop by name, so the name and the modes are
  ;; two statements of the same thing and have to agree
  (define encode-loop-modes
    '((utf-8-encode-write/bounded   bstr-yes bound-yes)
      (utf-8-encode-measure/bounded bstr-no  bound-yes)
      (utf-8-encode-measure         bstr-no  bound-no))))

;; Writes `expr ...` only in a mode that has a byte string to write to
(define-syntax (utf-8-encode-store! stx)
  (syntax-case stx ()
    [(_ mode out-bstr expr ...)
     (case (encode-bstr-mode #'mode 'utf-8-encode-store!)
       [(bstr-no) #'(void)]
       [(bstr-yes) #'(begin expr ...)]
       [(bstr-maybe) #'(when out-bstr expr ...)])]))

;; Checks `test` only in a mode that has a limit; a mode with no limit
;; gets #f, so the overflow branch of the `cond` is dropped
(define-syntax (utf-8-encode-no-room? stx)
  (syntax-case stx ()
    [(_ mode out-end test)
     (case (encode-bound-mode #'mode 'utf-8-encode-no-room?)
       [(bound-no) #'#f]
       [(bound-yes) #'test]
       [(bound-maybe) #'(and out-end test)])]))

(define-syntax (define-utf-8-encode-loop stx)
  (syntax-case stx ()
    [(_ name #:bstr bstr-mode #:bound bound-mode)
     (let ([n (syntax-e #'name)]
           [b (encode-bstr-mode #'bstr-mode 'define-utf-8-encode-loop)]
           [e (encode-bound-mode #'bound-mode 'define-utf-8-encode-loop)])
       (define expected (assq n encode-loop-modes))
       (unless expected
         (raise-syntax-error 'define-utf-8-encode-loop
                             "no modes recorded for this loop name" stx #'name))
       (unless (equal? (cdr expected) (list b e))
         (raise-syntax-error 'define-utf-8-encode-loop
                             (format "modes ~a do not match the ~a recorded for this name"
                                     (list b e) (cdr expected))
                             stx #'name))
       #'(define (name in-str in-start in-end
                       out-bstr out-start out-end)
           ;; Iterate through the given string
           (let loop ([i in-start] [j out-start])
             (cond
              [(fx= i in-end)
               (values (fx- in-end in-start) (fx- j out-start) 'complete)]
              [else
               (define b (char->integer (string-ref in-str i)))
               (define (continue next-j) (loop (fx+ i 1) next-j))
               (utf-8-encode-dispatch/mode #:bstr bstr-mode #:bound bound-mode
                                           b
                                           in-start i
                                           out-bstr out-start out-end j
                                           continue)]))))]))

;; `utf-8-encode-measure/bounded` has no caller in the tree: nothing asks
;; for a byte count under a limit, since `convert.rkt` measures with no
;; limit and then writes under one. It is kept because its answer differs
;; from the unbounded measuring loop --- it stops at the limit and says
;; `continues` --- so routing that case to the unbounded loop would drop
;; the limit from the answer. Nothing tests it.
(define-utf-8-encode-loop utf-8-encode-write/bounded   #:bstr bstr-yes #:bound bound-yes)
(define-utf-8-encode-loop utf-8-encode-measure/bounded #:bstr bstr-no  #:bound bound-yes)
(define-utf-8-encode-loop utf-8-encode-measure         #:bstr bstr-no  #:bound bound-no)

;; The UTF-16 converter shares this dispatch, and its output arguments
;; are not known at compile time, so it gets the `maybe` modes --- the
;; same code that this file had everywhere before the loop was split
(define-syntax-rule (utf-8-encode-dispatch b
                                           in-start i
                                           out-bstr out-start out-end j
                                           continue)
  (utf-8-encode-dispatch/mode #:bstr bstr-maybe #:bound bound-maybe
                              b
                              in-start i
                              out-bstr out-start out-end j
                              continue))

;; Each arm advances `j` past a character's last byte only after finding
;; that byte's index below `out-end`, so `j` never passes `out-end`
;; whatever `out-start` and `out-end` a caller gives: the loop stops
;; instead of writing outside the limit. The one-byte arm tested `fx=`
;; before the loop was split, which is the same test only while
;; `out-start` is no greater than `out-end`, so a caller starting past
;; its own limit used to get no limit at all.
(define-syntax (utf-8-encode-dispatch/mode stx)
  (syntax-case stx ()
    [(_ #:bstr bstr-mode #:bound bound-mode
        b
        in-start i
        out-bstr out-start out-end j
        continue)
     (let ([bm (encode-bstr-mode #'bstr-mode 'utf-8-encode-dispatch/mode)]
           [em (encode-bound-mode #'bound-mode 'utf-8-encode-dispatch/mode)])
       ;; A mode that writes has to have something to stop it, because
       ;; `bytes-set!` is `unsafe-bytes-set!` in this layer
       (when (and (memq bm '(bstr-yes bstr-maybe)) (eq? em 'bound-no))
         (raise-syntax-error 'utf-8-encode-dispatch/mode
                             "a mode that writes needs a limit" stx #'bstr-mode))
       #'(cond
           [(b . fx<= . #x7F)
            (cond
              [(utf-8-encode-no-room? bound-mode out-end (j . fx>= . out-end))
               (values (fx- i in-start) (fx- j out-start) 'continues)]
              [else
               (utf-8-encode-store! bstr-mode out-bstr
                                    (bytes-set! out-bstr j b))
               (continue (fx+ j 1))])]
           [(b . fx<= . #x7FF)
            (cond
              [(utf-8-encode-no-room? bound-mode out-end ((fx+ j 1) . fx>= . out-end))
               (values (fx- i in-start) (fx- j out-start) 'continues)]
              [else
               (utf-8-encode-store! bstr-mode out-bstr
                                    (bytes-set! out-bstr j (fxior #b11000000 (fxrshift b 6)))
                                    (bytes-set! out-bstr (fx+ j 1) (fxior #b10000000 (fxand b #b111111))))
               (continue (+ j 2))])]
           [(b . fx<= . #xFFFF)
            (cond
              [(utf-8-encode-no-room? bound-mode out-end ((fx+ j 2) . fx>= . out-end))
               (values (fx- i in-start) (fx- j out-start) 'continues)]
              [else
               (utf-8-encode-store! bstr-mode out-bstr
                                    (bytes-set! out-bstr j (fxior #b11100000 (fxrshift b 12)))
                                    (bytes-set! out-bstr (fx+ j 1) (fxior #b10000000 (fxand (fxrshift b 6)
                                                                                            #b111111)))
                                    (bytes-set! out-bstr (fx+ j 2) (fxior #b10000000 (fxand b #b111111))))
               (continue (fx+ j 3))])]
           [else
            (cond
              [(utf-8-encode-no-room? bound-mode out-end ((fx+ j 3) . fx>= . out-end))
               (values (fx- i in-start) (fx- j out-start) 'continues)]
              [else
               (utf-8-encode-store! bstr-mode out-bstr
                                    (bytes-set! out-bstr j (fxior #b11110000 (fxrshift b 18)))
                                    (bytes-set! out-bstr (fx+ j 1) (fxior #b10000000 (fxand (fxrshift b 12)
                                                                                            #b111111)))
                                    (bytes-set! out-bstr (fx+ j 2) (fxior #b10000000 (fxand (fxrshift b 6)
                                                                                            #b111111)))
                                    (bytes-set! out-bstr (fx+ j 3) (fxior #b10000000 (fxand b #b111111))))
               (continue (fx+ j 4))])]))]))

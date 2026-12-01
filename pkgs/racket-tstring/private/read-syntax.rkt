#lang racket/base

(require
 racket/port
 "source-transform.rkt"
 "source-location.rkt"
) ; end require

(provide
 read/tstring
 read-syntax/tstring
 read-interaction/tstring
 interaction-ready?/tstring
) ; end provide

(define (read/tstring in)
  (define v (read-syntax/tstring #f in))
  (if (syntax? v)
      (syntax->datum v)
      v
  ) ; end if
) ; end define read/tstring

(define (read-interaction/tstring source-name in)
  (flush-output)
  (parameterize ((read-accept-reader #t)
                 (read-accept-lang #f)
                ) ; end parameterize bindings
    (read-syntax/tstring source-name in)
  ) ; end parameterize
) ; end define read-interaction/tstring

;; Submit predicate for interactive editors (expeditor via
;; `drracket:submit-predicate`): #t when the buffered entry should be
;; handed to the reader, #f when more input is needed.
;;
;; Only two things mean "more input is needed": the template rewrite
;; stopped at the end of the entry inside a literal (`exn:fail:tstring-scan`
;; with `eof?`), or plain reading of the rewritten entry stops at eof.
;; Any other rewrite error (`F"x"`, `f'x'`) cannot be repaired by more
;; input, so the entry is submitted and the reader reports the error.
(define (interaction-ready?/tstring in [whitespace-after? #t])
  (define source (port->string in))
  (define transformed
    (with-handlers ((exn:fail:tstring-scan?
                     (lambda (exn)
                       (if (exn:fail:tstring-scan-eof? exn)
                           'need-more
                           'error
                       ) ; end if
                     ) ; end lambda
                    )
                   ) ; end handlers
      (transform-template-prefixes source)
    ) ; end with-handlers
  ) ; end define transformed
  (cond
    ((eq? transformed 'need-more)
     #f
    ) ; end incomplete literal
    ((eq? transformed 'error)
     #t
    ) ; end error to report
    (else
     (define transformed-in (open-input-string transformed))
     (parameterize ((read-accept-reader #t)
                    (read-accept-lang #f)
                   ) ; end parameterize bindings
       (let loop ((first? #t))
         (define status
           (with-handlers ((exn:fail:read:eof?
                            (lambda (exn) 'need-more)
                           )
                           (exn:fail:read?
                            (lambda (exn) 'ready)
                           )
                          ) ; end handlers
             (if (eof-object? (read transformed-in))
                 'eof
                 'ready
             ) ; end if
           ) ; end with-handlers
         ) ; end define status
         (case status
           ((eof) (not first?))
           ((need-more) #f)
           (else (loop #f))
         ) ; end case
       ) ; end let loop
     ) ; end parameterize
    ) ; end transformed source
  ) ; end cond
) ; end define interaction-ready?/tstring

;; ----------------------------------------------------------------
;; Peeked input

;; The characters peeked from `in` so far.  Nothing is consumed from
;; the port until a read knows how many characters its result took.
(struct input-buffer (in
                      (text #:mutable)
                      (byte-offset #:mutable)
                      (eof? #:mutable)
                      scratch
                     ) ; end fields
) ; end struct input-buffer

(define (make-input-buffer in)
  (input-buffer in "" 0 #f (make-bytes 4096))
) ; end define make-input-buffer

;; Appends up to `limit` characters that can be peeked without
;; waiting.  Returns the number appended.
(define (buffer-fill-available! buffer limit)
  (define in (input-buffer-in buffer))
  (define scratch (input-buffer-scratch buffer))
  (define out (open-output-string))
  (define taken
    (let chunk-loop ((taken 0))
      (define offset (input-buffer-byte-offset buffer))
      (define available
        (if (< taken limit)
            (peek-bytes-avail!* scratch offset #f in)
            0
        ) ; end if
      ) ; end define available
      (cond
        ((not (exact-positive-integer? available))
         taken
        ) ; end nothing buffered, eof, or special
        (else
         (define-values (used chars)
           (let char-loop ((position 0)
                           (chars 0)
                      ) ; end loop bindings
             (define sequence-length
               (and (< position available)
                    (< (+ taken chars) limit)
                    (utf-8-sequence-length (bytes-ref scratch position))
               ) ; end and
             ) ; end define sequence-length
             (cond
               ((and sequence-length
                     (<= (+ position sequence-length) available)
                ) ; end and
                (define ch (peek-char in (+ offset position)))
                (cond
                  ((char? ch)
                   (write-char ch out)
                   (char-loop (+ position
                                 (decoded-byte-length ch scratch position available)
                              ) ; end +
                              (add1 chars)
                   ) ; end char-loop
                  ) ; end character
                  (else
                   (values position chars)
                  ) ; end eof or special
                ) ; end cond
               ) ; end whole character buffered
               (else
                (values position chars)
               ) ; end chunk used up, limit reached, or character cut
             ) ; end cond
           ) ; end let char-loop
         ) ; end define-values
         (set-input-buffer-byte-offset! buffer (+ offset used))
         (if (zero? chars)
             taken
             (chunk-loop (+ taken chars))
         ) ; end if
        ) ; end bytes buffered
      ) ; end cond
    ) ; end let chunk-loop
  ) ; end define taken
  (unless (zero? taken)
    (set-input-buffer-text! buffer
                            (string-append (input-buffer-text buffer)
                                           (get-output-string out)
                            ) ; end string-append
    ) ; end set-input-buffer-text!
  ) ; end unless nothing
  taken
) ; end define buffer-fill-available!

;; Waits until one more character (or eof) can be peeked, then appends
;; up to `limit` characters that are there.  Never waits for more than
;; the first of them.
(define (buffer-fill! buffer limit)
  (define first
    (peek-char (input-buffer-in buffer) (input-buffer-byte-offset buffer))
  ) ; end define first
  (cond
    ((eof-object? first)
     (set-input-buffer-eof?! buffer #t)
    ) ; end eof
    ((zero? (buffer-fill-available! buffer limit))
     ;; a port that cannot say what it has buffered: take the one
     ;; character that was waited for
     (when (char? first)
       (set-input-buffer-text! buffer
                               (string-append (input-buffer-text buffer) (string first))
       ) ; end set-input-buffer-text!
       (set-input-buffer-byte-offset! buffer
                                      (+ (input-buffer-byte-offset buffer)
                                         (char-utf-8-length first)
                                      ) ; end +
       ) ; end set-input-buffer-byte-offset!
     ) ; end when char
    ) ; end fallback
    (else
     (void)
    ) ; end filled
  ) ; end cond
) ; end define buffer-fill!

(define (utf-8-sequence-length lead-byte)
  (cond
    ((< lead-byte #x80) 1)
    ((< lead-byte #xC0) 1)
    ((< lead-byte #xE0) 2)
    ((< lead-byte #xF0) 3)
    ((< lead-byte #xF8) 4)
    (else 1)
  ) ; end cond
) ; end define utf-8-sequence-length

;; Bytes of input behind a decoded character.  The port decodes a
;; byte that is not part of a valid encoding as U+FFFD, one byte at a
;; time.
(define (decoded-byte-length ch scratch position available)
  (cond
    ((not (char=? ch (integer->char #xFFFD)))
     (char-utf-8-length ch)
    ) ; end ordinary character
    ((and (<= (+ position 3) available)
          (= (bytes-ref scratch position) #xEF)
          (= (bytes-ref scratch (+ position 1)) #xBF)
          (= (bytes-ref scratch (+ position 2)) #xBD)
     ) ; end and
     3
    ) ; end encoded U+FFFD
    (else
     1
    ) ; end undecodable byte
  ) ; end cond
) ; end define decoded-byte-length

;; ----------------------------------------------------------------
;; Reading one interaction

;; Reads one datum and consumes exactly the characters it took.
;;
;; The end of the first datum is found by `scan-first-datum`, which
;; looks at nothing beyond that datum (apart from the delimiter that
;; ends a symbol or number).  Only that much text is rewritten and
;; given to the reader.  So text after the datum cannot change the
;; result: neither an unfinished template on a later line nor lines
;; that the program itself is going to read from the same port.
;;
;; Known limit: a read error inside a datum that is still incomplete
;; (`(a (1 . ) b` with the closing parenthesis yet to come) is
;; reported when the datum is complete or the input ends; the plain
;; reader reports it as soon as it reads that far.  An escape that the
;; reader rejects inside a string is the exception: it is reported at
;; once (see `string-illegal-escape-end`).
;;
;; Known cost: a single datum that arrives in k separate pieces costs
;; O(length * k).  Each piece is appended to the buffered text by
;; copying it, and a lexeme that a piece leaves unfinished (a long
;; string, block comment, here string or template) is scanned again
;; from its start when the next piece arrives; only whole lexemes are
;; resumed from saved state.  Input that is already buffered when it
;; is needed costs O(length).
;;
;; Input is peeked as it becomes available.  While the datum is
;; incomplete the reader waits for one more character and then takes
;; what else has already arrived, up to a limit that doubles each
;; time, and the scan resumes where it stopped; a datum of n
;; characters that is already buffered costs O(n) in total, and a line
;; holding many datums is not peeked again in full for each of them.
(define (read-syntax/tstring source-name in)
  (unless (input-port? in)
    (raise-argument-error 'read-syntax/tstring "input-port?" in)
  ) ; end unless input port
  (define-values (start-line start-column start-position)
    (port-source-start in)
  ) ; end define-values
  (define buffer (make-input-buffer in))
  (define (locator text)
    (make-source-locator text start-line start-column start-position)
  ) ; end define locator
  (define (finish! consumed value)
    (consume-chars in consumed)
    value
  ) ; end define finish!
  (define (fail! consumed exn)
    (consume-chars in consumed)
    (raise exn)
  ) ; end define fail!
  (define (scan-read-exn exn locate)
    (with-handlers ((exn:fail:read? values))
      (raise-scan-read-error exn source-name locate)
    ) ; end with-handlers
  ) ; end define scan-read-exn

  ;; Rewrites and reads `text`, a prefix of the buffered input.
  ;; Returns (values status value consumed):
  ;;   'ok          value is the syntax object, consumed its characters;
  ;;   'empty       only whitespace and comments;
  ;;   'eof-error   the reader hit the end of `text` inside a datum;
  ;;   'error       another read error, consumed the characters to drop;
  ;;   'scan-eof    the rewrite hit the end of `text` inside a literal;
  ;;   'scan-error  a rewrite error that more input cannot repair.
  ;; For the four error statuses value is the exception to raise.
  (define (read-prefix text)
    (define locate (locator text))
    (let/ec return
      (define-values (transformed consumed ends)
        (with-handlers ((exn:fail:tstring-scan?
                         (lambda (exn)
                           (define raw-tail
                             (and (exn:fail:tstring-scan-eof? exn)
                                  (transform-before-unclosed-string text)
                             ) ; end and
                           ) ; end define raw-tail
                           (cond
                             (raw-tail
                              (apply values raw-tail)
                             ) ; end unclosed ordinary string
                             (else
                              ;; a read error in the text before the
                              ;; failing lexeme comes first
                              (define cut (clean-prefix-end text))
                              (when (and cut (positive? cut))
                                (define-values (status value consumed)
                                  (read-prefix (substring text 0 cut))
                                ) ; end define-values
                                (when (eq? status 'error)
                                  (return status value consumed)
                                ) ; end when read error
                              ) ; end when prefix
                              (return (if (exn:fail:tstring-scan-eof? exn)
                                          'scan-eof
                                          'scan-error
                                      ) ; end if
                                      (scan-read-exn exn locate)
                                      0
                              ) ; end return
                             ) ; end other lexeme
                           ) ; end cond
                         ) ; end lambda
                        )
                       ) ; end handlers
          (transform-template-prefixes/locations text)
        ) ; end with-handlers
      ) ; end define-values
      (define-values (port consumed-bytes)
        (open-transformed-input-port source-name transformed ends locate)
      ) ; end define-values
      (define (consumed-chars)
        (vector-ref consumed
                    (min (consumed-bytes)
                         (sub1 (vector-length consumed))
                    ) ; end min
        ) ; end vector-ref
      ) ; end define consumed-chars
      (define stx
        (with-handlers ((exn:fail:read:eof?
                         (lambda (exn)
                           (return 'eof-error exn (consumed-chars))
                         ) ; end lambda
                        )
                        (exn:fail?
                         (lambda (exn)
                           (return 'error exn (max 1 (consumed-chars)))
                         ) ; end lambda
                        )
                       ) ; end handlers
          (read-syntax source-name port)
        ) ; end with-handlers
      ) ; end define stx
      (if (eof-object? stx)
          (values 'empty #f 0)
          (values 'ok stx (consumed-chars))
      ) ; end if
    ) ; end let/ec
  ) ; end define read-prefix

  ;; Index just after the first newline at or after `from`, or #f.
  (define (newline-after text from)
    (let loop ((index from))
      (cond
        ((>= index (string-length text)) #f)
        ((char=? (string-ref text index) #\newline) (add1 index))
        (else (loop (add1 index)))
      ) ; end cond
    ) ; end let loop
  ) ; end define newline-after

  ;; Feeds the reader whole lines, one more each time it asks for more,
  ;; starting with the line that contains `from`.  This is where the
  ;; reader decides what a datum is: used at the end of the input and
  ;; when the reader wants more than `scan-first-datum` gave it
  ;; (`#reader`, `#lang`).
  (define (read-lines from)
    (let loop ((from from))
      (define text (input-buffer-text buffer))
      (define line-end (newline-after text from))
      (cond
        ((and (not line-end)
              (not (input-buffer-eof? buffer))
         ) ; end and
         (buffer-fill! buffer 256)
         (loop from)
        ) ; end line still arriving
        (else
         (define end (or line-end (string-length text)))
         (define last?
           (and (input-buffer-eof? buffer)
                (= end (string-length text))
           ) ; end and
         ) ; end define last?
         (define-values (status value consumed)
           (read-prefix (substring text 0 end))
         ) ; end define-values
         (case status
           ((ok)
            (finish! consumed value)
           ) ; end datum
           ((error)
            (fail! consumed value)
           ) ; end read error
           ((scan-error)
            (fail! end value)
           ) ; end rewrite error
           ((empty)
            (if last?
                (finish! end eof)
                (loop end)
            ) ; end if
           ) ; end nothing yet
           (else
            (if last?
                (fail! end value)
                (loop end)
            ) ; end if
           ) ; end more input needed
         ) ; end case
        ) ; end line buffered
      ) ; end cond
    ) ; end let loop
  ) ; end define read-lines

  ;; A rewrite error inside the first datum: reported at once, and the
  ;; rest of its line is dropped with it (as much of the line as has
  ;; arrived).
  (define (fail-rewrite! exn)
    (define index (exn:fail:tstring-scan-index exn))
    (let loop ()
      (define text (input-buffer-text buffer))
      (define line-end (newline-after text index))
      (cond
        ((and (not line-end)
              (positive? (buffer-fill-available! buffer 4096))
         ) ; end and
         (loop)
        ) ; end more of the line has arrived
        (else
         (fail! (or line-end (string-length text))
                (scan-read-exn exn (locator text))
         ) ; end fail!
        ) ; end line end known
      ) ; end cond
    ) ; end let loop
  ) ; end define fail-rewrite!

  (let loop ((state initial-datum-scan-state)
             (limit 256)
        ) ; end loop bindings
    (define text (input-buffer-text buffer))
    (define-values (status value)
      (with-handlers ((exn:fail:tstring-scan?
                       (lambda (exn)
                         (values 'scan-error exn)
                       ) ; end lambda
                      )
                     ) ; end handlers
        (scan-first-datum text state)
      ) ; end with-handlers
    ) ; end define-values
    (cond
      ((eq? status 'complete)
       (define-values (read-status read-value consumed)
         (read-prefix (substring text 0 value))
       ) ; end define-values
       (case read-status
         ((ok)
          (finish! consumed read-value)
         ) ; end datum
         ((error)
          (fail! consumed read-value)
         ) ; end read error
         (else
          ;; the reader wants more than the bracket count gave it
          (read-lines value)
         ) ; end fall back to lines
       ) ; end case
      ) ; end first datum found
      ((eq? status 'reader-directive)
       (read-lines value)
      ) ; end #lang or #reader
      ((eq? status 'scan-error)
       (fail-rewrite! value)
      ) ; end rewrite error
      ((input-buffer-eof? buffer)
       (if (eq? status 'none)
           (finish! (string-length text) eof)
           (read-lines (string-length text))
       ) ; end if
      ) ; end end of input
      (else
       (buffer-fill! buffer limit)
       (loop value (* 2 limit))
      ) ; end more input needed
    ) ; end cond
  ) ; end let loop
) ; end define read-syntax/tstring

(define (consume-chars in count)
  (for ((index (in-range count)))
    (read-char in)
  ) ; end for
) ; end define consume-chars

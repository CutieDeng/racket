#lang racket/base

;; An input port that hands out the template-rewritten text of another
;; port while that text arrives.
;;
;; The port peeks the source port and never reads from it, so the
;; caller decides afterwards how much of the source a read used (see
;; `rewriting-port-consumed`).  Text outside template literals is
;; handed out unchanged, character for character; a template literal
;; is handed out as its rewritten form once the whole literal has
;; arrived.  A reader on this port therefore decides where a datum
;; ends, when to wait for input and when to stop exactly as it does on
;; the source port, except inside template literals.
;;
;; Lexemes are scanned with `scan-lexeme`, the scanner of the whole-text
;; rewrite, one lexeme ahead of what the reader has asked for.  When
;; the input arrived so far ends inside a lexeme that cannot become a
;; template literal, the part that has arrived is handed out at once;
;; only a lexeme that can start a template literal is held back until
;; it is known.  A rewrite error is raised when the reader asks for the
;; first character of the lexeme that has it, so errors come in the
;; order in which the reader meets them.
;;
;; Locations: the port counts lines and answers `port-next-location`
;; with the location of the corresponding character of the source
;; port, as `open-transformed-input-port` does for a complete text.
;;
;; Cost: a lexeme that arrives in k pieces is scanned again from its
;; start for each piece, and the characters peeked and not yet used
;; are copied when more arrive, so such a lexeme costs O(length * k).
;; Input that has already arrived is peeked in pieces that double in
;; size, so it costs O(length).
;;
;; A special (non-byte) value in the source port ends the text the
;; same way an end of file does.

(require
 "source-transform.rkt"
 "source-location.rkt"
) ; end require

(provide
 open-rewriting-input-port
 rewriting-port-close!
 rewriting-port-consumed
 rewriting-port-error?
 rewriting-port-error-end
) ; end provide

(struct rewriter (in
                  name
                  ;; peeked source text: characters from source index
                  ;; `base` on; source index 0 is where `in` was when
                  ;; the port was made
                  (text #:mutable)
                  (base #:mutable)
                  (byte-offset #:mutable)
                  (eof? #:mutable)
                  (fill-limit #:mutable)
                  scratch
                  ;; rewrite state
                  (start #:mutable)
                  (emitted #:mutable)
                  (in-token? #:mutable)
                  (pending #:mutable)
                  (raised #:mutable)
                  ;; rewritten bytes not read yet
                  out-in
                  out-out
                  ;; for p bytes of rewritten text: source characters
                  ;; consumed, and the source index of the location
                  ;; just after byte p - 1 (see
                  ;; `transform-template-prefixes/locations`)
                  (consumed #:mutable)
                  (ends #:mutable)
                  (produced #:mutable)
                  (port #:mutable)
                  ;; #f, or (vector byte-offset thread result): a
                  ;; thread that waits for the character at that offset
                  (waiter #:mutable)
                  locator
                 ) ; end fields
) ; end struct rewriter

(define initial-fill-limit 64)

;; Returns (values port rewriter).  The start values are the location
;; of the next character of `in`.
(define (open-rewriting-input-port name in start-line start-column start-position)
  (define-values (out-in out-out) (make-pipe))
  (define rw
    (rewriter in
              name
              ""
              0
              0
              #f
              initial-fill-limit
              (make-bytes 4096)
              0
              0
              #f
              #f
              #f
              out-in
              out-out
              (make-vector 64 0)
              (make-vector 64 0)
              0
              #f
              #f
              (make-incremental-locator start-line start-column start-position)
    ) ; end rewriter
  ) ; end define rw
  (define port
    (make-input-port name
                     (lambda (bytes)
                       (read-rewritten! rw bytes)
                     ) ; end lambda
                     (lambda (bytes skip _progress-evt)
                       (peek-rewritten rw bytes skip)
                     ) ; end lambda
                     void
                     #f
                     #f
                     (lambda ()
                       (location-at rw (map-ref (rewriter-ends rw) (bytes-read rw)))
                     ) ; end lambda
                     void
    ) ; end make-input-port
  ) ; end define port
  (set-rewriter-port! rw port)
  (port-count-lines! port)
  (values port rw)
) ; end define open-rewriting-input-port

;; Source characters that the bytes read from the port so far stand
;; for.  A template literal counts as consumed in full from its first
;; byte on.
(define (rewriting-port-consumed rw)
  (map-ref (rewriter-consumed rw) (bytes-read rw))
) ; end define rewriting-port-consumed

;; Whether `exn` is the rewrite error that the port raised.
(define (rewriting-port-error? rw exn)
  (eq? exn (rewriter-raised rw))
) ; end define rewriting-port-error?

;; For the rewrite error that the port raised: the number of source
;; characters to drop.  When the input ended inside a template literal
;; that is all of the input; otherwise it is up to the end of the line
;; that has the error (as much of that line as has arrived).
(define (rewriting-port-error-end rw)
  (define pending (rewriter-pending rw))
  (if (exn:fail:tstring-scan-eof? (car pending))
      ;; the input ended inside the literal: all of it is dropped, as
      ;; the plain reader drops an unclosed string
      (+ (rewriter-base rw) (string-length (rewriter-text rw)))
      (error-line-end rw pending)
  ) ; end if
) ; end define rewriting-port-error-end

(define (error-line-end rw pending)
  (define from (+ (cdr pending)
                  (exn:fail:tstring-scan-index (car pending))
               ) ; end +
  ) ; end define from
  (let loop ((index from))
    (define base (rewriter-base rw))
    (define text (rewriter-text rw))
    (define total (+ base (string-length text)))
    (cond
      ((< index total)
       (if (char=? (string-ref text (- index base)) #\newline)
           (add1 index)
           (loop (add1 index))
       ) ; end if
      ) ; end look at the next character
      ((positive? (fill! rw 4096))
       (loop index)
      ) ; end more of the line has arrived
      (else
       total
      ) ; end line end not here yet
    ) ; end cond
  ) ; end let loop
) ; end define error-line-end

;; ----------------------------------------------------------------
;; Port procedures

;; The result is the pipe of rewritten bytes itself when it has any:
;; the port system then reads (and peeks) from it directly until it is
;; empty.  The port's own position counts the bytes read (on CS the
;; pipe's position does not move when the port system reads from it
;; this way).
(define (read-rewritten! rw _bytes)
  (case (produce! rw 0)
    ((ready) (rewriter-out-in rw))
    ((eof) eof)
    (else (wait-evt rw))
  ) ; end case
) ; end define read-rewritten!

(define (peek-rewritten rw bytes skip)
  (case (produce! rw skip)
    ((ready)
     (peek-bytes-avail!* bytes skip #f (rewriter-out-in rw))
    ) ; end bytes ready
    ((eof)
     eof
    ) ; end end of text
    (else
     (wait-evt rw)
    ) ; end wait for input
  ) ; end case
) ; end define peek-rewritten

;; Ready when the source port has a character past those peeked, or
;; ends; the port procedure is then called again.  A port procedure
;; must not block, so a thread waits with a plain `peek-char`: that
;; works on every port, and the port itself decides when a character
;; is complete.
(define (wait-evt rw)
  (wrap-evt (thread-dead-evt (vector-ref (waiter-at rw (rewriter-byte-offset rw)) 1))
            (lambda (_v)
              0
            ) ; end lambda
  ) ; end wrap-evt
) ; end define wait-evt

(define (waiter-at rw offset)
  (define current (rewriter-waiter rw))
  (cond
    ((and current
          (= (vector-ref current 0) offset)
     ) ; end and
     current
    ) ; end already waiting there
    (else
     (when current
       (kill-thread (vector-ref current 1))
     ) ; end when
     (define waiter (vector offset #f #f))
     (vector-set! waiter
                  1
                  (thread (lambda ()
                            (vector-set! waiter
                                         2
                                         (with-handlers ((exn:fail? values))
                                           (peek-char (rewriter-in rw) offset)
                                         ) ; end with-handlers
                            ) ; end vector-set!
                          ) ; end lambda
                  ) ; end thread
     ) ; end vector-set!
     (set-rewriter-waiter! rw waiter)
     waiter
    ) ; end start waiting
  ) ; end cond
) ; end define waiter-at

;; The character that the waiting thread found at `offset`, or #f.
(define (waited-char rw offset)
  (define waiter (rewriter-waiter rw))
  (and waiter
       (= (vector-ref waiter 0) offset)
       (thread-dead? (vector-ref waiter 1))
       (char? (vector-ref waiter 2))
       (vector-ref waiter 2)
  ) ; end and
) ; end define waited-char

;; What the waiting thread found at `offset` when that is not a
;; character (eof, a special value, or an exception from the port), or
;; #f.
(define (waited-non-char rw offset)
  (define waiter (rewriter-waiter rw))
  (and waiter
       (= (vector-ref waiter 0) offset)
       (thread-dead? (vector-ref waiter 1))
       (not (char? (vector-ref waiter 2)))
       (vector-ref waiter 2)
  ) ; end and
) ; end define waited-non-char

;; Stops a thread that is still waiting for input.
(define (rewriting-port-close! rw)
  (define waiter (rewriter-waiter rw))
  (when waiter
    (kill-thread (vector-ref waiter 1))
  ) ; end when
) ; end define rewriting-port-close!

;; Rewrites until more than `skip` bytes are ready.  Returns 'ready,
;; 'eof (the text has ended and every byte of it has been read), or
;; 'wait (no input has arrived that would let the rewrite go on).
;; Raises the pending rewrite error when the bytes before it are used
;; up.  Lexemes that have already arrived are rewritten on until
;; `batch-bytes` more than needed are ready, so that the port
;; procedures are not called once per lexeme; no input is waited for
;; or peeked for them.
(define batch-bytes 64)

(define (produce! rw skip)
  (let loop ()
    (cond
      ((> (pipe-content-length (rewriter-out-in rw)) skip)
       'ready
      ) ; end enough bytes
      (else
       (case (step! rw (+ skip batch-bytes))
         ((progress)
          (loop)
         ) ; end rewrote lexemes
         ((need-input)
          (cond
            ((> (pipe-content-length (rewriter-out-in rw)) skip)
             'ready
            ) ; end the part that has arrived was copied
            ((positive? (fill! rw (rewriter-fill-limit rw)))
             (set-rewriter-fill-limit! rw (* 2 (rewriter-fill-limit rw)))
             (loop)
            ) ; end more input
            ((rewriter-eof? rw)
             (loop)
            ) ; end the text has ended
            ((waited-non-char rw (rewriter-byte-offset rw))
             => (lambda (result)
                  ;; the waiting thread found no character where the
                  ;; peeked bytes stop: an error is the reader's,
                  ;; anything else ends the text, as in `fill!`
                  (if (exn? result)
                      (raise result)
                      (begin
                        (set-rewriter-eof?! rw #t)
                        (loop)
                      ) ; end begin
                  ) ; end if
                ) ; end lambda
            ) ; end no character there
            (else
             'wait
            ) ; end nothing has arrived
          ) ; end cond
         ) ; end need input
         ((error)
          (raise-pending! rw)
         ) ; end rewrite error
         (else
          'eof
         ) ; end end of text
       ) ; end case
      ) ; end more bytes needed
    ) ; end cond
  ) ; end let loop
) ; end define produce!

(define (raise-pending! rw)
  (define pending (rewriter-pending rw))
  (define scan-exn (car pending))
  (define scan-base (cdr pending))
  (define read-exn
    (with-handlers ((exn:fail:read? values))
      (raise-scan-read-error scan-exn
                             (rewriter-name rw)
                             (lambda (index)
                               (location-at rw (+ scan-base index))
                             ) ; end lambda
      ) ; end raise-scan-read-error
    ) ; end with-handlers
  ) ; end define read-exn
  (set-rewriter-raised! rw read-exn)
  (raise read-exn)
) ; end define raise-pending!

;; ----------------------------------------------------------------
;; Rewrite

;; Rewrites lexemes from `start` on until more than `limit` bytes are
;; ready.  Returns 'progress when it rewrote any, else 'need-input,
;; 'error (a rewrite error at `start` is pending) or 'eof.
(define (step! rw limit)
  (define text (rewriter-text rw))
  (define base (rewriter-base rw))
  (define total (+ base (string-length text)))
  (cond
    ((rewriter-pending rw)
     'error
    ) ; end error already found
    ((= (rewriter-start rw) total)
     (if (rewriter-eof? rw)
         'eof
         'need-input
     ) ; end if
    ) ; end no text after start
    (else
     (define progressed? #f)
     (define-values (status index exn)
       (scan-lexemes text
                     (- (rewriter-start rw) base)
                     (rewriter-in-token? rw)
                     (rewriter-eof? rw)
                     (lambda (kind start end)
                       (cond
                         ((template-literal? kind)
                          (unless (= (rewriter-emitted rw) (+ base start))
                            (error 'rewriting-port "template literal in copied text at ~a" (+ base start))
                          ) ; end unless
                          (emit-template! rw text base kind)
                         ) ; end template literal
                         (else
                          (emit-copy! rw (+ base end))
                         ) ; end copied lexeme
                       ) ; end cond
                       (set-rewriter-start! rw (+ base end))
                       (set-rewriter-in-token?! rw (token-kind? kind))
                       (set! progressed? #t)
                       (<= (pipe-content-length (rewriter-out-in rw)) limit)
                     ) ; end lambda
       ) ; end scan-lexemes
     ) ; end define-values
     (define in-token? (rewriter-in-token? rw))
     (cond
       (progressed?
        'progress
       ) ; end rewrote lexemes; a stop at `index` is met on the next call
       ((eq? status 'more)
        ;; the input so far ends inside this lexeme; unless it can be
        ;; a template literal, what has arrived is copied
        (unless (template-candidate? text index in-token?)
          (emit-copy! rw total)
        ) ; end unless
        'need-input
       ) ; end incomplete lexeme
       ((and (exn:fail:tstring-scan-eof? exn)
             (not (template-candidate? text index in-token?))
        ) ; end and
        ;; the text ends inside a string or here string: the reader
        ;; reports that itself
        (emit-copy! rw total)
        (set-rewriter-start! rw total)
        'progress
       ) ; end unclosed plain lexeme
       (else
        (set-rewriter-pending! rw (cons exn base))
        'error
       ) ; end rewrite error
     ) ; end cond
    ) ; end lexemes to scan
  ) ; end cond
) ; end define step!

;; Writes the source characters from `emitted` up to source index `to`
;; unchanged.
(define (emit-copy! rw to)
  (define from (rewriter-emitted rw))
  (when (< from to)
    (define text (rewriter-text rw))
    (define base (rewriter-base rw))
    (write-string text (rewriter-out-out rw) (- from base) (- to base))
    (for ((index (in-range from to)))
      (record! rw
               (char-utf-8-length (string-ref text (- index base)))
               (add1 index)
               (add1 index)
      ) ; end record!
    ) ; end for
    (set-rewriter-emitted! rw to)
  ) ; end when
) ; end define emit-copy!

(define (emit-template! rw text base literal)
  (define literal-end (+ base (template-literal-end literal)))
  (for ((piece (in-list (template-literal-pieces text literal))))
    (define piece-text (car piece))
    (write-string piece-text (rewriter-out-out rw))
    (record! rw
             (string-utf-8-length piece-text)
             literal-end
             (+ base (cdr piece))
    ) ; end record!
  ) ; end for
  (set-rewriter-emitted! rw literal-end)
) ; end define emit-template!

;; Appends `byte-count` entries to the byte maps.
(define (record! rw byte-count consumed end)
  (define produced (rewriter-produced rw))
  (define needed (+ produced byte-count 1))
  (when (> needed (vector-length (rewriter-consumed rw)))
    (define size (max needed (* 2 (vector-length (rewriter-consumed rw)))))
    (set-rewriter-consumed! rw (grow-vector (rewriter-consumed rw) size))
    (set-rewriter-ends! rw (grow-vector (rewriter-ends rw) size))
  ) ; end when
  (define consumed-map (rewriter-consumed rw))
  (define ends-map (rewriter-ends rw))
  (for ((position (in-range (add1 produced) (+ produced byte-count 1))))
    (vector-set! consumed-map position consumed)
    (vector-set! ends-map position end)
  ) ; end for
  (set-rewriter-produced! rw (+ produced byte-count))
) ; end define record!

(define (grow-vector vector size)
  (define new (make-vector size 0))
  (vector-copy! new 0 vector)
  new
) ; end define grow-vector

(define (map-ref vector position)
  (vector-ref vector position)
) ; end define map-ref

;; ----------------------------------------------------------------
;; Source text

;; The location of source index `index`, which is not before any
;; location asked for earlier.
(define (location-at rw index)
  (define locator (rewriter-locator rw))
  (incremental-locator-advance! locator (rewriter-text rw) (rewriter-base rw) index)
  (incremental-locator-location locator)
) ; end define location-at

;; Appends up to `limit` characters that can be peeked from the source
;; port without waiting, and notes the end of the text.  Returns the
;; number of characters appended.
(define (fill! rw limit)
  (define in (rewriter-in rw))
  (define scratch (rewriter-scratch rw))
  (define out (open-output-string))
  (define taken
    (let chunk-loop ((taken 0))
      (define offset (rewriter-byte-offset rw))
      (define available
        (if (and (< taken limit)
                 (not (rewriter-eof? rw))
            ) ; end and
            (peek-bytes-avail!* scratch offset #f in)
            0
        ) ; end if
      ) ; end define available
      (cond
        ((or (eof-object? available)
             (procedure? available)
         ) ; end or
         (set-rewriter-eof?! rw #t)
         taken
        ) ; end end of text, or a special value
        ((not (exact-positive-integer? available))
         taken
        ) ; end nothing has arrived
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
                     (or (<= (+ position sequence-length) available)
                         ;; the bytes peeked end inside a character:
                         ;; take it once the waiting thread has seen
                         ;; it complete (the rest arrived, or the text
                         ;; ends there)
                         (waited-char rw (+ offset position))
                     ) ; end or
                ) ; end and
                (define ch (peek-char in (+ offset position)))
                (cond
                  ((char? ch)
                   (write-char ch out)
                   (char-loop (+ position
                                 (decoded-byte-length ch in (+ offset position))
                              ) ; end +
                              (add1 chars)
                   ) ; end char-loop
                  ) ; end character
                  (else
                   (values position chars)
                  ) ; end eof or special
                ) ; end cond
               ) ; end whole character peeked
               (else
                (values position chars)
               ) ; end chunk used up, limit reached, or character cut
             ) ; end cond
           ) ; end let char-loop
         ) ; end define-values
         (set-rewriter-byte-offset! rw (+ offset used))
         (if (zero? chars)
             taken
             (chunk-loop (+ taken chars))
         ) ; end if
        ) ; end bytes peeked
      ) ; end cond
    ) ; end let chunk-loop
  ) ; end define taken
  (unless (zero? taken)
    (append-text! rw (get-output-string out))
  ) ; end unless nothing
  taken
) ; end define fill!

;; Appends `new` to the peeked text, dropping the characters that are
;; no longer needed: those before both the location of the next byte
;; to read and two characters before `start` (`template-candidate?`
;; looks back two characters).
(define (append-text! rw new)
  (define base (rewriter-base rw))
  (define text (rewriter-text rw))
  (define read-end (map-ref (rewriter-ends rw) (bytes-read rw)))
  (incremental-locator-advance! (rewriter-locator rw) text base read-end)
  (define keep
    (max base
         (min (max 0 (- (rewriter-start rw) 2))
              (incremental-locator-index (rewriter-locator rw))
         ) ; end min
    ) ; end max
  ) ; end define keep
  (set-rewriter-text! rw (string-append (substring text (- keep base)) new))
  (set-rewriter-base! rw keep)
) ; end define append-text!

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

;; Bytes of input behind a character that `in` decoded at byte
;; `offset`.  The port decodes a byte that is not part of a valid
;; encoding as U+FFFD, one byte at a time; an encoded U+FFFD is three
;; bytes.  The bytes are peeked again from the port, not taken from a
;; chunk that may end inside the character.
(define (decoded-byte-length ch in offset)
  (cond
    ((not (char=? ch (integer->char #xFFFD)))
     (char-utf-8-length ch)
    ) ; end ordinary character
    ((and (eqv? (peek-byte in offset) #xEF)
          ;; the port decoded the character, so it has seen every
          ;; byte up to the one that decided it: each byte looked at
          ;; here is there
          (eqv? (peek-byte in (+ offset 1)) #xBF)
          (eqv? (peek-byte in (+ offset 2)) #xBD)
     ) ; end and
     3
    ) ; end encoded U+FFFD
    (else
     1
    ) ; end undecodable byte
  ) ; end cond
) ; end define decoded-byte-length

;; Bytes of rewritten text read so far.
(define (bytes-read rw)
  (file-position (rewriter-port rw))
) ; end define bytes-read

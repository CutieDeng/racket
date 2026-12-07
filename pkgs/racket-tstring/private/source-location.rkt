#lang racket/base

;; Source locations for readers that read rewritten text.
;;
;; `transform-template-prefixes/locations` changes the length of every
;; template literal, so a reader that counts positions in the
;; rewritten text reports wrong columns and positions for everything
;; after the first template on a line.  The port made here hands out
;; the rewritten text but answers `port-next-location` with the
;; location of the original character, so syntax objects and read
;; errors from any reader that uses the port carry original locations.

(require
 syntax/readerr
 "source-transform.rkt"
) ; end require

(provide
 port-source-start
 make-source-locator
 make-incremental-locator
 incremental-locator-index
 incremental-locator-advance!
 incremental-locator-location
 open-transformed-input-port
 raise-scan-read-error
 raise-first-read-error
 transform-before-unclosed-string
) ; end provide

;; Location of the next character of `in`, as the port reports it.  A
;; port that does not count lines reports no line and no column, and
;; counts positions in bytes; `make-source-locator` then does the
;; same, so locations agree with what the plain reader would report
;; on that port.
;;
;; Known limit of the byte-counting case: for a datum whose first
;; character takes more than one byte, the plain reader reports the
;; position of that character's first byte, and a reader on
;; `open-transformed-input-port` reports one less than the position
;; after the character (it reads the character, asks the port for the
;; location and steps back by one).  The port cannot give both
;; answers for the same byte offset.  Line-counting ports, which is
;; what the module readers and the REPL use, are not affected.
(define (port-source-start in)
  (define-values (line column position) (port-next-location in))
  (values line column (or position 1))
) ; end define port-source-start

;; Location counting, the way a line-counting port counts: a tab moves
;; to the next multiple of 8, and "\r\n" is one line break and one
;; position.  Without a line (a port that does not count lines) there
;; is no column either, and positions count bytes.

;; The location after `ch`, given the location before it.
;; `after-return?` says whether the character before `ch` was "\r".
;; Returns (values line column position after-return?).
(define (location-after line column position after-return? ch)
  (cond
    ((not line)
     (values #f #f (+ position (char-utf-8-length ch)) #f)
    ) ; end positions only
    ((char=? ch #\newline)
     (if after-return?
         (values line column position #f)
         (values (add1 line) 0 (add1 position) #f)
     ) ; end if
    ) ; end newline
    ((char=? ch #\return)
     (values (add1 line) 0 (add1 position) #t)
    ) ; end return
    ((char=? ch #\tab)
     (values line (+ (- column (remainder column 8)) 8) (add1 position) #f)
    ) ; end tab
    (else
     (values line (add1 column) (add1 position) #f)
    ) ; end ordinary character
  ) ; end cond
) ; end define location-after

;; Returns a procedure from a character index in `source` (0 up to and
;; including its length) to (values line column position).  The start
;; values are the location of `source`'s first character.  Without a
;; start line only positions are reported.
(define (make-source-locator source start-line start-column start-position)
  (define length (string-length source))
  (define lines (make-vector (add1 length) start-line))
  (define columns (make-vector (add1 length) (and start-line (or start-column 0))))
  (define positions (make-vector (add1 length) (or start-position 1)))
  (for/fold ((line start-line)
             (column (and start-line (or start-column 0)))
             (position (or start-position 1))
             (after-return? #f)
            ) ; end accumulators
            ((index (in-range length)))
    (define-values (next-line next-column next-position next-after-return?)
      (location-after line column position after-return? (string-ref source index))
    ) ; end define-values
    (vector-set! lines (add1 index) next-line)
    (vector-set! columns (add1 index) next-column)
    (vector-set! positions (add1 index) next-position)
    (values next-line next-column next-position next-after-return?)
  ) ; end for/fold
  (lambda (index)
    (define clamped (max 0 (min index length)))
    (values (vector-ref lines clamped)
            (vector-ref columns clamped)
            (vector-ref positions clamped)
    ) ; end values
  ) ; end lambda
) ; end define make-source-locator

;; A locator for text that is read once, front to back, and not kept:
;; `incremental-locator-advance!` moves it over characters, and
;; `incremental-locator-location` reports the location reached.
(struct incremental-locator ((index #:mutable)
                             (line #:mutable)
                             (column #:mutable)
                             (position #:mutable)
                             (after-return? #:mutable)
                            ) ; end fields
) ; end struct incremental-locator

;; The start values are the location of source index 0.
(define (make-incremental-locator start-line start-column start-position)
  (incremental-locator 0
                       start-line
                       (and start-line (or start-column 0))
                       (or start-position 1)
                       #f
  ) ; end incremental-locator
) ; end define make-incremental-locator

;; Moves `locator` to source index `target`, which is not before its
;; index.  `text` holds the source characters from index `base` on,
;; and `base` is not after the locator's index.
(define (incremental-locator-advance! locator text base target)
  (let loop ((index (incremental-locator-index locator))
             (line (incremental-locator-line locator))
             (column (incremental-locator-column locator))
             (position (incremental-locator-position locator))
             (after-return? (incremental-locator-after-return? locator))
        ) ; end loop bindings
    (cond
      ((< index target)
       (define-values (next-line next-column next-position next-after-return?)
         (location-after line column position after-return?
                         (string-ref text (- index base))
         ) ; end location-after
       ) ; end define-values
       (loop (add1 index) next-line next-column next-position next-after-return?)
      ) ; end more characters
      (else
       (set-incremental-locator-index! locator index)
       (set-incremental-locator-line! locator line)
       (set-incremental-locator-column! locator column)
       (set-incremental-locator-position! locator position)
       (set-incremental-locator-after-return?! locator after-return?)
      ) ; end reached
    ) ; end cond
  ) ; end let loop
) ; end define incremental-locator-advance!

(define (incremental-locator-location locator)
  (values (incremental-locator-line locator)
          (incremental-locator-column locator)
          (incremental-locator-position locator)
  ) ; end values
) ; end define incremental-locator-location

;; `transformed` and `ends` come from
;; `transform-template-prefixes/locations`; `locate` from
;; `make-source-locator`.  Returns (values port consumed-bytes), where
;; `(consumed-bytes)` is the number of bytes of `transformed` read so
;; far.
(define (open-transformed-input-port name transformed ends locate)
  (define inner (open-input-string transformed name))
  (define last-index (sub1 (vector-length ends)))
  ;; "Location of the next item" is the location just after the bytes
  ;; read so far.  The Racket reader asks after it has read the first
  ;; character of a datum and steps back by one itself.
  (define (get-location)
    (locate (vector-ref ends (min (file-position inner) last-index)))
  ) ; end define get-location
  (define port
    (make-input-port name
                     inner
                     inner
                     (lambda ()
                       (close-input-port inner)
                     ) ; end lambda
                     #f
                     #f
                     get-location
                     void
    ) ; end make-input-port
  ) ; end define port
  (port-count-lines! port)
  (values port
          (lambda ()
            (file-position inner)
          ) ; end lambda
  ) ; end values
) ; end define open-transformed-input-port

;; Re-raises a scan error as `exn:fail:read` (or `exn:fail:read:eof`
;; when the input ended inside a literal) located at the offending
;; character.
(define (raise-scan-read-error exn source-name locate)
  (define-values (line column position)
    (locate (exn:fail:tstring-scan-index exn))
  ) ; end define-values
  ((if (exn:fail:tstring-scan-eof? exn)
       raise-read-eof-error
       raise-read-error
   ) ; end if
   (string-append "racket-tstring-reader: " (exn:fail:tstring-scan-reason exn))
   source-name
   line
   column
   position
   1
  ) ; end raise
) ; end define raise-scan-read-error

;; The rewrite scans all of `source` before the reader sees any of it,
;; so a scan error late in the text would be reported ahead of a read
;; error that the reader alone would have reported earlier.  This
;; restores the reader's order: the text before the scan error is
;; rewritten and given to `read-all` (which reads it to the end with
;; the real reader); a read error from there is the first error and
;; propagates.  Only when that text reads cleanly, or ends inside a
;; datum, is the scan error raised.
(define (raise-first-read-error exn source source-name locate dialect read-all)
  (define (read-rewritten rewritten ends report-eof?)
    (define-values (port _consumed-bytes)
      (open-transformed-input-port source-name rewritten ends locate)
    ) ; end define-values
    (with-handlers ((exn:fail:read:eof?
                     (lambda (read-exn)
                       (when report-eof?
                         (raise read-exn)
                       ) ; end when
                     ) ; end lambda
                    ) ; end exn:fail:read:eof?
                    (exn:fail:read? raise)
                    (exn:fail? void)
                   ) ; end handlers
      (read-all port)
    ) ; end with-handlers
  ) ; end define read-rewritten
  (define raw-tail
    (and (exn:fail:tstring-scan-eof? exn)
         (transform-before-unclosed-string source dialect)
    ) ; end and
  ) ; end define raw-tail
  (cond
    (raw-tail
     ;; the unfinished lexeme is an ordinary string: the reader itself
     ;; reports it (an escape it rejects, or the missing quote)
     (read-rewritten (car raw-tail) (caddr raw-tail) #t)
    ) ; end unclosed string
    (else
     ;; one scan finds where the failing top-level lexeme starts; one
     ;; rewrite and one read cover the text before it
     (define prefix-end (clean-prefix-end source dialect))
     (when (and prefix-end
                (positive? prefix-end)
           ) ; end and
       (define-values (rewritten _consumed ends)
         (transform-template-prefixes/locations (substring source 0 prefix-end)
                                                #:dialect dialect
         ) ; end transform-template-prefixes/locations
       ) ; end define-values
       (read-rewritten rewritten ends #f)
     ) ; end when prefix
    ) ; end other lexeme
  ) ; end cond
  (raise-scan-read-error exn source-name locate)
) ; end define raise-first-read-error

;; `text` ends inside a lexeme.  When that lexeme is an ordinary
;; string, the reader is the one to report it: it reports an escape
;; it rejects at that escape and reads on from there, and an unclosed
;; string at the end of the input.  So the text before the string is
;; rewritten and the string is passed on as it is.  Returns
;; (list transformed consumed ends) as
;; `transform-template-prefixes/locations` would, or #f when the
;; unfinished lexeme is not an ordinary string.
(define (transform-before-unclosed-string text (dialect 'racket))
  (define cut (clean-prefix-end text dialect))
  (and cut
       (< cut (string-length text))
       (char=? (string-ref text cut) #\")
       (let-values (((transformed consumed ends)
                     (transform-template-prefixes/locations (substring text 0 cut)
                                                            #:dialect dialect
                     ) ; end transform-template-prefixes/locations
                    ))
         (define tail-counts
           (for*/list ((index (in-range cut (string-length text)))
                       (_byte (in-range (char-utf-8-length (string-ref text index))))
                      ) ; end for*/list clauses
             (add1 index)
           ) ; end for*/list
         ) ; end define tail-counts
         (list (string-append transformed (substring text cut))
               (list->vector (append (vector->list consumed) tail-counts))
               (list->vector (append (vector->list ends) tail-counts))
         ) ; end list
       ) ; end let-values
  ) ; end and
) ; end define transform-before-unclosed-string

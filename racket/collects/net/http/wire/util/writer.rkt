#lang racket/base
;; Writing HTTP/1.1 messages into a byte buffer (RFC 9112): request and status lines, field
;; sections, chunked content and trailers. Every part that comes from the caller is checked before it
;; is written (method a token, target visible ASCII, reason and field values without CR, LF or other
;; controls), so no argument can end a line early and split the message.
;;
;; headers: an http-headers table (already checked when it was built) or a list of (cons name value)
;; with names as bytes, strings or symbols and values as bytes, strings or exact nonnegative integers.

(require racket/fixnum
         "../../message/util/syntax.rkt"
         "../../message/util/headers.rkt"
         "../../message/util/status.rkt"
         "buffer.rkt")

(provide http1-write-request-head!
         http1-write-response-head!
         http1-write-fields!
         http1-write-status-line!
         http1-write-fields-only!
         http1-write-field!
         http1-write-chunk!
         http1-write-last-chunk!
         http1-request-head->bytes
         http1-response-head->bytes)

(define (version-bytes who v)
  (case v
    [(http/1.1) #"HTTP/1.1"]
    [(http/1.0) #"HTTP/1.0"]
    [else (raise-argument-error who "(or/c 'http/1.1 'http/1.0)" v)]))

(define (http1-write-request-head! buf method target headers #:version [version 'http/1.1])
  (define m (if (string? method) (string->bytes/latin-1 method (char->integer #\?)) method))
  (define t (if (string? target) (string->bytes/utf-8 target) target))
  (unless (and (bytes? m) (token? m)) (raise-argument-error 'http1-write-request-head! "token" method))
  (unless (and (bytes? t) (target? t)) (raise-argument-error 'http1-write-request-head! "request target of visible ASCII" target))
  (byte-buffer-add! buf m)
  (byte-buffer-add-byte! buf 32)
  (byte-buffer-add! buf t)
  (byte-buffer-add-byte! buf 32)
  (byte-buffer-add! buf (version-bytes 'http1-write-request-head! version))
  (byte-buffer-add! buf #"\r\n")
  (http1-write-fields! buf headers))

;; "HTTP/1.1 <status> <registered reason>\r\n" for 100-599, made on first use
(define status-lines (make-vector 600 #f))
(define (status-line status)
  (or (vector-ref status-lines status)
      (let ([b (bytes->immutable-bytes
                (bytes-append #"HTTP/1.1 " (string->bytes/latin-1 (number->string status)) #" "
                              (http-status-reason status) #"\r\n"))])
        (vector-set! status-lines status b)
        b)))

;; reason: bytes or string; #f for the registered phrase of status
(define (http1-write-response-head! buf status headers #:reason [reason #f] #:version [version 'http/1.1])
  (http1-write-status-line! buf status reason version)
  (http1-write-fields! buf headers))

;; the status line alone; a writer that adds its own fields then ends the section with CRLF
(define (http1-write-status-line! buf status [reason #f] [version 'http/1.1])
  (unless (and (exact-integer? status) (<= 100 status 999))
    (raise-argument-error 'http1-write-response-head! "status code in 100-999" status))
  (if (and (not reason) (eq? version 'http/1.1) (< status 600))
      (byte-buffer-add! buf (status-line status))
      (write-status-line! buf status reason version)))

(define (write-status-line! buf status reason version)
  (define r (cond
              [(not reason) (http-status-reason status)]
              [(string? reason) (string->bytes/utf-8 reason)]
              [else reason]))
  (unless (and (bytes? r) (field-value? r))
    (raise-argument-error 'http1-write-response-head! "reason without control characters" reason))
  (byte-buffer-add! buf (version-bytes 'http1-write-response-head! version))
  (byte-buffer-add-byte! buf 32)
  (byte-buffer-add-decimal! buf status)
  (byte-buffer-add-byte! buf 32)
  (byte-buffer-add! buf r)
  (byte-buffer-add! buf #"\r\n"))

;; the field lines of a checked table, without the empty line that ends the section
(define (http1-write-fields-only! buf h)
  (for ([f (in-list (http-headers-fields h))])
    (write-field! buf (http-field-name f) (http-field-value f))))

;; one field line; name and value must already be checked (a token, a value without controls)
(define (http1-write-field! buf name value) (write-field! buf name value))

;; field lines and the empty line that ends the section
(define (http1-write-fields! buf headers)
  (cond
    [(http-headers? headers) (http1-write-fields-only! buf headers)]
    [(list? headers)
     (for ([pr (in-list headers)])
       (unless (pair? pr) (raise-argument-error 'http1-write-fields! "(cons name value)" pr))
       (write-field! buf (check-field-name 'http1-write-fields! (car pr))
                     (check-field-value 'http1-write-fields! (cdr pr))))]
    [else (raise-argument-error 'http1-write-fields! "(or/c http-headers? list?)" headers)])
  (byte-buffer-add! buf #"\r\n"))

(define (write-field! buf name value)
  (byte-buffer-add! buf name)
  (byte-buffer-add! buf #": ")
  (byte-buffer-add! buf value)
  (byte-buffer-add! buf #"\r\n"))

;; one chunk: size in hex, CRLF, data, CRLF; nothing for empty data (a zero size is the last chunk)
(define (http1-write-chunk! buf bs [start 0] [end (bytes-length bs)])
  (when (fx> end start)
    (byte-buffer-add-hex! buf (fx- end start))
    (byte-buffer-add! buf #"\r\n")
    (byte-buffer-add! buf bs start end)
    (byte-buffer-add! buf #"\r\n")))

;; the last chunk, the trailer section and the empty line that ends the message
(define (http1-write-last-chunk! buf [trailers empty-http-headers])
  (byte-buffer-add! buf #"0\r\n")
  (http1-write-fields! buf trailers))

(define (http1-request-head->bytes method target headers #:version [version 'http/1.1])
  (define buf (make-byte-buffer))
  (http1-write-request-head! buf method target headers #:version version)
  (byte-buffer-take! buf))

(define (http1-response-head->bytes status headers #:reason [reason #f] #:version [version 'http/1.1])
  (define buf (make-byte-buffer))
  (http1-write-response-head! buf status headers #:reason reason #:version version)
  (byte-buffer-take! buf))

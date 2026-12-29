#lang racket/base
;; Status codes (RFC 9110 §15) and their reason phrases. A reason phrase is only for people
;; (RFC 9112 §4); the code carries the meaning.

(provide http-status-reason
         http-status-informational?
         http-status-without-content?
         http-status-switches?
         http-status-has-body?)

(define reasons
  #hasheqv((100 . #"Continue") (101 . #"Switching Protocols") (103 . #"Early Hints")
           (200 . #"OK") (201 . #"Created") (202 . #"Accepted") (203 . #"Non-Authoritative Information")
           (204 . #"No Content") (205 . #"Reset Content") (206 . #"Partial Content")
           (300 . #"Multiple Choices") (301 . #"Moved Permanently") (302 . #"Found") (303 . #"See Other")
           (304 . #"Not Modified") (307 . #"Temporary Redirect") (308 . #"Permanent Redirect")
           (400 . #"Bad Request") (401 . #"Unauthorized") (402 . #"Payment Required") (403 . #"Forbidden")
           (404 . #"Not Found") (405 . #"Method Not Allowed") (406 . #"Not Acceptable")
           (407 . #"Proxy Authentication Required") (408 . #"Request Timeout") (409 . #"Conflict")
           (410 . #"Gone") (411 . #"Length Required") (412 . #"Precondition Failed")
           (413 . #"Content Too Large") (414 . #"URI Too Long") (415 . #"Unsupported Media Type")
           (416 . #"Range Not Satisfiable") (417 . #"Expectation Failed") (421 . #"Misdirected Request")
           (422 . #"Unprocessable Content") (426 . #"Upgrade Required") (428 . #"Precondition Required")
           (429 . #"Too Many Requests") (431 . #"Request Header Fields Too Large")
           (500 . #"Internal Server Error") (501 . #"Not Implemented") (502 . #"Bad Gateway")
           (503 . #"Service Unavailable") (504 . #"Gateway Timeout") (505 . #"HTTP Version Not Supported")))

;; the reason phrase of a registered code, #"" for others
(define (http-status-reason code) (hash-ref reasons code #""))

(define (http-status-informational? code) (<= 100 code 199))

;; 1xx, 204 and 304: no content, whatever the request (RFC 9112 §6.3)
(define (http-status-without-content? code) (or (<= 100 code 199) (= code 204) (= code 304)))

;; Whether a response with this status to a request with this method ends HTTP on the connection: 101
;; (RFC 9110 §7.8), and 2xx to CONNECT (§9.3.6)
(define (http-status-switches? method status)
  (or (= status 101) (and (bytes=? method #"CONNECT") (<= 200 status 299))))

;; Whether a response with this status to a request with this method has content (RFC 9110 §6.4.1,
;; RFC 9112 §6.3): not to HEAD, not 1xx, 204 or 304, and not a 2xx to CONNECT.
(define (http-status-has-body? method status)
  (not (or (bytes=? method #"HEAD")
           (http-status-without-content? status)
           (http-status-switches? method status))))

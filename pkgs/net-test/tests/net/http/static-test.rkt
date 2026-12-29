#lang racket/base
;; static/util (content types, entity tags, ranges, the conditional-request plan) and the static
;; component through http-serve over TCP, with Racket's net/http-client as the client: content,
;; HEAD, ranges, 304 without a Content-Length, directories, and paths that try to leave the root.
(require rackunit
         racket/file
         racket/port
         racket/list
         racket/path
         net/http-client
         net/http-server
         net/http/message/util/headers
         net/http/message/util/date
         net/http/static/util/static)

;; ---- util

(test-case "content types by extension"
  (check-equal? (mime-type-for "index.HTML") #"text/html; charset=utf-8")
  (check-equal? (mime-type-for "a/b.tar.gz") #"application/gzip")
  (check-equal? (mime-type-for "noext") #"application/octet-stream")
  (check-equal? (mime-type-for ".hidden") #"application/octet-stream")
  (check-equal? (mime-type-for "x.weird" #:default #"text/plain") #"text/plain")
  (check-equal? (mime-type-for "x.foo" (hash "foo" #"application/foo")) #"application/foo"))

(test-case "entity tag lists"
  (check-equal? (parse-entity-tags #"*") '*)
  (check-equal? (parse-entity-tags #" \"a\" , W/\"b\",\"\"") '((#f . #"\"a\"") (#t . #"\"b\"") (#f . #"\"\"")))
  (check-equal? (parse-entity-tags #"\"a,b\"") '((#f . #"\"a,b\"")))
  (check-false (parse-entity-tags #"a"))
  (check-false (parse-entity-tags #"\"a\" \"b\""))
  (check-false (parse-entity-tags #"")))

(test-case "byte ranges (RFC 9110 §14.1.2)"
  (define (r v [size 100]) (parse-byte-ranges v size))
  (check-equal? (r #"bytes=0-0") '((0 . 1)))
  (check-equal? (r #"bytes=0-99") '((0 . 100)))
  (check-equal? (r #"bytes=0-1000") '((0 . 100)))
  (check-equal? (r #"bytes=99-") '((99 . 100)))
  (check-equal? (r #"bytes=-1") '((99 . 100)))
  (check-equal? (r #"bytes=-1000") '((0 . 100)))
  (check-equal? (r #"bytes=1-2, 5-6") '((1 . 3) (5 . 7)))
  (check-equal? (r #"bytes=200-300, 5-6") '((5 . 7)))
  (check-equal? (r #"bytes=100-") 'unsatisfiable)
  (check-equal? (r #"bytes=-0") 'unsatisfiable)
  (check-equal? (r #"bytes=0-" 0) 'unsatisfiable)
  (check-equal? (r #"bytes=-5" 0) 'unsatisfiable)
  (for ([bad '(#"bytes=" #"bytes=5-1" #"bytes=a-b" #"bytes=1-2-3" #"lines=1-2" #"bytes=--1" #"bytes=1-2,x")])
    (check-false (r bad) (format "~s" bad))))

(define mtime 1700000000)
(define size 1000)
(define etag (static-etag size mtime))
(define (plan method . fields)
  (define p (make-static-plan method (make-http-headers fields) size mtime))
  (list (static-plan-status p) (static-plan-range p)))
(define (date s) (seconds->http-date s))

(test-case "the order of RFC 9110 §13.2.2"
  (check-equal? (plan #"GET") '(200 #f))
  (check-equal? (plan #"POST") '(405 #f))
  ;; If-Match: strong comparison; it hides If-Unmodified-Since
  (check-equal? (plan #"GET" (cons #"If-Match" etag)) '(200 #f))
  (check-equal? (plan #"GET" (cons #"If-Match" (bytes-append #"W/" etag))) '(412 #f))
  (check-equal? (plan #"GET" (cons #"If-Match" #"\"other\"")) '(412 #f))
  (check-equal? (plan #"GET" (cons #"If-Match" #"not a tag")) '(412 #f))
  (check-equal? (plan #"GET" (cons #"If-Match" #"*")) '(200 #f))
  (check-equal? (plan #"GET" (cons #"If-Match" etag) (cons #"If-Unmodified-Since" (date (- mtime 10)))) '(200 #f))
  (check-equal? (plan #"GET" (cons #"If-Unmodified-Since" (date (- mtime 10)))) '(412 #f))
  (check-equal? (plan #"GET" (cons #"If-Unmodified-Since" (date mtime))) '(200 #f))
  ;; If-None-Match: weak comparison; it hides If-Modified-Since
  (check-equal? (plan #"GET" (cons #"If-None-Match" etag)) '(304 #f))
  (check-equal? (plan #"HEAD" (cons #"If-None-Match" (bytes-append #"\"x\", W/" etag))) '(304 #f))
  (check-equal? (plan #"GET" (cons #"If-None-Match" #"*")) '(304 #f))
  (check-equal? (plan #"GET" (cons #"If-None-Match" #"\"other\"") (cons #"If-Modified-Since" (date mtime))) '(200 #f))
  (check-equal? (plan #"GET" (cons #"If-None-Match" #"junk") (cons #"If-Modified-Since" (date mtime))) '(200 #f))
  (check-equal? (plan #"GET" (cons #"If-Modified-Since" (date mtime))) '(304 #f))
  (check-equal? (plan #"GET" (cons #"If-Modified-Since" (date (- mtime 1)))) '(200 #f))
  (check-equal? (plan #"GET" (cons #"If-Modified-Since" #"not a date")) '(200 #f)))

(test-case "Range and If-Range"
  (check-equal? (plan #"GET" (cons #"Range" #"bytes=10-19")) '(206 (10 . 20)))
  (check-equal? (plan #"HEAD" (cons #"Range" #"bytes=10-19")) '(200 #f))
  (check-equal? (plan #"GET" (cons #"Range" #"bytes=5000-")) '(416 #f))
  (check-equal? (plan #"GET" (cons #"Range" #"bytes=0-1,5-6")) '(200 #f))
  (check-equal? (plan #"GET" (cons #"Range" #"bytes=10-19") (cons #"If-Range" etag)) '(206 (10 . 20)))
  (check-equal? (plan #"GET" (cons #"Range" #"bytes=10-19") (cons #"If-Range" (bytes-append #"W/" etag))) '(200 #f))
  (check-equal? (plan #"GET" (cons #"Range" #"bytes=10-19") (cons #"If-Range" #"\"old\"")) '(200 #f))
  (check-equal? (plan #"GET" (cons #"Range" #"bytes=10-19") (cons #"If-Range" (date mtime))) '(206 (10 . 20)))
  (check-equal? (plan #"GET" (cons #"Range" #"bytes=10-19") (cons #"If-Range" (date (- mtime 1)))) '(200 #f))
  ;; a 304 comes before the range
  (check-equal? (plan #"GET" (cons #"Range" #"bytes=10-19") (cons #"If-None-Match" etag)) '(304 #f))
  (define p (make-static-plan #"GET" (make-http-headers (list (cons #"Range" #"bytes=990-"))) size mtime))
  (check-equal? (assoc #"Content-Range" (static-plan-headers p)) '(#"Content-Range" . #"bytes 990-999/1000"))
  (check-equal? (static-plan-length p) 10)
  (define u (make-static-plan #"GET" (make-http-headers (list (cons #"Range" #"bytes=1000-"))) size mtime))
  (check-equal? (assoc #"Content-Range" (static-plan-headers u)) '(#"Content-Range" . #"bytes */1000")))

;; ---- the component over TCP

(define root (make-temporary-directory "net-http-static-~a"))
(define outside (make-temporary-directory "net-http-outside-~a"))
(define content (list->bytes (for/list ([i 300000]) (modulo (* i 7) 256))))
(define (put! path bs) (call-with-output-file path (lambda (o) (void (write-bytes bs o)))))
(put! (build-path root "data.bin") content)
(put! (build-path root "page.html") #"<p>hi</p>")
(put! (build-path root ".secret") #"no")
(make-directory (build-path root "dir"))
(put! (build-path root "dir" "index.html") #"index")
(make-directory (build-path root "empty"))
(put! (build-path outside "x.txt") #"outside")
(make-file-or-directory-link (build-path outside "x.txt") (build-path root "link.txt"))

(define srv (http-serve #:host "127.0.0.1"
                        #:routes (list (route 'GET "/assets/*path" (make-static-handler root #:cache-control #"max-age=60"))
                                       (route 'GET "/linked/*path" (make-static-handler root #:outside-links? #t #:dotfiles? #t)))
                        #:handler (make-static-handler root)))
(define port (http-server-port srv))

;; (list status headers body); headers: hash of lower-case name strings to strings
(define (fetch path #:method [method "GET"] #:headers [headers '()])
  (define-values (status hs in)
    (http-sendrecv "127.0.0.1" path #:port port #:method method #:headers headers))
  (list (string->number (bytes->string/utf-8 (cadr (regexp-match #rx#"^HTTP/1.1 ([0-9]+)" status))))
        (for/hash ([h hs])
          (define m (regexp-match #rx#"^([^:]+): *(.*)$" h))
          (values (string-downcase (bytes->string/utf-8 (cadr m))) (bytes->string/utf-8 (caddr m))))
        (port->bytes in)))

(define (status-of path #:method [method "GET"] #:headers [headers '()])
  (car (fetch path #:method method #:headers headers)))

(test-case "GET and HEAD: content, type, validators, Accept-Ranges, Cache-Control under a route"
  (define r (fetch "/data.bin"))
  (check-equal? (car r) 200)
  (check-equal? (caddr r) content)
  (check-equal? (hash-ref (cadr r) "content-type") "application/octet-stream")
  (check-equal? (hash-ref (cadr r) "content-length") "300000")
  (check-equal? (hash-ref (cadr r) "accept-ranges") "bytes")
  (check-true (regexp-match? #rx"^\"[0-9a-f]+-493e0\"$" (hash-ref (cadr r) "etag")))
  (check-true (hash-has-key? (cadr r) "last-modified"))
  (check-false (hash-has-key? (cadr r) "cache-control"))
  (define h (fetch "/data.bin" #:method "HEAD"))
  (check-equal? (car h) 200)
  (check-equal? (hash-ref (cadr h) "content-length") "300000")
  (check-equal? (caddr h) #"")
  (define a (fetch "/assets/page.html"))
  (check-equal? (caddr a) #"<p>hi</p>")
  (check-equal? (hash-ref (cadr a) "content-type") "text/html; charset=utf-8")
  (check-equal? (hash-ref (cadr a) "cache-control") "max-age=60"))

(test-case "ranges and conditional requests over the wire; 304 has no Content-Length"
  (define r (fetch "/data.bin" #:headers '("Range: bytes=100000-100009")))
  (check-equal? (car r) 206)
  (check-equal? (caddr r) (subbytes content 100000 100010))
  (check-equal? (hash-ref (cadr r) "content-range") "bytes 100000-100009/300000")
  (define tail (fetch "/data.bin" #:headers '("Range: bytes=-5")))
  (check-equal? (caddr tail) (subbytes content 299995))
  (define u (fetch "/data.bin" #:headers '("Range: bytes=300000-")))
  (check-equal? (car u) 416)
  (check-equal? (hash-ref (cadr u) "content-range") "bytes */300000")
  (define etag (hash-ref (cadr (fetch "/data.bin" #:method "HEAD")) "etag"))
  (define nm (fetch "/data.bin" #:headers (list (string-append "If-None-Match: " etag))))
  (check-equal? (car nm) 304)
  (check-false (hash-has-key? (cadr nm) "content-length"))
  (check-equal? (hash-ref (cadr nm) "etag") etag)
  (check-equal? (status-of "/data.bin" #:headers '("If-Match: \"nope\"")) 412)
  (check-equal? (status-of "/data.bin" #:method "POST") 405))

(test-case "directories: redirect to the path with /, then the index; no listing"
  (define r (fetch "/dir?x=1"))
  (check-equal? (car r) 301)
  (check-equal? (hash-ref (cadr r) "location") "/dir/?x=1")
  (check-equal? (caddr (fetch "/dir/")) #"index")
  (check-equal? (caddr (fetch "/assets/dir/")) #"index")
  (check-equal? (hash-ref (cadr (fetch "/assets/dir")) "location") "/assets/dir/")
  (check-equal? (status-of "/empty/") 404)
  (check-equal? (status-of "/missing") 404))

(test-case "paths that try to leave the root, dot files, and links out of it"
  (for ([p '("/../etc/passwd" "/%2e%2e/etc/passwd" "/dir/..%2f..%2fetc/passwd" "/./data.bin" "/dir//index.html"
             "/assets/../data.bin" "/assets/%2E%2E/data.bin" "/data.bin%00" "/.secret" "/assets/.secret" "/%zz")])
    (check-not-equal? (status-of p) 200 p))
  (check-equal? (status-of "/link.txt") 404)
  (check-equal? (caddr (fetch "/linked/link.txt")) #"outside")
  (check-equal? (caddr (fetch "/linked/.secret")) #"no")
  ;; with #:outside-links? and #:dotfiles? the resolved-path and dot-file checks are off, so the
  ;; segment check alone must stop .. (Racket's bytes->path-element would refuse it with a 500)
  (define sibling (path->string (file-name-from-path outside)))
  (check-equal? (status-of (string-append "/linked/../" sibling "/x.txt")) 404)
  (check-equal? (status-of (string-append "/linked/%2e%2e/" sibling "/x.txt")) 404))

(http-server-stop! srv #:grace 1)
(delete-directory/files root)
(delete-directory/files outside)

#lang racket/base
;; Serving files under a directory. The handler takes a request and optional route params:
;;   (route 'GET "/assets/*path" (make-static-handler "public"))   ; the file is params' path
;;   (http-serve #:handler (make-static-handler "public"))         ; the file is the request path
;;
;; A path is a list of decoded segments. A segment that is empty (except a last one, which asks
;; for a directory), "." or "..", that starts with "." (unless #:dotfiles? is true), or that has a
;; NUL or a "/" or on Windows a "\" or ":", gives 404; so does a file that is not under root once symbolic links are resolved, unless
;; #:outside-links? is true. A directory asked for without a final "/" is redirected (301) to the
;; path with one; with it, the first of #:index that exists is served, else 404 (no listings).
;;
;; The answer comes from static-plan (static/util): 200 or 206 with the file's content (an input
;; port the server reads and closes), 304, 405, 412 or 416. A file that changes size between the
;; stat and the read ends the connection (the server's Content-Length check).

(require racket/port
         racket/path
         racket/string
         "../util/static.rkt"
         "../../route/util/route.rkt"
         "../../server/util/message.rkt")

(provide make-static-handler)

(define (make-static-handler root
                             #:param [param 'path]
                             #:index [index '("index.html")]
                             #:mime-types [mime-types default-mime-types]
                             #:cache-control [cache-control #f]
                             #:outside-links? [outside-links? #f]
                             #:dotfiles? [dotfiles? #f])
  (define who 'make-static-handler)
  (unless (directory-exists? root) (raise-argument-error who "an existing directory" root))
  (unless (or (not cache-control) (bytes? cache-control)) (raise-argument-error who "(or/c #f bytes?)" cache-control))
  (define base (simple-form-path root))
  (define real-base (normalize-path base))
  (lambda (req [params #f])
    (define segs (request-segments req params param))
    (define full (and segs (safe-path base segs dotfiles?)))
    (cond
      [(not full) (not-found)]
      [(directory-exists? full)
       (cond
         [(and (pair? segs) (not (equal? (car (reverse segs)) #""))) (redirect req)]
         [(and (null? segs) (not (regexp-match? #rx#"/$" (http-request-path req)))) (redirect req)]
         [else
          (define file (for/or ([i (in-list index)]) (let ([p (build-path full i)]) (and (file-exists? p) p))))
          (if file (serve req file real-base outside-links? mime-types cache-control) (not-found))])]
      [(file-exists? full) (serve req full real-base outside-links? mime-types cache-control)]
      [else (not-found)])))

;; decoded segments (bytes), or #f
(define (request-segments req params param)
  (define v (and params (hash-ref params param #f)))
  (cond
    [v (if (string=? v "") '() (map string->bytes/utf-8 (string-split v "/" #:trim? #f)))]
    [else
     (define segs (http-path-segments (http-request-path req)))
     (and segs (cdr* segs))]))

;; the segments after the leading "/" of the path: "/" is (""), so the directory itself is ()
(define (cdr* segs) (if (equal? segs '(#"")) '() segs))

;; root/segs, or #f when a segment is not allowed (see the file header); a last empty segment is dropped
(define (safe-path base segs dotfiles?)
  (define names (if (and (pair? segs) (equal? (car (reverse segs)) #"")) (reverse (cdr (reverse segs))) segs))
  (and (for/and ([s (in-list names)])
         (and (not (member s '(#"" #"." #"..")))
              (or dotfiles? (not (= (bytes-ref s 0) 46)))
              (not (regexp-match? (if (eq? (system-type) 'windows) #rx#"[\0/\\:]" #rx#"[\0/]") s))))
       (apply build-path base (map bytes->path-element names))))

(define (under? p real-base)
  (define a (explode-path real-base))
  (define b (explode-path p))
  (and (>= (length b) (length a))
       (for/and ([x (in-list a)] [y (in-list b)]) (equal? x y))))

(define (serve req file real-base outside-links? mime-types cache-control)
  (cond
    [(and (not outside-links?) (not (under? (normalize-path file) real-base))) (not-found)]
    [else
     (define size (file-size file))
     (define mtime (file-or-directory-modify-seconds file))
     (define method (http-request-method req))
     (define plan (make-static-plan method (http-request-headers req) size mtime))
     (define status (static-plan-status plan))
     (define headers
       (append (static-plan-headers plan)
               (if (memv status '(200 206))
                   (list (cons #"Content-Type" (mime-type-for (path->string (file-name-from-path file)) mime-types)))
                   '())
               (if (and cache-control (memv status '(200 206 304))) (list (cons #"Cache-Control" cache-control)) '())))
     (cond
       [(not (memv status '(200 206))) (http-response status headers #f)]
       [(bytes=? method #"HEAD") (http-response status headers #f #:length (static-plan-length plan))]
       [else
        (define in (open-input-file file))
        (define r (static-plan-range plan))
        (when r (file-position in (car r)))
        (http-response status headers (make-limited-input-port in (static-plan-length plan) #t)
                       #:length (static-plan-length plan))])]))

(define (redirect req)
  (define q (http-request-query req))
  (http-response 301 (list (cons #"Location" (bytes-append (http-request-path req) #"/" (if q (bytes-append #"?" q) #""))))
                 #f))

(define (not-found)
  (http-response 404 '((#"Content-Type" . #"text/plain; charset=utf-8")) "not found\n"))

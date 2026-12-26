#lang racket/base
;; route/util: patterns, matching priority and backtracking, methods (HEAD to GET, 405 with Allow),
;; rest segments, percent-decoding, and router->handler's answers.
(require rackunit
         racket/port
         racket/bytes
         net/http/wire/util/parser
         net/http/message/util/message
         net/http/message/util/headers
         net/http/server/util/message
         net/http/route/util/route)

(define (h tag) (lambda (req params) (list tag params)))

;; route-handler gives the procedure; calling it with a dummy request gives (tag params)
(define (tag-of r method path)
  (define m (router-match r method path))
  (if (and (pair? m) (eq? (car m) 'match))
      ((route-handler (cadr m)) #f (caddr m))
      m))

(define (request method target)
  (define-values (head n)
    (http1-parse-request-head (string->bytes/utf-8 (format "~a ~a HTTP/1.1\r\nHost: x\r\n\r\n" method target))))
  (http-request 0 head #f #f #f (open-input-bytes #"")))

(test-case "patterns: bad ones are refused"
  (check-exn exn:fail:contract? (lambda () (route 'GET "a/b" (h 1))))
  (check-exn exn:fail:contract? (lambda () (route 'GET "/*a/b" (h 1))))
  (check-exn exn:fail:contract? (lambda () (route 'GET "/:a/:a" (h 1))))
  (check-exn exn:fail:contract? (lambda () (route "GET POST" "/a" (h 1))))
  (check-exn exn:fail:contract? (lambda () (route 'GET "/a" (lambda (req) 1))))
  (check-exn exn:fail:contract? (lambda () (make-router (list 'x)))))

(test-case "literals before params before rests; backtracking out of a dead end"
  (define r (make-router (list (route 'GET "/files/*rest" (h 'rest))
                               (route 'GET "/a/:p/c" (h 'param))
                               (route 'GET "/a/b/x" (h 'literal))
                               (route 'GET "/a/b/c/*more" (h 'deep-rest))
                               (route 'GET "/u/:id" (h 'user))
                               (route 'GET "/u/me" (h 'me)))))
  (check-equal? (tag-of r #"GET" #"/a/b/x") '(literal #hasheq()))
  (check-equal? (tag-of r #"GET" #"/a/b/c") '(param #hasheq((p . "b"))))
  (check-equal? (tag-of r #"GET" #"/a/z/c") '(param #hasheq((p . "z"))))
  (check-equal? (tag-of r #"GET" #"/a/b/c/d/e") '(deep-rest #hasheq((more . "d/e"))))
  (check-equal? (tag-of r #"GET" #"/u/me") '(me #hasheq()))
  (check-equal? (tag-of r #"GET" #"/u/7") '(user #hasheq((id . "7"))))
  (check-equal? (tag-of r #"GET" #"/files") 'not-found)
  (check-equal? (tag-of r #"GET" #"/a/b/c/") '(deep-rest #hasheq((more . ""))))
  (check-equal? (tag-of r #"GET" #"/files/") '(rest #hasheq((rest . ""))))
  (check-equal? (tag-of r #"GET" #"/files/x/y/") '(rest #hasheq((rest . "x/y/"))))
  (check-equal? (tag-of r #"GET" #"/u/7/") 'not-found)
  (check-equal? (tag-of r #"GET" #"/a/b") 'not-found)
  (check-equal? (tag-of r #"GET" #"") 'bad-path)
  (check-equal? (tag-of r #"GET" #"*") 'bad-path))

(test-case "literals: many at one node, prefixes of each other, added in any order"
  (define names '("a" "ab" "b" "abc" "c" "ba" "x" "y" "z"))
  (define r (make-router (append (for/list ([n (in-list names)]) (route 'GET (string-append "/" n) (h (string->symbol n))))
                                 (for/list ([n (in-list names)]) (route 'GET (string-append "/" n "/" n) (h (string->symbol (string-append n "2"))))))))
  (for ([n (in-list names)])
    (check-equal? (tag-of r #"GET" (string->bytes/utf-8 (string-append "/" n))) (list (string->symbol n) #hasheq()))
    (check-equal? (tag-of r #"GET" (string->bytes/utf-8 (string-append "/" n "/" n))) (list (string->symbol (string-append n "2")) #hasheq())))
  (check-equal? (tag-of r #"GET" #"/abcd") 'not-found)
  (check-equal? (tag-of r #"GET" #"/a/b") 'not-found)
  (check-equal? (tag-of r #"GET" #"/A") 'not-found))

(test-case "methods: first route for the method wins, HEAD falls back to GET, 405 lists Allow"
  (define r (make-router (list (route 'GET "/x/me" (h 'get-me))
                               (route 'DELETE "/x/:id" (h 'delete))
                               (route '(PUT "PATCH") "/x/:id" (h 'put-or-patch))
                               (route 'HEAD "/y" (h 'head-y))
                               (route 'GET "/y" (h 'get-y))
                               (route '* "/any" (h 'any))
                               (route 'GET "/dup" (h 'first))
                               (route 'GET "/dup" (h 'second)))))
  (check-equal? (tag-of r #"DELETE" #"/x/me") '(delete #hasheq((id . "me"))))
  (check-equal? (tag-of r #"PATCH" #"/x/1") '(put-or-patch #hasheq((id . "1"))))
  (check-equal? (tag-of r #"HEAD" #"/x/me") '(get-me #hasheq()))
  (check-equal? (tag-of r #"HEAD" #"/y") '(head-y #hasheq()))
  (check-equal? (tag-of r #"BREW" #"/any") '(any #hasheq()))
  (check-equal? (tag-of r #"GET" #"/dup") '(first #hasheq()))
  (check-equal? (router-match r #"POST" #"/x/me") '(method-not-allowed (#"DELETE" #"GET" #"HEAD" #"PATCH" #"PUT")))
  (check-equal? (router-match r #"POST" #"/x/2") '(method-not-allowed (#"DELETE" #"PATCH" #"PUT"))))

(test-case "percent-decoding: literals match decoded text; params are decoded UTF-8; bad escapes are 400"
  (define r (make-router (list (route 'GET "/café/:name" (h 'cafe)) (route 'GET "/a b" (h 'space)))))
  (check-equal? (tag-of r #"GET" #"/caf%C3%A9/J%C3%BCrgen") '(cafe #hasheq((name . "Jürgen"))))
  (check-equal? (tag-of r #"GET" #"/caf%c3%a9/a%2Fb") '(cafe #hasheq((name . "a/b"))))
  (check-equal? (tag-of r #"GET" #"/a%20b") '(space #hasheq()))
  (check-equal? (tag-of r #"GET" #"/caf%C3%A9/%FF") 'bad-path)
  (check-equal? (tag-of r #"GET" #"/caf%C3%A9/%4") 'bad-path)
  (check-equal? (tag-of r #"GET" #"/caf%C3%A9/%zz") 'bad-path)
  (check-equal? (http-path-segments #"/a//b/") '(#"a" #"" #"b" #"")))

(test-case "router->handler: handler result, 404 or the not-found handler, 405 with Allow, 400"
  (define handler
    (router->handler (make-router (list (route 'GET "/hello/:who" (lambda (req params) (http-response 200 '() (hash-ref params 'who))))
                                        (route 'POST "/only-post" (lambda (req params) (http-response 201 '() #"")))))))
  (define (answer method target) (handler (request method target)))
  (check-equal? (http-response-body (answer "GET" "/hello/world?x=1")) #"world")
  (check-equal? (http-response-status (answer "GET" "/nothing")) 404)
  (define r405 (answer "GET" "/only-post"))
  (check-equal? (http-response-status r405) 405)
  (check-equal? (http-headers-ref (http-response-headers r405) #"allow") #"POST")
  (check-equal? (http-response-status (answer "GET" "/hello/%zz")) 400)
  (define custom (router->handler (make-router '()) #:not-found (lambda (req) (http-response 418 '() #""))))
  (check-equal? (http-response-status (custom (request "GET" "/"))) 418))

;; router->handler matches a plain path in the request target itself; router-match, which works on the
;; decoded segments, is the reference
(test-case "router->handler finds what router-match finds"
  (define routes
    (for/list ([m (in-list '(GET GET HEAD POST * GET (PUT PATCH) GET GET GET GET GET GET))]
               [p (in-list '("/" "/a/:x" "/a/:x" "/a/b" "/any/:x/end" "/a/b/*rest" "/a/:x/c" "/a//b" "/:x/:y/:z"
                             "/é/:x" "/a%b" "/files/*rest" "/ab"))])
      (route m p (lambda (req params) (list p params)))))
  (define r (make-router routes))
  (define handler (router->handler r #:not-found (lambda (req) 'not-found)))
  (define targets
    (for*/list ([a (in-list '("" "a" "ab" "any" "files" "b" "%C3%A9" "é" "a%25b" "a%b" "%61"))]
                [b (in-list '("" "/" "/b" "/x" "/7%2F" "/%zz" "//b" "/b/" "/b/c" "/x/c" "/x/end" "/x/end/" "/b/c/%20/d" "/b/c/%" "/~/\u7f"))]
                [q (in-list '("" "?" "?x=/a/%zz?"))])
      (string->bytes/utf-8 (string-append "/" a b q))))
  (for* ([method (in-list '(#"GET" #"HEAD" #"POST" #"PATCH" #"OPTIONS" #"BREW"))]
         [target (in-list (append '(#"*" #"" #"http://h/a/b?q" #"http://h") targets))])
    (define path (car (regexp-match #rx#"^[^?]*" (regexp-replace #rx#"^http://h/?" target #"/"))))
    (define m (router-match r method path))
    (define v (handler (http-request 0 (http-request-head method target 'http/1.1 empty-http-headers) #f #f #f #f)))
    (define what (format "~a ~a" method target))
    (cond
      [(eq? m 'not-found) (check-eq? v 'not-found what)]
      [(eq? m 'bad-path) (check-equal? (http-response-status v) 400 what)]
      [(eq? (car m) 'match) (check-equal? v (list (route-pattern (cadr m)) (caddr m)) what)]
      [else
       (check-equal? (http-response-status v) 405 what)
       (check-equal? (http-headers-ref (http-response-headers v) #"allow") (bytes-join (cadr m) #", ") what)]))
  ;; the target of CONNECT is not a path, and has no query to leave out
  (define connect (router->handler (make-router (list (route 'CONNECT "/:x" (lambda (req params) (hash-ref params 'x)))))))
  (check-equal? (connect (http-request 0 (http-request-head #"CONNECT" #"/a?b" 'http/1.1 empty-http-headers) #f #f #f #f)) "a?b")
  ;; a param is a string of its own
  (define again (router->handler (make-router (list (route 'GET "/:x" (lambda (req params) (hash-ref params 'x)))))))
  (define one (again (request "GET" "/seg")))
  (check-false (immutable? one))
  (string-set! one 0 #\S)
  (check-equal? (again (request "GET" "/seg")) "seg"))

;; the route that answers, by its method and pattern: a wrong choice among routes that all take the request
(test-case "router->handler: priorities and methods"
  (define (finder . specs)
    (define h (router->handler (make-router (for/list ([s specs]) (route (car s) (cadr s) (lambda (req params) (list s params)))))))
    (lambda (method target)
      (define v (h (request method target)))
      (if (http-response? v) (http-response-status v) (append (car v) (for/list ([(k v) (cadr v)]) (list k v))))))
  ;; a param before a rest, also for an empty segment
  (define a (finder '(GET "/*r") '(GET "/:x")))
  (check-equal? (a "GET" "/a") '(GET "/:x" (x "a")))
  (check-equal? (a "GET" "/") '(GET "/:x" (x "")))
  (check-equal? (a "GET" "/a/b") '(GET "/*r" (r "a/b")))
  (check-equal? (a "POST" "/a/b") 405)
  ;; a later route of the same pattern, before a less specific one
  (define b (finder '(POST "/s") '(GET "/s") '(GET "/:x") '(GET "/h") '(HEAD "/:y") '(* "/w") '(PUT "/s/*r") '(GET "/:x/*r")))
  (check-equal? (b "GET" "/s") '(GET "/s"))
  (check-equal? (b "POST" "/s") '(POST "/s"))
  (check-equal? (b "HEAD" "/h") '(HEAD "/:y" (y "h")))   ; not the GET route
  (check-equal? (b "HEAD" "/w") '(* "/w"))
  (check-equal? (b "GET" "/s/1") '(GET "/:x/*r" (r "1") (x "s")))
  (check-equal? (b "PUT" "/s/1/2") '(PUT "/s/*r" (r "1/2"))))

(test-case "router->handler: many branches and a long path"
  ;; 64 nodes at one depth; plain-match gives up when it has scanned a segment too often
  (define k 6)
  (define patterns
    (for/list ([i (in-range (expt 2 k))])
      (string-append (apply string-append (for/list ([j k]) (if (bitwise-bit-set? i j) (format "/:p~a" j) "/a"))) "/end" (number->string i))))
  (define h (router->handler (make-router (for/list ([p patterns]) (route 'GET p (lambda (req params) (list p params)))))))
  (define (path as last) (string-append (apply string-append (for/list ([x as]) (string-append "/" x))) "/" last))
  ;; longer than the parser allows
  (define (long-request method target)
    (http-request 0 (http-request-head (string->bytes/utf-8 method) (string->bytes/utf-8 target) 'http/1.1 empty-http-headers) #f #f #f #f))
  (define (status v) (http-response-status v))
  (for ([len '(1 100 5000)])
    (define x (make-string len #\x))
    (for ([i (in-range (expt 2 k))])
      (define v (h (long-request "GET" (path (for/list ([j k]) (if (bitwise-bit-set? i j) x "a")) (format "end~a" i)))))
      (check-equal? v (list (list-ref patterns i)
                            (for/hasheq ([j k] #:when (bitwise-bit-set? i j)) (values (string->symbol (format "p~a" j)) x)))))
    (check-equal? (status (h (long-request "GET" (path '("a" "a" "a" "a" "a" "a") x)))) 404)
    (check-equal? (status (h (long-request "GET" (path '("a" "a" "a" "a" "a" "a") (string-append x "%zz"))))) 400)
    (check-equal? (status (h (long-request "PUT" (path '("a" "a" "a" "a" "a" "a") "end0")))) 405)))

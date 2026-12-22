#lang racket/base
;; route/util: patterns, matching priority and backtracking, methods (HEAD to GET, 405 with Allow),
;; rest segments, percent-decoding, and router->handler's answers.
(require rackunit
         racket/port
         net/http/wire/util/parser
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

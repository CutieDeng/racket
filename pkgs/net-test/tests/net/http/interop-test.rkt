#lang racket/base
;; net/http against other implementations over loopback: curl (HTTP and HTTPS), Node's http and
;; https clients, Node's WebSocket client (ws and wss, through net/http-server), and ab (keep-alive
;; and not). A tool that is not installed is skipped with a note.
(require rackunit
         racket/port
         racket/system
         racket/string
         racket/runtime-path
         openssl/rkttls
         net/http/transport/component/tcp
         net/http/transport/component/rkttls
         net/http/transport/component/rkttls-engine
         net/http/server/util/config
         net/http/server/util/message
         net/http/server/util/stats
         net/http/server/component/server
         net/http/server/component/clock
         (only-in net/http-server http-serve websocket-upgrade websocket-send! websocket-ping! websocket-receive
                  ws-message? ws-message-data ws-message-type))

(define-runtime-path here ".")
(define (cert f) (build-path here "certs" f))

(define (handler req)
  (define path (http-request-path req))
  (cond
    [(regexp-match? #rx#"^/n/" path) (http-response 200 '((#"Content-Type" . #"text/plain")) path)]
    [(equal? path #"/echo") (http-response 200 '() (port->bytes (http-request-body req)))]
    [(equal? path #"/length") (http-response 200 '() (number->string (bytes-length (port->bytes (http-request-body req)))))]
    [(equal? path #"/stream") (http-response 200 '() (lambda (send) (for ([i 3]) (send (make-bytes 100000 97)))))]
    [else (http-response 200 '() #"hello")]))

(define (with-server listener proc)
  (define srv (make-http-server default-http-server-config #:listener listener #:handler handler
                                #:clock (make-system-http-clock)))
  (http-server-start! srv)
  (dynamic-wind void (lambda () (proc srv (http-server-port srv))) (lambda () (http-server-stop! srv #:grace 1))))

;; the two TLS listeners: openssl/rkttls's port API (three threads per connection) and its engine API
(define (tls-listener kind)
  (define ctx (rkttls-server-context (cert "server.crt") (cert "server.key") #:alpn '("http/1.1")))
  (case kind
    [(ports) (make-rkttls-http-listener ctx #:host "127.0.0.1")]
    [(engine) (make-rkttls-engine-http-listener ctx #:host "127.0.0.1")]))


;; (values exit-code output) of a program run with arguments, stdin from bytes; a program still
;; running after 60 s is killed and gives exit code 'timeout
(define (run prog args #:stdin [stdin #""])
  (define-values (p out in err) (apply subprocess #f #f #f prog args))
  (define (collect port) (let ([b (box #"")]) (values b (thread (lambda () (set-box! b (port->bytes port)))))))
  (define-values (o o-thread) (collect out))
  (define-values (e e-thread) (collect err))
  (thread (lambda () (with-handlers ([exn:fail? void]) (write-bytes stdin in)) (close-output-port in)))
  (define status
    (cond
      [(sync/timeout 60 p) (subprocess-status p)]
      [else (subprocess-kill p #t) 'timeout]))
  (sync/timeout 5 o-thread)
  (sync/timeout 5 e-thread)
  (close-input-port out)
  (close-input-port err)
  (values status (bytes-append (unbox o) (unbox e))))

(define (tool name)
  (or (find-executable-path name)
      (begin (eprintf "interop-test: ~a not found, skipped\n" name) #f)))

(define curl (tool "curl"))
(define node (tool "node"))
(define ab (tool "ab"))

(when curl
  (test-case "curl: GET, POST, chunked upload, Expect: 100-continue, HEAD, keep-alive reuse"
    (with-server
     (make-tcp-http-listener #:host "127.0.0.1")
     (lambda (srv port)
       (define base (format "http://127.0.0.1:~a" port))
       (define-values (rc1 o1) (run curl (list "-sS" "-i" (string-append base "/n/a?x=1"))))
       (check-equal? rc1 0)
       (check-true (regexp-match? #rx#"^HTTP/1.1 200 OK\r\n" o1))
       (check-true (regexp-match? #rx#"\r\n\r\n/n/a$" o1))
       (define big (make-bytes 2000000 98))
       (define-values (rc2 o2) (run curl (list "-sS" "--data-binary" "@-" (string-append base "/length")) #:stdin big))
       (check-equal? o2 #"2000000")
       (define-values (rc3 o3) (run curl (list "-sS" "-H" "Transfer-Encoding: chunked" "--data-binary" "@-" (string-append base "/echo"))
                                    #:stdin #"chunked body"))
       (check-equal? o3 #"chunked body")
       (define-values (rc4 o4) (run curl (list "-sS" "-H" "Expect: 100-continue" "--data-binary" "@-" (string-append base "/length"))
                                    #:stdin #"twelve bytes"))
       (check-equal? o4 #"12")
       (define-values (rc5 o5) (run curl (list "-sS" "-I" (string-append base "/n/h"))))
       (check-true (regexp-match? #rx#"Content-Length: 4\r\n" o5))
       ;; how many connections curl made for each
       (define-values (rc6 o6) (run curl (list "-sS" "-w" " %{num_connects};" (string-append base "/n/1") (string-append base "/n/2"))))
       (check-equal? o6 #"/n/1 1;/n/2 0;"))))

  (for ([kind '(ports engine)])
    (test-case (format "curl: HTTPS through the rkttls ~a listener" kind)
      (with-server
       (tls-listener kind)
       (lambda (srv port)
         (define-values (rc o) (run curl (list "-sS" "--cacert" (path->string (cert "ca.crt"))
                                               (format "https://localhost:~a/n/tls" port))))
         (check-equal? rc 0 (format "~a" o))
         (check-equal? o #"/n/tls"))))))

(when node
  (for ([scheme '("http" "https" "https")]
        [kind '(#f ports engine)])
    (test-case (format "node ~a client~a: keep-alive, POST, chunked upload, streamed response, HEAD" scheme
                       (if kind (format " (rkttls ~a listener)" kind) ""))
      (with-server
       (if kind (tls-listener kind) (make-tcp-http-listener #:host "127.0.0.1"))
       (lambda (srv port)
         (define-values (rc o) (run node (list (path->string (build-path here "interop" "node-client.mjs")) scheme
                                               (number->string port) (path->string (cert "ca.crt")))))
         (check-equal? rc 0 (format "~a" o))
         (check-equal? (string-trim (bytes->string/utf-8 o))
                       "{\"gets\":true,\"sockets\":1,\"post\":true,\"chunked\":true,\"stream\":true,\"head\":true,\"sockets_after\":1}"))))))

(define (ws-echo req)
  (websocket-upgrade req
                     (lambda (ws)
                       (let loop ()
                         (define m (websocket-receive ws))
                         (when (ws-message? m)
                           (when (equal? (ws-message-data m) "ping me") (websocket-ping! ws #"p"))
                           (websocket-send! ws (ws-message-data m) #:type (ws-message-type m))
                           (loop))))
                     #:protocol (lambda (offered) (and (member #"v1.test" offered) #"v1.test"))))

(when node
  (for ([scheme '("ws" "wss")])
    (test-case (format "node WebSocket client over ~a: subprotocol, text, binary, 1 MB, order, ping, Close" scheme)
      (define srv (http-serve #:host "127.0.0.1" #:handler ws-echo
                              #:tls (and (equal? scheme "wss")
                                         (rkttls-server-context (cert "server.crt") (cert "server.key") #:alpn '("http/1.1")))))
      (dynamic-wind
       void
       (lambda ()
         (define-values (rc o)
           (parameterize ([current-environment-variables (environment-variables-copy (current-environment-variables))])
             (putenv "NODE_EXTRA_CA_CERTS" (path->string (cert "ca.crt")))
             (run node (list (path->string (build-path here "interop" "node-ws-client.mjs")) scheme
                             (number->string (http-server-port srv))))))
         (check-equal? rc 0 (format "~a" o))
         (check-equal? (string-trim (bytes->string/utf-8 o))
                       (string-append "{\"protocol\":\"v1.test\",\"text\":true,\"binary\":true,\"big\":true,\"order\":true,"
                                      "\"afterPing\":true,\"close\":{\"code\":4001,\"reason\":\"\",\"clean\":true}}")))
       (lambda () (http-server-stop! srv #:grace 1))))))

(when ab
  (test-case "ab: 2000 keep-alive requests over 10 connections, 500 without keep-alive"
    (with-server
     (make-tcp-http-listener #:host "127.0.0.1")
     (lambda (srv port)
       (define url (format "http://127.0.0.1:~a/" port))
       (define-values (rc1 o1) (run ab (list "-q" "-k" "-n" "2000" "-c" "10" url)))
       (check-equal? rc1 0)
       (check-true (regexp-match? #rx#"Failed requests: +0" o1))
       (define s1 (http-server-stats srv))
       (check-equal? (list (http-stats-requests s1) (http-stats-responses s1)) '(2000 2000))
       ;; 10 connections, and at most a few that ab opened and did not use
       (check-true (<= 10 (http-stats-accepted s1) 20) (format "~a connections" (http-stats-accepted s1)))
       (define-values (rc2 o2) (run ab (list "-q" "-n" "500" "-c" "10" url)))
       (check-equal? rc2 0)
       (check-true (regexp-match? #rx#"Failed requests: +0" o2))
       (define s2 (http-server-stats srv))
       (check-equal? (list (http-stats-requests s2) (http-stats-responses s2)) '(2500 2500))))))

#lang racket/base
;; The WebSocket opening handshake, server side (RFC 6455 §4.2): checking a request head, the
;; Sec-WebSocket-Accept value, and the fields of the 101 response. Also the client's request fields,
;; for tests and a later client.

(require racket/fixnum
         net/base64
         "../../message/util/headers.rkt"
         "../../message/util/message.rkt"
         "../../message/util/syntax.rkt")

(provide (struct-out ws-handshake)
         (struct-out ws-handshake-failure)
         websocket-handshake-check
         websocket-accept-value
         websocket-response-headers
         websocket-request-headers
         websocket-key-valid?)

(define ws-guid #"258EAFA5-E914-47DA-95CA-C5AB0DC85B11")

;; key: the Sec-WebSocket-Key value; protocols: the offered subprotocols (tokens, in order);
;; extensions: the offered extension elements as sent (none is supported, so none is accepted);
;; origin: the Origin value or #f (the application decides whether to accept it, §10.2)
(struct ws-handshake (key protocols extensions origin) #:transparent
  #:sealed)

;; status: the response to send; message: why; headers: fields that the response must carry
(struct ws-handshake-failure (status message headers) #:transparent
  #:sealed)

;; An http-request-head -> ws-handshake or ws-handshake-failure (§4.2.1)
(define (websocket-handshake-check head)
  (define h (http-request-head-headers head))
  (define key (http-headers-ref* h #"sec-websocket-key"))
  (define versions (http-headers-ref* h #"sec-websocket-version"))
  (cond
    [(not (member #"websocket" (http-upgrade-protocols h)))
     (ws-handshake-failure 426 "no Upgrade: websocket" '((#"Upgrade" . #"websocket") (#"Connection" . #"Upgrade")))]
    [(not (bytes=? (http-request-head-method head) #"GET")) (ws-handshake-failure 400 "the method is not GET" '())]
    [(not (eq? (http-request-head-version head) 'http/1.1)) (ws-handshake-failure 400 "the version is not HTTP/1.1" '())]
    [(not (member #"upgrade" (http-connection-tokens h))) (ws-handshake-failure 400 "Connection has no upgrade" '())]
    [(not (equal? versions '(#"13")))
     (ws-handshake-failure 426 "Sec-WebSocket-Version is not 13" '((#"Sec-WebSocket-Version" . #"13")))]
    [(not (and (= (length key) 1) (websocket-key-valid? (car key))))
     (ws-handshake-failure 400 "Sec-WebSocket-Key is not 16 bytes in base64" '())]
    [else
     (ws-handshake (car key)
                   (for*/list ([v (in-list (http-headers-ref* h #"sec-websocket-protocol"))]
                               [e (in-list (http-list-elements v))])
                     e)
                   (for*/list ([v (in-list (http-headers-ref* h #"sec-websocket-extensions"))]
                               [e (in-list (http-list-elements v))])
                     e)
                   (http-headers-ref h #"origin"))]))

;; 16 bytes in base64 are 22 characters and "=="; the last character carries 2 bits, so its low 4
;; bits are 0 (A, Q, g or w)
(define (websocket-key-valid? key)
  (and (fx= (bytes-length key) 24)
       (bytes=? (subbytes key 22) #"==")
       (for/and ([b (in-bytes key 0 22)]) (base64-char? b))
       (memv (bytes-ref key 21) (bytes->list #"AQgw"))
       #t))

(define (base64-char? b)
  (or (fx<= 65 b 90) (fx<= 97 b 122) (fx<= 48 b 57) (fx= b 43) (fx= b 47)))

;; §4.2.2 item 5.4: base64 of the SHA-1 of the key and the GUID
(define (websocket-accept-value key)
  (base64-encode (sha1-bytes (bytes-append key ws-guid)) #""))

;; Fields of the 101 response: Upgrade, Connection, Sec-WebSocket-Accept, and Sec-WebSocket-Protocol
;; when protocol (one of the offered ones) is given; then the caller's extra fields
(define (websocket-response-headers hs #:protocol [protocol #f] #:headers [extra '()])
  (when (and protocol (not (member protocol (ws-handshake-protocols hs))))
    (raise-arguments-error 'websocket-response-headers "the protocol was not offered"
                           "protocol" protocol "offered" (ws-handshake-protocols hs)))
  (append `((#"Upgrade" . #"websocket")
            (#"Connection" . #"Upgrade")
            (#"Sec-WebSocket-Accept" . ,(websocket-accept-value (ws-handshake-key hs))))
          (if protocol `((#"Sec-WebSocket-Protocol" . ,protocol)) '())
          extra))

;; Fields of a client's request (key: 16 random bytes, chosen by the caller)
(define (websocket-request-headers key-bytes #:protocols [protocols '()] #:origin [origin #f])
  (unless (and (bytes? key-bytes) (= 16 (bytes-length key-bytes)))
    (raise-argument-error 'websocket-request-headers "(bytes of length 16)" key-bytes))
  (append `((#"Upgrade" . #"websocket")
            (#"Connection" . #"Upgrade")
            (#"Sec-WebSocket-Key" . ,(base64-encode key-bytes #""))
            (#"Sec-WebSocket-Version" . #"13"))
          (if (null? protocols)
              '()
              `((#"Sec-WebSocket-Protocol"
                 . ,(apply bytes-append (car protocols) (for/list ([p (in-list (cdr protocols))]) (bytes-append #", " p))))))
          (if origin `((#"Origin" . ,origin)) '())))

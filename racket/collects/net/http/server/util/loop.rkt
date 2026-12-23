#lang racket/base
;; The interface between the server and an event loop (README, "H19"): the loop answers the requests
;; that the fast lane can answer whole, for many connections in one thread; the server's connection
;; threads do everything else. A connection belongs to one side at a time and moves with `enter!`
;; and `hand-off!`.

(provide (struct-out loop-conn)
         (struct-out http-loop-host)
         (struct-out http-loop)
         (struct-out http-loop-maker))

;; transport: the http-transport: a plaintext TCP connection, or one with an http-records, which the
;;   server has entered
;; owner: the server's own record of the connection
;; after: how many requests in a row the fast lane must have answered in the connection's thread for
;;   the connection to enter the loop; +inf.0 once a loop could not take it
;; served?: whether it has had a request, after which it is idle for the keep-alive timeout, not the
;;   header timeout
;; deadline: the clock time when it has been idle for too long
(struct loop-conn (transport owner [after #:mutable] [served? #:mutable] [deadline #:mutable])
  #:authentic #:sealed)

;; What a loop gets from the server.
;; config: http-server-config; clock: http-clock; router: fast-router
;; stopped?: -> whether the server is stopping
;; count-requests!: n -> void: n requests received and their responses started
;; count-error!: kind -> void; log!: level message exn-or-#f -> void
;; hand-off!: loop-conn input output end? -> void: a thread takes the connection: it writes output,
;;   the rest of the responses, then closes the connection (end?) or goes on with input, the bytes
;;   read and not used. For a connection with an http-records output is ciphertext and input plaintext
;; release!: loop-conn -> void: closes the connection and ends the server's record of it
(struct http-loop-host (config clock router stopped? count-requests! count-error! log! hand-off! release!)
  #:sealed)

;; A loop that runs.
;; enter!: loop-conn -> whether the loop took it (not when the loop is stopping). The connection is
;;   between two requests, with nothing to send and no input in its port
;; stop!: -> an event ready when the loop has given up all its connections; stopped? is true
(struct http-loop (enter! stop!)
  #:sealed)

;; after: the initial `after` of connections; start: http-loop-host -> http-loop, or #f where there
;; is no poll set. The loop's thread belongs to the custodian current at the call.
(struct http-loop-maker (after start)
  #:sealed)

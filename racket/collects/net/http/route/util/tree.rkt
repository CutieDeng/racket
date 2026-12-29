#lang racket/base
;; What a router is made of (route.rkt makes it, plain-match.rkt and route.rkt search it). Not in the
;; module with unchecked operations: the application gets the accessors of route.

(provide (struct-out node)
         (struct-out route))

;; methods: #f for any, else a list of method bytes; segments: list of (cons 'literal bytes),
;; (cons 'param symbol), (cons 'rest symbol)
(struct route (methods pattern handler segments)
  #:property prop:custom-write
  (lambda (r port mode) (fprintf port "#<route ~a ~a>" (or (route-methods r) "*") (route-pattern r)))
  ;; plain-match.rkt has no checks of these
  #:guard (lambda (methods pattern handler segments name)
            (unless (or (not methods) (and (list? methods) (andmap bytes? methods)))
              (raise-argument-error name "(or/c #f (listof bytes?))" methods))
            (unless (and (list? segments)
                         (for/and ([s (in-list segments)])
                           (and (pair? s)
                                (case (car s) [(literal) (bytes? (cdr s))] [(param rest) (symbol? (cdr s))] [else #f]))))
              (raise-argument-error name "list of (cons 'literal bytes), (cons 'param symbol), (cons 'rest symbol)" segments))
            (values methods pattern handler segments))
  #:sealed)

(struct node ([literals #:mutable] ; list of (cons bytes node): few per node, so bytes=? beats hashing
              [param #:mutable]  ; node or #f
              [ends #:mutable]   ; routes ending here, in order
              [rests #:mutable]) ; routes with a * segment here, in order
  #:authentic #:sealed)

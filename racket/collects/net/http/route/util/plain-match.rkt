#lang racket/base
;; The match of a request whose path is plain, ASCII without "%", in the tree of a router (tree.rkt). Such a
;; path is matched where it is, in the bytes of the request target, without a list of its segments
;; (README, "H24"). plain-match finds the route that first-match of route.rkt finds for the decoded
;; segments, or #f: then the path is not plain, or no route takes it with this method, and route.rkt decides.

(require racket/fixnum
         "tree.rkt")

;; Unchecked operations in this module. Both functions check their arguments; a tree has only nodes and routes
;; that make-router put there, and a route checks its parts (tree.rkt). An index into the target is less than its
;; length where it is read, whatever the bytes are, also when another thread changes them.
(#%declare #:unsafe)

(provide plain-match
         plain-params)

(define (plain-match root target method)
  (and (node? root) (bytes? target) (bytes? method)
       (fx> (bytes-length target) 0)
       (fx= (bytes-ref target 0) 47)
       ;; the target of CONNECT has no path and no query
       (not (same? method 0 (bytes-length method) #"CONNECT"))
       (let* ([n (bytes-length target)]
              [r (walk root target 1 n method (fx+ (fx* 2 n) 64))])
         (and (not (fixnum? r)) r))))

;; The first route below nd that takes the segments of t from s on, n being the length of t; else how much of
;; fuel is left, 0 when the search is over in every branch. A segment is scanned again for each node that is
;; reached with it, so fuel limits the bytes that are scanned: route.rkt, which splits the path once, decides
;; for a long path in a tree with many branches. "%" and bytes past 127 also end the search: a route is found
;; only after all segments were looked at.
(define (walk nd t s n method fuel)
  (define e (segment-end t s n))
  (define left (if e (fx- fuel (fx+ (fx- e s) 1)) 0))
  (cond
    [(fx<= left 0) 0]
    [else
     (define last? (path-end? t e n))
     (define (below next left)
       (cond
         [(not next) left]
         [last? (or (first-taking (node-ends next) method) left)]
         [else (walk next t (fx+ e 1) n method left)]))
     (define l (below (literal-at (node-literals nd) t s e) left))
     (cond
       [(not (fixnum? l)) l]
       [(fx= l 0) 0]
       [else
        (define p (below (node-param nd) l))
        (cond
          [(not (fixnum? p)) p]
          [(or (fx= p 0) (null? (node-rests nd))) p]
          [else
           (define r (first-taking (node-rests nd) method))
           (cond
             [(not r) p]
             [(rest-end t e n) r]
             [else 0])])])]))

(define (path-end? t e n) (or (fx= e n) (fx= (bytes-ref t e) 63)))

;; the index after the segment of t that starts at s: of a "/" or "?", or n; #f when it is not plain
(define (segment-end t s n)
  (let loop ([i s])
    (cond
      [(fx= i n) n]
      [else
       (define b (bytes-ref t i))
       (cond
         [(fx> b 63) (and (fx< b 128) (loop (fx+ i 1)))]
         [(or (fx= b 47) (fx= b 63)) i]
         [(fx= b 37) #f]
         [else (loop (fx+ i 1))])])))

;; the end of the path, from the end e of one of its segments; #f when what is between is not plain
(define (rest-end t e n)
  (let loop ([e e])
    (cond
      [(not e) #f]
      [(path-end? t e n) e]
      [else (loop (segment-end t (fx+ e 1) n))])))

(define (literal-at l t s e)
  (cond
    [(null? l) #f]
    [(same? t s e (car (car l))) (cdr (car l))]
    [else (literal-at (cdr l) t s e)]))

;; [s, e) of t is the bytes of c
(define (same? t s e c)
  (and (fx= (fx- e s) (bytes-length c))
       (let loop ([i s] [j 0])
         (or (fx= i e)
             (and (fx= (bytes-ref t i) (bytes-ref c j))
                  (loop (fx+ i 1) (fx+ j 1)))))))

(define (first-taking routes method)
  (cond
    [(null? routes) #f]
    [(let ([ms (route-methods (car routes))])
       (or (not ms)
           (let loop ([ms ms])
             (and (pair? ms)
                  (or (same? method 0 (bytes-length method) (car ms)) (loop (cdr ms)))))))
     (car routes)]
    [else (first-taking (cdr routes) method)]))

;; The params of rt, which plain-match found for target
(define (plain-params rt target)
  (unless (and (route? rt) (bytes? target)) (raise-arguments-error 'plain-params "not a match" "route" rt "target" target))
  (define n (bytes-length target))
  (let loop ([segs (route-segments rt)] [start 1] [h #hasheq()])
    (cond
      [(null? segs) h]
      [else
       (define seg (car segs))
       (cond
         [(eq? (car seg) 'literal) (loop (cdr segs) (fx+ start (fx+ (bytes-length (cdr seg)) 1)) h)]
         [else
          ;; past the end only when the target has changed since plain-match
          (define s (fxmin start n))
          (define e1 (or (segment-end target s n) n))
          (define e (if (eq? (car seg) 'rest) (or (rest-end target e1 n) n) e1))
          (loop (cdr segs) (fx+ e 1) (hash-set h (cdr seg) (ascii-string target s e)))])])))

(define (ascii-string bs s e)
  (define str (make-string (fx- e s)))
  (let loop ([i s])
    (when (fx< i e)
      (string-set! str (fx- i s) (integer->char (bytes-ref bs i)))
      (loop (fx+ i 1))))
  str)

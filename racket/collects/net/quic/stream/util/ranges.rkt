#lang racket/base
;; Sets of non-negative integers as sorted lists of disjoint, non-adjacent half-open ranges
;; (start . end), start < end. Immutable: every operation returns a new set. Used for byte offsets
;; of stream data (sent, acknowledged, to send again) and for received packet numbers.

(provide empty-ranges
         ranges-empty?
         ranges-add
         ranges-remove
         ranges-contains?
         ranges-covered-from
         ranges-gaps
         ranges-first
         ranges-last
         ranges-count
         ranges-size)

(define empty-ranges '())

(define (ranges-empty? rs) (null? rs))

;; add [s, e), merging with ranges it overlaps or touches
(define (ranges-add rs s e)
  (cond
    [(>= s e) rs]
    [(null? rs) (list (cons s e))]
    [else
     (define r (car rs))
     (cond
       [(< (cdr r) s) (cons r (ranges-add (cdr rs) s e))]        ; r entirely before, not touching
       [(< e (car r)) (cons (cons s e) rs)]                      ; [s, e) entirely before r, not touching
       [else (ranges-add (cdr rs) (min s (car r)) (max e (cdr r)))])]))

;; remove [s, e)
(define (ranges-remove rs s e)
  (cond
    [(or (>= s e) (null? rs)) rs]
    [else
     (define r (car rs))
     (cond
       [(<= (cdr r) s) (cons r (ranges-remove (cdr rs) s e))]
       [(<= e (car r)) rs]
       [else
        (append (if (< (car r) s) (list (cons (car r) s)) '())
                (if (< e (cdr r)) (list (cons e (cdr r))) '())
                (ranges-remove (cdr rs) s e))])]))

(define (ranges-contains? rs n)
  (for/or ([r (in-list rs)]) (and (<= (car r) n) (< n (cdr r)))))

;; the end of the run covered from n: n itself when n is not in the set
(define (ranges-covered-from rs n)
  (or (for/first ([r (in-list rs)] #:when (and (<= (car r) n) (< n (cdr r)))) (cdr r)) n))

;; the parts of [s, e) not in the set, in order
(define (ranges-gaps rs s e)
  (let loop ([rs rs] [pos s] [acc '()])
    (cond
      [(>= pos e) (reverse acc)]
      [(or (null? rs) (>= (car (car rs)) e)) (reverse (cons (cons pos e) acc))]
      [else
       (define r (car rs))
       (cond
         [(<= (cdr r) pos) (loop (cdr rs) pos acc)]
         [(< pos (car r)) (loop (cdr rs) (cdr r) (cons (cons pos (car r)) acc))]
         [else (loop (cdr rs) (cdr r) acc)])])))

(define (ranges-first rs) (and (pair? rs) (car rs)))
(define (ranges-last rs) (and (pair? rs) (let loop ([rs rs]) (if (null? (cdr rs)) (car rs) (loop (cdr rs))))))
;; number of ranges
(define (ranges-count rs) (length rs))
;; number of integers in the set
(define (ranges-size rs) (for/sum ([r (in-list rs)]) (- (cdr r) (car r))))

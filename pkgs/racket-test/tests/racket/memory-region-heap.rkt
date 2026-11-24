#lang racket/base
;; Heap consistency of memory regions across region-local collections.
;; Each case runs in its own process, since a broken heap can abort the
;; process or fail only after enough unrelated allocation; the parent
;; checks the exit status and the case's "ok" line.
;;
;; - g1: an object of a region promoted to the static generation keeps
;;   its region, so its pointers to other objects of the same region
;;   must be remembered like the pointers of kept spaces
;; - g2: an immutable field of a record in `space_impure_record` that
;;   refers to a region object must be updated when a region-local
;;   collection moves that object (Chez record type and, after a dump
;;   with backreferences on, an ordinary struct)
;; - g2-all-pointers: that update must stay within the record when every
;;   field of the record is a pointer, and not rewrite a raw field of the
;;   record after it
;; - g5: writing an immutable field of a record in
;;   `space_pure_typed_object` (where records go when they are copied
;;   with backreferences on), as pvector shells do, must not abort the
;;   next collection, and must keep a pointer into another region for
;;   region-local collections after a minor one
;; - r1: an unrelated minor collection moves where a region reaches its
;;   limit by at most the step that a collection near the limit allows
;;   past it (1/16 of the limit)

(require ffi/unsafe/vm
         racket/port
         racket/sandbox
         (for-syntax racket/base))

(define regions? (custodian-memory-accounting-available? 'region))

;; binds region primitives in the context of its use; only the case
;; submodules use it, since the primitives exist only on CS
(define-syntax (define-region-prims stx)
  (syntax-case stx ()
    [(_)
     (with-syntax ([(make-memory-region-custodian call-with-memory-region
                     collect-region allocation-region space-of gen-of)
                    (for/list ([s (in-list '(make-memory-region-custodian call-with-memory-region
                                             collect-region allocation-region space-of gen-of))])
                      (datum->syntax stx s))])
       #'(begin
           (define make-memory-region-custodian
             (dynamic-require ''#%kernel 'make-memory-region-custodian))
           (define call-with-memory-region
             (dynamic-require ''#%kernel 'call-with-memory-region))
           (define collect-region
             (let ([c (vm-eval '($primitive $collect-region))])
               (lambda (r)
                 ;; a declined request would make a case pass without testing
                 (unless (c r) (error 'collect-region "declined for region ~a" r)))))
           (define allocation-region
             (vm-eval '(foreign-procedure "(cs)allocation_region" () unsigned-32)))
           (define space-of
             (vm-eval '(lambda (x) (($primitive $seginfo-space) (($primitive $maybe-seginfo) x)))))
           (define gen-of (vm-eval '($primitive $generation)))))]))

;; `space-impure-record` in Chez Scheme's "cmacros.ss"
(define space-impure-record 8)

(define (junk!)
  ;; reuse freed segments, so that a stale pointer reads something else
  (for ([i 200]) (make-vector 100000 'junk)))

(define (report name bad)
  (if (zero? bad)
      (printf "ok ~a\n" name)
      (printf "FAIL ~a: ~a bad\n" name bad)))

(module+ g1
  (define-region-prims)
  (define collect-static
    (vm-eval '(lambda () (collect (collect-maximum-generation) 'static 'static))))
  (define c (make-memory-region-custodian))
  (custodian-limit-memory c (* 1024 1024 1024))
  (define r (call-with-memory-region c allocation-region))
  (define n 20000)
  (define holders
    (call-with-memory-region c (lambda () (for/vector ([i n]) (make-vector 1 #f)))))
  (collect-static)
  ;; the static generation is above every collectable one
  (unless (> (gen-of (vector-ref holders 0)) (vm-eval '(collect-maximum-generation)))
    (error 'g1 "holder not static: ~a" (gen-of (vector-ref holders 0))))
  (call-with-memory-region
   c
   (lambda ()
     (for ([h (in-vector holders)] [i (in-naturals)])
       (vector-set! h 0 (make-vector 20 i)))))
  (collect-garbage)
  (collect-garbage)
  (collect-region r)
  (junk!)
  (collect-garbage 'minor)
  (report 'g1
          (for/sum ([h (in-vector holders)] [i (in-naturals)])
            (define v (vector-ref h 0))
            (if (and (vector? v) (eqv? (vector-ref v 0) i)) 0 1))))

(module+ g2-chez-record
  (define-region-prims)
  (define rtd
    (vm-eval '(make-record-type "hr" '((immutable scheme-object x)
                                       (mutable scheme-object y)
                                       (immutable double-float d)))))
  (define make-hr (vm-eval `(record-constructor ',rtd)))
  (define hr-x (vm-eval `(record-accessor ',rtd 0)))
  (define c (make-memory-region-custodian))
  (custodian-limit-memory c (* 1024 1024 1024))
  (define r (call-with-memory-region c allocation-region))
  (define n 20000)
  (define xs (call-with-memory-region c (lambda () (for/vector ([i n]) (vector i)))))
  (define hs (for/list ([i n]) (make-hr (vector-ref xs i) #f 1.5)))
  (collect-garbage)
  (collect-garbage)
  (unless (eqv? (space-of (car hs)) space-impure-record)
    (error 'g2-chez-record "host not in impure-record: ~a" (space-of (car hs))))
  (collect-region r)
  (define stale
    (for/sum ([h (in-list hs)] [i (in-naturals)])
      (if (eq? (hr-x h) (vector-ref xs i)) 0 1)))
  (junk!)
  (collect-garbage)
  (report 'g2-chez-record
          (+ stale
             (for/sum ([h (in-list hs)] [i (in-naturals)])
               (define v (hr-x h))
               (if (and (vector? v) (eqv? (vector-ref v 0) i)) 0 1)))))

(module+ g2-struct
  (define-region-prims)
  (struct hs (x [y #:mutable]))
  (define c (make-memory-region-custodian))
  (custodian-limit-memory c (* 1024 1024 1024))
  (define r (call-with-memory-region c allocation-region))
  (define n 20000)
  (define xs (call-with-memory-region c (lambda () (for/vector ([i n]) (vector i)))))
  (define h-list (for/list ([i n]) (hs (vector-ref xs i) #f)))
  ;; copies with backreferences on, which puts the structs in
  ;; `space_impure_record`; the dump goes to stderr, which the parent drops
  (dump-memory-stats 'box)
  (collect-garbage)
  (unless (eqv? (space-of (car h-list)) space-impure-record)
    (error 'g2-struct "host not in impure-record: ~a" (space-of (car h-list))))
  (collect-region r)
  (define stale
    (for/sum ([h (in-list h-list)] [i (in-naturals)])
      (if (eq? (hs-x h) (vector-ref xs i)) 0 1)))
  (junk!)
  (collect-garbage)
  (report 'g2-struct
          (+ stale
             (for/sum ([h (in-list h-list)] [i (in-naturals)])
               (define v (hs-x h))
               (if (and (vector? v) (eqv? (vector-ref v 0) i)) 0 1)))))

(module+ g2-all-pointers
  (define-region-prims)
  ;; A is a record whose only field is a pointer, so its pointer mask is
  ;; all ones; B, allocated right after each A, has a raw `uptr` field
  ;; that holds the bits of a pointer to region object `t`
  (define setup
    (vm-eval
     '(lambda (n)
        (let* ([A (make-record-type "A" '((mutable scheme-object x)))]
               [B (make-record-type "B" '((mutable scheme-object y) (mutable uptr u)))]
               [mkA (record-constructor A)]
               [mkB (record-constructor B)]
               [setx (record-mutator A 0)]
               [getu (record-accessor B 1)]
               [sety (record-mutator B 0)])
          (let ([v (make-vector (* 2 n))])
            (do ([i 0 (fx+ i 1)]) ((fx= i n))
              (vector-set! v (* 2 i) (mkA #f))
              (vector-set! v (+ 1 (* 2 i)) (mkB #f 0)))
            (vector v
                    ;; copies the bits of `t` into b's raw field
                    (lambda (b t)
                      (sety b 12345)
                      (let ([off (let loop ([o -16])
                                   (if (= (($primitive $object-ref) 'uptr b o) (* 12345 8))
                                       o
                                       (loop (+ o 1))))])
                        (sety b t)
                        (let ([raw (($primitive $object-ref) 'uptr b off)])
                          (sety b #f)
                          (($primitive $object-set!) 'uptr b (+ off 8) raw))))
                    getu
                    setx))))))
  (define c (make-memory-region-custodian))
  (custodian-limit-memory c (* 1024 1024 1024))
  (define r (call-with-memory-region c allocation-region))
  (define t (call-with-memory-region c (lambda () (vector 42))))
  (define n 2000)
  (define s (setup n))
  (define v (vector-ref s 0))
  (define set-raw! (vector-ref s 1))
  (define getu (vector-ref s 2))
  (define setx! (vector-ref s 3))
  (define backreferences (vm-eval 'enable-object-backreferences))
  ;; copying with backreferences on puts both kinds in `space_impure_record`
  (backreferences #t)
  (collect-garbage)
  (backreferences #f)
  (collect-garbage)
  (unless (eqv? (space-of (vector-ref v 0)) space-impure-record)
    (error 'g2-all-pointers "A not in impure-record: ~a" (space-of (vector-ref v 0))))
  (for ([i n]) (set-raw! (vector-ref v (+ 1 (* 2 i))) t))
  (define u0 (getu (vector-ref v 1)))
  ;; dirty the A cards with pointers to new region objects
  (call-with-memory-region
   c
   (lambda () (for ([i n]) (setx! (vector-ref v (* 2 i)) (vector i)))))
  (collect-region r)
  (report 'g2-all-pointers
          (for/sum ([i n]) (if (= (getu (vector-ref v (+ 1 (* 2 i)))) u0) 0 1))))

;; `make-reader-graph` allocates a pvector shell, converts the elements,
;; then writes the shell's immutable fields; converting a large vector
;; in between requests a collection, which (with backreferences on, as
;; during a dump) copies the shell into `space_pure_typed_object`.
;; mode 'host: shells and elements outside regions; 'region: both in a
;; region; 'cross: shells outside, with an element from a region, and
;; only a minor collection before the region-local ones, so that the
;; region-local collection relies on what the minor one recorded
(define (shell-write-case name mode)
  (define-region-prims)
  (define pvector-ref (dynamic-require 'racket/pvector 'pvector-ref))
  (define backreferences (vm-eval 'enable-object-backreferences))
  (define c (make-memory-region-custodian))
  (custodian-limit-memory c (* 1024 1024 1024))
  (define r (call-with-memory-region c allocation-region))
  (define k 4)
  (define elems
    (if (eq? mode 'cross)
        (call-with-memory-region c (lambda () (for/list ([i k]) (make-string 100 (integer->char (+ 65 i))))))
        (for/list ([i k]) i)))
  (collect-garbage)
  (define (cyclic e)
    (define ph (make-placeholder #f))
    (define big (make-vector 2000000 ph))
    (define pvp (make-pvector-placeholder (list 1 ph big e 4 5)))
    (placeholder-set! ph pvp)
    (make-reader-graph pvp))
  (backreferences #t)
  (define gs
    (if (eq? mode 'region)
        (call-with-memory-region c (lambda () (for/list ([e (in-list elems)]) (cyclic e))))
        (for/list ([e (in-list elems)]) (cyclic e))))
  (backreferences #f)
  (collect-garbage 'minor)
  (unless (eq? mode 'cross) (collect-garbage))
  (unless (eq? mode 'host) (collect-region r))
  (junk!)
  (unless (eq? mode 'host) (collect-region r))
  (collect-garbage 'minor)
  (report name
          (for/sum ([g (in-list gs)] [e (in-list elems)])
            (if (and (eq? (pvector-ref g 1) g)
                     (eq? (vector-ref (pvector-ref g 2) 0) g)
                     (eq? (pvector-ref g 3) e))
                0
                1))))

(module+ g5
  (shell-write-case 'g5 'host))

(module+ g5-region
  (shell-write-case 'g5-region 'region))

(module+ g5-cross
  (shell-write-case 'g5-cross 'cross))

(module+ r1
  ;; count kilobyte allocations until a 16 MB region limit stops the
  ;; evaluation; with `force`, do a minor collection at that count
  (define (count-at-limit force)
    (define ev (parameterize ([sandbox-memory-region #t]
                              [sandbox-memory-limit #f]
                              [sandbox-eval-limits (list 120 16)])
                 (make-evaluator 'racket/base)))
    (ev '(define n 0))
    (with-handlers ([exn:fail:resource? void])
      (ev `(let loop ([kept '()])
             (set! n (add1 n))
             (when (eqv? n ,force) (collect-garbage 'minor))
             (loop (cons (make-bytes 1000) kept)))))
    (begin0
      (ev 'n)
      (kill-evaluator ev)))
  (define plain (count-at-limit #f))
  ;; a minor collection a few hundred kilobytes before the limit, which
  ;; is inside the last 1/16 of it
  (define forced (count-at-limit (- plain 200)))
  ;; After a collection that leaves a region less than 1/16 of its limit
  ;; under it, the region is next checked once it grows by 1/16 of the
  ;; limit (`region_trigger_after` in Chez Scheme's "region-calc.h"),
  ;; which spaces out collections of a region whose live data nears its
  ;; limit; so whether such a collection lands just under or just over
  ;; the limit moves the stopping point by up to 1 MB, about 1016 of
  ;; these allocations, plus a segment or two before the collection
  ;; runs. Limiting the step to what the collection freed would remove
  ;; that, but doubled region-local collections in pi2's memory budget
  ;; test (328 to 620).
  (if (< (abs (- plain forced)) 1200)
      (printf "ok r1\n")
      (printf "FAIL r1: ~a without and ~a with a minor collection\n" plain forced)))

(define cases '(g1 g2-chez-record g2-struct g2-all-pointers g5 g5-region g5-cross r1))

(define (run-case name)
  (define-values (p out in err)
    (parameterize ([subprocess-group-enabled #t])
      (subprocess #f #f #f (find-system-path 'exec-file)
                  "-e" (format "(require (submod (file ~s) ~a))"
                               (path->string (variable-reference->module-source
                                              (#%variable-reference)))
                               name))))
  (close-output-port in)
  (define out-box (box ""))
  (define err-reader (thread (lambda () (port->string err))))
  (define out-reader (thread (lambda () (set-box! out-box (port->string out)))))
  (unless (sync/timeout 600 p)
    (subprocess-kill p #t))
  (sync p)
  (thread-wait out-reader)
  (thread-wait err-reader)
  (close-input-port out)
  (close-input-port err)
  (values (subprocess-status p) (unbox out-box)))

(module+ test
  (cond
    [(not regions?)
     (printf "memory-region-heap: skipped, no memory regions on ~a\n" (system-type 'vm))]
    [else
     (define failures
       (for/list ([name (in-list cases)]
                  #:unless
                  (let-values ([(status out) (run-case name)])
                    (define ok? (and (eqv? status 0)
                                     (regexp-match? (format "ok ~a\n" name) out)))
                    (printf "memory-region-heap ~a: status ~a ~a" name status
                            (if (regexp-match? #rx"\n$" out) out (string-append out "\n")))
                    ok?))
         name))
     (unless (null? failures)
       (error 'memory-region-heap "failed: ~a" failures))]))

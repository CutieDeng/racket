#lang racket/base
(require racket/file
         racket/list
         racket/path
         racket/string)

;; Checks the layering of the memory-region code. The layers are
;; stated here in full because the design note this used to cite is not
;; in the tree:
;;  - computation: functions of their arguments only;
;;  - components: keep their own state, reach other components only
;;    through their functions, and do not request collections;
;;  - drivers: the only ones that call drivers are Scheme entry points
;;    and the collector's wrapper.
;; Comments are removed before matching.
;;
;; Usage: racket region-structure-check.rkt [<src-dir>]
;; checks the "racket/src" tree that contains this file, or <src-dir>;
;; exits with status 1 and a list of violations when there are any.

(define src-dir
  (let ([args (current-command-line-arguments)])
    (if (> (vector-length args) 0)
        (path->complete-path (vector-ref args 0))
        (let ([p (variable-reference->module-source (#%variable-reference))])
          (simplify-path (build-path (if (path? p) (path-only p) (current-directory)) 'up))))))
(define c-dir (build-path src-dir "ChezScheme" "c"))
(define thread-dir (build-path src-dir "thread"))
(define rumble-dir (build-path src-dir "cs" "rumble"))

(define (strip-c-comments s)
  (regexp-replace* #rx"//[^\n]*" (regexp-replace* #rx"/[*].*?[*]/" s " ") ""))

(define (strip-scheme-comments s)
  (regexp-replace* #rx";[^\n]*" s ""))

(define violations '())
(define (violation! file rule what)
  (set! violations (cons (format "~a: ~a: ~a" file rule what) violations)))

(define (read-code path strip)
  (cond
    [(file-exists? path) (strip (file->string path))]
    [else
     (violation! path "missing" "the file of a layer")
     ""]))

;; Reports each match of `rx` in the code of `file`
(define (forbid! file rule code rx)
  (for ([m (in-list (regexp-match* rx code))])
    (violation! file rule m)))

(define c-files
  (sort (for/list ([p (in-list (directory-list c-dir))]
                   #:when (regexp-match? #rx"[.][ch]$" (path->string p)))
          (path->string p))
        string<?))

(define (c-code f) (read-code (build-path c-dir f) strip-c-comments))

;; ----------------------------------------
;; Computation: "region-calc.h"

(let ([code (c-code "region-calc.h")])
  (forbid! "region-calc.h" "computation reads or writes global state"
           code #px"\\bS_G\\b|\\bTHREAD_GC\\b|\\bget_thread_context\\b|\\btgc\\b|\\btc\\b")
  (forbid! "region-calc.h" "computation allocates, locks, or does I/O"
           code #px"\\b(malloc|free|printf|fprintf|S_error|S_error_abort)\\s*\\(|mutex")
  (forbid! "region-calc.h" "computation has a static that is not an inline function"
           code #px"\\bstatic\\s+(?!inline\\b)\\w+"))

;; ----------------------------------------
;; Components

(define component-files '("region.c" "remset.c" "parking.c"))

(define driver-functions
  '("S_set_allocation_region" "S_region_limit" "S_region_stats"
    "S_regions_before_collection" "S_regions_after_collection"))

(define driver-call-rx
  (pregexp (string-append "\\b(" (string-join driver-functions "|") ")\\s*\\(")))

(for ([f (in-list component-files)])
  (define code (c-code f))
  (forbid! f "a component requests a collection"
           code #px"\\b(S_fire_collector|S_maybe_fire_collector|queued_fire)\\b")
  (forbid! f "a component calls the driver" code driver-call-rx))

;; Each component's state is touched only by that component; the
;; definitions of the state are in "types.h" and "globals.h"
(define owned
  (list
   (list "region.c" "the region table"
         #px"\\bS_G\\.(regions|region_next|region_free|regions_live|region_seq|regions_released|regions_over|limited_regions|collect_region|region_collect_off|region_collecting|region_transfer|region_capacity)\\b")
   (list "remset.c" "the remembered sets"
         #px"\\bS_G\\.(remsets|remsets_cap|remsets_valid|remsets_gen0|remsets_pending|pending_segments|pending_cards|pending_segments_n|pending_segments_cap)\\b|->(cards|cards_cap|cards_n|objects|objects_n|objects_cap)\\b")
   ;; a new segment's bit is cleared where the segment is initialized
   (list "remset.c" "a segment's pending bit (written)"
         #px"\\bremset_pending\\s*=(?!=)"
         '("segment.c"))
   (list "parking.c" "the parked areas"
         #px"\\b(gc_parked|parked_areas|parked_area_ids|parked_areas_n|parked_areas_cap)\\b|->(by_region|nranges|ranges)\\b")
   (list "parking.c" "a thread's region fields (written)"
         #px"\\b(alloc_region|find_region)\\s*=(?!=)|\\bcursor_region\\[[^]]*\\]\\[[^]]*\\]\\s*=(?!=)")))

(for* ([f (in-list c-files)]
       #:unless (member f '("types.h" "globals.h"))
       [o (in-list owned)])
  (define owner (first o))
  (unless (or (equal? f owner)
              (and (pair? (cdddr o)) (member f (fourth o))))
    (forbid! f (format "touches ~a, which ~a keeps" (second o) owner) (c-code f) (third o))))

;; ----------------------------------------
;; Drivers: only Scheme's entry points ("prim.c") and the collector's
;; wrapper call them

(for ([f (in-list c-files)]
      #:unless (member f '("region-driver.c" "prim.c" "gcwrapper.c" "externs.h")))
  (forbid! f "calls the driver" (c-code f) driver-call-rx))

;; ----------------------------------------
;; Racket side

(define (scheme-code dir f) (read-code (build-path dir f) strip-scheme-comments))

;; computation in the thread layer
(let ([code (scheme-code thread-dir "memory-region-util.rkt")])
  (forbid! "thread/memory-region-util.rkt" "computation has state or calls the host"
           code #px"set!|\\bhost:|\\(require\\b|hash-set!|hash-remove!"))

;; the thread layer's component uses only data, the host, and computation
(let ([code (scheme-code thread-dir "memory-region.rkt")])
  (define reqs (regexp-match* #px"\"([^\"]+[.]rkt)\"" code #:match-select cadr))
  (for ([r (in-list reqs)]
        #:unless (member r '("host.rkt" "custodian-object.rkt" "memory-region-util.rkt")))
    (violation! "thread/memory-region.rkt" "a component requires something other than data, the host, or computation" r)))

;; rumble's component does not drive collections
(let ([code (scheme-code rumble-dir "memory-region.ss")])
  (forbid! "rumble/memory-region.ss" "a component drives collections"
           code #px"\\(collect\\b|\\$collect-region|collect-request|collect/report"))

(cond
  [(null? violations)
   (printf "region-structure-check: ok (~a C files)\n" (length c-files))]
  [else
   (for ([v (in-list (reverse violations))])
     (eprintf "~a\n" v))
   (eprintf "region-structure-check: ~a violations\n" (length violations))
   (exit 1)])

#lang racket/base

;; Picks the manuals the site publishes: the Scribble documents this branch adds
;; or changes, minus the ones another selected document already includes, minus
;; the roots of whole manuals. Prints a .rktd so the workflow and the page
;; generator read the same decision.

(require racket/system
         racket/port
         racket/string
         racket/list
         racket/path
         racket/file
         racket/cmdline)

(provide include-sections
         covered-by-others
         direct-selected-children
         manual-output-name
         selected-scrbl
         loadable?)

(define include-rx #px"include-section\\[\\s*\"([^\"]+)\"")

;; include-sections : path-string -> (listof string)
;; The documents a document includes, as paths relative to the repository.
(define (include-sections file)
  (if (file-exists? file)
      (let ([dir (path-only (string->path file))])
        (for/list ([m (in-list (regexp-match* include-rx (file->string file) #:match-select cadr))])
          (path->string (simplify-path (build-path (or dir (string->path ".")) m) #f))))
      '()))

;; covered-by-others : (listof string) -> (listof string)
;; Those selected documents that another selected document includes, directly or
;; through other documents. A cycle among selected documents would drop every
;; member of it, which would silently shrink the site, so it is an error.
(define (covered-by-others selected)
  (define selected-set (for/hash ([f (in-list selected)]) (values f #t)))
  (define covered (make-hash))   ; document -> the document that includes it
  (for ([f (in-list selected)])
    (let loop ([pending (include-sections f)] [seen (hash)])
      (cond
        [(null? pending) (void)]
        [else
         (define g (car pending))
         (cond
           [(hash-ref seen g #f) (loop (cdr pending) seen)]
           [else
            (when (and (hash-ref selected-set g #f) (not (string=? g f)))
              (hash-set! covered g f))
            (loop (append (include-sections g) (cdr pending)) (hash-set seen g #t))]
           ) ; end inner cond
         ]
        ) ; end outer cond
      ) ; end loop
    ) ; end for
  (for ([(included includer) (in-hash covered)])
    (when (equal? (hash-ref covered includer #f) included)
      (raise-user-error 'manual-set
                        "~a and ~a include each other; neither would be rendered"
                        included includer)))
  (sort (hash-keys covered) string<?)
  ) ; end covered-by-others

;; direct-selected-children : string (listof string) -> (listof string)
;; The selected documents this one includes itself, which is what a document
;; that cannot be rendered leaves behind when it is dropped.
(define (direct-selected-children file selected)
  (for/list ([g (in-list (include-sections file))]
             #:when (and (member g selected) (not (string=? g file))))
    g))

;; manual-output-name : string -> string
;; The directory `raco scribble --htmls` writes a document to.
(define (manual-output-name file)
  (path->string (path-replace-extension (file-name-from-path (string->path file)) #"")))

(define (git-changed-scrbl base)
  ;; A name that resolves here may not resolve in a fresh checkout: a tag
  ;; object is not fetched by a CI checkout, and a branch name moves. Only a
  ;; commit that the history carries is dependable, so say which it is before
  ;; the diff fails with nothing but the name.
  (unless (parameterize ([current-output-port (open-output-nowhere)]
                         [current-error-port (open-output-nowhere)])
            (system* (find-executable-path "git") "rev-parse" "--verify" "--quiet"
                     (string-append base "^{commit}")))
    (raise-user-error 'manual-set
                      "~a is not a commit in this checkout; name the commit itself, since a tag object is not fetched"
                      base))
  (define out
    (with-output-to-string
      (lambda ()
        (unless (system* (find-executable-path "git") "diff" "--name-status" "--no-renames"
                         base "HEAD" "--" "*.scrbl")
          (raise-user-error 'manual-set "git diff against ~a failed" base)))))
  ;; --no-renames keeps this to A, M and D: a rename shows up as one of each,
  ;; so no status needs a second path and none is quietly dropped.
  (for*/list ([line (in-list (string-split out "\n"))]
              [parts (in-value (string-split line "\t"))]
              #:when (and (= 2 (length parts))
                          (member (first parts) '("A" "M"))))
    (cons (string->symbol (string-downcase (first parts))) (second parts))))

;; selected-scrbl : string (listof string) -> (listof (cons (or 'a 'm) string))
;; The Scribble documents this branch adds or changes, minus the manual roots.
(define (selected-scrbl base roots)
  (for/list ([c (in-list (git-changed-scrbl base))]
             #:unless (member (cdr c) roots))
    c))

;; loadable? : path-string string -> boolean
;; Whether a document's `doc` export loads, which scribble needs before it
;; renders anything at all: one that does not would stop the whole run.
(define (loadable? racket-exe file)
  (define ok?
    (parameterize ([current-output-port (open-output-nowhere)]
                   [current-error-port (open-output-nowhere)])
      (system* racket-exe "-e"
               "(void (dynamic-require (string->path (vector-ref (current-command-line-arguments) 0)) 'doc))"
               "--" file)))
  (unless ok? (eprintf "manual-set: cannot load ~a\n" file))
  ok?)

(define (probe-loadable racket-exe files)
  (for/list ([f (in-list files)]
             #:when (let ([ok? (parameterize ([current-output-port (open-output-nowhere)]
                                              [current-error-port (open-output-nowhere)])
                                 (system* racket-exe "-l" "racket/base" "-e"
                                          (format "(dynamic-require ~s 'doc)" f)))])
                      (unless ok? (eprintf "manual-set: cannot load ~a\n" f))
                      ok?))
    f))

(module+ main
  (define base (make-parameter #f))
  (define roots (make-parameter '()))
  (define report (make-parameter #f))
  (define racket-exe (make-parameter #f))
  (command-line
   #:program "manual-set"
   #:once-each
   [("--base") rev "revision this branch started from" (base rev)]
   [("--report") path "where to write the .rktd report" (report path)]
   [("--probe") exe "drop documents this racket cannot load" (racket-exe exe)]
   #:multi
   [("--root") path "a manual root to leave out" (roots (cons path (roots)))])
  (unless (base) (raise-user-error 'manual-set "--base is required"))
  (define changed (git-changed-scrbl (base)))
  (define selected
    (for/list ([c (in-list changed)]
               #:unless (member (cdr c) (roots)))
      (cdr c)))
  (define covered (covered-by-others selected))
  (define kept0 (for/list ([f (in-list selected)] #:unless (member f covered)) f))
  (define kept (if (racket-exe) (probe-loadable (racket-exe) kept0) kept0))
  (define added (for/list ([c (in-list changed)]
                           #:when (and (eq? 'a (car c)) (member (cdr c) kept)))
                  (manual-output-name (cdr c))))
  (define data (list (cons 'base (base))
                     (cons 'changed (length changed))
                     (cons 'covered covered)
                     (cons 'dropped-by-probe (for/list ([f (in-list kept0)] #:unless (member f kept)) f))
                     (cons 'manuals kept)
                     (cons 'new-manuals (sort added string<?))))
  (when (report) (write-to-file data (report) #:exists 'truncate/replace))
  (for ([f (in-list kept)]) (displayln f))
  ) ; end main

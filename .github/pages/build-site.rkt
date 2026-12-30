#lang racket/base

;; Builds the whole site: picks the manuals, renders them with cross references
;; redirected to the upstream manuals, writes the overview page, and checks the
;; result against the gates in site.rktd. Everything it needs comes from that
;; file and from its arguments, so the workflow holds no policy of its own.

(require racket/cmdline
         racket/file
         racket/list
         racket/string
         racket/system
         racket/path
         racket/port
         setup/dirs
         (file "manual-set.rkt"))

(define (conf data key [default 'none])
  (define hit (assq key data))
  (cond
    [hit (cdr hit)]
    [(eq? 'none default) (raise-user-error 'build-site "~a is missing from the configuration" key)]
    [else default]))

(define (directory-bytes dir)
  (for/sum ([f (in-list (find-files file-exists? dir))]) (file-size f)))

(define (html-files dir)
  (find-files (lambda (p) (regexp-match? #rx"[.]html$" (path->string p))) dir))

;; link-shapes : path -> (listof (cons string exact-nonnegative-integer))
;; The most common shapes of link that leave the page: a site with no upstream
;; links has them somewhere, and this says where they went instead.
(define (link-shapes dir [how-many 8])
  (define counts (make-hash))
  (for* ([f (in-list (html-files dir))]
         [href (in-list (regexp-match* #px"href=\"([^\"]*)\"" (file->string f) #:match-select cadr))])
    (define shape
      (cond
        [(regexp-match #px"^([a-z]+://[^/]*/[^/]*)" href) => cadr]
        [(regexp-match #px"^((?:[.][.]/)+[^/]*)" href) => cadr]
        [else #f]))
    (when shape (hash-update! counts shape add1 0)))
  (for/list ([pair (in-list (sort (hash->list counts) > #:key cdr))]
             [_ (in-range how-many)])
    pair))

(define (grep-count dir rx)
  (for/sum ([f (in-list (html-files dir))])
    (length (regexp-match* rx (file->string f)))))

;; undefined-tag-count : path -> exact-nonnegative-integer
;; Scribble lists the tags it could not resolve under one warning line and then
;; one indented line each; those are references that render as plain text.
(define (undefined-tag-count log-file)
  (define lines (if (file-exists? log-file) (file->lines log-file) '()))
  (let loop ([lines lines] [in-list? #f] [n 0])
    (cond
      [(null? lines) n]
      [(regexp-match? #rx"undefined tags:" (car lines)) (loop (cdr lines) #t n)]
      [(and in-list? (regexp-match? #px"^ " (car lines))) (loop (cdr lines) #t (add1 n))]
      [else (loop (cdr lines) #f n)]
      ) ; end cond
    ) ; end loop
  ) ; end undefined-tag-count

(module+ main
  (define config-path (make-parameter ".github/pages/site.rktd"))
  (define out-dir (make-parameter "_site"))
  (define xref-dir (make-parameter #f))
  (define racket-exe (make-parameter #f))
  (define probe? (make-parameter #t))
  (command-line
   #:program "build-site"
   #:once-each
   [("--config") path "site configuration" (config-path path)]
   [("--out") path "directory to write the site into" (out-dir path)]
   [("--xref") path "rendered documentation to take cross references from" (xref-dir path)]
   [("--racket") path "racket to render with" (racket-exe path)]
   [("--no-probe") "keep manuals even when they do not load" (probe? #f)])

  (define (tool name given)
    (or given
        (let ([p (find-executable-path name)]) (and p (path->string p)))
        (raise-user-error 'build-site "no ~a on PATH; pass --~a" name name)))
  (define racket (tool "racket" (racket-exe)))
  (define data (file->value (config-path)))
  (define (non-empty who v)
    (if (and (string? v) (not (string=? "" v)))
        v
        (raise-user-error 'build-site "~a is empty" who)))
  (define xref (non-empty "--xref"
                          (or (xref-dir)
                              (let ([e (getenv "PAGES_XREF_DOC_DIR")]) (and e (not (string=? "" e)) e))
                              (raise-user-error 'build-site "pass --xref with a rendered doc tree"))))
  (unless (directory-exists? xref)
    (raise-user-error 'build-site "no such directory: ~a" xref))

  ;; ----------------------------------------------------- pick the manuals
  (define changed (selected-scrbl (conf data 'base) (conf data 'roots)))
  (define all-paths (map cdr changed))
  (define by-path (for/hash ([c (in-list changed)]) (values (cdr c) c)))
  (define covered (covered-by-others all-paths))
  ;; Start from the documents nothing else includes. A document that does not
  ;; load is dropped, and the documents it was standing in for take its place,
  ;; so a missing package costs one chapter rather than everything under it.
  (define-values (selected dropped)
    (let loop ([queue (for/list ([p (in-list all-paths)] #:unless (member p covered)) p)]
               [seen '()]
               [chosen '()]
               [missed '()])
      (cond
        [(null? queue) (values (reverse chosen) (reverse missed))]
        [(member (car queue) seen) (loop (cdr queue) seen chosen missed)]
        [else
         (define p (car queue))
         (define seen* (cons p seen))
         (cond
           [(or (not (probe?)) (loadable? racket p))
            (loop (cdr queue) seen* (cons (hash-ref by-path p) chosen) missed)]
           [else
            (loop (append (direct-selected-children p all-paths) (cdr queue))
                  seen* chosen (cons p missed))]
           ) ; end inner cond
         ]
        ) ; end outer cond
      ) ; end loop
    ) ; end define-values
  (let ([least (conf data 'min-manuals)])
    (when (< (length selected) least)
      (raise-user-error 'build-site
                        "only ~a manuals to render, need ~a; dropped ~a"
                        (length selected) least
                        (if (null? dropped) "nothing" (string-join dropped ", ")))))
  (define manual-paths (map cdr selected))
  (define output-names (map manual-output-name manual-paths))
  (let ([clash (check-duplicates output-names)])
    (when clash
      (raise-user-error 'build-site
                        "two manuals would be written to ~a: ~a"
                        clash
                        (string-join (for/list ([p (in-list manual-paths)]
                                                #:when (string=? clash (manual-output-name p)))
                                       p)
                                     ", "))))
  (define new-names (for/list ([c (in-list selected)] #:when (eq? 'a (car c)))
                      (manual-output-name (cdr c))))
  (printf "build-site: ~a manuals, ~a new in this branch, ~a dropped as unloadable\n"
          (length manual-paths) (length new-names) (length dropped))

  ;; The cross-reference tree has to be an upstream one. A fork build resolves
  ;; this branch's own identifiers, and --redirect-main then sends them to an
  ;; upstream page that does not exist.
  (for ([n (in-list new-names)])
    (when (directory-exists? (build-path xref n))
      (raise-user-error 'build-site
                        "~a carries a ~a manual, so it is a build of this branch, not an upstream one"
                        xref n)))

  ;; --------------------------------------------------------------- render
  (define docs-dir (build-path (out-dir) "docs"))
  (delete-directory/files (out-dir) #:must-exist? #f)
  (make-directory* docs-dir)

  ;; A reference is rewritten to the upstream site only when it resolves to a
  ;; path under the doc directory this installation names, so the renderer has
  ;; to call the cross-reference tree its own. Everything else in the
  ;; configuration is kept: collections and packages still come from where they
  ;; were. It is written outside the site: the site is published, and this
  ;; names paths on the machine that built it.
  (define config-dir (make-temporary-file "pages-config-~a" 'directory))
  (define base-config
    (let ([f (and (find-config-dir) (build-path (find-config-dir) "config.rktd"))])
      (if (and f (file-exists? f))
          (let ([v (file->value f)]) (if (hash? v) v (hash)))
          (hash))))
  (write-to-file (hash-set base-config 'doc-dir (path->string (path->complete-path xref)))
                 (build-path config-dir "config.rktd")
                 #:exists 'truncate/replace)
  (void (putenv "PLTCONFIGDIR" (path->string (path->complete-path config-dir))))
  ;; And say so, because a configuration that does not take effect costs a
  ;; whole render to find out about.
  (let* ([reported (with-output-to-string
                     (lambda () (system* racket "-e" "(require setup/dirs) (display (find-doc-dir))")))]
         [want (path->string (path->complete-path xref))])
    (unless (equal? (simplify-path (string->path reported) #f)
                    (simplify-path (string->path want) #f))
      (raise-user-error 'build-site
                        "the renderer would look for documentation in ~a, not in ~a, so nothing would be redirected"
                        reported want))
    (printf "build-site: renderer doc directory is ~a\n" reported))
  (define render-log (build-path (out-dir) "render.log"))
  (define xref-report (build-path (out-dir) "xref.rktd"))
  (void (putenv "PAGES_XREF_DOC_DIR" xref))
  (void (putenv "PAGES_XREF_REPORT" (path->string (path->complete-path xref-report))))
  (define xref-module
    (format "(file \"~a\")"
            (path->string (path->complete-path ".github/pages/xref-from-dir.rkt"))))
  (define rendered?
    (call-with-output-file* render-log #:exists 'truncate/replace
      (lambda (log)
        (parameterize ([current-output-port log] [current-error-port log])
          ;; scribble/run directly, not through raco: the raco command table
          ;; is built by a setup pass, and an installation that linked the
          ;; documentation packages without one has no scribble command.
          (apply system* racket
                 "-l-" "scribble/run"
                 "--htmls" "--dest" (path->string docs-dir)
                 "++xref-in" xref-module "load-doc-dir-xref"
                 "--redirect-main" (conf data 'upstream-url)
                 manual-paths)))))
  (unless rendered?
    (eprintf "~a" (file->string render-log))
    (raise-user-error 'build-site "rendering failed; see ~a" render-log))

  ;; The cross references have to have come from somewhere: a tree whose files
  ;; all failed to deserialize renders without an error and without a link.
  (define xref-loaded
    (if (file-exists? xref-report) (cdr (assq 'loaded (file->value xref-report))) 0))
  (define min-docs (conf data 'min-xref-documents))
  (when (< xref-loaded min-docs)
    (raise-user-error 'build-site "~a loaded ~a cross-reference documents, need ~a"
                      xref xref-loaded min-docs))

  ;; ----------------------------------------------------------- front page
  (unless (apply system* racket ".github/pages/main.rkt"
                 "--features" (conf data 'features)
                 "--docs" (path->string docs-dir)
                 "--out" (path->string (build-path (out-dir) "index.html"))
                 "--upstream" (conf data 'upstream-url)
                 "--title" (conf data 'title)
                 (append* (for/list ([n (in-list new-names)]) (list "--new-chapter" n))))
    (raise-user-error 'build-site "writing the overview page failed"))

  ;; ---------------------------------------------------------------- gates
  ;; Measure first and write the report, then judge: a failed gate still
  ;; leaves the numbers behind for whoever has to read them.
  (define links (grep-count docs-dir #rx"href=\"https://docs[.]racket-lang[.]org/"))
  ;; A manual that exists only in this branch has no page upstream, so a
  ;; redirected link to one would be dead wherever it points.
  (define dead
    (if (null? new-names)
        0
        (grep-count docs-dir
                    (pregexp (format "href=\"~a[^\"]*/(~a)([.]html|/)"
                                     (regexp-quote (conf data 'upstream-url))
                                     (string-join (map regexp-quote new-names) "|"))))))
  (define undefined (undefined-tag-count render-log))
  (define bytes (directory-bytes (out-dir)))
  (write-to-file (list (cons 'manuals manual-paths)
                       (cons 'new-manuals new-names)
                       (cons 'covered covered)
                       (cons 'dropped-as-unloadable dropped)
                       (cons 'xref-documents xref-loaded)
                       (cons 'upstream-links links)
                       (cons 'branch-only-links dead)
                       (cons 'undefined-tags undefined)
                       (cons 'link-shapes (link-shapes docs-dir))
                       (cons 'bytes bytes))
                 (build-path (out-dir) "build-report.rktd")
                 #:exists 'truncate/replace)
  (define min-links (conf data 'min-upstream-links))
  (when (< links min-links)
    (raise-user-error 'build-site "only ~a redirected cross references, need ~a" links min-links))
  (unless (zero? dead)
    (raise-user-error 'build-site "~a links point at manuals that exist only in this branch" dead))
  (define max-undefined (conf data 'max-undefined-tags))
  (when (> undefined max-undefined)
    (raise-user-error 'build-site "~a unresolved cross references, over the ~a allowed"
                      undefined max-undefined))
  (define max-bytes (conf data 'max-site-bytes))
  (when (> bytes max-bytes)
    (raise-user-error 'build-site "site is ~a bytes, over the ~a byte limit" bytes max-bytes))
  (printf "build-site: ~a bytes, ~a redirected cross references, ~a unresolved, no branch-only links\n"
          bytes links undefined)
  ) ; end main

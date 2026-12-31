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
         (file "util.rkt")
         (file "manual-set.rkt"))

;; The driver's own pieces, so that a test can run them over a real render.
(provide dir-files
         dangling-references
         manual-style-sheets
         mirror-support-files!)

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

;; dir-files : path regexp -> (listof path)
;; A rendered manual is one flat directory, so this is all of it.
(define (dir-files dir rx)
  (if (directory-exists? dir)
      (for/list ([f (in-list (directory-list dir))]
                 #:when (regexp-match? rx (path->string f)))
        (build-path dir f))
      '()))

;; dangling-references : path -> (listof string)
;; What a manual directory asks for and does not hold.
(define (dangling-references dir)
  (remove-duplicates
   (for*/list ([f (in-list (append (dir-files dir #px"[.]html$") (dir-files dir #px"[.]css$")))]
               [want (in-list (local-references (file->string f)))]
               #:unless (file-exists? (build-path dir want)))
     want)))

;; manual-style-sheets : -> (listof path)
;; The style sheets that the scribble/manual language attaches to a document on
;; its own, in the order manual-defaults.rkt gives them. All but one of the
;; manuals this site renders are written in scribble/doc, which attaches none,
;; and the renderer then falls back to an empty style file without saying so:
;; the pages come out carrying class names that no rule defines.
;; manual-style.css pulls manual-fonts.css in with an import rule rather than a
;; link, so that one is not passed to the renderer; it is copied in afterwards
;; like any other file a page asks for.
(define (manual-style-sheets)
  (for/list ([name (in-list '("manual-style.css" "manual-fonts.css" "manual-racket.css"))])
    (define p (collection-file-path name "scribble" #:fail (lambda (msg) #f)))
    ;; collection-file-path reports a missing collection, not a missing file:
    ;; asked for a file it does not have, it still answers where one would go.
    (unless (and p (file-exists? p))
      (raise-user-error 'build-site
                        "the scribble collection has no ~a, so the manuals would render unstyled"
                        name))
    p))

;; mirror-support-files! : path (listof string) (listof path) -> exact-nonnegative-integer
;; scribble installs a support file once for a whole renderer, not once for
;; each directory it writes: base-render.rkt keeps what it has copied in a hash
;; keyed by the source path, and every manual here goes through one renderer,
;; so a file they share is written beside whichever manual was rendered first
;; and the rest link to a file that is not there. Copying is what is left. A
;; copied style sheet can ask for a file of its own, so this runs until a pass
;; finds nothing; the bound is there because a build should not be able to spin.
(define (mirror-support-files! docs-dir names sheets)
  (define dirs (for/list ([n (in-list names)]) (build-path docs-dir n)))
  (define from-collection
    (for/hash ([s (in-list sheets)]) (values (path->string (file-name-from-path s)) s)))
  (define rendered
    (for*/hash ([d (in-list dirs)]
                [f (in-list (dir-files d #px"[.](?:css|js)$"))])
      (values (path->string (file-name-from-path f)) f)))
  (for/sum ([d (in-list dirs)] #:when (directory-exists? d))
    (let loop ([round 0] [copied 0])
      (define missing (dangling-references d))
      (cond
        [(null? missing) copied]
        [(> round 8)
         (raise-user-error 'build-site
                           "~a still wants ~a after ~a rounds of copying"
                           d (car missing) round)]
        [else
         (for ([want (in-list missing)])
           (define from (or (hash-ref from-collection want #f) (hash-ref rendered want #f)))
           (unless from
             (raise-user-error 'build-site
                               "~a asks for ~a and nothing the render produced has it" d want))
           (copy-file from (build-path d want) #t))
         (loop (add1 round) (+ copied (length missing)))]))))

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
  ;; manual-fonts.css is deliberately not on the command line: upstream pages
  ;; do not link it either, and mirror-support-files! puts it where the import
  ;; rule in manual-style.css looks for it.
  ;; Two things the scribble/manual language also attaches cannot be had this
  ;; way, because the command line reaches no style property: manual-racket.js,
  ;; which gives a heading its link button and a code block its copy button,
  ;; and an initial scale of 0.8, which is the zoom a phone opens the page at.
  ;; Both are behaviour, not layout, so the pages still read as upstream's do.
  (define style-sheets (manual-style-sheets))
  (printf "build-site: manual style sheets from ~a\n"
          (path->string (path-only (car style-sheets))))
  (define style-args
    (list "--style" (path->string (first style-sheets))
          "++style" (path->string (third style-sheets))))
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
                 (append (list "-l-" "scribble/run"
                               "--htmls" "--dest" (path->string docs-dir))
                         style-args
                         (list "++xref-in" xref-module "load-doc-dir-xref"
                               "--redirect-main" (conf data 'upstream-url))
                         manual-paths))))))
  (unless rendered?
    (eprintf "~a" (file->string render-log))
    (raise-user-error 'build-site "rendering failed; see ~a" render-log))

  (define renderer-version
    (string-trim
     (with-output-to-string (lambda () (system* racket "-e" "(display (version))")))))

  (define mirrored (mirror-support-files! docs-dir output-names style-sheets))
  (printf "build-site: ~a support files copied into the manuals the renderer skipped\n"
          mirrored)
  ;; Judged further down, with the other gates, so that a failure still leaves
  ;; the report behind. A page that lost its style sheets renders, links and
  ;; reads as a whole document, so nothing else here would notice.
  (define unstyled
    (for/list ([n (in-list output-names)]
               #:unless (for/and ([s (in-list style-sheets)])
                          (file-exists? (build-path docs-dir n (file-name-from-path s)))))
      n))
  (define dangling
    (for*/list ([n (in-list output-names)]
                [want (in-list (dangling-references (build-path docs-dir n)))])
      (string-append n "/" want)))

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
                       ;; Which racket rendered this, since the workflow
                       ;; accepts any release of the tree's own series and
                       ;; the two versions need not be the same one.  It is
                       ;; the racket at --racket, not the one running this
                       ;; script, so it is asked rather than assumed.
                       (cons 'renderer-version renderer-version)
                       (cons 'package-tag (or (getenv "PACKAGE_TAG") ""))
                       (cons 'style-sheets (map path->string style-sheets))
                       (cons 'mirrored-support-files mirrored)
                       (cons 'unstyled-manuals unstyled)
                       (cons 'dangling-support-references dangling)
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
  (unless (null? unstyled)
    (raise-user-error 'build-site
                      "~a of ~a manuals carry no manual style sheet, among them ~a"
                      (length unstyled) (length output-names) (car unstyled)))
  (unless (null? dangling)
    (raise-user-error 'build-site
                      "~a support files are asked for and not there, among them ~a"
                      (length dangling) (car dangling)))
  (define max-bytes (conf data 'max-site-bytes))
  (when (> bytes max-bytes)
    (raise-user-error 'build-site "site is ~a bytes, over the ~a byte limit" bytes max-bytes))
  (printf "build-site: ~a bytes, ~a redirected cross references, ~a unresolved, no branch-only links, every support file in place\n"
          bytes links undefined)
  ) ; end main

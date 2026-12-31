#lang racket/base

;; Tests for the computation layer, as a table of cases. Writes a .rktd report
;; and exits non-zero when a case fails, so a workflow can gate on it.

(require racket/file
         racket/list
         racket/string
         racket/cmdline
         (file "../util.rkt")
         (file "../component.rkt"))

(define report-path (make-parameter #f))
(define features-path (make-parameter "v9.4-dev-features.md"))

;; Each case is (list name thunk expected); the thunk's value must be `equal?`
;; to expected.
(define (unit-cases)
  (list
   (list 'escape-amp (lambda () (escape-html "a & b")) "a &amp; b")
   (list 'escape-angles (lambda () (escape-html "<p>")) "&lt;p&gt;")
   (list 'escape-order (lambda () (escape-html "&lt;")) "&amp;lt;")
   (list 'inline-plain (lambda () (parse-inline "plain")) '((text . "plain")))
   (list 'inline-code (lambda () (parse-inline "a `b` c"))
         '((text . "a ") (code . "b") (text . " c")))
   (list 'inline-bold (lambda () (parse-inline "**x** y"))
         '((bold . "x") (text . " y")))
   (list 'inline-adjacent (lambda () (parse-inline "`a``b`"))
         '((code . "a") (code . "b")))
   (list 'inline-empty-code (lambda () (parse-inline "``")) '((code . "")))
   (list 'heading-level
         (lambda () (parse-blocks '("### 34. x")))
         '((heading 3 "34. x")))
   (list 'heading-trims
         (lambda () (parse-blocks '("## Title  ")))
         '((heading 2 "Title")))
   (list 'bullets-group
         (lambda () (parse-blocks '("- one" "- two" "" "- three")))
         '((bullets ("one" "two")) (bullets ("three"))))
   (list 'table-shape
         (lambda () (parse-blocks '("| a | b |" "|---|---|" "| 1 | 2 |")))
         '((table ("a" "b") (("1" "2")))))
   (list 'para-kept
         (lambda () (parse-blocks '("just text")))
         '((para "just text")))
   (list 'anchor-numbered (lambda () (heading-anchor "12. thing")) "f12")
   (list 'anchor-stable
         (lambda () (equal? (heading-anchor "same") (heading-anchor "same")))
         #t)
   (list 'html-escapes-code
         (lambda () (blocks->html '((para "x `<a>` y"))))
         "<p>x <code>&lt;a&gt;</code> y</p>\n")
   (list 'html-table
         (lambda () (blocks->html '((table ("h") (("c"))))))
         (string-append "<table>\n<thead><tr><th>h</th></tr></thead>\n"
                        "<tbody>\n<tr><td>c</td></tr>\n</tbody>\n</table>\n"))
   (list 'inline-bold-holds-code
         (lambda () (inline->html "**a `b` c**"))
         "<strong>a <code>b</code> c</strong>")
   (list 'fence-kept-verbatim
         (lambda () (parse-blocks '("```sh" "a <b>" "```")))
         '((code-block "sh" ("a <b>"))))
   (list 'fence-html-escapes
         (lambda () (blocks->html '((code-block "" ("x & <y>")))))
         "<pre><code>x &amp; &lt;y&gt;</code></pre>\n")
   (list 'bullet-continuation
         (lambda () (parse-blocks '("- item starts" "  and continues")))
         '((bullets ("item starts and continues"))))
   (list 'bullet-nested-joined
         (lambda () (parse-blocks '("- top" "  - nested")))
         '((bullets ("top nested"))))
   (list 'table-pipe-in-code
         (lambda () (parse-blocks '("| `a|b` | 2 |" "|---|---|")))
         '((table ("`a|b`" "2") ())))
   (list 'table-two-tables
         (lambda () (length (parse-blocks '("| a |" "|---|" "| 1 |" "" "| b |" "|---|" "| 2 |"))))
         2)
   (list 'anchors-unique-across-levels
         (lambda () (sort (hash-values (anchor-table (parse-blocks '("## 1. a" "### 1. b")))) string<?))
         '("f1" "f1-2"))
   (list 'toc-uses-anchor-table
         (lambda ()
           (define bs (parse-blocks '("## 1. a" "### 1. b")))
           (toc-html bs (anchor-table bs)))
         "<nav class=\"toc\">\n  <a href=\"#f1-2\">1. b</a>\n</nav>\n")
   (list 'toc-renders-inline
         (lambda ()
           (define bs (parse-blocks '("### 7. x (`y`)")))
           (toc-html bs (anchor-table bs)))
         "<nav class=\"toc\">\n  <a href=\"#f7\">7. x (<code>y</code>)</a>\n</nav>\n")
   (list 'manual-list-markup
         (lambda () (manual-list-html '(("docs/ssh/index.html" "SSH & co" "new"))))
         (string-append "<ul class=\"manuals\">\n"
                        "  <li><span class=\"name\"><a href=\"docs/ssh/index.html\">SSH &amp; co</a></span>"
                        "<span class=\"kind\">new</span></li>\n</ul>\n"))
   (list 'bullets-markup
         (lambda () (blocks->html '((bullets ("a" "b")))))
         "<ul>\n  <li>a</li>\n  <li>b</li>\n</ul>\n")
   (list 'manual-list-empty (lambda () (manual-list-html '())) "")
   (list 'toc-empty (lambda () (toc-html '((para "no headings")) (hash))) "")
   ;; What a rendered manual asks for from its own directory. The renderer
   ;; writes a shared support file beside one manual only, so the build copies
   ;; the rest in and then checks that nothing is still asked for in vain.
   (list 'ref-link
         (lambda () (local-references "<link rel=\"stylesheet\" href=\"manual-style.css\" title=\"default\"/>"))
         '("manual-style.css"))
   (list 'ref-script
         (lambda () (local-references "<script type=\"text/javascript\" src=\"scribble-common.js\"></script>"))
         '("scribble-common.js"))
   (list 'ref-import
         (lambda () (local-references "@import url(\"manual-fonts.css\");"))
         '("manual-fonts.css"))
   (list 'ref-order
         (lambda () (local-references "href=\"a.css\" src=\"b.js\" @import url(\"c.css\")"))
         '("a.css" "b.js" "c.css"))
   (list 'ref-dedup
         (lambda () (local-references "href=\"a.css\" href=\"a.css\""))
         '("a.css"))
   ;; A link that leaves the directory is not a support file.
   (list 'ref-not-upstream
         (lambda () (local-references "href=\"https://docs.racket-lang.org/reference/x.css\""))
         '())
   (list 'ref-not-parent
         (lambda () (local-references "href=\"../manual-style.css\""))
         '())
   (list 'ref-not-page
         (lambda () (local-references "href=\"ssh-client.html\""))
         '())
   (list 'ref-not-fragment
         (lambda () (local-references "href=\"a.css?v=2\" href=\"b.css#x\""))
         '())
   ) ; end unit-cases
  ) ; end define

;; Checks that run against the real feature list in the repository.
(define (document-cases lines)
  (define blocks (parse-blocks lines))
  (define entries (filter (lambda (b) (and (eq? 'heading (car b)) (= 3 (cadr b)))) blocks))
  (define tables (filter (lambda (b) (eq? 'table (car b))) blocks))
  (define anchors (map (lambda (b) (heading-anchor (caddr b))) entries))
  (list
   (list 'doc-has-an-entry-table
         (lambda () (and (pair? tables) (pair? (cadr (car tables)))))
         #t)
   (list 'doc-entries-match-table
         (lambda () (= (length entries) (length (caddr (car tables)))))
         #t)
   (list 'doc-anchors-unique
         (lambda () (= (length anchors) (length (remove-duplicates anchors))))
         #t)
   (list 'doc-table-numbered-in-order
         (lambda () (for/and ([row (in-list (caddr (car tables)))]
                              [i (in-naturals 1)])
                      (equal? (car row) (number->string i))))
         #t)
   (list 'doc-toc-has-every-entry
         (lambda () (= (length entries)
                       (length (regexp-match* #rx"<a href=\"#" (toc-html blocks (anchor-table blocks))))))
         #t)
   (list 'doc-toc-anchors-match-body
         (lambda ()
           (define anchors (anchor-table blocks))
           (define body (blocks->html blocks anchors))
           (for/and ([id (in-list (regexp-match* #px"href=\"#([^\"]+)\"" (toc-html blocks anchors) #:match-select cadr))])
             (regexp-match? (pregexp (format "id=\"~a\"" (regexp-quote id))) body)))
         #t)
   (list 'doc-no-raw-markup-in-toc
         (lambda () (regexp-match? #rx"`" (toc-html blocks (anchor-table blocks))))
         #f)
   (list 'doc-page-renders
         (lambda ()
           (> (string-length (page-html "t" blocks '() "u" #:rendered-by "9.9.9")) 10000))
         #t)
   ;; The title names the branch's version and the manuals are rendered by a
   ;; release package of the series, which is not always the same version, so
   ;; the page says which one it was.  The argument carries no default: a page
   ;; that does not say would otherwise be one keyword away.
   (list 'doc-footer-names-the-renderer
         (lambda ()
           (regexp-match? #rx"手册由 Racket <code>9[.]9[.]9</code> 的发行包渲染。"
                          (page-html "t" blocks (list (list "ssh" "ssh" "net/ssh")) "u"
                                     #:rendered-by "9.9.9")))
         #t)
   (list 'doc-footer-claims-no-manual-when-there-is-none
         (lambda ()
           (regexp-match? #rx"发行包渲染" (page-html "t" blocks '() "u" #:rendered-by "9.9.9")))
         #f)
   ) ; end list
  ) ; end define

(module+ main
  (command-line
   #:once-each
   [("--features") path "feature list to check" (features-path path)]
   [("--report") path "where to write the .rktd report" (report-path path)])
  (unless (file-exists? (features-path))
    (raise-user-error 'util-test
                      "no feature list at ~a, so the document checks cannot run"
                      (features-path)))
  (define lines (file->lines (features-path)))
  (define cases (append (unit-cases) (document-cases lines)))
  (define results
    (for/list ([c (in-list cases)])
      (define name (first c))
      (define expected (third c))
      (define-values (status detail)
        (with-handlers ([exn:fail? (lambda (e) (values 'error (exn-message e)))])
          (define got ((second c)))
          (if (equal? got expected)
              (values 'pass "")
              (values 'fail (format "got ~s, expected ~s" got expected)))))
      (list name status detail)))
  (define failures (filter (lambda (r) (not (eq? 'pass (second r)))) results))
  (when (report-path)
    (write-to-file
     (list (cons 'cases (length results))
           (cons 'failures (length failures))
           (cons 'results results))
     (report-path)
     #:exists 'truncate/replace))
  (for ([r (in-list failures)])
    (eprintf "~a: ~a ~a\n" (first r) (second r) (third r)))
  (printf "~a cases, ~a failures\n" (length results) (length failures))
  (when (pair? failures) (exit 1))
  ) ; end main

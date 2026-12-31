#lang racket/base

;; Driver for the feature-overview page: reads the feature list and the rendered
;; manuals, writes index.html. Every decision it makes comes from an argument;
;; the layout and the text transformations live in component.rkt and util.rkt.

(require racket/cmdline
         racket/file
         racket/list
         racket/string
         racket/path
         (file "util.rkt")
         (file "component.rkt"))

(define features-path (make-parameter "v9.4-dev-features.md"))
(define docs-dir (make-parameter #f))
(define out-path (make-parameter "index.html"))
(define upstream-url (make-parameter "https://docs.racket-lang.org/"))
(define new-chapters (make-parameter '()))
(define page-title (make-parameter "Racket 9.4.2 自研特性"))

;; unescape-html : string -> string
;; Undoes what the renderer escaped, so that a title is escaped exactly once
;; when the page puts it back in.
(define (unescape-html s)
  (regexp-replaces s '((#rx"&lt;" "<")
                       (#rx"&gt;" ">")
                       (#rx"&quot;" "\"")
                       (#rx"&#39;" "'")
                       (#rx"&amp;" "\\&"))))

;; manual-title : path string -> string
;; The <title> of a rendered manual, or its directory name when it has none.
(define (manual-title index-file fallback)
  (define text (file->string index-file))
  (define m (regexp-match #px"(?i:<title>)(.*?)(?i:</title>)" text))
  (if m
      (let* ([raw (cadr m)]
             [without-tags (regexp-replace* #px"<[^>]*>" raw "")]
             [collapsed (string-trim (regexp-replace* #px"\\s+" without-tags " "))])
        (if (string=? "" collapsed) fallback (unescape-html collapsed)))
      fallback))

;; collect-manuals : path (listof string) -> (listof (list string string string))
(define (collect-manuals dir new-names)
  (sort
   (for/list ([sub (in-list (directory-list dir))]
              #:when (directory-exists? (build-path dir sub))
              #:when (file-exists? (build-path dir sub "index.html")))
     (define name (path->string sub))
     (list (string-append "docs/" name "/index.html")
           (manual-title (build-path dir sub "index.html") name)
           (if (member name new-names)
               "本分支新增"
               "上游章节，含本分支改动")))
   string<?
   #:key second))

(module+ main
  (command-line
   #:program "pages"
   #:once-each
   [("--features") path "Markdown feature list to render" (features-path path)]
   [("--docs") path "directory of rendered manuals" (docs-dir path)]
   [("--out") path "HTML file to write" (out-path path)]
   [("--upstream") url "where redirected cross references point" (upstream-url url)]
   [("--title") text "page title" (page-title text)]
   #:multi
   [("--new-chapter") name "a manual directory that this branch adds" (new-chapters (cons name (new-chapters)))])
  (define blocks (parse-blocks (file->lines (features-path))))
  (when (null? blocks)
    (raise-user-error 'pages "no content in ~a" (features-path)))
  (define manuals
    (if (and (docs-dir) (directory-exists? (docs-dir)))
        (collect-manuals (string->path (docs-dir)) (new-chapters))
        '()))
  (define html (page-html (page-title) blocks manuals (upstream-url)
                          #:rendered-by (version)))
  (make-parent-directory* (string->path (out-path)))
  (call-with-output-file* (out-path) #:exists 'truncate/replace
    (lambda (o) (display html o)))
  (printf "wrote ~a: ~a blocks, ~a manuals, ~a bytes\n"
          (out-path) (length blocks) (length manuals) (string-length html))
  ) ; end main

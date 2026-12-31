#lang racket/base

;; Tests for the support-file mirror in the driver. scribble installs a file
;; that several documents share into whichever directory it rendered first, so
;; the build copies the rest in; these cases build a small tree, run the copy
;; over it, and read the result back. Same shape as util-test.rkt: a table of
;; cases, a .rktd report, and a non-zero exit when one fails.

(require racket/file
         racket/list
         racket/path
         racket/cmdline
         (file "../build-site.rkt"))

(define report-path (make-parameter #f))

;; with-tree : (listof (list string string string)) (path (listof string) -> any) -> any
;; Builds one directory per manual out of (manual file content) triples, runs
;; the body on it, and takes the tree away again.
(define (with-tree spec body)
  (define root (make-temporary-file "mirror-test-~a" 'directory))
  (dynamic-wind
   void
   (lambda ()
     (define names (remove-duplicates (map first spec)))
     (for ([n (in-list names)]) (make-directory (build-path root n)))
     (for ([f (in-list spec)])
       (call-with-output-file* (build-path root (first f) (second f))
         #:exists 'truncate/replace
         (lambda (o) (display (third f) o))))
     (body root names))
   (lambda () (delete-directory/files root #:must-exist? #f))))

;; names-in : path string -> (listof string)
(define (names-in root n)
  (sort (for/list ([f (in-list (dir-files (build-path root n) #px"[.](?:css|js)$"))])
          (path->string (file-name-from-path f)))
        string<?))

(define LINKS
  (string-append "<link rel=\"stylesheet\" href=\"s.css\"/>"
                 "<script src=\"j.js\"></script>"))

(define (cases)
  (list
   ;; The renderer gave a the files and b only the page that asks for them.
   (list 'copies-what-the-page-asks-for
         (lambda ()
           (with-tree (list (list "a" "index.html" LINKS)
                            (list "a" "s.css" "body { }")
                            (list "a" "j.js" "void 0;")
                            (list "b" "index.html" LINKS))
                      (lambda (root names)
                        (mirror-support-files! root names '())
                        (names-in root "b"))))
         '("j.js" "s.css"))
   ;; A copied style sheet brings its own import along, which takes a second
   ;; pass: this is how manual-fonts.css reaches a manual.
   (list 'follows-an-import-rule
         (lambda ()
           (with-tree (list (list "a" "index.html" "<link href=\"s.css\"/>")
                            (list "a" "s.css" "@import url(\"f.css\");")
                            (list "a" "f.css" "@font-face { }")
                            (list "b" "index.html" "<link href=\"s.css\"/>"))
                      (lambda (root names)
                        (mirror-support-files! root names '())
                        (names-in root "b"))))
         '("f.css" "s.css"))
   (list 'counts-what-it-copied
         (lambda ()
           (with-tree (list (list "a" "index.html" LINKS)
                            (list "a" "s.css" "body { }")
                            (list "a" "j.js" "void 0;")
                            (list "b" "index.html" LINKS)
                            (list "c" "index.html" LINKS))
                      (lambda (root names) (mirror-support-files! root names '()))))
         4)
   ;; Nothing is asked for twice, and the directory that had the files keeps
   ;; exactly what it had.
   (list 'leaves-the-first-directory-alone
         (lambda ()
           (with-tree (list (list "a" "index.html" LINKS)
                            (list "a" "s.css" "body { }")
                            (list "a" "j.js" "void 0;")
                            (list "b" "index.html" LINKS))
                      (lambda (root names)
                        (mirror-support-files! root names '())
                        (names-in root "a"))))
         '("j.js" "s.css"))
   ;; A reference that leaves the directory is not a support file.
   (list 'ignores-references-that-leave
         (lambda ()
           (with-tree (list (list "a" "index.html"
                                  (string-append "<link href=\"../up.css\"/>"
                                                 "<link href=\"https://example.org/x.css\"/>"
                                                 "<a href=\"other.html\">p</a>")))
                      (lambda (root names)
                        (list (mirror-support-files! root names '())
                              (dangling-references (build-path root "a"))))))
         '(0 ()))
   ;; A file nothing produced is a build failure, not a silent gap.
   (list 'refuses-what-nothing-has
         (lambda ()
           (with-tree (list (list "a" "index.html" "<link href=\"gone.css\"/>"))
                      (lambda (root names)
                        (with-handlers ([exn:fail? (lambda (e) 'refused)])
                          (mirror-support-files! root names '())
                          'copied))))
         'refused)
   ;; A sheet passed in by the caller wins over the render, so a file no
   ;; manual carries can still be delivered.
   (list 'takes-a-sheet-from-the-caller
         (lambda ()
           (define sheet (make-temporary-file "mirror-sheet-~a.css"))
           (call-with-output-file* sheet #:exists 'truncate/replace
             (lambda (o) (display "body { }" o)))
           (define wanted (path->string (file-name-from-path sheet)))
           (begin0
             (with-tree (list (list "a" "index.html"
                                    (format "<link href=\"~a\"/>" wanted)))
                        (lambda (root names)
                          (mirror-support-files! root names (list sheet))
                          (equal? (names-in root "a") (list wanted))))
             (delete-file sheet)))
         #t)
   ;; The three sheets exist and are the ones manual-defaults.rkt names.
   (list 'names-the-three-manual-sheets
         (lambda () (for/list ([p (in-list (manual-style-sheets))])
                      (path->string (file-name-from-path p))))
         '("manual-style.css" "manual-fonts.css" "manual-racket.css"))
   (list 'the-three-sheets-are-there
         (lambda () (for/and ([p (in-list (manual-style-sheets))]) (file-exists? p)))
         #t)
   ) ; end list
  ) ; end cases

(module+ main
  (command-line
   #:once-each
   [("--report") path "where to write the .rktd report" (report-path path)])
  (define all (cases))
  (define results
    (for/list ([c (in-list all)])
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

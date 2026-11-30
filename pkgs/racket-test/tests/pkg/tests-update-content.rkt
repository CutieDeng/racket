#lang racket/base
;; `raco pkg update` with a local source (directory or archive) skips
;; the update when the content is the same as what is installed. That
;; applies only when the package stays with its recorded source:
;;
;;  * a linked package given as `--copy <dir>` is converted to a copy
;;    (this used to fail with a `find-relative-path` contract error
;;    when the link target is outside the scope directory, and used to
;;    be skipped otherwise);
;;  * a package from a catalog given as a local archive with the same
;;    content gets the archive as its recorded source;
;;  * a rebuilt archive at the recorded path with the same content is
;;    skipped (and the recorded checksum stays);
;;  * a rebuilt archive at the recorded path with new content is
;;    installed.
;;
;; Unlike the other tests in this directory, this one does not use
;; "util.rkt" (which needs a web server): it runs offline in its own
;; scope directory and with its own addon directory, and it is run
;; directly by `raco test`.

(require racket/file
         racket/port
         compiler/find-exe)

(define racket (find-exe))

(define failures 0)
(define (check name ok? fmt . args)
  (cond
    [ok? (printf "~a: ok\n" name)]
    [else
     (set! failures (add1 failures))
     (printf "~a: FAILED, ~a\n" name (apply format fmt args))]))

(define (write-file! p s)
  (call-with-output-file p #:exists 'truncate (lambda (o) (write-string s o))))

(define (test-all)
  (define work (make-temporary-directory "pkg-update-content-~a"))
  (define scope (build-path work "scope"))
  (define src (build-path work "src"))
  (define zips (build-path work "zips"))
  (define catalog (build-path work "cat"))
  (define addon (build-path work "addon"))
  (for ([d (list scope src zips (build-path catalog "pkg") addon
                 (build-path src "pkga") (build-path scope "in" "pkgb"))])
    (make-directory* d))

  ;; -> (values status stdout+stderr)
  (define (raco-pkg . args)
    (define-values (p out in err)
      (parameterize ([current-environment-variables
                      (environment-variables-copy (current-environment-variables))])
        (putenv "PLTADDONDIR" (path->string addon))
        (apply subprocess #f #f 'stdout racket "-l-" "raco" "pkg"
               (for/list ([a (in-list args)])
                 (if (path? a) (path->string a) a)))))
    (close-output-port in)
    (define out-box (box ""))
    (define reader (thread (lambda () (set-box! out-box (port->string out)))))
    (unless (sync/timeout 300 p) (subprocess-kill p #t))
    (sync p)
    (thread-wait reader)
    (close-input-port out)
    (values (subprocess-status p) (unbox out-box)))
  ;; Every command names the local catalog, so that no state of the
  ;; package database makes a command consult a catalog on the network
  (define (scoped command . args)
    (apply raco-pkg command "--scope-dir" scope "--no-setup"
           (append (if (member command '("install" "update"))
                       (list "--catalog" (string-append "file://" (path->string catalog)))
                       '())
                   args)))
  ;; -> the recorded `orig-pkg` and checksum of a package
  (define (record name)
    (define db (call-with-input-file (build-path scope "pkgs.rktd") read))
    (define v (hash-ref db name #f))
    (and v
         (let ([l (vector->list (struct->vector v))])
           ;; #(struct:sc-pkg-info orig-pkg checksum auto? collect) or
           ;; #(struct:pkg-info orig-pkg checksum auto?)
           (cons (cadr l) (caddr l)))))

  (define (write-pkga! v)
    (write-file! (build-path src "pkga" "info.rkt")
                 "#lang info\n(define collection \"pkga\")\n(define deps '())\n")
    (write-file! (build-path src "pkga" "main.rkt")
                 (format "#lang racket/base\n(provide v)\n(define v ~a)\n" v)))
  (define (installed-pkga-main)
    ;; a scope directory holds its packages directly
    (define p (build-path scope "pkga" "main.rkt"))
    (and (file-exists? p) (file->string p)))
  (define (create-zip!)
    (define-values (status out) (raco-pkg "create" "--format" "zip" "--dest" zips (build-path src "pkga")))
    (unless (eqv? status 0)
      (error 'tests-update-content "raco pkg create failed: ~a" out))
    (file->string (build-path zips "pkga.zip.CHECKSUM")))
  (define zip (build-path zips "pkga.zip"))

  (write-pkga! 1)
  (write-file! (build-path scope "in" "pkgb" "info.rkt")
               "#lang info\n(define collection \"pkgb\")\n(define deps '())\n")
  (write-file! (build-path scope "in" "pkgb" "main.rkt") "#lang racket/base\n")

  ;; 1. linked package, link target outside the scope directory
  (let-values ([(status out) (scoped "install" "--link" (build-path src "pkga"))])
    (check "install as link" (and (eqv? status 0) (eq? 'link (car (car (record "pkga")))))
           "status ~a: ~a" status out))
  (let-values ([(status out) (scoped "update" "--copy" (build-path src "pkga"))])
    (check "link converted to copy (target outside the scope directory)"
           (and (eqv? status 0)
                (eq? 'dir (car (car (record "pkga"))))
                (installed-pkga-main)
                #t)
           "status ~a, record ~s: ~a" status (record "pkga") out))

  ;; 2. linked package, link target inside the scope directory
  (let-values ([(status out) (scoped "install" "--link" (build-path scope "in" "pkgb"))])
    (check "install as link (inside the scope directory)"
           (and (eqv? status 0) (eq? 'link (car (car (record "pkgb")))))
           "status ~a: ~a" status out))
  (let-values ([(status out) (scoped "update" "--copy" (build-path scope "in" "pkgb"))])
    (check "link converted to copy (target inside the scope directory)"
           (and (eqv? status 0)
                (eq? 'dir (car (car (record "pkgb"))))
                (file-exists? (build-path scope "pkgb" "main.rkt")))
           "status ~a, record ~s: ~a" status (record "pkgb") out))

  ;; 3. catalog package, then the same content as a local archive
  (let-values ([(status out) (scoped "remove" "--no-trash" "pkga")])
    (check "remove" (eqv? status 0) "status ~a: ~a" status out))
  (define checksum-1 (create-zip!))
  (write-file! (build-path catalog "pkg" "pkga")
               (format "~s\n" (hash 'name "pkga"
                                    'source (path->string zip)
                                    'checksum checksum-1
                                    'author "a"
                                    'description "d")))
  (let-values ([(status out) (scoped "install" "pkga")])
    (check "install from catalog" (and (eqv? status 0) (eq? 'catalog (car (car (record "pkga")))))
           "status ~a, record ~s: ~a" status (record "pkga") out))
  (let-values ([(status out) (scoped "update" "--no-trash" zip)])
    (check "catalog package given a local archive gets the archive as its source"
           (and (eqv? status 0)
                (eq? 'file (car (car (record "pkga"))))
                (equal? checksum-1 (cdr (record "pkga"))))
           "status ~a, record ~s: ~a" status (record "pkga") out))

  ;; 4. the archive at the recorded path is rebuilt with the same
  ;;    content: a new checksum, nothing to install
  (sleep 2) ; so that the archive's timestamps, and with them its checksum, change
  (file-or-directory-modify-seconds (build-path src "pkga" "main.rkt") (current-seconds))
  (define checksum-2 (create-zip!))
  (cond
    [(equal? checksum-1 checksum-2)
     (printf "rebuilt archive has the same checksum; skip-on-same-content case not exercised\n")]
    [else
     (let-values ([(status out) (scoped "update" "--no-trash" zip)])
       (check "rebuilt archive with the same content is skipped"
              (and (eqv? status 0)
                   (regexp-match? #rx"Content of pkga is unchanged; skipping update" out)
                   (not (regexp-match? #rx"Uninstalling" out))
                   (equal? checksum-1 (cdr (record "pkga"))))
              "status ~a, record ~s: ~a" status (record "pkga") out))])

  ;; 5. the archive at the recorded path is rebuilt with new content
  (write-pkga! 2)
  (define checksum-3 (create-zip!))
  (let-values ([(status out) (scoped "update" "--no-trash" zip)])
    (check "rebuilt archive with new content is installed"
           (and (eqv? status 0)
                (equal? checksum-3 (cdr (record "pkga")))
                (let ([s (installed-pkga-main)])
                  (and s (regexp-match? #rx"define v 2" s))))
           "status ~a, record ~s, installed ~s: ~a" status (record "pkga") (installed-pkga-main) out))

  ;; 6. a package installed as a copy of a directory, and the same
  ;;    directory offered again: the recorded source has a trailing
  ;;    separator, and the two ways to write the directory on the
  ;;    command line must give the same result
  (define dir-plain (path->string (build-path src "pkga")))
  (define dir-slash (path->string (path->directory-path (build-path src "pkga"))))
  (let-values ([(status out) (scoped "remove" "--no-trash" "pkga")])
    (check "remove (before the directory cases)" (eqv? status 0) "status ~a: ~a" status out))
  (let-values ([(status out) (scoped "install" "--copy" dir-plain)])
    (check "install as a copy of a directory"
           (and (eqv? status 0) (eq? 'dir (car (car (record "pkga")))))
           "status ~a, record ~s: ~a" status (record "pkga") out))
  (for ([spelling (list dir-plain dir-slash)]
        [label '("without" "with")])
    (let-values ([(status out) (scoped "update" "--no-trash" "--copy" spelling)])
      (check (format "same directory ~a a trailing separator, same content: skipped" label)
             (and (eqv? status 0)
                  (regexp-match? #rx"Content of pkga is unchanged; skipping update" out)
                  (not (regexp-match? #rx"Uninstalling" out)))
             "status ~a, record ~s: ~a" status (record "pkga") out)))
  (for ([spelling (list dir-plain dir-slash)]
        [label '("without" "with")]
        [v '(3 4)])
    (write-pkga! v)
    (let-values ([(status out) (scoped "update" "--no-trash" "--copy" spelling)])
      (check (format "same directory ~a a trailing separator, new content: installed" label)
             (and (eqv? status 0)
                  (let ([s (installed-pkga-main)])
                    (and s (regexp-match? (regexp (format "define v ~a" v)) s))))
             "status ~a, installed ~s: ~a" status (installed-pkga-main) out)))

  ;; 7. through the API: a `clone` description without a clone path
  ;;    (the path is filled in only when the update goes ahead). The
  ;;    planning step must treat it as a different source, not fail
  ;;    while comparing sources. The description carries a checksum,
  ;;    so that planning asks no server; the update itself then fails
  ;;    on the repository address, which nothing listens on.
  (let ()
    (define clone-cwd (build-path work "clone-cwd"))
    (make-directory* clone-cwd)
    (define expr
      `(begin
         (require pkg/lib net/url)
         (parameterize ([current-pkg-scope (string->path ,(path->string scope))]
                        [current-pkg-catalogs
                         (list (string->url ,(string-append "file://" (path->string catalog))))]
                        [current-directory (string->path ,(path->string clone-cwd))])
           (with-handlers ([exn:fail? (lambda (e) (printf "RAISED: ~a\n" (exn-message e)))])
             (with-pkg-lock
              (pkg-update (list (pkg-desc "http://127.0.0.1:1/a/b.git?path=c" 'clone "pkga"
                                          "0000000000000000000000000000000000000000" #f))
                          #:dry-run? #t
                          #:use-cache? #f))
             (printf "RETURNED\n")))))
    (define-values (p out in err)
      (parameterize ([current-environment-variables
                      (environment-variables-copy (current-environment-variables))])
        (putenv "PLTADDONDIR" (path->string addon))
        (subprocess #f #f 'stdout racket "-l" "racket/base" "-e" (format "~s" expr))))
    (close-output-port in)
    (define out-box (box ""))
    (define reader (thread (lambda () (set-box! out-box (port->string out)))))
    (unless (sync/timeout 300 p) (subprocess-kill p #t))
    (sync p)
    (thread-wait reader)
    (close-input-port out)
    (define o (unbox out-box))
    (check "clone description without a path is planned as an update (API)"
           (and (regexp-match? #rx"RAISED|RETURNED" o)
                (not (regexp-match? #rx"build-path|contract violation" o)))
           "output: ~a" o))

  (delete-directory/files work)
  (unless (zero? failures)
    (error 'tests-update-content "~a case(s) failed" failures)))

(module+ main (test-all))
(module+ test (test-all))

#lang racket/base
;; A user-scope package operation runs `raco setup` so that it avoids
;; the main installation. Checked here, with a package that installs a
;; foreign library, a shared file and a man page:
;;
;;  * installing and removing the package does not build the main
;;    installation's startup pack ("<share>/startup.pack"): the pack
;;    is a file of the main installation, and its members depend on
;;    the view of whoever builds it. The subprocesses run with a
;;    configuration whose "share" directory is a temporary one (the
;;    way "tests/pkg/util.rkt" fakes an installation), so the pack
;;    path belongs to this test: the real installation's pack, which
;;    another process may rebuild at any time, is neither read nor
;;    written;
;;  * removing the package removes the three files that it installed
;;    and their entries in the receipt files ("libs.rktd",
;;    "shares.rktd", "mans.rktd"). They used to stay forever, because
;;    a receipt whose collection does not resolve was kept.
;;
;; Also checked, without running anything: the compiled-file cache's
;; log lives inside the cache root, and the roots that
;; `--unsafe-delete-all` refuses.
;;
;; Everything happens in temporary directories; nothing of the
;; installation is written.

(require racket/file
         racket/port
         racket/path
         setup/dirs
         setup/compiled-cache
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

(define (test-user-scope)
  (define work (make-temporary-directory "setup-user-scope-~a"))
  (define addon (build-path work "addon"))
  (define pkg (build-path work "pkgf"))
  (define config-dir (build-path work "etc"))
  (define share (build-path work "share"))
  (for ([d (list addon config-dir share (build-path pkg "man" "man1") (build-path pkg "sh"))])
    (make-directory* d))
  ;; "share" redirected; links and packages of the real installation
  ;; stay visible
  (call-with-output-file (build-path config-dir "config.rktd")
    (lambda (o)
      (write (hash 'share-dir (path->string share)
                   'installation-name "user-scope-files-test"
                   'links-search-files (cons #f (map path->string (get-links-search-files)))
                   'pkgs-search-dirs (cons #f (map path->string (get-pkgs-search-dirs))))
             o)
      (newline o)))
  (write-file! (build-path pkg "info.rkt")
               (string-append
                "#lang info\n"
                "(define collection \"pkgf\")\n"
                "(define deps '())\n"
                "(define copy-foreign-libs '(\"libpkgfdemo.dylib\"))\n"
                "(define copy-shared-files '(\"sh/pkgf-shared.txt\"))\n"
                "(define copy-man-pages '(\"man/man1/pkgf.1\"))\n"))
  (write-file! (build-path pkg "main.rkt") "#lang racket/base\n")
  (write-file! (build-path pkg "libpkgfdemo.dylib") "not really a library\n")
  (write-file! (build-path pkg "sh" "pkgf-shared.txt") "shared\n")
  (write-file! (build-path pkg "man" "man1" "pkgf.1") ".TH pkgf 1\n")

  ;; -> (values status stdout+stderr)
  (define (raco . args)
    (define-values (p out in err)
      (parameterize ([current-environment-variables
                      (environment-variables-copy (current-environment-variables))])
        (putenv "PLTADDONDIR" (path->string addon))
        (putenv "PLTCONFIGDIR" (path->string config-dir))
        (apply subprocess #f #f 'stdout racket "-l-" "raco"
               (for/list ([a (in-list args)])
                 (if (path? a) (path->string a) a)))))
    (close-output-port in)
    (define out-box (box ""))
    (define reader (thread (lambda () (set-box! out-box (port->string out)))))
    (unless (sync/timeout 600 p) (subprocess-kill p #t))
    (sync p)
    (thread-wait reader)
    (close-input-port out)
    (values (subprocess-status p) (unbox out-box)))

  ;; the three installed files, wherever under the addon directory
  (define (installed)
    (sort
     (for/list ([f (in-directory addon)]
                #:when (file-exists? f)
                #:when (let-values ([(base name dir?) (split-path f)])
                         (member (path->string name)
                                 '("libpkgfdemo.dylib" "pkgf-shared.txt" "pkgf.1")))
                ;; not the package's own copy, and not the trash
                #:unless (member (string->path "pkgs")
                                 (explode-path (find-relative-path addon f))))
       (let-values ([(base name dir?) (split-path f)])
         (path->string name)))
     string<?))
  (define (receipts)
    (for/list ([f (in-directory addon)]
               #:when (let-values ([(base name dir?) (split-path f)])
                        (member (path->string name) '("libs.rktd" "shares.rktd" "mans.rktd"))))
      (call-with-input-file f read)))

  ;; where the subprocesses would build the pack
  (define pack (build-path share "startup.pack"))
  (define (no-pack?)
    (for/and ([f (in-list (directory-list share))])
      (not (regexp-match? #rx"^startup[._]pack" (path->string f)))))

  (let-values ([(status out) (raco "pkg" "install" "-u" "--copy" "--no-docs" pkg)])
    (check "user-scope install"
           (and (eqv? status 0)
                (equal? (installed) '("libpkgfdemo.dylib" "pkgf-shared.txt" "pkgf.1")))
           "status ~a, installed ~s: ~a" status (installed) out)
    (check "install does not build the main installation's startup pack"
           (and (not (regexp-match? #rx"building startup pack" out))
                (no-pack?))
           "share: ~s" (directory-list share)))

  (let-values ([(status out) (raco "pkg" "remove" "-u" "--no-docs" "pkgf")])
    (check "user-scope remove deletes what the package installed"
           (and (eqv? status 0)
                (null? (installed))
                (andmap (lambda (ht) (and (hash? ht) (zero? (hash-count ht)))) (receipts)))
           "status ~a, still installed ~s, receipts ~s: ~a" status (installed) (receipts) out)
    (check "remove does not build the main installation's startup pack"
           (and (not (regexp-match? #rx"building startup pack" out))
                (no-pack?))
           "share: ~s" (directory-list share)))

  (delete-directory/files work))

(define (test-compiled-cache)
  (define work (make-temporary-directory "setup-cache-log-~a"))
  (define root (build-path work "c" "root"))
  (define log (compiled-cache-debug-log-path root))
  (check "cache log is inside the cache root"
         (equal? log (build-path root "racket-compiled-cache.log"))
         "log path ~s" log)
  ;; no root, no log
  (write-compiled-cache-debug-event! root 'test (hash))
  (check "logging does not create the cache root"
         (not (directory-exists? root))
         "~a exists" root)
  (make-directory* root)
  (write-compiled-cache-debug-event! root 'test (hash))
  (check "log written in the root"
         (and (file-exists? log)
              (equal? (directory-list (build-path work "c")) (list (string->path "root"))))
         "c: ~s, root: ~s" (directory-list (build-path work "c")) (directory-list root))
  ;; a link in place of the log is not written through
  (unless (eq? 'windows (system-type))
    (delete-file log)
    (define victim (build-path work "victim.txt"))
    (write-file! victim "victim\n")
    (make-file-or-directory-link victim log)
    (parameterize ([current-error-port (open-output-nowhere)])
      (write-compiled-cache-debug-event! root 'test (hash)))
    (check "log is not written through a link"
           (equal? (file->string victim) "victim\n")
           "victim content ~s" (file->string victim)))
  (delete-directory/files work)

  (define (unsafe? p) (and (compiled-cache-root-unsafe-to-delete? p) #t))
  (define home (find-system-path 'home-dir))
  (define-values (home-parent home-name home-dir?) (split-path home))
  (define collects (find-collects-dir))
  (define-values (collects-parent collects-name collects-dir?) (split-path collects))
  (define unix? (not (eq? 'windows (system-type))))
  (define case-insensitive? (and (memq (system-type) '(macosx windows)) #t))
  (define refused
    (append
     (list home collects (car (filesystem-root-list)))
     (if (path? home-parent) (list home-parent) '())
     (if (path? collects-parent) (list collects-parent) '())
     ;; another spelling of the home directory, where case is ignored
     (if case-insensitive?
         (list (string-downcase (path->string home)) (string-upcase (path->string home)))
         '())
     (list (build-path home "Library" "Caches") (build-path home ".cache"))
     (if unix?
         '("/usr" "/var" "/var/cache" "/tmp" "/private" "/Library"
           "/usr/local" "/usr/lib" "/usr/share" "/var/lib"
           ;; what "/var" and "/var/cache" are links to on macOS
           "/private/var" "/private/var/cache"
           "/opt/homebrew" "/etc/ssh" "/Users/Shared" "/Users/someoneelse"
           "/home/someoneelse" "/Library/Caches" "/System/Library")
         '())))
  (define accepted
    (append
     (list (build-path (find-system-path 'temp-dir) "stage" "var" "cache" "racket" "compiled")
           (build-path home ".cache" "racket-test-cache" "compiled")
           (build-path home "Library" "Caches" "Racket" "compiled"))
     (if unix?
         ;; a directory of its own directly under the root is a
         ;; legitimate cache root
         '("/cache" "/racket-cache" "/var/cache/racket/compiled" "/var/cache/racket"
           "/private/var/cache/racket/compiled" "/tmp/stage" "/opt/racket-cache")
         (list (build-path (car (filesystem-root-list)) "cache")))))
  (let ([wrong (for/list ([p (in-list refused)] #:unless (unsafe? p)) p)])
    (check "roots refused for deletion as a whole" (null? wrong) "not refused: ~s" wrong))
  (let ([wrong (for/list ([p (in-list accepted)] #:when (unsafe? p)) p)])
    (check "a cache directory of its own is not refused" (null? wrong) "refused: ~s" wrong)))

(define (test-all)
  (test-compiled-cache)
  (test-user-scope)
  (unless (zero? failures)
    (error 'user-scope-files "~a case(s) failed" failures)))

(module+ main (test-all))
(module+ test (test-all))

#lang racket/base

(require racket/file
         racket/list
         racket/path
         setup/dirs
         setup/link)

(provide compiled-cache-root
         compiled-cache-source-dirs
         delete-compiled-cache!
         compiled-cache-root-unsafe-to-delete?
         compiled-cache-debug-log-path
         write-compiled-cache-debug-event!)

(define (read-config)
  (define dir (find-config-dir))
  (define file (and dir (build-path dir "config.rktd")))
  (or (and file
           (file-exists? file)
           (with-handlers ([exn:fail? (lambda (exn) #hash())])
             (call-with-input-file*
              file
              (lambda (in)
                (call-with-default-reading-parameterization
                 (lambda ()
                   (define v (read in))
                   (if (hash? v) v #hash())))))))
      #hash()))

(define (coerce-complete-path p)
  (cond
    [(string? p) (simplify-path (path->complete-path (string->path p)))]
    [(bytes? p) (simplify-path (path->complete-path (bytes->path p)))]
    [(path? p) (simplify-path (path->complete-path p))]
    [else #f]))

(define (default-system-cache-root)
  (case (system-type)
    [(windows) (build-path (find-system-path 'cache-dir) "compiled-system")]
    [else (build-path "/" "var" "cache" "racket" "compiled")]))

(define (compiled-cache-root kind [config (read-config)])
  (case kind
    [(user) (build-path (find-system-path 'cache-dir) "compiled")]
    [(system)
     (or (coerce-complete-path
          (hash-ref config 'compiled-file-system-cache-root #f))
         (default-system-cache-root))]
    [else
     (raise-argument-error 'compiled-cache-root "(or/c 'user 'system)" kind)]))

(define (existing-dir-or-path p)
  (and p (simplify-path (path->complete-path p))))

(define (link-file-source-dirs link-file)
  (with-handlers ([exn:fail? (lambda (exn) null)])
    (append
     (for/list ([p (in-list (links #:file link-file #:root? #t))])
       (existing-dir-or-path p))
     (for/list ([name+path (in-list (links #:file link-file #:with-path? #t))])
       (existing-dir-or-path (cdr name+path))))))

(define (linked-source-dirs)
  (append*
   (for/list ([p (in-list (current-library-collection-links))]
              #:when (path? p))
     (link-file-source-dirs p))))

(define (compiled-cache-source-dirs)
  (remove-duplicates
   (filter values
           (append
            (for/list ([p (in-list (current-library-collection-paths))])
              (existing-dir-or-path p))
            (for/list ([p (in-list (get-pkgs-search-dirs))])
              (existing-dir-or-path p))
            (list (existing-dir-or-path (find-pkgs-dir)))
            (linked-source-dirs)))
   equal?))

(define (cache-path-for-source root source)
  ;; Must mirror how the compile manager maps a source under a
  ;; `current-compiled-file-roots` root, which is `reroot-path`: on Unix
  ;; a source under /usr/share/racket maps under <root>/usr/share/racket
  ;; (same as the previous strip-leading-slashes mapping), and on Windows
  ;; the drive letter becomes a normalized directory element (C:\x ->
  ;; <root>\c\x) -- the previous mapping left the path absolute there,
  ;; and `build-path` refused it.
  (reroot-path (simplify-path (path->complete-path source)) root))

;; The log is a file of the cache: it lives inside the cache root, so
;; that its location is as protected as the cache is. (It used to be a
;; file with a fixed name next to the root; with a root such as
;; "/tmp/stage", that is a file in a directory where anyone can plant
;; a link.)
(define (debug-log-path root)
  (build-path root "racket-compiled-cache.log"))

(define (path->debug-string p)
  (cond
    [(path? p) (path->string p)]
    [(eq? p 'same) "same"]
    [else (format "~s" p)]))

(define (write-compiled-cache-debug-event! root event data)
  (define log-file (debug-log-path root))
  (with-handlers ([exn:fail?
                   (lambda (exn)
                     (eprintf "warning: could not write compiled-cache debug log ~a: ~a\n"
                              log-file
                              (exn-message exn)))])
    (cond
      ;; Logging never creates the root: a deletion of the whole root
      ;; has to leave nothing behind, and a root that was never set up
      ;; has nothing to log about
      [(not (directory-exists? root)) (void)]
      ;; Never write through a link
      [(link-exists? log-file)
       (eprintf "warning: compiled-cache debug log ~a is a link; not writing\n" log-file)]
      [else
       (call-with-output-file*
        log-file
        #:exists 'append
        (lambda (out)
          (write
           (hash 'time (current-seconds)
                 'event event
                 'root (path->debug-string root)
                 'data data)
           out)
          (newline out)))])))

;; Deleting the whole root is refused for a root that is clearly not a
;; cache of its own:
;;  * a filesystem root;
;;  * a directory that is, or that contains, the home directory, a
;;    directory that holds source files of this installation, or one
;;    of the well-known directories listed below (so "/usr" and
;;    "/var" are refused, and so is "/usr/local");
;;  * a directory inside one of the system trees listed below
;;    ("/etc/ssh");
;;  * another account's home directory (a direct child of "/Users" or
;;    "/home", or of the directory that holds the home directory on
;;    Windows).
;; Paths are compared in a canonical form: complete, simplified, with
;; symbolic links resolved as far as the path exists (on macOS, "/var"
;; is a link to "/private/var"), and with case folded on the platforms
;; whose default filesystems ignore case (macOS, Windows).
;; A directory of its own that is none of these, such as "/cache" or
;; "/var/cache/racket/compiled", is not refused.
(define (compiled-cache-root-unsafe-to-delete? root)
  (unsafe-root? root))

(define (compiled-cache-debug-log-path root)
  (debug-log-path root))

;; Resolves symbolic links in `p`, element by element, as far as the
;; path exists; the rest is kept as written
(define (resolve-links p)
  (define elems (explode-path (simplify-path (path->complete-path p) #f)))
  (let loop ([cur (car elems)] [rest (cdr elems)] [fuel 64])
    (cond
      [(null? rest) cur]
      [else
       (define next (build-path cur (car rest)))
       (cond
         [(and (positive? fuel) (link-exists? next))
          (define target (resolve-path next))
          (define full (simplify-path (if (complete-path? target)
                                          target
                                          (build-path cur target))
                                      #f))
          ;; start over on the link's target, which can go through
          ;; further links
          (define new-elems (append (explode-path full) (cdr rest)))
          (loop (car new-elems) (cdr new-elems) (sub1 fuel))]
         [else (loop next (cdr rest) fuel)])])))

;; -> list of strings, one per path element, for comparing
(define (canonical-elements p)
  (define fold
    (if (memq (system-type) '(macosx windows))
        (lambda (s) (string-foldcase (string-normalize-nfc s)))
        values))
  (for/list ([e (in-list (explode-path (resolve-links p)))])
    (fold (path->string (if (path? e) e (build-path e))))))

(define well-known-unix-dirs
  ;; refused together with every directory that contains one of them
  '("/usr" "/usr/local" "/usr/share" "/usr/lib" "/usr/bin" "/usr/sbin"
    "/bin" "/sbin" "/lib" "/lib64" "/etc" "/opt" "/opt/homebrew" "/opt/local"
    "/var" "/var/cache" "/var/lib" "/var/log" "/var/tmp" "/var/db" "/tmp"
    "/home" "/root" "/boot" "/dev" "/proc" "/sys" "/run" "/srv" "/mnt" "/media"
    "/Users" "/Users/Shared" "/System" "/System/Library" "/Library"
    "/Library/Caches" "/Applications" "/Volumes" "/cores"
    "/private" "/private/var" "/private/etc" "/private/tmp"
    ;; what the "/var" entries are on macOS, where "/var" is a link to
    ;; "/private/var"; listed so that the same names are refused where
    ;; "/private" is an ordinary directory
    "/private/var/cache" "/private/var/lib" "/private/var/log"
    "/private/var/tmp" "/private/var/db"))

(define system-unix-trees
  ;; refused together with everything inside
  '("/etc" "/bin" "/sbin" "/lib" "/lib64" "/boot" "/dev" "/proc" "/sys"
    "/usr/bin" "/usr/sbin" "/usr/lib" "/usr/libexec" "/usr/include"
    "/System" "/private/etc"))

(define home-relative-dirs
  ;; well-known directories of a home directory
  '("Library" "Library/Caches" "Library/Preferences" "Library/Application Support"
    ".cache" ".config" ".local" ".local/share"
    "Documents" "Desktop" "Downloads" "AppData" "AppData/Local" "AppData/Roaming"))

(define (unsafe-root? root)
  (define elems (canonical-elements root))
  (define n (length elems))
  (define (prefix? a b) ; `a` is `b` or contains it
    (and (<= (length a) (length b))
         (for/and ([x (in-list a)] [y (in-list b)])
           (equal? x y))))
  (define (contains-or-is? other)
    (and other (prefix? elems (canonical-elements other))))
  (define (inside-or-is? other)
    (and other (prefix? (canonical-elements other) elems)))
  (define (child-of? other)
    (and other
         (let ([o (canonical-elements other)])
           (and (= n (add1 (length o))) (prefix? o elems)))))
  (define home (find-system-path 'home-dir))
  (define unix? (not (eq? (system-type) 'windows)))
  (define (windows-env-dir name)
    (define v (and (not unix?) (getenv name)))
    (and v (complete-path? v) v))
  (or (= n 1)
      (contains-or-is? home)
      (for/or ([d (in-list home-relative-dirs)])
        (contains-or-is? (build-path home d)))
      (for/or ([d (in-list (compiled-cache-source-dirs))])
        (contains-or-is? d))
      (cond
        [unix?
         (or (for/or ([d (in-list well-known-unix-dirs)])
               (contains-or-is? d))
             (for/or ([d (in-list system-unix-trees)])
               (inside-or-is? d))
             (child-of? "/Users")
             (child-of? "/home"))]
        [else
         (define-values (home-parent home-name home-dir?) (split-path home))
         (or (inside-or-is? (find-system-path 'sys-dir))
             (contains-or-is? (find-system-path 'sys-dir))
             (for/or ([name (in-list '("ProgramFiles" "ProgramFiles(x86)" "ProgramData"
                                       "SystemRoot" "PUBLIC" "ALLUSERSPROFILE"))])
               (contains-or-is? (windows-env-dir name)))
             (and (path? home-parent) (child-of? home-parent)))])))

(define (delete-path! p)
  (cond
    [(directory-exists? p) (delete-directory/files p #:must-exist? #f)]
    [(file-exists? p) (delete-file p)]
    [else (void)]))

(define (delete-compiled-cache! #:system? [system? #f]
                                #:unsafe-delete-all? [unsafe-delete-all? #f]
                                #:delete-only? [delete-only? #f]
                                #:root [root-override #f]
                                #:who [who 'raco-setup])
  (define root (or root-override
                   (compiled-cache-root (if system? 'system 'user))))
  (define sources (compiled-cache-source-dirs))
  (define targets
    (if unsafe-delete-all?
        (list root)
        (for/list ([source (in-list sources)])
          (cache-path-for-source root source))))
  (write-compiled-cache-debug-event!
   root
   'delete-start
   (hash 'who (format "~a" who)
         'system? system?
         'unsafe-delete-all? unsafe-delete-all?
         'delete-only? delete-only?
         'sources (map path->debug-string sources)
         'targets (map path->debug-string targets)))
  (when (and unsafe-delete-all? (unsafe-root? root))
    (write-compiled-cache-debug-event!
     root
     'delete-refused
     (hash 'reason "refusing to delete a dangerous cache root"
           'root (path->debug-string root)))
    (raise-user-error who
                      (format "refusing to delete dangerous compiled-cache root: ~a" root)))
  (define deleted '())
  (define skipped '())
  (define errors '())
  (for ([target (in-list targets)])
    (cond
      [(or (file-exists? target) (directory-exists? target))
       (with-handlers ([exn:fail?
                        (lambda (exn)
                          (set! errors
                                (cons (cons (path->debug-string target)
                                            (exn-message exn))
                                      errors)))])
         (delete-path! target)
         (set! deleted (cons (path->debug-string target) deleted)))]
      [else
       (set! skipped (cons (path->debug-string target) skipped))]))
  (write-compiled-cache-debug-event!
   root
   'delete-finish
   (hash 'deleted (reverse deleted)
         'skipped (reverse skipped)
         'errors (reverse errors)))
  (unless (null? errors)
    (raise-user-error who
                      (format "compiled-cache deletion failed; see debug log: ~a"
                              (debug-log-path root))))
  (values root (reverse deleted) (reverse skipped)))

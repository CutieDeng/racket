#lang racket/base
;; The local file system for an SFTP server, whole or only what is below a directory. macOS and Linux.
;;
;; Below a root, names are resolved here, link by link, the way chroot does it: "/" and absolute links mean the
;; root, and ".." does not leave it. One lock covers resolving a name and using it, so clients
;; cannot exchange a directory for a link in between. It is one for all file systems made here, since roots can
;; overlap. Other programs on this machine that change the tree could (and other places of this one):
;; the root protects from the clients, not from them.

(require ffi/unsafe
         ffi/unsafe/custodian
         ffi/unsafe/port
         "../util/codec.rkt"
         "../util/interface.rkt")

(provide make-local-fs)

(define os (system-type 'os*))
(define mac? (eq? os 'macosx))
(define posix? (and (memq os '(macosx linux)) #t))
(define-syntax-rule (define-c name type) (define name (and posix? (get-ffi-obj 'name #f type))))
(define-c chown (_fun #:save-errno 'posix _path _uint32 _uint32 -> _int))
(define-c fchown (_fun #:save-errno 'posix _int _uint32 _uint32 -> _int))
(define-c fchmod (_fun #:save-errno 'posix _int _int -> _int))
(define-c utimes (_fun #:save-errno 'posix _path _bytes -> _int))
(define-c futimes (_fun #:save-errno 'posix _int _bytes -> _int))
(define-c fsync (_fun #:save-errno 'posix _int -> _int))
(define-c statvfs (_fun #:save-errno 'posix _path _bytes -> _int))

(define (fail code fmt . args) (apply sftp-fail 'sftp code fmt args))
(define (fail-errno e)
  (define code (case e [(2 20) FX-NO-SUCH-FILE] [(1 13 30) FX-PERMISSION-DENIED] [else FX-FAILURE]))
  (fail code "~a"
        (cond
          [(not (= code FX-FAILURE)) (status-text code)]
          [(= e 17) "file exists"] [(= e 21) "is a directory"] [(= e 28) "no space left on device"] [(= e 27) "file too large"]
          [(= e (if mac? 66 39)) "directory not empty"] [(= e 18) "not on the same file system"] [else (format "system error ~a" e)])))
;; errors of this machine become status codes; their messages, which name real paths, stay here
(define-syntax-rule (translating e ...)
  (with-handlers ([exn:fail:filesystem:errno? (lambda (x) (fail-errno (car (exn:fail:filesystem:errno-errno x))))]
                  [exn:fail:filesystem:exists? (lambda (x) (fail-errno 17))])
    e ...))
(define (check-c r) (unless (zero? r) (fail-errno (saved-errno))))

(define (stat->attrs h)
  (attrs (hash-ref h 'size) (hash-ref h 'user-id) (hash-ref h 'group-id) (hash-ref h 'mode) (hash-ref h 'access-time-seconds) (hash-ref h 'modify-time-seconds)))
;; struct timeval[2]; both systems take 16 bytes for each, seconds first
(define (times a) (bytes-append (integer->integer-bytes (attrs-atime a) 8 #t) (make-bytes 8 0) (integer->integer-bytes (attrs-mtime a) 8 #t) (make-bytes 8 0)))
(define MAX-LINKS 40)

;; Calls proc while nobody else does. It runs in a thread that ends with nothing else: a session that is killed in the
;; middle, because its client is gone, must not keep the lock. What proc opens belongs to the caller's custodian.
(define at-root (make-custodian-at-root))
(define lock (make-semaphore 1))
(define (alone proc)
  (define owner (current-custodian))
  (define result #f)                    ; procedure that returns or raises
  (parameterize-break #f
    (sync (parameterize ([current-custodian at-root])
            (thread (lambda ()
                      (call-with-semaphore lock
                        (lambda ()
                          (set! result
                                (with-handlers ([(lambda (e) #t) (lambda (e) (lambda () (raise e)))])
                                  (call-with-values (lambda () (parameterize ([current-custodian owner]) (proc)))
                                                    (lambda vs (lambda () (apply values vs)))))))))))))
  (result))

;; root: directory that clients see as "/"; directory: where relative names start, as clients see it
;; (default: the current directory if the root is "/", else "/")
;; Only regular files can be opened.
(define (make-local-fs #:root [root "/"] #:directory [directory (if (equal? root "/") (current-directory) "/")] #:read-only? [read-only? #f])
  (define who 'make-local-fs)
  (unless posix? (raise (exn:fail:unsupported (format "~a: not supported on this platform" who) (current-continuation-marks))))
  (unless (directory-exists? root) (raise-arguments-error who "no such directory" "root" root))
  ;; without the slashes at the end; "" for "/"
  (define base (regexp-replace #rx#"/+$" (path->bytes (simplify-path (path->complete-path root))) #""))
  (define start (names (if (path? directory) (path->bytes directory) (string->bytes/utf-8 directory))))
  (define-syntax-rule (locked e ...) (alone (lambda () (translating e ...))))
  (define-syntax-rule (define-change (name arg ...) e ...)
    (define (name arg ...) (when read-only? (fail FX-PERMISSION-DENIED "read-only")) (locked e ...)))

  ;; real path of a list of names, last first
  (define (real l) (bytes->path (if (null? l) (if (equal? base #"") #"/" base) (apply bytes-append base (for/fold ([acc '()]) ([n l]) (list* #"/" n acc))))))
  ;; -> list of names below the root, last first, none of them a link, except the last one unless follow?
  (define (resolve p follow?)
    (when (for/or ([b (in-bytes p)]) (eqv? b 0)) (fail FX-NO-SUCH-FILE "malformed name"))
    (let loop ([done (if (absolute? p) '() (reverse start))] [left (names p)] [links 0])
      (cond
        [(null? left) done]
        [(equal? (car left) #"..") (loop (if (null? done) '() (cdr done)) (cdr left) links)]
        [else
         (define next (cons (car left) done))
         (define target (and (or follow? (pair? (cdr left))) (link-target (real next))))
         (cond
           [target
            (when (= links MAX-LINKS) (fail FX-FAILURE "too many links"))
            (loop (if (absolute? target) '() done) (append (names target) (cdr left)) (add1 links))]
           [else (loop next (cdr left) links)])])))
  (define (file p follow?) (real (resolve p follow?)))
  ;; for changes to a directory's entry: the root itself has none
  (define (entry p) (define l (resolve p #f)) (when (null? l) (fail FX-PERMISSION-DENIED "~a" (status-text FX-PERMISSION-DENIED))) (real l))

  (define (open p flags a)
    (define (on? f) (memq f flags))
    (define write? (or (on? 'write) (on? 'append)))
    (define read? (or (on? 'read) (not write?)))
    (when (and read-only? (or write? (on? 'create) (on? 'truncate))) (fail FX-PERMISSION-DENIED "read-only"))
    (define-values (in out)
      (locked
       (define path (file p #t))
       (define there (with-handlers ([exn:fail:filesystem? (lambda (e) #f)]) (file-or-directory-stat path)))
       ;; a pipe or a device could block the server, or do more than hold data
       (when (and there (not (= #o100000 (bitwise-and #o170000 (hash-ref there 'mode))))) (fail FX-FAILURE "not a regular file"))
       (define exists
         (cond [(and (on? 'create) (on? 'exclusive)) 'error]
               [(on? 'truncate) (if (on? 'create) 'truncate 'must-truncate)]
               [(on? 'create) 'can-update]
               [else 'update]))
       (define mode (bitwise-and #o777 (or (attrs-permissions a) #o666)))
       (cond
         [(not write?) (values (open-input-file path) #f)]
         [read? (open-input-output-file path #:exists exists #:permissions mode)]
         [else (values #f (open-output-file path #:exists exists #:permissions mode))])))
    (when in (file-stream-buffer-mode in 'none))
    (when out (file-stream-buffer-mode out 'none))
    (define port (or in out))
    (define append? (on? 'append))
    (define fd (unsafe-port->file-descriptor port))
    (define (writable) (or out (fail FX-PERMISSION-DENIED "not open for writing")))
    (sftp-fs-file
     (lambda (offset n)
       (unless in (fail FX-PERMISSION-DENIED "not open for reading"))
       (translating (file-position in offset) (read-bytes n in)))
     (lambda (offset bs)
       (writable)
       (translating (file-position out (if append? eof offset)) (write-bytes bs out) (void)))
     (lambda () (translating (stat->attrs (port-file-stat port))))
     (lambda (a)
       (when read-only? (fail FX-PERMISSION-DENIED "read-only"))
       (when (attrs-size a) (writable) (translating (file-truncate out (attrs-size a))))
       (when (attrs-uid a) (check-c (fchown fd (attrs-uid a) (attrs-gid a))))
       (when (attrs-permissions a) (check-c (fchmod fd (bitwise-and #o7777 (attrs-permissions a)))))
       (when (attrs-mtime a) (check-c (futimes fd (times a)))))
     (lambda () (check-c (fsync fd)))
     (lambda () (translating (when in (close-input-port in)) (when out (close-output-port out))))))

  (define-change (set-stat p a)
    (define path (file p #t))
    (define h (file-or-directory-stat path))
    (when (attrs-size a)
      (unless (= #o100000 (bitwise-and #o170000 (hash-ref h 'mode))) (fail FX-FAILURE "not a regular file"))
      (call-with-output-file path #:exists 'update (lambda (o) (file-truncate o (attrs-size a)))))
    (when (attrs-uid a) (check-c (chown path (attrs-uid a) (attrs-gid a))))
    (when (attrs-permissions a) (file-or-directory-permissions path (bitwise-and #o7777 (attrs-permissions a))))
    (when (attrs-mtime a) (check-c (utimes path (times a)))))
  (define-change (make-dir p a)
    (define path (entry p))
    (if (attrs-permissions a) (make-directory path (bitwise-and #o777 (attrs-permissions a))) (make-directory path)))
  (define-change (remove-dir p) (delete-directory (entry p)))
  (define-change (delete p)
    (define path (entry p))
    (when (= #o040000 (bitwise-and #o170000 (hash-ref (file-or-directory-stat path #t) 'mode))) (fail-errno 21))
    (delete-file path))
  (define-change (rename from to replace?)
    (define a (entry from)) (define b (entry to))
    ;; the check also covers a link that leads nowhere
    (when (and (not replace?) (or (link-exists? b) (file-exists? b) (directory-exists? b))) (fail-errno 17))
    (rename-file-or-directory a b replace?))
  (define-change (make-link target p)
    (define path (entry p))
    (when (or (equal? target #"") (for/or ([b (in-bytes target)]) (eqv? b 0))) (fail FX-FAILURE "malformed name"))
    (make-file-or-directory-link (bytes->path target) path))

  (sftp-fs
   open
   (lambda (p follow?) (locked (stat->attrs (file-or-directory-stat (file p follow?) (not follow?)))))
   set-stat
   (lambda (p) (locked (map path->bytes (directory-list (file p #t)))))
   make-dir remove-dir delete rename make-link
   (lambda (p) (locked (define path (entry p)) (file-or-directory-stat path #t) (or (link-target path) (fail FX-FAILURE "not a link"))))
   (lambda (p) (locked (define l (resolve p #t)) (if (null? l) #"/" (apply bytes-append (for/fold ([acc '()]) ([n l]) (list* #"/" n acc))))))
   (lambda (p) (locked (vfs-numbers (file p #t))))))

(define (absolute? p) (and (positive? (bytes-length p)) (eqv? 47 (bytes-ref p 0))))
(define (names p) (for/list ([n (regexp-split #rx#"/+" p)] #:unless (member n '(#"" #"."))) n))
;; -> bytes, or #f when the path is not a link
(define (link-target path)
  (define t (resolve-path path))
  (and (not (equal? t path)) (path->bytes t)))

(define (vfs-numbers path)
  (define b (make-bytes 256 0))
  (check-c (statvfs path b))
  (define (long at) (integer-bytes->integer b #f #f at (+ at 8)))
  (define (int at) (integer-bytes->integer b #f #f at (+ at 4)))
  (define l
    (if mac?
        (append (list (long 0) (long 8)) (for/list ([i 6]) (int (+ 16 (* 4 i)))) (for/list ([i 3]) (long (+ 40 (* 8 i)))))
        (for/list ([i 11]) (long (* 8 i)))))
  ;; flags: only read-only and no-suid, which have the same numbers here
  (for/list ([v l] [i (in-naturals)]) (if (= i 9) (bitwise-and v 3) v)))

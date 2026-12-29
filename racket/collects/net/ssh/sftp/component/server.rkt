#lang racket/base
;; SFTP server over ports. Requests are answered one after another, in order.

(require "../util/codec.rkt"
         "../util/interface.rkt"
         "../util/listing.rkt"
         "../../wire/util/codec.rkt"
         "../../wire/util/error.rkt")

(provide sftp-serve)

(define MAX-DATA (- MAX-SFTP-PACKET 1024))

;; a directory being read: names still to tell
(struct listing (path [names #:mutable]))

;; Serves until the client ends the connection or breaks the protocol; closes the files that it left open.
;; max-handles: files and directories open at once; places: a semaphore with one post for each one that may be open in all
;; the calls that share it, or #f
;; on-error: exception -> void, for failures in fs other than exn:fail:sftp
(define (sftp-serve in out fs #:max-handles [max-handles 256] #:places [places #f] #:on-error [on-error void])
  (define handles (make-hash))      ; bytes -> sftp-fs-file or listing
  (define next 0)
  (define (fail code fmt . args) (apply sftp-fail 'sftp code fmt args))
  (define (send! . parts)
    (define n (for/sum ([p parts]) (bytes-length p)))
    (write-bytes (u32 n) out)
    (for ([p parts]) (write-bytes p out)))
  (define (status id code [text (status-text code)]) (send! (u8 FXP-STATUS) (u32 id) (u32 code) (sstring (string->bytes/utf-8 text)) (sstring #"")))
  (define (need n) (define b (if (zero? n) #"" (read-bytes n in))) (and (bytes? b) (= n (bytes-length b)) b))
  (define (read-packet)
    (define h (need 4))
    (define n (and h (integer-bytes->integer h #f #t)))
    (and n (<= 1 n MAX-SFTP-PACKET) (need n)))
  ;; get: -> what the new handle stands for
  (define (add-handle! get)
    (unless (and (< (hash-count handles) max-handles) (or (not places) (semaphore-try-wait? places))) (fail FX-FAILURE "too many open files"))
    (define v (with-handlers ([(lambda (e) #t) (lambda (e) (leave!) (raise e))]) (get)))
    (define h (u32 next))
    (set! next (add1 next))
    (hash-set! handles h v)
    h)
  (define (leave!) (when places (semaphore-post places)))
  (define (file h) (define f (hash-ref handles h #f)) (if (sftp-fs-file? f) f (fail FX-FAILURE "not an open file")))
  (define (ok id v) (status id FX-OK))
  (define (names id l)    ; l: list of (vector name longname attrs)
    (apply send! (u8 FXP-NAME) (u32 id) (u32 (length l))
           (for/list ([n l]) (bytes-append (sstring (vector-ref n 0)) (sstring (vector-ref n 1)) (write-attrs (vector-ref n 2))))))
  (define (attributes id a) (send! (u8 FXP-ATTRS) (u32 id) (write-attrs a)))

  (define (answer type id r)
    (define (path) (rd-string r))
    (define-syntax-rule (case-type [t e ...] ... [else x ...]) (cond [(= type t) e ...] ... [else x ...]))
    (case-type
     [FXP-OPEN
      (define p (path)) (define bits (rd-u32 r)) (define a (read-attrs r))
      (define flags (for/list ([b (list FXF-READ FXF-WRITE FXF-APPEND FXF-CREAT FXF-TRUNC FXF-EXCL)] [s '(read write append create truncate exclusive)]
                               #:unless (zero? (bitwise-and b bits))) s))
      (send! (u8 FXP-HANDLE) (u32 id) (sstring (add-handle! (lambda () ((sftp-fs-open fs) p flags a)))))]
     [FXP-CLOSE
      (define h (rd-string r))
      (define v (hash-ref handles h (lambda () (fail FX-FAILURE "not an open file"))))
      (hash-remove! handles h)
      (dynamic-wind void (lambda () (when (sftp-fs-file? v) ((sftp-fs-file-close v)))) leave!)
      (ok id #t)]
     [FXP-READ
      (define f (file (rd-string r))) (define offset (rd-u64 r)) (define n (rd-u32 r))
      (define d (if (zero? n) #"" ((sftp-fs-file-read f) offset (min n MAX-DATA))))
      (if (eof-object? d) (status id FX-EOF) (send! (u8 FXP-DATA) (u32 id) (u32 (bytes-length d)) d))]
     [FXP-WRITE
      (define f (file (rd-string r))) (define offset (rd-u64 r))
      (ok id ((sftp-fs-file-write f) offset (rd-string r)))]
     [FXP-LSTAT (attributes id ((sftp-fs-stat fs) (path) #f))]
     [FXP-STAT (attributes id ((sftp-fs-stat fs) (path) #t))]
     [FXP-FSTAT (attributes id ((sftp-fs-file-stat (file (rd-string r)))))]
     [FXP-SETSTAT (define p (path)) (ok id ((sftp-fs-set-stat fs) p (read-attrs r)))]
     [FXP-FSETSTAT (define f (file (rd-string r))) (ok id ((sftp-fs-file-set-stat f) (read-attrs r)))]
     [FXP-OPENDIR
      (define p (path))
      (send! (u8 FXP-HANDLE) (u32 id) (sstring (add-handle! (lambda () (listing p (list* #"." #".." ((sftp-fs-list fs) p)))))))]
     [FXP-READDIR
      (define l (hash-ref handles (rd-string r) #f))
      (unless (listing? l) (fail FX-FAILURE "not an open directory"))
      (let loop ([acc '()] [size 0])
        (define left (listing-names l))
        (cond
          [(and (pair? left) (< size 30000) (< (length acc) 100))
           (define name (car left))
           (set-listing-names! l (cdr left))
           ;; a file that is gone by now is left out
           (define a (with-handlers ([exn:fail? (lambda (e) #f)]) ((sftp-fs-stat fs) (bytes-append (listing-path l) (if (equal? (listing-path l) #"") #"" #"/") name) #f)))
           (if a
               (let ([long (long-name name a)]) (loop (cons (vector name long a) acc) (+ size 64 (bytes-length name) (bytes-length long))))
               (loop acc size))]
          [(null? acc) (status id FX-EOF)]
          [else (names id (reverse acc))]))]
     [FXP-REMOVE (ok id ((sftp-fs-delete fs) (path)))]
     [FXP-MKDIR (define p (path)) (ok id ((sftp-fs-make-directory fs) p (read-attrs r)))]
     [FXP-RMDIR (ok id ((sftp-fs-remove-directory fs) (path)))]
     [FXP-REALPATH (define p ((sftp-fs-real-path fs) (path))) (names id (list (vector p p no-attrs)))]
     [FXP-RENAME (define from (path)) (ok id ((sftp-fs-rename fs) from (path) #f))]
     [FXP-READLINK (define p ((sftp-fs-read-link fs) (path))) (names id (list (vector p p no-attrs)))]
     ;; the order of OpenSSH, not of the draft
     [FXP-SYMLINK (define target (path)) (ok id ((sftp-fs-make-link fs) target (path)))]
     [FXP-EXTENDED
      (case (rd-text r)
        [("posix-rename@openssh.com") (define from (path)) (ok id ((sftp-fs-rename fs) from (path) #t))]
        [("fsync@openssh.com")
         (define f (file (rd-string r)))
         (if (sftp-fs-file-sync f) (ok id ((sftp-fs-file-sync f))) (status id FX-OP-UNSUPPORTED))]
        [("statvfs@openssh.com")
         (if (sftp-fs-statvfs fs) (apply send! (u8 FXP-EXTENDED-REPLY) (u32 id) (map u64 ((sftp-fs-statvfs fs) (path)))) (status id FX-OP-UNSUPPORTED))]
        [("limits@openssh.com") (send! (u8 FXP-EXTENDED-REPLY) (u32 id) (u64 MAX-SFTP-PACKET) (u64 MAX-DATA) (u64 MAX-DATA) (u64 max-handles))]
        [else (status id FX-OP-UNSUPPORTED)])]
     [else (status id FX-OP-UNSUPPORTED)]))

  (define (serve)
    (let loop ()
      (define p (read-packet))
      (when p
        (define r (make-reader p))
        (define type (rd-u8 r))
        ;; without a number there is nothing to answer to
        (define id (and (>= (reader-left r) 4) (rd-u32 r)))
        (when id
          (with-handlers ([exn:fail:sftp? (lambda (e) (status id (or (exn:fail:sftp-code e) FX-FAILURE) (regexp-replace #rx"^sftp: " (exn-message e) "")))]
                          [exn:fail:ssh? (lambda (e) (status id FX-BAD-MESSAGE))]
                          [(lambda (e) (and (exn:fail? e) (not (port-closed? out)))) (lambda (e) (on-error e) (status id FX-FAILURE))])
            (answer type id r))
          ;; answers to requests that are here already go out together
          (unless (byte-ready? in) (flush-output out))
          (loop)))))

  (dynamic-wind
   void
   (lambda ()
     (define hello (read-packet))
     (when (and hello (>= (bytes-length hello) 5) (= FXP-INIT (bytes-ref hello 0)))
       (define (extension name version) (list (sstring name) (sstring version)))
       (apply send! (u8 FXP-VERSION) (u32 3)
              (append (extension "posix-rename@openssh.com" "1") (extension "fsync@openssh.com" "1") (extension "limits@openssh.com" "1")
                      (if (sftp-fs-statvfs fs) (extension "statvfs@openssh.com" "2") '())))
       (flush-output out)
       (serve)))
   (lambda ()
     (for ([v (in-list (hash-values handles))])
       (when (sftp-fs-file? v) (with-handlers ([exn:fail? on-error]) ((sftp-fs-file-close v))))
       (leave!))))
  (void))

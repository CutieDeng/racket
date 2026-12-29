#lang racket/base
;; SFTP client over a stream (the "sftp" subsystem of a session channel). Requests may come from any
;; number of threads and overlap; answers are matched by number. One thread reads, one writes.

(require "../util/codec.rkt"
         "../util/interface.rkt"
         "../../sock/util/interface.rkt"
         "../../wire/util/codec.rkt")

(provide
         sftp-start
         sftp?
         sftp-close!
         sftp-extensions
         ;; files
         sftp-open
         sftp-file?
         sftp-file-close!
         sftp-read
         sftp-write
         sftp-file-stat
         sftp-file-sync!
         ;; names
         sftp-stat sftp-lstat sftp-set-stat! sftp-realpath sftp-list sftp-readlink sftp-statvfs
         sftp-make-directory sftp-remove-directory sftp-delete sftp-rename sftp-make-link
         ;; whole files
         sftp-download sftp-upload sftp-get-bytes sftp-put-bytes)

;; requests: the thread that owns the table of waiting requests and writes; done: semaphore posted at the end
;; reason: exception, once ended. max-read, max-write: bytes of data per request
(struct sftp (stream extensions [manager #:mutable] done [reason #:mutable] [max-read #:mutable] [max-write #:mutable] custodian))
(struct sftp-file (client handle path [open? #:mutable]))
;; an answer that comes once
(struct cell ([value #:mutable] sema))

(define (read-packet in)
  (define (need n) (define b (if (zero? n) #"" (read-bytes n in))) (if (and (bytes? b) (= n (bytes-length b))) b #f))
  (define h (need 4))
  (and h
       (let ([n (integer-bytes->integer h #f #t)])
         (unless (<= 1 n MAX-SFTP-PACKET) (sftp-fail 'sftp FX-BAD-MESSAGE "packet of ~a bytes" n))
         (need n))))

;; stream: ssh-stream to the server; it is closed by sftp-close!
(define (sftp-start stream)
  (define in (ssh-stream-in stream)) (define out (ssh-stream-out stream))
  (write-bytes (sstring (bytes-append (u8 FXP-INIT) (u32 3))) out)
  (flush-output out)
  (define hello (or (read-packet in) (sftp-fail 'sftp-start #f "the server ended the session")))
  (define r (make-reader hello))
  (unless (= FXP-VERSION (rd-u8 r)) (sftp-fail 'sftp-start FX-BAD-MESSAGE "not an SFTP server"))
  (define version (rd-u32 r))
  (when (< version 3) (sftp-fail 'sftp-start FX-OP-UNSUPPORTED "the server speaks only version ~a" version))
  (define extensions (let loop ([h (hash)]) (if (zero? (reader-left r)) h (let* ([k (rd-text r)] [v (rd-string r)]) (loop (hash-set h k v))))))
  (define cust (make-custodian))
  (define c (sftp stream extensions #f (make-semaphore 0) #f 32768 32768 cust))
  (parameterize ([current-custodian cust])
    (define manager (thread (lambda () (manage c out))))
    (set-sftp-manager! c manager)
    (thread (lambda ()
              (define e
                (with-handlers ([exn:fail? values])
                  (let loop ()
                    (define p (read-packet in))
                    (cond [p (thread-send manager p) (loop)]
                          [else (exn:fail:sftp "sftp: the server ended the session" (current-continuation-marks) #f)]))))
              (thread-send manager e))))
  ;; the server's own limits, when it tells them; 32768 always works
  (when (equal? #"1" (hash-ref extensions "limits@openssh.com" #f))
    (define a (request c 'sftp-start FXP-EXTENDED (sstring "limits@openssh.com")))
    (when (= FXP-EXTENDED-REPLY (car a))
      (define r (cdr a))
      (rd-u64 r)
      (define (pick v) (if (zero? v) 32768 (max 1 (min v (- MAX-SFTP-PACKET 1024)))))
      (define rd (rd-u64 r)) (define wr (rd-u64 r))
      (set-sftp-max-read! c (pick rd)) (set-sftp-max-write! c (pick wr))))
  c)

;; messages: (vector cell type body) for a request, bytes for a packet from the server, an exception at the end
(define (manage c out)
  (define waiting (make-hasheqv))
  (define next 0)
  (define (settle! cl v) (set-cell-value! cl v) (semaphore-post (cell-sema cl)))
  (define (end! e)
    (set-sftp-reason! c e)
    (for ([cl (in-hash-values waiting)]) (settle! cl e))
    (hash-clear! waiting)
    (semaphore-post (sftp-done c))
    (let drain () (define m (thread-receive)) (when (vector? m) (settle! (vector-ref m 0) e)) (drain)))
  (let loop ()
    (define m (thread-receive))
    (define e
      (with-handlers ([exn:fail? values])
        (cond
          [(vector? m)
           (define id (let find ([id next]) (if (hash-ref waiting id #f) (find (bitwise-and (add1 id) #xFFFFFFFF)) id)))
           (set! next (bitwise-and (add1 id) #xFFFFFFFF))
           (hash-set! waiting id (vector-ref m 0))
           (define body (vector-ref m 2))
           (write-bytes (bytes-append (u32 (+ 5 (bytes-length body))) (u8 (vector-ref m 1)) (u32 id)) out)
           (write-bytes body out)
           (flush-output out)
           #f]
          [(bytes? m)
           (define r (make-reader m))
           (define type (rd-u8 r)) (define id (rd-u32 r))
           (define cl (hash-ref waiting id #f))
           (unless cl (sftp-fail 'sftp FX-BAD-MESSAGE "answer to no request"))
           (hash-remove! waiting id)
           (settle! cl (cons type r))
           #f]
          [else m])))
    (if e (end! e) (loop))))

;; sends a request -> cell for the answer
(define (post c type . parts)
  (define cl (cell #f (make-semaphore 0)))
  (thread-send (sftp-manager c) (vector cl type (apply bytes-append parts)) void)
  cl)
;; -> (cons type reader); the reader stands after the number
(define (collect c who cl)
  (sync (semaphore-peek-evt (cell-sema cl)) (thread-dead-evt (sftp-manager c)))
  (define v (cell-value cl))
  (cond [(exn? v) (raise (exn:fail:sftp (exn-message v) (current-continuation-marks) (and (exn:fail:sftp? v) (exn:fail:sftp-code v))))]
        [(not v) (sftp-fail who #f "the session is closed")]
        [else v]))
(define (request c who type . parts) (collect c who (apply post c type parts)))

;; the text of a server's string
(define (rd-text* r) (bytes->string/utf-8 (rd-string r) #\uFFFD))
;; a STATUS answer -> its code and message
(define (status a) (define code (rd-u32 (cdr a))) (cons code (if (zero? (reader-left (cdr a))) "" (rd-text* (cdr a)))))
(define (raise-status who s what)
  (define text (status-text (car s)))
  (sftp-fail who (car s) "~a~a\n  path: ~a" text (if (or (equal? (cdr s) "") (string-ci=? (cdr s) text)) "" (format " (~a)" (cdr s))) what))
(define (expect who a type what)
  (cond [(= (car a) type) (cdr a)]
        [(= (car a) FXP-STATUS) (raise-status who (status a) what)]
        [else (sftp-fail who FX-BAD-MESSAGE "unexpected answer ~a" (car a))]))
(define (expect-ok who a what)
  (unless (= (car a) FXP-STATUS) (sftp-fail who FX-BAD-MESSAGE "unexpected answer ~a" (car a)))
  (define st (status a))
  (unless (= (car st) FX-OK) (raise-status who st what)))

(define (path-arg who p) (unless (or (path-string? p) (bytes? p)) (raise-argument-error who "(or/c path-string? bytes?)" p)) (sstring (path->wire p)))

(define (sftp-close! c)
  ((ssh-stream-close (sftp-stream c)))
  (sync/timeout 5 (semaphore-peek-evt (sftp-done c)))
  (custodian-shutdown-all (sftp-custodian c)))

;; ================================ names

(define (sftp-stat c p) (read-attrs (expect 'sftp-stat (request c 'sftp-stat FXP-STAT (path-arg 'sftp-stat p)) FXP-ATTRS p)))
(define (sftp-lstat c p) (read-attrs (expect 'sftp-lstat (request c 'sftp-lstat FXP-LSTAT (path-arg 'sftp-lstat p)) FXP-ATTRS p)))
(define (sftp-set-stat! c p a) (expect-ok 'sftp-set-stat! (request c 'sftp-set-stat! FXP-SETSTAT (path-arg 'sftp-set-stat! p) (write-attrs a)) p))
(define (one-name who a p)
  (define r (expect who a FXP-NAME p))
  (unless (= 1 (rd-u32 r)) (sftp-fail who FX-BAD-MESSAGE "expected one name"))
  (rd-string r))
;; paths from the server are byte strings: they need not be in any encoding
(define (sftp-realpath c p) (one-name 'sftp-realpath (request c 'sftp-realpath FXP-REALPATH (path-arg 'sftp-realpath p)) p))
(define (sftp-readlink c p) (one-name 'sftp-readlink (request c 'sftp-readlink FXP-READLINK (path-arg 'sftp-readlink p)) p))
(define (sftp-make-directory c p [a no-attrs]) (expect-ok 'sftp-make-directory (request c 'sftp-make-directory FXP-MKDIR (path-arg 'sftp-make-directory p) (write-attrs a)) p))
(define (sftp-remove-directory c p) (expect-ok 'sftp-remove-directory (request c 'sftp-remove-directory FXP-RMDIR (path-arg 'sftp-remove-directory p)) p))
(define (sftp-delete c p) (expect-ok 'sftp-delete (request c 'sftp-delete FXP-REMOVE (path-arg 'sftp-delete p)) p))
(define (extension? c name version) (equal? version (hash-ref (sftp-extensions c) name #f)))
;; replace?: whether an existing file at `to` is replaced, atomically; needs a server with the POSIX extension
(define (sftp-rename c from to #:replace? [replace? #f])
  (define who 'sftp-rename)
  (define names (bytes-append (path-arg who from) (path-arg who to)))
  (cond
    [replace?
     (unless (extension? c "posix-rename@openssh.com" #"1") (sftp-fail who FX-OP-UNSUPPORTED "the server cannot replace files by renaming"))
     (expect-ok who (request c who FXP-EXTENDED (sstring "posix-rename@openssh.com") names) from)]
    [else (expect-ok who (request c who FXP-RENAME names) from)]))
;; path: the new link; the draft and OpenSSH disagree about the order of the names, and servers follow OpenSSH
(define (sftp-make-link c to path) (expect-ok 'sftp-make-link (request c 'sftp-make-link FXP-SYMLINK (path-arg 'sftp-make-link to) (path-arg 'sftp-make-link path)) path))

;; -> list of (cons name attrs), names as byte strings, without "." and ".."
(define (sftp-list c p)
  (define who 'sftp-list)
  (define h (rd-string (expect who (request c who FXP-OPENDIR (path-arg who p)) FXP-HANDLE p)))
  (dynamic-wind
   void
   (lambda ()
     (let loop ([acc '()])
       (define a (request c who FXP-READDIR (sstring h)))
       (cond
         [(= (car a) FXP-STATUS)
          (define s (status a))
          (if (= FX-EOF (car s)) (reverse acc) (raise-status who s p))]
         [else
          (define r (expect who a FXP-NAME p))
          (define n (rd-u32 r))
          (when (zero? n) (sftp-fail who FX-BAD-MESSAGE "empty list of names"))
          (loop (for/fold ([acc acc]) ([i n])
                  (define name (rd-string r)) (rd-string r) (define at (read-attrs r))
                  (if (member name '(#"." #"..")) acc (cons (cons name at) acc))))])))
   (lambda () (post c FXP-CLOSE (sstring h)))))

;; -> hash of numbers: 'block-size 'fragment-size 'blocks 'free 'available 'files 'files-free 'files-available 'id 'flags 'name-max
(define (sftp-statvfs c p)
  (define who 'sftp-statvfs)
  (unless (extension? c "statvfs@openssh.com" #"2") (sftp-fail who FX-OP-UNSUPPORTED "the server does not support it"))
  (define r (expect who (request c who FXP-EXTENDED (sstring "statvfs@openssh.com") (path-arg who p)) FXP-EXTENDED-REPLY p))
  (for/hasheq ([k '(block-size fragment-size blocks free available files files-free files-available id flags name-max)]) (values k (rd-u64 r))))

;; ================================ files

;; mode: list of 'read 'write 'append 'create 'truncate 'exclusive
(define (sftp-open c p mode [a no-attrs])
  (define who 'sftp-open)
  (define flags (for/fold ([f 0]) ([m mode])
                  (bitwise-ior f (case m [(read) FXF-READ] [(write) FXF-WRITE] [(append) FXF-APPEND] [(create) FXF-CREAT] [(truncate) FXF-TRUNC] [(exclusive) FXF-EXCL]
                                   [else (raise-argument-error who "a list of 'read 'write 'append 'create 'truncate 'exclusive" mode)]))))
  (define h (rd-string (expect who (request c who FXP-OPEN (path-arg who p) (u32 flags) (write-attrs a)) FXP-HANDLE p)))
  (sftp-file c h p #t))
(define (sftp-file-close! f)
  (when (sftp-file-open? f)
    (set-sftp-file-open?! f #f)
    (expect-ok 'sftp-file-close! (request (sftp-file-client f) 'sftp-file-close! FXP-CLOSE (sstring (sftp-file-handle f))) (sftp-file-path f))))
(define (handle who f) (unless (sftp-file-open? f) (raise-arguments-error who "the file is closed" "path" (sftp-file-path f))) (sstring (sftp-file-handle f)))

;; -> bytes, at most `amount` and maybe fewer, or eof
(define (sftp-read f offset amount)
  (define c (sftp-file-client f))
  (data-answer 'sftp-read f (request c 'sftp-read FXP-READ (handle 'sftp-read f) (u64 offset) (u32 (min amount (sftp-max-read c)))) amount))
(define (data-answer who f a amount)
  (cond
    [(= (car a) FXP-DATA)
     (define d (rd-string (cdr a)))
     (when (or (zero? (bytes-length d)) (> (bytes-length d) amount)) (sftp-fail who FX-BAD-MESSAGE "~a bytes of data for ~a" (bytes-length d) amount))
     d]
    [(= (car a) FXP-STATUS)
     (define s (status a))
     (if (= FX-EOF (car s)) eof (raise-status who s (sftp-file-path f)))]
    [else (sftp-fail who FX-BAD-MESSAGE "unexpected answer ~a" (car a))]))
(define (sftp-write f offset bs)
  (define c (sftp-file-client f))
  (define step (sftp-max-write c))
  (define h (handle 'sftp-write f))
  (for ([i (in-range 0 (bytes-length bs) step)])
    (expect-ok 'sftp-write (request c 'sftp-write FXP-WRITE h (u64 (+ offset i)) (sstring (subbytes bs i (min (bytes-length bs) (+ i step))))) (sftp-file-path f))))
(define (sftp-file-stat f) (read-attrs (expect 'sftp-file-stat (request (sftp-file-client f) 'sftp-file-stat FXP-FSTAT (handle 'sftp-file-stat f)) FXP-ATTRS (sftp-file-path f))))
;; what was written is on the server's disk; needs the extension
(define (sftp-file-sync! f)
  (define c (sftp-file-client f))
  (unless (extension? c "fsync@openssh.com" #"1") (sftp-fail 'sftp-file-sync! FX-OP-UNSUPPORTED "the server does not support it"))
  (expect-ok 'sftp-file-sync! (request c 'sftp-file-sync! FXP-EXTENDED (sstring "fsync@openssh.com") (handle 'sftp-file-sync! f)) (sftp-file-path f)))

;; ================================ whole files, with many requests under way at once

;; writes the remote file to the port -> number of bytes. A file that shrinks or grows meanwhile gives what
;; the server returned up to its first end-of-file.
(define (sftp-download c p out #:requests [requests 64] #:progress [progress void])
  (define f (sftp-open c p '(read)))
  (dynamic-wind
   void
   (lambda ()
     (define size (sftp-max-read c))
     (define h (handle 'sftp-download f))
     (define (ask offset amount) (post c FXP-READ h (u64 offset) (u32 amount)))
     ;; queue: requests in order, as (vector cell offset amount); front and back lists
     (let loop ([front '()] [back '()] [count 0] [next 0] [done 0])
       (cond
         [(< count requests) (loop front (cons (vector (ask next size) next size) back) (add1 count) (+ next size) done)]
         [(null? front) (loop (reverse back) '() count next done)]
         [else
          (define q (car front))
          (define d (data-answer 'sftp-download f (collect c 'sftp-download (vector-ref q 0)) (vector-ref q 2)))
          (cond
            [(eof-object? d) done]
            [else
             (write-bytes d out)
             (define n (bytes-length d))
             (progress (+ done n))
             (define left (- (vector-ref q 2) n))
             ;; a short answer in the middle: ask for the rest first
             (if (zero? left)
                 (loop (cdr front) back (sub1 count) next (+ done n))
                 (loop (cons (vector (ask (+ (vector-ref q 1) n) left) (+ (vector-ref q 1) n) left) (cdr front)) back count next (+ done n)))])])))
   (lambda () (when (sftp-file-open? f) (set-sftp-file-open?! f #f) (post c FXP-CLOSE (sstring (sftp-file-handle f)))))))

;; writes the port's content to the remote file, which it creates or truncates -> number of bytes
(define (sftp-upload c in p [a no-attrs] #:requests [requests 64] #:progress [progress void] #:exclusive? [exclusive? #f])
  (define f (sftp-open c p (if exclusive? '(write create exclusive) '(write create truncate)) a))
  (define (settle cl) (expect-ok 'sftp-upload (collect c 'sftp-upload cl) p))
  (dynamic-wind
   void
   (lambda ()
     (define size (sftp-max-write c))
     (define h (handle 'sftp-upload f))
     (define total
       (let loop ([front '()] [back '()] [count 0] [offset 0])
         (cond
           [(= count requests)
            (cond [(null? front) (loop (reverse back) '() count offset)]
                  [else (settle (car front)) (loop (cdr front) back (sub1 count) offset)])]
           [else
            (define bs (read-bytes size in))
            (cond
              [(eof-object? bs) (for-each settle front) (for-each settle (reverse back)) offset]
              [else
               (define end (+ offset (bytes-length bs)))
               (define cl (post c FXP-WRITE h (u64 offset) (sstring bs)))
               (progress end)
               (loop front (cons cl back) (add1 count) end)])])))
     ;; closing can report a write that failed late
     (sftp-file-close! f)
     total)
   (lambda () (when (sftp-file-open? f) (set-sftp-file-open?! f #f) (post c FXP-CLOSE (sstring (sftp-file-handle f)))))))

(define (sftp-get-bytes c p) (define o (open-output-bytes)) (sftp-download c p o) (get-output-bytes o #t))
(define (sftp-put-bytes c bs p [a no-attrs]) (sftp-upload c (open-input-bytes bs) p a))

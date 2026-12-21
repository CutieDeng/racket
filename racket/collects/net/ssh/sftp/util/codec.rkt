#lang racket/base
;; SFTP version 3 (draft-ietf-secsh-filexfer-02) and the OpenSSH extensions used here: packets without the
;; length in front, attributes, status codes.

(require "../../wire/util/codec.rkt"
         "../../wire/util/error.rkt")

(provide (struct-out attrs)
         no-attrs
         write-attrs
         read-attrs
         attrs-type
         FXP-INIT FXP-VERSION FXP-OPEN FXP-CLOSE FXP-READ FXP-WRITE FXP-LSTAT FXP-FSTAT FXP-SETSTAT FXP-FSETSTAT
         FXP-OPENDIR FXP-READDIR FXP-REMOVE FXP-MKDIR FXP-RMDIR FXP-REALPATH FXP-STAT FXP-RENAME FXP-READLINK FXP-SYMLINK
         FXP-STATUS FXP-HANDLE FXP-DATA FXP-NAME FXP-ATTRS FXP-EXTENDED FXP-EXTENDED-REPLY
         FXF-READ FXF-WRITE FXF-APPEND FXF-CREAT FXF-TRUNC FXF-EXCL
         FX-OK FX-EOF FX-NO-SUCH-FILE FX-PERMISSION-DENIED FX-FAILURE FX-BAD-MESSAGE FX-NO-CONNECTION FX-CONNECTION-LOST FX-OP-UNSUPPORTED
         status-text
         path->wire
         MAX-SFTP-PACKET)

(define-syntax-rule (define-numbers (name n) ...) (begin (define name n) ...))
(define-numbers
  (FXP-INIT 1) (FXP-VERSION 2) (FXP-OPEN 3) (FXP-CLOSE 4) (FXP-READ 5) (FXP-WRITE 6) (FXP-LSTAT 7) (FXP-FSTAT 8)
  (FXP-SETSTAT 9) (FXP-FSETSTAT 10) (FXP-OPENDIR 11) (FXP-READDIR 12) (FXP-REMOVE 13) (FXP-MKDIR 14) (FXP-RMDIR 15)
  (FXP-REALPATH 16) (FXP-STAT 17) (FXP-RENAME 18) (FXP-READLINK 19) (FXP-SYMLINK 20)
  (FXP-STATUS 101) (FXP-HANDLE 102) (FXP-DATA 103) (FXP-NAME 104) (FXP-ATTRS 105) (FXP-EXTENDED 200) (FXP-EXTENDED-REPLY 201)
  (FXF-READ 1) (FXF-WRITE 2) (FXF-APPEND 4) (FXF-CREAT 8) (FXF-TRUNC 16) (FXF-EXCL 32)
  (FX-OK 0) (FX-EOF 1) (FX-NO-SUCH-FILE 2) (FX-PERMISSION-DENIED 3) (FX-FAILURE 4) (FX-BAD-MESSAGE 5) (FX-NO-CONNECTION 6)
  (FX-CONNECTION-LOST 7) (FX-OP-UNSUPPORTED 8)
  ;; as OpenSSH limits them
  (MAX-SFTP-PACKET 262144))

(define (status-text code)
  (case code
    [(0) "success"] [(1) "end of file"] [(2) "no such file"] [(3) "permission denied"] [(4) "failure"] [(5) "bad message"]
    [(6) "no connection"] [(7) "connection lost"] [(8) "operation not supported"] [else (format "error ~a" code)]))

;; each #f when not given. size: bytes; uid, gid; permissions: mode bits with the file type; atime, mtime: seconds
(struct attrs (size uid gid permissions atime mtime) #:transparent)
(define no-attrs (attrs #f #f #f #f #f #f))

(define (write-attrs a)
  (define ids? (and (attrs-uid a) (attrs-gid a)))
  (define times? (and (attrs-atime a) (attrs-mtime a)))
  (bytes-append
   (u32 (+ (if (attrs-size a) 1 0) (if ids? 2 0) (if (attrs-permissions a) 4 0) (if times? 8 0)))
   (if (attrs-size a) (u64 (attrs-size a)) #"")
   (if ids? (bytes-append (u32 (attrs-uid a)) (u32 (attrs-gid a))) #"")
   (if (attrs-permissions a) (u32 (attrs-permissions a)) #"")
   (if times? (bytes-append (u32 (clamp (attrs-atime a))) (u32 (clamp (attrs-mtime a)))) #"")))
(define (clamp t) (max 0 (min #xFFFFFFFF t)))
(define (read-attrs r)
  (define flags (rd-u32 r))
  (define (on? b) (bitwise-bit-set? flags b))
  (define size (and (on? 0) (rd-u64 r)))
  (define uid (and (on? 1) (rd-u32 r))) (define gid (and (on? 1) (rd-u32 r)))
  (define permissions (and (on? 2) (rd-u32 r)))
  (define atime (and (on? 3) (rd-u32 r))) (define mtime (and (on? 3) (rd-u32 r)))
  (when (on? 31)
    (for ([i (rd-u32 r)]) (rd-string r) (rd-string r)))
  (attrs size uid gid permissions atime mtime))

;; -> 'file 'directory 'link or 'other; #f when the permissions are not known
(define (attrs-type a)
  (define p (attrs-permissions a))
  (and p (case (bitwise-and p #o170000) [(#o100000) 'file] [(#o040000) 'directory] [(#o120000) 'link] [else 'other])))

;; paths are bytes on the wire; strings go as UTF-8
(define (path->wire p) (cond [(string? p) (string->bytes/utf-8 p)] [(bytes? p) p] [else (path->bytes p)]))

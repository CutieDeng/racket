#lang racket/base
;; What an SFTP server serves: a file system as procedures. Paths are byte strings as the client sent them.
;; A procedure that fails raises exn:fail:sftp, whose code and message go to the client; the message of any other
;; exception does not.

(provide (struct-out exn:fail:sftp)
         sftp-fail
         (struct-out sftp-fs)
         (struct-out sftp-fs-file))

;; code: a FX-... number, or #f when the connection ended
(struct exn:fail:sftp exn:fail (code))
(define (sftp-fail who code fmt . args)
  (raise (exn:fail:sftp (format "~a: ~a" who (apply format fmt args)) (current-continuation-marks) code)))

(struct sftp-fs
  (open               ; path flags attrs -> sftp-fs-file; flags: list of 'read 'write 'append 'create 'truncate 'exclusive
   stat               ; path follow? -> attrs
   set-stat           ; path attrs -> void
   list               ; path -> list of names (bytes)
   make-directory     ; path attrs -> void
   remove-directory   ; path -> void
   delete             ; path -> void
   rename             ; from to replace? -> void
   make-link          ; target path -> void
   read-link          ; path -> bytes
   real-path          ; path -> bytes
   statvfs))          ; path -> list of 11 numbers, or #f when not supported at all
(struct sftp-fs-file
  (read               ; offset amount -> bytes or eof
   write              ; offset bytes -> void
   stat               ; -> attrs
   set-stat           ; attrs -> void
   sync               ; -> void, or #f when not supported
   close))            ; -> void

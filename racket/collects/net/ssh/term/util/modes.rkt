#lang racket/base
;; Pseudo-terminal requests (RFC 4254 §6.2, §8): size and terminal modes.

(require "../../wire/util/codec.rkt")

(provide (struct-out pty-spec)
         make-pty-spec
         encode-pty-request
         decode-pty-request
         encode-window-change
         decode-window-change
         encode-modes
         decode-modes)

;; term: the TERM name; sizes in characters and pixels (0: unknown); modes: immutable hasheq from the
;; names below to exact nonnegative integers
(struct pty-spec (term columns rows width height modes) #:transparent)
(define (make-pty-spec #:term [term "xterm-256color"] #:columns [columns 80] #:rows [rows 24] #:width [width 0] #:height [height 0] #:modes [modes (hasheq)])
  (pty-spec term columns rows width height modes))

(define table
  '((1 . vintr) (2 . vquit) (3 . verase) (4 . vkill) (5 . veof) (6 . veol) (7 . veol2) (8 . vstart) (9 . vstop)
    (10 . vsusp) (11 . vdsusp) (12 . vreprint) (13 . vwerase) (14 . vlnext) (15 . vflush) (16 . vswtch) (17 . vstatus) (18 . vdiscard)
    (30 . ignpar) (31 . parmrk) (32 . inpck) (33 . istrip) (34 . inlcr) (35 . igncr) (36 . icrnl) (37 . iuclc) (38 . ixon)
    (39 . ixany) (40 . ixoff) (41 . imaxbel) (42 . iutf8)
    (50 . isig) (51 . icanon) (52 . xcase) (53 . echo) (54 . echoe) (55 . echok) (56 . echonl) (57 . noflsh) (58 . tostop)
    (59 . iexten) (60 . echoctl) (61 . echoke) (62 . pendin)
    (70 . opost) (71 . olcuc) (72 . onlcr) (73 . ocrnl) (74 . onocr) (75 . onlret)
    (90 . cs7) (91 . cs8) (92 . parenb) (93 . parodd) (128 . ispeed) (129 . ospeed)))

(define (encode-modes modes)
  (for ([k (in-hash-keys modes)]) (unless (for/or ([e table]) (eq? k (cdr e))) (raise-arguments-error 'encode-modes "unknown terminal mode" "name" k)))
  (bytes-append
   (apply bytes-append (for/list ([e table] #:when (hash-has-key? modes (cdr e))) (bytes-append (bytes (car e)) (u32 (hash-ref modes (cdr e))))))
   #"\0"))
;; unknown modes are left out; opcodes from 160 on end the list (RFC 4254 §8)
(define (decode-modes bs)
  (define r (make-reader bs))
  (let loop ([h (hasheq)])
    (cond
      [(< (reader-left r) 1) h]
      [else
       (define op (rd-u8 r))
       (cond [(or (= op 0) (>= op 160) (< (reader-left r) 4)) h]
             [else (define v (rd-u32 r)) (define e (assv op table)) (loop (if e (hash-set h (cdr e) v) h))])])))

;; the data of a "pty-req"
(define (encode-pty-request p)
  (bytes-append (sstring (pty-spec-term p)) (encode-window-change p) (sstring (encode-modes (pty-spec-modes p)))))
(define (decode-pty-request bs)
  (define r (make-reader bs))
  (define term (rd-text r))
  (define c (rd-u32 r)) (define rows (rd-u32 r)) (define w (rd-u32 r)) (define h (rd-u32 r))
  (define modes (rd-string r))
  (rd-end r)
  (pty-spec term c rows w h (decode-modes modes)))
;; the data of a "window-change"
(define (encode-window-change p) (bytes-append (u32 (pty-spec-columns p)) (u32 (pty-spec-rows p)) (u32 (pty-spec-width p)) (u32 (pty-spec-height p))))
(define (decode-window-change bs p)
  (define r (make-reader bs))
  (define c (rd-u32 r)) (define rows (rd-u32 r)) (define w (rd-u32 r)) (define h (rd-u32 r))
  (rd-end r)
  (struct-copy pty-spec p [columns c] [rows rows] [width w] [height h]))

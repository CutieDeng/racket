#lang racket/base
;; The C library's struct termios as bytes, for macOS and Linux (the generic layout, which x86, ARM and RISC-V
;; use): translation from and to the terminal modes of SSH (modes.rkt).

(provide termios-modes
         termios-apply-modes)

;; per system: size of the flag words; offsets of input, output, control and local flags and of the control
;; characters; how a disabled control character is written; flag masks; indices of control characters
(define mac
  (vector 8 0 8 16 24 32 255
          (hasheq 'ignpar '(i . #x4) 'parmrk '(i . #x8) 'inpck '(i . #x10) 'istrip '(i . #x20) 'inlcr '(i . #x40) 'igncr '(i . #x80) 'icrnl '(i . #x100)
                  'ixon '(i . #x200) 'ixoff '(i . #x400) 'ixany '(i . #x800) 'imaxbel '(i . #x2000) 'iutf8 '(i . #x4000)
                  'opost '(o . #x1) 'onlcr '(o . #x2) 'ocrnl '(o . #x10) 'onocr '(o . #x20) 'onlret '(o . #x40)
                  'echoke '(l . #x1) 'echoe '(l . #x2) 'echok '(l . #x4) 'echo '(l . #x8) 'echonl '(l . #x10) 'echoctl '(l . #x40) 'isig '(l . #x80)
                  'icanon '(l . #x100) 'iexten '(l . #x400) 'tostop '(l . #x400000) 'pendin '(l . #x20000000) 'noflsh '(l . #x80000000))
          (hasheq 'veof 0 'veol 1 'veol2 2 'verase 3 'vwerase 4 'vkill 5 'vreprint 6 'vintr 8 'vquit 9 'vsusp 10 'vdsusp 11 'vstart 12 'vstop 13
                  'vlnext 14 'vdiscard 15 'vstatus 18)))
(define linux
  (vector 4 0 4 8 12 17 0
          (hasheq 'ignpar '(i . #x4) 'parmrk '(i . #x8) 'inpck '(i . #x10) 'istrip '(i . #x20) 'inlcr '(i . #x40) 'igncr '(i . #x80) 'icrnl '(i . #x100)
                  'iuclc '(i . #x200) 'ixon '(i . #x400) 'ixany '(i . #x800) 'ixoff '(i . #x1000) 'imaxbel '(i . #x2000) 'iutf8 '(i . #x4000)
                  'opost '(o . #x1) 'olcuc '(o . #x2) 'onlcr '(o . #x4) 'ocrnl '(o . #x8) 'onocr '(o . #x10) 'onlret '(o . #x20)
                  'isig '(l . #x1) 'icanon '(l . #x2) 'xcase '(l . #x4) 'echo '(l . #x8) 'echoe '(l . #x10) 'echok '(l . #x20) 'echonl '(l . #x40)
                  'noflsh '(l . #x80) 'tostop '(l . #x100) 'echoctl '(l . #x200) 'echoke '(l . #x800) 'pendin '(l . #x4000) 'iexten '(l . #x8000))
          (hasheq 'vintr 0 'vquit 1 'verase 2 'vkill 3 'veof 4 'vswtch 7 'vstart 8 'vstop 9 'vsusp 10 'veol 11 'vreprint 12 'vdiscard 13 'vwerase 14
                  'vlnext 15 'veol2 16)))
(define (layout os) (case os [(macosx) mac] [(linux) linux] [else (raise-argument-error 'termios "(or/c 'macosx 'linux)" os)]))
(define (offset l where) (vector-ref l (case where [(i) 1] [(o) 2] [(l) 4])))

(define (word bs at size) (if (= size 8) (integer-bytes->integer bs #f #f at (+ at 8)) (integer-bytes->integer bs #f #f at (+ at 4))))
;; -> immutable hasheq as in pty-spec
(define (termios-modes os bs)
  (define l (layout os)) (define size (vector-ref l 0))
  (define flags
    (for/fold ([h (hasheq)]) ([(name f) (in-hash (vector-ref l 7))])
      (hash-set h name (if (zero? (bitwise-and (cdr f) (word bs (offset l (car f)) size))) 0 1))))
  (for/fold ([h flags]) ([(name i) (in-hash (vector-ref l 8))])
    (define v (bytes-ref bs (+ (vector-ref l 5) i)))
    ;; 255 stands for "disabled" in SSH
    (hash-set h name (if (= v (vector-ref l 6)) 255 v))))
;; changes bs
(define (termios-apply-modes os bs modes)
  (define l (layout os)) (define size (vector-ref l 0))
  (for ([(name v) (in-hash modes)])
    (define f (hash-ref (vector-ref l 7) name #f))
    (define i (hash-ref (vector-ref l 8) name #f))
    (cond
      [f (define at (offset l (car f)))
         (define old (word bs at size))
         (integer->integer-bytes (if (zero? v) (bitwise-and old (bitwise-xor (cdr f) (sub1 (expt 2 (* 8 size))))) (bitwise-ior old (cdr f))) size #f #f bs at)]
      [i (bytes-set! bs (+ (vector-ref l 5) i) (if (= v 255) (vector-ref l 6) (bitwise-and v 255)))]
      [else (void)])))

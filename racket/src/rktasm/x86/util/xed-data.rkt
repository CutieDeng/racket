#lang racket/base

;; Parsers for the text formats of Intel XED's datafiles (pure: lines in, data out).
;; The generator driver/x86-xed-decode-gen.rkt reads the files and calls these; the
;; decoder (x86/util/decode.rkt) consumes the generated table.
;;
;; Formats (XED misc/engineering-notes.txt and pysrc/ for the reference reader):
;;   *.cfg          key : value [: more]                       (files.cfg, per extension)
;;   dec-patterns   NAME()::  then rules  "lhs tokens | rhs tokens"
;;   dec-instr.     NAME()::  then blocks { KEY : value ... }, top-level "UDELETE : uname"
;;   state          name  token ...                             (macros)
;;   fields         NAME aggtype ctype width visibility print internal dio eio
;;   widths         name xtype bytes | bytes16 bytes32 bytes64
;;   registers      NAME class width max-enclosing ordinal [h]
;;   map-descr.     name space esc mapopc mapno modrm disp imm opcpos 'pattern'

(require racket/string racket/list)

(provide strip-comment
         parse-cfg-lines
         parse-nt-lines
         parse-isa-lines
         parse-state-lines
         parse-field-lines
         parse-width-lines
         parse-register-lines
         parse-map-lines
         nt-header)

(define (strip-comment line)
  (string-trim (car (regexp-split #rx"#" line))))

(define (content-lines lines)
  (for*/list ([l (in-list lines)]
              [s (in-value (strip-comment l))]
              #:unless (string=? s ""))
    s))

;; "key : a : b" -> ("key" "a" "b")
(define (parse-cfg-lines lines)
  (for/list ([s (in-list (content-lines lines))])
    (map string-trim (string-split s ":" #:trim? #f))))

;; "NAME()::" -> "NAME", else #f
(define (nt-header s)
  (define m (regexp-match #px"^(?:[A-Za-z0-9_]+\\s+)?([A-Za-z0-9_]+)\\(\\)::$" s))
  (and m (cadr m)))

;; -> list of (name . rules) in file order; rule = (lhs-tokens rhs-tokens)
;; A rule line has one "|"; lines before the first header or without "|" are reported.
(define (parse-nt-lines lines)
  (define out '())
  (define cur #f)
  (define cur-rules '())
  (define stray '())
  (define (flush!)
    (when cur (set! out (cons (cons cur (reverse cur-rules)) out)))
    (set! cur #f)
    (set! cur-rules '()))
  (for ([s (in-list (content-lines lines))])
    (cond
      [(nt-header s) => (lambda (n) (flush!) (set! cur n))]
      [(and cur (regexp-match #rx"^([^|]*)[|](.*)$" s))
       => (lambda (m)
            (set! cur-rules (cons (list (string-split (cadr m)) (string-split (caddr m))) cur-rules)))]
      [else (set! stray (cons s stray))]))
  (flush!)
  (values (reverse out) (reverse stray)))

;; -> list of items in file order:
;;   (block group fields)   fields = list of (KEY . value) in block order
;;   (udelete uname)       drop blocks with this UNAME (anywhere in the group)
;;   (delete iclass)       drop every block of this ICLASS
(define (parse-isa-lines lines)
  (define out '())
  (define group #f)
  (define cur #f)
  (for ([s (in-list (content-lines lines))])
    (cond
      [(and (not cur) (nt-header s)) => (lambda (n) (set! group n))]
      [(string=? s "{") (set! cur '())]
      [(string=? s "}")
       (when cur (set! out (cons (list 'block group (reverse cur)) out)))
       (set! cur #f)]
      [(regexp-match #px"^([A-Z_0-9]+)\\s*:\\s*(.*)$" s)
       => (lambda (m)
            (define k (cadr m)) (define v (string-trim (caddr m)))
            (cond
              [cur (set! cur (cons (cons k v) cur))]
              [(string=? k "UDELETE") (set! out (cons (list 'udelete v) out))]
              [(string=? k "DELETE") (set! out (cons (list 'delete v) out))]
              [else (void)]))]
      [else (void)]))
  (reverse out))

;; -> list of (name token ...)
(define (parse-state-lines lines)
  (for/list ([s (in-list (content-lines lines))])
    (string-split s)))

;; -> list of (name ctype width-bits dio eio)
(define (parse-field-lines lines)
  (for/list ([s (in-list (content-lines lines))]
             #:when (>= (length (string-split s)) 9))
    (define p (string-split s))
    (list (list-ref p 0) (list-ref p 2) (string->number (list-ref p 3)) (list-ref p 7) (list-ref p 8))))

;; -> list of (name xtype (bytes16 bytes32 bytes64)); a width written once applies to all three.
;; Widths are in bytes unless suffixed "bits".
(define (parse-width-lines lines)
  (for/list ([s (in-list (content-lines lines))])
    (define p (string-split s))
    (define (num t)
      (cond [(regexp-match #px"^([0-9]+)bits$" t) => (lambda (m) (list 'bits (string->number (cadr m))))]
            [else (string->number t)]))
    (define ws (map num (cddr p)))
    (list (car p) (cadr p) (if (= (length ws) 1) (list (car ws) (car ws) (car ws)) ws))))

;; -> list of (name class width-bits max-enclosing ordinal high-byte?)
(define (parse-register-lines lines)
  (for/list ([s (in-list (content-lines lines))]
             #:when (>= (length (string-split s)) 3))
    (define p (string-split s))
    (list (list-ref p 0) (list-ref p 1)
          (string->number (list-ref p 2))
          (and (> (length p) 3) (list-ref p 3))
          (and (> (length p) 4) (string->number (list-ref p 4)))
          (and (> (length p) 5) (string=? (list-ref p 5) "h")))))

;; -> list of (name space esc mapopc mapno modrm disp imm opcpos)
;;    esc/mapopc: byte or #f; modrm/disp: 'yes 'no 'var; imm: 0 1 2 4 or 'var
(define (parse-map-lines lines)
  (for/list ([s (in-list (content-lines lines))])
    (define p (string-split (car (regexp-split #rx"'" s))))
    (define (byte t) (and (regexp-match? #rx"^0[xX]" t) (string->number (substring t 2) 16)))
    (define (ynv t) (cond [(string->number t) => values] [else (string->symbol t)]))
    (list (list-ref p 0) (list-ref p 1) (byte (list-ref p 2)) (byte (list-ref p 3))
          (string->number (list-ref p 4)) (ynv (list-ref p 5)) (ynv (list-ref p 6))
          (ynv (list-ref p 7)) (string->number (list-ref p 8)))))

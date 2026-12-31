#lang racket/base
;; x86-64 disassembler driven by the XED decoder table (x86/util/decode.rkt, x86/util/disasm.rkt).
;;   racket driver/x86-disasm.rkt [--base ADDR] [--offset N] [--length N] FILE
;;   racket driver/x86-disasm.rkt [--base ADDR] --hex "48 01 d8 c3"
;; FILE is raw machine code (no object-file parsing). Output, one line per instruction, in the
;; layout of llvm-objdump: "<addr>:\t<bytes>\t<mnemonic>\t<operands>"; bytes that do not decode
;; are listed one at a time as "(bad: <reason>)". --base is the address of the first byte
;; (hex with 0x, else decimal); branch targets are shown as absolute addresses.
(require racket/cmdline racket/string racket/port
         "wiring-x86.rkt"
         "../x86/util/decode.rkt"
         "../x86/util/disasm.rkt"
         "../x86/util/data-file.rkt")

(define (num s) (if (regexp-match? #rx"^0[xX]" s) (string->number (substring s 2) 16) (string->number s)))
(define base 0)
(define offset 0)
(define len #f)
(define hex #f)
(define file
  (command-line
   #:once-each
   [("--base") a "address of the first byte" (set! base (num a))]
   [("--offset") n "start this many bytes into FILE" (set! offset (num n))]
   [("--length") n "decode at most this many bytes" (set! len (num n))]
   [("--hex") h "decode these hex bytes instead of a file" (set! hex h)]
   #:args ([f #f]) f))

;; Load the table before anything is read, so a missing one is reported first. It is an
;; incomplete checkout, not a defect and not a bad input: the same message the assembler driver
;; prints, with the path the wiring actually used (x86/util/data-file.rkt).
(with-handlers ([exn:fail:x86-data? (lambda (e) (eprintf "rktasm/x86: ~a\n" (exn-message e)) (exit 2))])
  (x86-decode-load!))
(define bs
  (cond
    [hex (apply bytes (for/list ([h (string-split (regexp-replace* #rx"0x|," hex " "))]) (string->number h 16)))]
    [file (call-with-input-file file port->bytes)]
    [else (eprintf "x86-disasm: give FILE or --hex\n") (exit 2)]))
(define end (if len (min (bytes-length bs) (+ offset len)) (bytes-length bs)))

(define (hexbytes b s e)
  (string-join (for/list ([x (in-bytes b s e)]) (string-append (if (< x 16) "0" "") (number->string x 16))) " "))
(let loop ([p offset])
  (when (< p end)
    (define addr (+ base (- p offset)))
    (define-values (i why) (x86-decode-one bs p end))
    (cond
      [i (printf "~a:\t~a\t~a\n" (number->string addr 16) (hexbytes bs p (+ p (insn-length i))) (insn->intel i addr))
         (loop (+ p (insn-length i)))]
      [else (printf "~a:\t~a\t(bad: ~a)\n" (number->string addr 16) (hexbytes bs p (add1 p)) why)
            (loop (add1 p))])))

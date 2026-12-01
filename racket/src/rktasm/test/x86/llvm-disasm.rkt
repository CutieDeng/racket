#lang racket/base
;; LLVM's x86-64 disassembler through its C API (llvm-c/Disassembler.h), as a test oracle:
;;   (llvm-disasm-available?)            #t when libLLVM was found
;;   (llvm-decode bs start pc) -> (values len text) or (values 0 #f) for an invalid encoding
;;   A prefix LLVM decodes on its own (lock, rep, data16 ... followed by bytes it does not join)
;;   is joined here with the instruction after it: "lock add ...".
;; Intel syntax, hex immediates. libLLVM: $LLVM_LIB, else Homebrew's /opt/homebrew/opt/llvm/lib.
(module test racket/base)
(require ffi/unsafe racket/string)
(provide llvm-disasm-available? llvm-decode)

(define lib
  (with-handlers ([exn:fail? (lambda (e) #f)])
    (ffi-lib (or (getenv "LLVM_LIB") "/opt/homebrew/opt/llvm/lib/libLLVM"))))
(define (llvm-disasm-available?) (and lib #t))

(define-values (create disasm set-options)
  (if lib
      (values (get-ffi-obj "LLVMCreateDisasm" lib (_fun _string _pointer _int _pointer _pointer -> _pointer))
              (get-ffi-obj "LLVMDisasmInstruction" lib (_fun _pointer _pointer _uint64 _uint64 _pointer _size -> _size))
              (get-ffi-obj "LLVMSetDisasmOptions" lib (_fun _pointer _uint64 -> _int)))
      (values #f #f #f)))
(when lib
  (for ([n '("LLVMInitializeX86TargetInfo" "LLVMInitializeX86TargetMC" "LLVMInitializeX86Disassembler")])
    ((get-ffi-obj n lib (_fun -> _void)))))
(define ctx
  (and lib
       (let ([c (create "x86_64-unknown-unknown" #f 0 #f #f)])
         (when (ptr-equal? c #f) (error 'llvm-disasm "LLVMCreateDisasm failed"))
         ;; 4: AsmPrinterVariant (Intel) - it replaces the printer, so PrintImmHex (2) goes after it
         (set-options c 4)
         (set-options c 2)
         c)))

(define outbuf (and lib (malloc 512 'raw)))
(define (llvm-decode bs start pc)
  (let loop ([start start] [pc pc] [plen 0] [ptext '()])
    (define-values (n t) (llvm-decode1 bs start pc))
    (cond
      [(and t (regexp-match? #px"^((lock|rep|repne|xacquire|xrelease|data16|data32|addr32|cs|ds|es|ss|fs|gs|notrack|rex[.a-z0-9]*) ?)+$" t)
            (< (+ start n) (bytes-length bs)) (< (+ plen n) 15))
       (loop (+ start n) (+ pc n) (+ plen n) (cons t ptext))]
      [(= n 0) (values 0 #f)]
      [else (values (+ plen n) (string-join (reverse (cons t ptext)) " "))])))
(define (llvm-decode1 bs start pc)
  (define n (min 15 (- (bytes-length bs) start)))
  (define in (malloc (max n 1) 'raw))
  (memcpy in (subbytes bs start (+ start n)) n)
  (define len (disasm ctx in n pc outbuf 512))
  (free in)
  (if (= len 0)
      (values 0 #f)
      (values len (string-trim (regexp-replace* #px"[ \t]+" (cast outbuf _pointer _string) " ")))))

#lang racket/base
;; Diagnostics of the x86-64 register allocator, as records.
;;
;;   level 'error       the input is refused: the allocator raises exn:fail:x86-alloc, whose
;;                      message is the text it always printed and whose diagnostic field is the
;;                      record
;;   level 'suspicious  the allocation is correct, the source is written in a way that usually
;;                      is a mistake or hides one: collected and returned with the result
;;
;; This layer only produces the records. Which suspicious categories are ignored, printed or
;; turned into errors is a policy of the caller (x86/util/diag-policy.rkt; the defaults are data in config/x86-diagnostics.rktd, the driver's options override them).
(provide (struct-out diagnostic) (struct-out exn:fail:x86-alloc) suspicious-category-ids
         current-diagnostic-function call-with-diagnostics note-suspicious! raise-alloc-error raise-alloc-error/note
         raise-emit-error)

;; category: symbol; fn: function name or #f; line: source line or #f; text: the instruction as
;; written, or #f for a diagnostic about the function as a whole; message: string;
;; note: #f, or a remark that goes with the message without being part of it (what the calling
;; convention says about the register an error is about): printed after it by a caller that
;; wants it, so the message itself does not depend on the convention
(struct diagnostic (category level fn line text message [note #:auto #:mutable]) #:transparent)
(struct exn:fail:x86-alloc exn:fail (diagnostic) #:transparent)

;; every category note-suspicious! is called with in the allocator
(define suspicious-category-ids
  '(value-independent-idiom partial-write-wide-read undeclared-argument-read callee-saved-entry-read
    undeclared-result-write undefined-virtual-read direction-flag-set unreachable-code
    callee-saved-not-restored sse-avx-mix isa-beyond-simd-level immediate-semantic-range
    physical-argument-moved hand-placed-call-arguments))
(define current-diagnostic-function (make-parameter #f))
(define current-collector (make-parameter #f))

;; -> (values result-of-thunk suspicious-records-in-order)
(define (call-with-diagnostics fn-name thunk)
  (define b (box '()))
  (define r (parameterize ([current-collector b] [current-diagnostic-function fn-name]) (thunk)))
  (values r (reverse (unbox b))))

;; one record per (category, line, text): the allocator analyses a body more than once
(define (note-suspicious! category line text fmt . args)
  (unless (memq category suspicious-category-ids) (error 'x86-regalloc "internal error: unlisted suspicious category ~a" category))
  (define b (current-collector))
  (when b
    (define d (diagnostic category 'suspicious (current-diagnostic-function) line text (apply format fmt args)))
    (unless (member d (unbox b)) (set-box! b (cons d (unbox b))))))

;; message: the complete text after "x86-regalloc: "
(define (raise-alloc-error category line text fmt . args)
  (apply raise-alloc-error/note #f category line text fmt args))
(define (raise-alloc-error/note note category line text fmt . args)
  (define msg (apply format fmt args))
  (define d (diagnostic category 'error (current-diagnostic-function) line text msg))
  (set-diagnostic-note! d note)
  (raise (exn:fail:x86-alloc (string-append "x86-regalloc: " msg) (current-continuation-marks) d)))
;; What the emitter refuses is a diagnosis of the input like the allocator's: the same kind of
;; exception with the same kind of record, under the emitter's name. fn: the function, or #f for
;; a refusal about the output as a whole. message: the complete text after "x86-emit: "
(define (raise-emit-error category fn line text fmt . args)
  (define msg (apply format fmt args))
  (raise (exn:fail:x86-alloc (string-append "x86-emit: " msg) (current-continuation-marks)
                             (diagnostic category 'error fn line text msg))))

#lang racket/base
;; What the emitter needs to know about an object-file format: the structure and the check of a
;; description. The formats themselves are data (config/x86-object-formats.rktd, read by
;; x86/component/object-format.rkt); the caller (the driver) chooses one and passes it in.
(require racket/list racket/string)
(provide (struct-out object-format) datum->object-format object-format-lines)

(struct object-format
  (name
   guard            ; preprocessor condition
   export-symbol    ; lines before the label of an exported function ({name})
   local-symbol     ; the same, function not exported
   function-end     ; lines after a function
   rodata-section   ; the line that opens the constant section
   call-suffix      ; after the name in `call NAME`
   trailer          ; lines at the end of the output
   unwind           ; 'none or 'seh
   assembler-target); target triple an assembler takes for this format (the driver's --roundtrip)
  #:transparent)

(define format-fields '(guard export-symbol local-symbol function-end rodata-section call-suffix trailer unwind assembler-target))

;; the lines of a field with {name} filled in
(define (object-format-lines lines name)
  (for/list ([l lines]) (string-replace l "{name}" name)))

;; One format as read from the data file, (NAME (FIELD VALUE ...) ...), -> object-format.
(define (datum->object-format d)
  (define (bad fmt . args)
    (error 'x86-object-format "~a: ~a" (if (and (pair? d) (symbol? (car d))) (car d) "object format") (apply format fmt args)))
  (unless (and (list? d) (pair? d) (symbol? (car d))
               (andmap (lambda (e) (and (list? e) (pair? e) (symbol? (car e)))) (cdr d)))
    (bad "expected (NAME (FIELD VALUE ...) ...)"))
  (define fields (cdr d))
  (for ([e fields] #:unless (memq (car e) format-fields)) (bad "unknown field ~a" (car e)))
  (let ([dup (check-duplicates (map car fields))]) (when dup (bad "field ~a given twice" dup)))
  (for ([n format-fields] #:unless (assq n fields)) (bad "missing field ~a" n))
  ;; a line is one line of text: a line break inside it would put text at the left margin
  (define (line? v) (and (string? v) (not (regexp-match? #rx"[\r\n]" v))))
  (define (lines n)
    (define l (cdr (assq n fields)))
    (unless (andmap line? l) (bad "~a: expected strings without a line break" n))
    l)
  (define (one n ok? what)
    (define l (cdr (assq n fields)))
    (unless (and (= 1 (length l)) (ok? (car l))) (bad "~a: expected ~a" n what))
    (car l))
  (define guard (one 'guard (lambda (v) (and (line? v) (not (string=? v "")))) "a preprocessor condition"))
  ;; the guard is quoted in a C comment at the end of the output
  (when (regexp-match? #rx"[*]/" guard) (bad "guard: */ would end the comment the condition is repeated in"))
  (object-format (car d) guard
                 (lines 'export-symbol) (lines 'local-symbol) (lines 'function-end)
                 (one 'rodata-section (lambda (v) (and (line? v) (not (string=? v "")))) "one directive")
                 (one 'call-suffix line? "a string")
                 (lines 'trailer)
                 (one 'unwind (lambda (v) (memq v '(none seh))) "none or seh")
                 (one 'assembler-target (lambda (v) (and (line? v) (regexp-match? #rx"^[A-Za-z0-9_.-]+$" v))) "a target triple")))

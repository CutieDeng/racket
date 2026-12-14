#lang racket/base

(require
 racket/port
 syntax/strip-context
 "../private/source-transform.rkt"
 "../private/source-location.rkt"
) ; end require

(provide
 read
 read-syntax
 get-info
) ; end provide

(define base-read-syntax
  (dynamic-require 'racket/base 'read-syntax)
) ; end define base-read-syntax

(define (read in)
  (syntax->datum (read-syntax #f in))
) ; end define read

(define (read-syntax path in)
  (port-count-lines! in)
  (define-values (start-line start-column start-position)
    (port-next-location in)
  ) ; end define-values
  (define source (port->string in))
  (define locate
    (make-source-locator source start-line start-column start-position)
  ) ; end define locate
  (define-values (transformed-body _consumed ends)
    (with-handlers ((exn:fail:tstring-scan?
                     (lambda (exn)
                       (raise-first-read-error exn
                                               source
                                               path
                                               locate
                                               'racket
                                               (lambda (port)
                                                 (read-all-syntax path port)
                                               ) ; end lambda
                       ) ; end raise-first-read-error
                     ) ; end lambda
                    ) ; end exn:fail:tstring-scan?
                   ) ; end handlers
      (transform-template-prefixes/locations source)
    ) ; end with-handlers
  ) ; end define-values
  ;; The port reports locations in `source`, not in the rewritten
  ;; text, so forms after a template keep their real columns.
  (define-values (transformed-in _consumed-bytes)
    (open-transformed-input-port path transformed-body ends locate)
  ) ; end define-values
  (define body-forms (map strip-context (read-all-syntax path transformed-in)))
  (define module-name-stx
    (datum->syntax #f (module-name-from-path path))
  ) ; end define module-name-stx
  ;; Collection paths, not file paths: a file path would be compiled
  ;; into every client module's .zo as an absolute path.
  (strip-context
   #`(module #,module-name-stx racket/base
       (require racket-tstring)
       (require (only-in racket-tstring/private/expand
                         #%tstring-tpl
                         #%tstring-fpl
                ) ; end only-in
       ) ; end require
       #,@body-forms
     ) ; end module
  ) ; end strip-context
) ; end define read-syntax

(define (read-all-syntax path in)
  (let loop ((forms '()))
    (define form (base-read-syntax path in))
    (cond
      ((eof-object? form)
       (reverse forms)
      ) ; end eof
      (else
       (loop (cons form forms))
      ) ; end form
    ) ; end cond
  ) ; end let loop
) ; end define read-all-syntax

(define (module-name-from-path path)
  (cond
    ((path? path)
     (define-values (_base name _dir?) (split-path path))
     (string->symbol
      (path->string (path-replace-extension name #""))
     ) ; end string->symbol
    ) ; end path
    ((symbol? path)
     path
    ) ; end symbol
    (else
     'anonymous-module
    ) ; end fallback
  ) ; end cond
) ; end define module-name-from-path

;; Reader-module protocol: called with the port and the location of
;; the `#lang` line, returns a (key default) -> any procedure.
(define (get-info in module-path line column position)
  (lambda (key default)
    default
  ) ; end lambda
) ; end define get-info

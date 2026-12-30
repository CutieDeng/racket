#lang racket/base

;; Cross-reference input for `raco scribble ++xref-in`: reads the rendered
;; documentation of another installation, so that the fork's own manuals can be
;; rendered on their own and still link to the manuals they refer to. The
;; directory comes from PAGES_XREF_DOC_DIR, falling back to this installation's
;; own doc directory, so the caller decides which tree is authoritative.

(require scribble/xref
         racket/fasl
         racket/path
         racket/file
         setup/dirs)

(provide load-doc-dir-xref)

(define (sxref-files root)
  (if (and root (directory-exists? root))
      (sort (find-files (lambda (p)
                          (regexp-match? #rx"out[0-9]+[.]sxref$" (path->string p)))
                        root)
            path<?)
      '()))

(define (doc-id-of file)
  (define dir (path-only file))
  (and dir
       (let-values ([(base name dir?) (split-path dir)])
         (and (path? name) (path->string name)))))

(define (reader-thunk file)
  (lambda ()
    (with-handlers ([exn:fail? (lambda (exn)
                                (log-warning "pages xref: skipping ~a: ~a"
                                             file (exn-message exn))
                                #f)])
      (make-data+root+doc-id+pkg
       (cadr (call-with-input-file* file fasl->s-exp))
       (path-only file)
       (doc-id-of file)
       #f))))

;; report! : path exact-nonnegative-integer exact-nonnegative-integer -> void
;; Records what actually loaded, so the caller can gate on it: a tree whose
;; files all fail to deserialize looks the same from outside as one that worked.
(define (report! root loaded failed)
  (define dest (getenv "PAGES_XREF_REPORT"))
  (when (and dest (not (string=? "" dest)))
    (call-with-output-file* dest #:exists 'truncate/replace
      (lambda (o)
        (write (list (cons 'root (if (path? root) (path->string root) root))
                     (cons 'loaded loaded)
                     (cons 'failed failed))
               o)))))

(define (load-doc-dir-xref)
  (define root
    (let ([from-env (getenv "PAGES_XREF_DOC_DIR")])
      (if (and from-env (not (string=? "" from-env)))
          (string->path from-env)
          (find-doc-dir))))
  (define files (sxref-files root))
  (define failures (box 0))
  (define thunks (for/list ([f (in-list files)])
                   (define thunk (reader-thunk f))
                   (lambda ()
                     (define v (thunk))
                     (unless v (set-box! failures (add1 (unbox failures))))
                     v)))
  (log-info "pages xref: ~a documents from ~a" (length files) root)
  (begin0
    (load-xref thunks)
    (report! root (- (length files) (unbox failures)) (unbox failures)))
  ) ; end load-doc-dir-xref

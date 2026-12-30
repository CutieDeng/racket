#lang racket/base

;; Says what the renderer will see: where this installation keeps its
;; documentation, and what the cross-reference tree resolves a known tag to.
;; --redirect-main rewrites a reference only when the resolved path sits under
;; find-doc-dir, so these two lines decide whether the site gets upstream links
;; at all. Run it when a build reports that it redirected nothing.

(require racket/path
         scribble/xref
         setup/dirs
         (file "xref-from-dir.rkt"))

(module+ main
  (define doc (find-doc-dir))
  (printf "find-doc-dir: ~a (exists ~a)\n" doc (and doc (directory-exists? doc)))
  (printf "PAGES_XREF_DOC_DIR: ~a\n" (getenv "PAGES_XREF_DOC_DIR"))
  (define x (load-doc-dir-xref))
  (for ([tag (in-list '((mod-path "racket/base")
                        (mod-path "racket/list")
                        (mod-path "net/url")))])
    (define-values (p a) (xref-tag->path+anchor x tag))
    (printf "~s\n  path: ~s\n  under find-doc-dir: ~s\n"
            tag p
            (cond
              [(not (path? p)) 'no-path]
              [(relative-path? p) 'stayed-relative]
              [(not doc) 'no-doc-dir]
              [else
               (define rel (find-relative-path doc p))
               (if (and (relative-path? rel) (not (memq 'up (explode-path rel))))
                   rel
                   'outside)]
              ) ; end cond
            ) ; end printf
    ) ; end for
  ) ; end main

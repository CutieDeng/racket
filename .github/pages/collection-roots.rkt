#lang racket/base

;; Prints the collection roots a minimal installation needs in order to render
;; the manuals: the in-tree packages the documentation packages depend on,
;; closed over their own dependencies. The released packages carry only the
;; base distribution, so scribble and the documentation sources have to come
;; from the tree, and they have to come from the tree anyway -- the point of
;; the site is to publish what this branch changed, not what was released.

(require racket/list
         racket/path
         racket/string
         setup/getinfo)

(provide package-dependencies
         collection-roots)

;; package-dependencies : path-string? -> (listof string)
;; The names in a package's `deps` and `build-deps`, whether each is written as
;; a name or as a list of a name and version constraints.
(define (package-dependencies dir)
  (define info (get-info/full dir))
  (cond
    [(not info) '()]
    [else
     (for*/list ([key (in-list '(deps build-deps))]
                 [dep (in-list (info key (lambda () '())))])
       (cond
         [(string? dep) dep]
         [(and (pair? dep) (string? (car dep))) (car dep)]
         [else ""]
         ) ; end cond
       ) ; end for*/list
     ]
    ) ; end cond
  ) ; end package-dependencies

;; collection-roots : path-string? (listof string) -> (listof path)
;; The directories under `pkgs` that the named packages need, in dependency
;; order, with the roots the named packages themselves live in first.
(define (collection-roots tree seeds)
  (define pkgs-dir (build-path tree "pkgs"))
  (define (package-dir name)
    (define d (build-path pkgs-dir name))
    (and (directory-exists? d) d))
  (let loop ([queue seeds] [seen '()] [roots '()])
    (cond
      [(null? queue) (reverse roots)]
      [(member (car queue) seen) (loop (cdr queue) seen roots)]
      [else
       (define name (car queue))
       (define dir (package-dir name))
       (define seen* (cons name seen))
       (cond
         [dir (loop (append (cdr queue) (package-dependencies dir))
                    seen*
                    (cons dir roots))]
         ;; Not in this tree: it belongs to another repository, and either the
         ;; installation already has it or the document that needs it is
         ;; dropped by the loadability probe.
         [else (loop (cdr queue) seen* roots)]
         ) ; end inner cond
       ]
      ) ; end outer cond
    ) ; end loop
  ) ; end collection-roots

(module+ main
  (require racket/cmdline)
  (define tree (make-parameter "."))
  (define separator (make-parameter ":"))
  (define seeds
    (command-line
     #:program "collection-roots"
     #:once-each
     [("--tree") path "the checkout to take packages from" (tree path)]
     [("--separator") s "what to join the roots with" (separator s)]
     #:args package-name
     package-name))
  (when (null? seeds)
    (raise-user-error 'collection-roots "name at least one package"))
  (displayln
   (string-join (for/list ([d (in-list (collection-roots (tree) seeds))])
                  (path->string (path->complete-path d)))
                (separator)))
  ) ; end main

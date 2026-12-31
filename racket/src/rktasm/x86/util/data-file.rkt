#lang racket/base

;; A data file of the x86 back end that is not there: a generated table of x86/data/ or
;; configuration data of config/.
;;
;; This is neither a defect of rktasm nor a diagnosis of the input: both kinds are committed, so a
;; complete checkout has them, and when one is missing the checkout is incomplete (a `git clean`
;; that took it, a sparse checkout, an export that dropped it), the pin was moved without
;; regenerating, or the directory the caller pointed at (ASMP_X86_DATA, ASMP_X86_CONFIG) is not
;; the one that holds it. The caller cannot fix it by changing its source, so the message says
;; what is not there, where it was looked for, and - for a generated table - the command that
;; writes it into that directory, and nothing else.
;;
;; The drivers tell this apart from the two other kinds of failure by the exception's type:
;;   exn:fail:x86-alloc (x86/util/diag.rkt)   a diagnosis of the input
;;   exn:fail:x86-data  (here)                a data file of the tree that is not there
;;   anything else                            a defect of rktasm (the internal-error wording)
;;
;; Pure: the existence check belongs to the component that holds the path (x86/component/spec.rkt,
;; x86/component/decode.rkt) or to the driver, the layers allowed to touch the filesystem. What
;; was found at the path instead of the file comes in as `found`; nothing here looks at the disk,
;; and the path arithmetic below (`simplify-path` with #f, `split-path`) does not either.
(provide (struct-out exn:fail:x86-data)
         raise-x86-data-missing x86-data-missing-message
         raise-x86-config-missing x86-config-missing-message
         x86-data-regen-command)

;; path: the file that is not there; command: the shell command that writes it (#f for
;; configuration data, which no command of ours writes)
(struct exn:fail:x86-data exn:fail (path command) #:transparent)

;; `simplify-path` with #f does path arithmetic only (no filesystem): it turns the
;; driver/../x86/data/... a runtime-path build gives into the path as the tree spells it.
(define (spell path) (if (path-string? path) (simplify-path path #f) path))

;; what the component found at the path: 'nothing (no entry) or 'directory
(define (found-phrase found)
  (case found
    [(directory) "is a directory, not a file"]
    [else "is missing"]))

;; The directory of a path, as a string without the trailing separator; #f when the path has no
;; directory part (just a file name, or a root).
(define (directory-of path)
  (define-values (base name dir?) (split-path (spell path)))
  (and (path? base) (regexp-replace #rx"[/\\]$" (path->string base) "")))

;; The command that writes the generated tables. prepare-xed.sh writes them into x86/data of the
;; tree unless XED_OUT names another directory, so a table looked for elsewhere (the caller set
;; ASMP_X86_DATA) gets the command for *that* directory: the command the message prints always
;; writes the file the message says is not there.
(define (x86-data-regen-command path)
  (define dir (directory-of path))
  (if (or (not dir) (regexp-match? #rx"(^|/)x86/data$" dir))
      "sh x86/data/prepare-xed.sh regen"
      (format "XED_OUT=~a sh x86/data/prepare-xed.sh regen" dir)))

;; a generated table of x86/data (xed-x86.rktd, xed-decode.rktd)
(define (x86-data-missing-message what path #:found [found 'nothing])
  (format "the generated ~a ~a ~a\n  write it with:  ~a\n  (it is generated from the pinned Intel XED release and committed to the tree, so a complete checkout of rktasm already has it; x86/data/README.md)"
          what (spell path) (found-phrase found) (x86-data-regen-command path)))

(define (raise-x86-data-missing what path #:found [found 'nothing])
  (define command (x86-data-regen-command path))
  (raise (exn:fail:x86-data (x86-data-missing-message what path #:found found)
                            (current-continuation-marks)
                            path command)))

;; configuration data of config/ (x86-assembler-names.rktd, x86-isa-levels.rktd, ...): written by
;; hand and committed, so there is no command that writes it back
(define (x86-config-missing-message what path #:found [found 'nothing])
  (format "the ~a ~a ~a\n  (it is configuration data of rktasm, committed in config/ of the tree, so a complete checkout has it; the directory it is read from is ASMP_X86_CONFIG where that is set and config/ otherwise)"
          what (spell path) (found-phrase found)))

(define (raise-x86-config-missing what path #:found [found 'nothing])
  (raise (exn:fail:x86-data (x86-config-missing-message what path #:found found)
                            (current-continuation-marks)
                            path #f)))

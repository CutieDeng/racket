#lang racket/base
;; Intel XED checkout -> decoder table x86/data/xed-decode.rktd (generated and committed; the
;; checkout is the pinned release of x86/data/xed-pin.rktd, prepared by x86/data/prepare-xed.sh).
;;   racket driver/x86-xed-decode-gen.rkt [--version V] [--commit C] <xed-dir> [out.rktd]
;;
;; Which datafiles are read follows XED's default build (xed_mbuild.py): datafiles/files.cfg,
;; datafiles/files-xregs.cfg, the extensions added by _add_normal_ext(env,'...') in
;; xed_mbuild.py, then every layer of every chip in pysrc/xed_chips_to_layers.py (all chips are
;; on by default). Both lists are read from the checkout, so a newer XED is followed without
;; editing this file. Within a cfg, paths are relative to the cfg's directory.
;;
;; Output: an attribution header (driver/x86-xed-checkout.rkt) and one hasheq (read back with
;; `read`, to which the header is whitespace):
;;   source        (xed-version commit)   the release the datafiles belong to: --version/--commit
;;                                       where the caller gave them (prepare-xed.sh does, once
;;                                       the sha256 matched the pin), else the checkout's own
;;                                       VERSION and .git/HEAD, "unknown" where it does not say.
;;                                       The path of the checkout is deliberately NOT recorded:
;;                                       this file is committed, and a local path in it would
;;                                       make the table differ from machine to machine.
;;   spine         ISA() rule tokens of the highest-priority dec-spine
;;   nts           hash name -> list of (lhs rhs)    from all dec-patterns files, in file order
;;   nt-dups       names defined in more than one dec-patterns file (merged by appending rules)
;;   instructions  list of #(group iclass uname category extension isa-set attributes
;;                           disasm-intel disasm forms)  forms = list of (pattern operands iform)
;;   macros        hash name -> tokens              (state files)
;;   fields        hash name -> (ctype bits dio eio)
;;   widths        hash name -> (xtype (b16 b32 b64))
;;   registers     list of (name class bits max-enclosing ordinal high?)
;;   maps          list of (name space esc mapopc mapno modrm disp imm opcpos)
(require racket/list racket/string racket/file racket/path racket/pretty
         "../x86/util/xed-data.rkt" "x86-xed-checkout.rkt")

(define-values (positional id-version id-commit)
  (xed-gen-command-line (current-command-line-arguments)
                        "racket driver/x86-xed-decode-gen.rkt [--version V] [--commit C] <xed-dir> [out.rktd]"
                        1 2))
(define xed (simplify-path (path->complete-path (car positional))))
(define out
  (if (= (length positional) 2)
      (cadr positional)
      (let-values ([(base name dir?) (split-path (resolved-module-path-name
                                                  (variable-reference->resolved-module-path
                                                   (#%variable-reference))))])
        (build-path base 'up "x86" "data" "xed-decode.rktd"))))
(define datafiles (build-path xed "datafiles"))

;; ---------------------------------------------------------------- which cfg files
(define (strip-py-comments s) (regexp-replace* #rx"#[^\n]*" s ""))
(define normal-exts
  (map cadr (regexp-match* #px"_add_normal_ext\\(\\s*env\\s*,\\s*'([^']+)'\\s*\\)"
                           (strip-py-comments (file->string (build-path xed "xed_mbuild.py")))
                           #:match-select values)))
(define chip-layers
  (let* ([s (strip-py-comments (file->string (build-path xed "pysrc" "xed_chips_to_layers.py")))]
         [m (regexp-match #px"CHIPS_TO_LAYER[^=]*=\\s*\\{(.*?)\n\\s*\\}" s)])
    (unless m (error 'x86-xed-decode-gen "CHIPS_TO_LAYER not found in pysrc/xed_chips_to_layers.py"))
    (for*/list ([e (regexp-match* #px"'[^']+'\\s*:\\s*\\[([^]]*)\\]" (cadr m) #:match-select cadr)]
                [l (regexp-match* #px"'([^']+)'" e #:match-select cadr)])
      l)))
(define (ext->cfg p)
  (define full (build-path datafiles p))
  (if (regexp-match? #rx"[.]cfg$" p) full (build-path full "files.cfg")))
(define cfgs
  (remove-duplicates
   (map simplify-path
        (append (list (build-path datafiles "files.cfg") (build-path datafiles "files-xregs.cfg"))
                (map ext->cfg normal-exts)
                (map ext->cfg chip-layers)))))
(for ([c cfgs] #:unless (file-exists? c))
  (error 'x86-xed-decode-gen "missing cfg ~a" c))

;; ---------------------------------------------------------------- collect files by kind
(define kinds (make-hasheq))          ; kind -> list of paths (in order, deduplicated)
(define spines '())                   ; (priority . path)
(define (add! kind p)
  (define l (hash-ref kinds kind '()))
  (unless (member p l) (hash-set! kinds kind (append l (list p)))))
(define kind-of
  (hash "dec-patterns" 'nt "dec-pattern" 'nt
        "dec-instructions" 'isa "dec-instruction" 'isa
        "state" 'state "fields" 'fields "field" 'fields
        "registers" 'regs "register" 'regs
        "widths" 'widths "width" 'widths "extra-widths" 'widths "extra-width" 'widths
        "map-descriptions" 'maps "map-description" 'maps))
(for ([cfg cfgs])
  (define dir (path-only cfg))
  (for ([e (parse-cfg-lines (file->lines cfg))])
    (define key (car e))
    (cond
      [(string=? key "dec-spine") (set! spines (cons (cons 0 (simplify-path (build-path dir (cadr e)))) spines))]
      [(and (string=? key "add") (>= (length e) 4) (string=? (cadr e) "dec-spine"))
       (set! spines (cons (cons (string->number (cadddr e)) (simplify-path (build-path dir (caddr e)))) spines))]
      [(hash-ref kind-of key #f)
       => (lambda (k) (add! k (simplify-path (build-path dir (cadr e)))))]
      [else (void)])))
(define (files k) (hash-ref kinds k '()))

;; ---------------------------------------------------------------- parse
(define spine-file (cdr (argmax car (reverse spines))))
(define spine
  (let-values ([(nts stray) (parse-nt-lines (file->lines spine-file))])
    (cadr (assoc "ISA" nts))))

(define nts (make-hash))
(define nt-origin (make-hash))
(define nt-dups '())
(for ([f (files 'nt)])
  (define-values (defs stray) (parse-nt-lines (file->lines f)))
  (for ([s stray])
    (eprintf "warning: ~a: line outside a rule: ~a\n" (find-relative-path datafiles f) s))
  (for ([d defs])
    (define name (car d))
    (when (and (hash-ref nt-origin name #f) (not (equal? (hash-ref nt-origin name) f)))
      (set! nt-dups (cons (list name (path->string (find-relative-path datafiles (hash-ref nt-origin name)))
                                (path->string (find-relative-path datafiles f)))
                          nt-dups)))
    (hash-ref! nt-origin name f)
    (hash-set! nts name (append (hash-ref nts name '()) (cdr d)))))

;; instructions: blocks in file order; UDELETE removes an earlier block with that UNAME
(define instrs '())                   ; reversed
(define deleted '())
(define (block->instr group kv) ; -> vector (see header)
  (define (get k) (cond [(assoc k kv) => cdr] [else #f]))
  ;; PATTERN / OPERANDS / IFORM repeat in order: each PATTERN opens a form
  (define forms
    (let loop ([l kv] [cur #f] [acc '()])
      (define (close) (if cur (cons (reverse cur) acc) acc))
      (cond
        [(null? l) (reverse (close))]
        [(equal? (caar l) "PATTERN") (loop (cdr l) (list (string-split (cdar l))) (close))]
        [(and cur (equal? (caar l) "OPERANDS"))
         (loop (cdr l) (cons (string-split (cdar l)) cur) acc)]
        [(and cur (equal? (caar l) "IFORM"))
         (loop (cdr l) (cons (cdar l) cur) acc)]
        [else (loop (cdr l) cur acc)])))
  (vector group (get "ICLASS") (get "UNAME") (get "CATEGORY") (get "EXTENSION")
          (or (get "ISA_SET") (get "EXTENSION"))
          (if (get "ATTRIBUTES") (string-split (get "ATTRIBUTES")) '())
          (get "DISASM_INTEL") (get "DISASM")
          (for/list ([f forms])
            ;; (pattern) | (pattern operands) | (pattern operands iform)
            (list (car f)
                  (if (> (length f) 1) (cadr f) '())
                  (if (> (length f) 2) (caddr f) #f)))))
;; XED pysrc/generator.py read_input + remove_overridden_versions, per instruction group:
;; UDELETE / DELETE drop matching blocks wherever they are in the group's files; of the
;; remaining blocks of one ICLASS only those with the highest VERSION (default 0) are kept
;; (e.g. hswbmi/tzcnt-isa.xed.txt's BSF, VERSION 1, replaces the base BSF).
(define udeleted (make-hash))         ; (group . uname) -> #t
(define ideleted (make-hash))         ; (group . iclass) -> #t
(define versions (make-hash))         ; vector -> version
(for ([f (files 'isa)])
  (define group #f)
  (for ([it (parse-isa-lines (file->lines f))])
    (case (car it)
      [(udelete) (set! deleted (cons it deleted))]
      [(delete) (set! deleted (cons it deleted))]
      [(block)
       (define v (block->instr (cadr it) (caddr it)))
       (hash-set! versions v (cond [(assoc "VERSION" (caddr it)) => (lambda (p) (string->number (cdr p)))] [else 0]))
       (set! instrs (cons v instrs))])))
;; a delete applies within the group of the file it is in; record it with the groups seen
(for ([d deleted])
  (for ([g (remove-duplicates (map (lambda (v) (vector-ref v 0)) instrs))])
    (if (eq? (car d) 'udelete)
        (hash-set! udeleted (cons g (cadr d)) #t)
        (hash-set! ideleted (cons g (cadr d)) #t))))
(set! instrs (reverse instrs))
(define n-blocks (length instrs))
(set! instrs (filter (lambda (v)
                       (not (or (and (vector-ref v 2) (hash-ref udeleted (cons (vector-ref v 0) (vector-ref v 2)) #f))
                                (hash-ref ideleted (cons (vector-ref v 0) (vector-ref v 1)) #f))))
                     instrs))
(define n-after-delete (length instrs))
(define max-version (make-hash))
(for ([v instrs])
  (hash-update! max-version (cons (vector-ref v 0) (vector-ref v 1))
                (lambda (m) (max m (hash-ref versions v))) (hash-ref versions v)))
(set! instrs (filter (lambda (v) (= (hash-ref versions v) (hash-ref max-version (cons (vector-ref v 0) (vector-ref v 1)))))
                     instrs))
(eprintf "blocks ~a; deleted ~a; replaced by a newer VERSION ~a\n"
         n-blocks (- n-blocks n-after-delete) (- n-after-delete (length instrs)))

(define macros
  (for*/hash ([f (files 'state)] [l (parse-state-lines (file->lines f))])
    (values (car l) (cdr l))))
(define fields
  (for*/hash ([f (files 'fields)] [l (parse-field-lines (file->lines f))])
    (values (car l) (cdr l))))
(define widths
  (for*/hash ([f (files 'widths)] [l (parse-width-lines (file->lines f))])
    (values (car l) (cdr l))))
(define registers
  (for*/list ([f (files 'regs)] [l (parse-register-lines (file->lines f))]) l))
(define maps
  (remove-duplicates (for*/list ([f (files 'maps)] [l (parse-map-lines (file->lines f))]) l)))

;; the identity written into the header and into `source`: the checkout's own unless the
;; caller gave it (driver/x86-xed-checkout.rkt)
(define commit (or id-commit (xed-checkout-commit xed)))
(define xed-version (or id-version (xed-checkout-version xed)))

(make-parent-directory* out)
(with-output-to-file out #:exists 'truncate
  (lambda ()
    (write-xed-attribution xed "driver/x86-xed-decode-gen.rkt" #:version xed-version #:commit commit)
    (write (hasheq 'source (list xed-version commit)
                   'spine spine
                   'nts (for/hash ([(k v) nts]) (values k v))
                   'nt-dups (reverse nt-dups)
                   'instructions instrs
                   'macros macros
                   'fields fields
                   'widths widths
                   'registers registers
                   'maps maps))))

(printf "xed ~a ~a (~a)\n" xed xed-version commit)
(printf "cfg files ~a; nt files ~a; isa files ~a; spine ~a\n"
        (length cfgs) (length (files 'nt)) (length (files 'isa)) (find-relative-path datafiles spine-file))
(printf "nonterminals ~a (defined in more than one file: ~a); instructions ~a (UDELETE ~a); forms ~a\n"
        (hash-count nts) (length nt-dups) (length instrs)
        (length deleted)
        (for/sum ([v instrs]) (length (vector-ref v 9))))
(printf "macros ~a; fields ~a; widths ~a; registers ~a; maps ~a\n"
        (hash-count macros) (hash-count fields) (hash-count widths) (length registers) (length maps))
(printf "written ~a (~a KB)\n" (simplify-path out) (quotient (file-size out) 1024))

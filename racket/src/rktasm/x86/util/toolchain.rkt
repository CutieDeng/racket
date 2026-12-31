#lang racket/base
;; What the round trip of the x86-64 back end (driver/x86-as.rkt --roundtrip) has to know about
;; the two outside programs it runs: one that assembles the emitted .S into an object file, and
;; one that reads the object file back. The programs themselves are data
;; (config/x86-toolchains.rktd, read by x86/component/toolchain.rkt); this module holds the
;; structure, the check of that data, and the pure computation around it:
;;
;;   - filling {target} / {in} / {out} / {obj} into a program name or an argument list;
;;   - deciding whether a program's own target triple is the one a variant needs
;;     (the GNU driver takes no target option: its target *is* the program);
;;   - turning the disassembler's text into the mnemonic sequence to compare, and
;;     normalising the spellings that mean the same instruction.
;;
;; The two kinds of program are chosen independently: an object file is a neutral interchange,
;; so clang's assembler may be read back by GNU objdump and gcc's by llvm-objdump. Mnemonic
;; spelling is the disassembler's choice, so the alias table belongs to the disassembler entry.
(require racket/list racket/string "spec.rkt")
(provide (struct-out assembler-tool) (struct-out disassembler-tool) (struct-out chosen-tool)
         chosen-tool-shown program-words
         datum->x86-tool x86-tool-table-check
         tool-name tool-kind tool-programs tool-version-pattern tool-timeout
         fill-placeholders assembler-command disassembler-command
         triple-cpu triple-system triples-agree? triple-describe first-lines program-notes
         disassembly-mnemonics emitted-mnemonics roundtrip-padding? normalize-mnemonic
         first-mnemonic-difference)

;; ---------------------------------------------------------------- the two kinds of entry
;; programs: candidate program names, tried in the order written ({target} filled in).
;; version-pattern: a regexp the first lines of `PROGRAM --version` must match, so that a
;;   program with the right name but from the other toolchain (Apple's `gcc`, which is clang;
;;   `objdump`, which on a Mac is llvm-objdump) is passed over instead of being run with
;;   arguments it does not take.
;; args: the command line, with {target} (assembler only, and only when target is 'argument),
;;   {in} and {out}, or {obj} for a disassembler.
;; target: 'argument  the program assembles for the target named in args;
;;         'program   the program assembles for its own target only, which is read from
;;                    `PROGRAM -dumpmachine` and has to be the target of the variant.
;; unsupported-target: a regexp over the program's stderr that means "this program has no
;;   assembler for that target" (a reason to report the variant as not checked, not as refused);
;;   "" when the program cannot say that.
;; instruction-line: a regexp over one line of the disassembler's output; group 1 is the mnemonic.
;; rewrites: ((REGEX . REPLACEMENT) ...), spellings this disassembler uses for an instruction the
;;   emitter writes under another name, applied in order to the disassembler's mnemonic. Each one
;;   has to name the same instruction, not merely a similar one: a rewrite that covered two
;;   different instructions would hide exactly what this check looks for.
;; timeout: seconds this program gets, for a `--version` probe as well as for a run. It is a
;; limit this layer puts on the one above (the kernel-maintenance script), so it is written in
;; the data file and the driver's --tool-timeout overrides it.
(struct assembler-tool (name description programs version-pattern args target unsupported-target timeout) #:transparent)
(struct disassembler-tool (name description programs version-pattern args instruction-line rewrites timeout) #:transparent)

;; One entry of the table together with the program that was found for it: `program` is the
;; executable, `leading` the arguments that come before the entry's own (a candidate may be
;; written as a command, e.g. "xcrun llvm-objdump", where the first word is the executable).
(struct chosen-tool (tool program leading) #:transparent)
(define (chosen-tool-shown ct)
  (string-join (cons (if (path? (chosen-tool-program ct)) (path->string (chosen-tool-program ct)) (chosen-tool-program ct))
                     (chosen-tool-leading ct))
               " "))

;; A candidate program name as written in the data file -> the words of the command, {target}
;; filled in. "" and a name of only spaces give '(), which the caller reports as a bad entry.
(define (program-words name target)
  (string-split (fill-placeholders name (list (cons 'target target)))))

(define (tool-name t) (if (assembler-tool? t) (assembler-tool-name t) (disassembler-tool-name t)))
(define (tool-kind t) (if (assembler-tool? t) 'assembler 'disassembler))
(define (tool-programs t) (if (assembler-tool? t) (assembler-tool-programs t) (disassembler-tool-programs t)))
(define (tool-version-pattern t) (if (assembler-tool? t) (assembler-tool-version-pattern t) (disassembler-tool-version-pattern t)))
(define (tool-timeout t) (if (assembler-tool? t) (assembler-tool-timeout t) (disassembler-tool-timeout t)))

(define assembler-fields '(description program version args target unsupported-target timeout))
(define disassembler-fields '(description program version args instruction-line mnemonic-rewrite timeout))

;; ---------------------------------------------------------------- reading one entry
;; d = (assembler NAME (FIELD VALUE ...) ...) or (disassembler NAME ...) -> a tool structure
(define (datum->x86-tool d)
  (define (bad fmt . args)
    (error 'x86-toolchains "~a: ~a"
           (if (and (list? d) (>= (length d) 2) (symbol? (car d)) (symbol? (cadr d)))
               (format "~a ~a" (car d) (cadr d))
               "entry")
           (apply format fmt args)))
  (unless (and (list? d) (>= (length d) 2) (memq (car d) '(assembler disassembler)) (symbol? (cadr d))
               (andmap (lambda (e) (and (list? e) (pair? e) (symbol? (car e)))) (cddr d)))
    (error 'x86-toolchains "expected (assembler NAME (FIELD VALUE ...) ...) or (disassembler NAME ...), got ~s" d))
  (define kind (car d))
  (define fields (cddr d))
  (define known (if (eq? kind 'assembler) assembler-fields disassembler-fields))
  (for ([e fields] #:unless (memq (car e) known)) (bad "unknown field ~a (known: ~a)" (car e) (string-join (map symbol->string known) " ")))
  (let ([dup (check-duplicates (map car fields))]) (when dup (bad "field ~a given twice" dup)))
  (for ([n known] #:unless (assq n fields)) (bad "missing field ~a" n))
  (define (line? v) (and (string? v) (not (regexp-match? #rx"[\r\n]" v))))
  (define (strings n what)
    (define l (cdr (assq n fields)))
    (unless (andmap line? l) (bad "~a: expected ~a" n what))
    l)
  (define (one n ok? what)
    (define l (cdr (assq n fields)))
    (unless (and (= 1 (length l)) (ok? (car l))) (bad "~a: expected ~a" n what))
    (car l))
  ;; a pattern that does not compile is a mistake in the data file, reported here and not at
  ;; the moment the program's output happens to be matched against it
  (define (pattern n)
    (define s (one n line? "one regular expression"))
    (with-handlers ([exn:fail? (lambda (e) (bad "~a: ~s is not a regular expression: ~a" n s (exn-message e)))])
      (pregexp s))
    s)
  (define programs (strings 'program "program names, as strings"))
  (when (null? programs) (bad "program: at least one program name"))
  (define timeout (one 'timeout (lambda (v) (and (real? v) (> v 0))) "a positive number of seconds"))
  (define args (strings 'args "command-line arguments, as strings"))
  (define (mentions? ph) (for/or ([a args]) (string-contains? a (string-append "{" ph "}"))))
  (cond
    [(eq? kind 'assembler)
     (define target (one 'target (lambda (v) (memq v '(argument program))) "argument or program"))
     (unless (mentions? "in") (bad "args: {in}, the file to assemble, is not among them"))
     (unless (mentions? "out") (bad "args: {out}, the object file to write, is not among them"))
     (case target
       [(argument) (unless (mentions? "target") (bad "target argument: {target} is not among the arguments"))]
       [(program) (when (mentions? "target")
                    (bad "target program: {target} is among the arguments, but this program takes no target option (it goes in the program name)"))]
       ;; no else: `one` above admits nothing else
       )
     (assembler-tool (cadr d) (one 'description line? "one line") programs (pattern 'version)
                     args target (one 'unsupported-target line? "a regular expression, or \"\"") timeout)]
    [else
     (unless (mentions? "obj") (bad "args: {obj}, the object file to read, is not among them"))
     (define rx (pattern 'instruction-line))
     (unless (regexp-match? #rx"[(]" rx) (bad "instruction-line: ~s has no group for the mnemonic" rx))
     (disassembler-tool (cadr d) (one 'description line? "one line") programs (pattern 'version)
                        args rx
                        (for/list ([a (cdr (assq 'mnemonic-rewrite fields))])
                          (unless (and (list? a) (= 2 (length a)) (andmap line? a))
                            (bad "mnemonic-rewrite: expected (REGEX REPLACEMENT), both strings without a line break, got ~s" a))
                          (with-handlers ([exn:fail? (lambda (e) (bad "mnemonic-rewrite: ~s is not a regular expression: ~a" (car a) (exn-message e)))])
                            (pregexp (car a)))
                          (cons (car a) (cadr a)))
                        timeout)]))

;; The table as a whole: a name is given once per kind, and there is at least one of each kind
;; (a file with no disassembler would leave every variant unchecked, which is a mistake in the
;; data and not something to discover one variant at a time).
(define (x86-tool-table-check tools path)
  (define (names kind) (for/list ([t tools] #:when (eq? (tool-kind t) kind)) (tool-name t)))
  (for ([kind '(assembler disassembler)])
    (define ns (names kind))
    (when (null? ns) (error 'x86-toolchains "~a: no ~a entry" path kind))
    (let ([dup (check-duplicates ns)]) (when dup (error 'x86-toolchains "~a: ~a ~a is defined twice" path kind dup))))
  tools)

;; ---------------------------------------------------------------- command lines
(define (fill-placeholders s subs)
  (for/fold ([s s]) ([kv (in-list subs)])
    (string-replace s (string-append "{" (symbol->string (car kv)) "}") (cdr kv))))

(define (assembler-command t #:target target #:in in #:out out)
  (for/list ([a (assembler-tool-args t)]) (fill-placeholders a (list (cons 'target target) (cons 'in in) (cons 'out out)))))

(define (disassembler-command t #:obj obj)
  (for/list ([a (disassembler-tool-args t)]) (fill-placeholders a (list (cons 'obj obj)))))

;; ---------------------------------------------------------------- target triples
;; A triple names the CPU first and the system in one of the tokens after it. Only those two
;; decide whether a program can produce the object file a variant needs: the vendor token and
;; the environment token do not change the container or the instruction set. The tables below
;; are closed; a token that is in neither is *not* guessed at - triple-system answers #f, and
;; the caller reports the variant as not checked instead of running a program whose target it
;; cannot name.
(define cpu-aliases
  '(("x86_64" . "x86-64") ("amd64" . "x86-64") ("x64" . "x86-64") ("x86-64" . "x86-64")
    ("i386" . "x86-32") ("i486" . "x86-32") ("i586" . "x86-32") ("i686" . "x86-32") ("x86" . "x86-32")
    ("aarch64" . "arm64") ("arm64" . "arm64") ("arm64e" . "arm64")))
(define system-aliases
  '(("linux" . linux)
    ;; mingw32 and mingw64 both strip to mingw; the w64 of x86_64-w64-mingw32 is a vendor token
    ;; and is in no table, so it is skipped like any other token this does not name
    ("windows" . windows) ("mingw" . windows) ("cygwin" . windows) ("msys" . windows)
    ("darwin" . darwin) ("macos" . darwin) ("macosx" . darwin) ("ios" . darwin)
    ("freebsd" . freebsd) ("netbsd" . netbsd) ("openbsd" . openbsd) ("dragonfly" . dragonfly)
    ("solaris" . solaris) ("haiku" . haiku) ("fuchsia" . fuchsia)))

(define (triple-tokens t) (string-split (string-downcase (string-trim t)) "-"))
;; darwin27.2.0 -> darwin, mingw32 -> mingw, w64 -> w
(define (strip-version s) (regexp-replace #px"[0-9].*$" s ""))

(define (triple-cpu t)
  (define toks (triple-tokens t))
  (cond [(null? toks) #f]
        [(assoc (car toks) cpu-aliases) => cdr]
        [else (car toks)]))

(define (triple-system t)
  (define toks (triple-tokens t))
  (and (pair? toks)
       (for/or ([tok (in-list (cdr toks))])
         (cond [(assoc (strip-version tok) system-aliases) => cdr] [else #f]))))

;; #t only when both triples name a CPU and a system and both agree. An unknown system in
;; either triple gives #f, which the caller turns into "not checked" with the triple printed.
(define (triples-agree? a b)
  (define ca (triple-cpu a)) (define cb (triple-cpu b))
  (define sa (triple-system a)) (define sb (triple-system b))
  (and ca cb sa sb (string=? ca cb) (eq? sa sb)))

;; The first `n` lines of a program's output, with a note when there were more. Used for the
;; message of a program that failed a probe or refused an object file: the reason is in the first
;; lines, while some programs print their whole usage after it (GNU objdump prints about 130
;; lines). What the assembler says about the emitted text is *not* cut: every one of those lines
;; is a diagnosis the maintainer needs.
(define (first-lines s n)
  (define ls (string-split (string-trim s) "\n"))
  (if (<= (length ls) n)
      (string-join ls "\n")
      (string-append (string-join (take ls n) "\n") (format "\n  (... ~a more lines of its output)" (- (length ls) n)))))

;; What a program printed while still succeeding, named by the program it came from; "" when it
;; printed nothing. An assembler that warns keeps its exit status 0 - GNU as and clang both warn
;; and go on - so this text is the only trace of it, and the round trip reports it instead of
;; dropping it. It is not cut to a few lines: every line is about the emitted code.
(define (program-notes who s)
  (if (string=? (string-trim s) "") "" (format "~a printed:\n~a\n" who (string-trim s))))

(define (triple-describe t)
  (format "~a (CPU ~a, system ~a)" t (or (triple-cpu t) "?")
          (cond [(triple-system t) => values] [else "not named by any token of the triple"])))

;; ---------------------------------------------------------------- mnemonic sequences
;; Padding, left out on both sides: the assembler's own alignment filler (.p2align) is not an
;; instruction of the module. The nop forms are what every assembler writes; `xchg ax, ax` and a
;; `cs` prefix are how the one-byte and the prefixed paddings are shown.
(define (roundtrip-padding? m) (regexp-match? #rx"^(nop|data16|cs|xchg)" (symbol->string m)))

;; One spelling per instruction: this disassembler's rewrites first, then the condition-code
;; spelling XED names once (je = jz, ...). Conditional jumps keep their condition - a `je` read
;; back as `jne` is exactly the kind of difference this check is for, so nothing collapses them.
(define (normalize-mnemonic m rewrites)
  (canonical-mnemonic
   (string->symbol
    (for/fold ([s (symbol->string m)]) ([r (in-list rewrites)])
      (regexp-replace (pregexp (car r)) s (cdr r))))))

;; The mnemonics of the disassembler's output, padding removed, in order.
(define (disassembly-mnemonics text t)
  (define rx (pregexp (disassembler-tool-instruction-line t)))
  (define rewrites (disassembler-tool-rewrites t))
  (for*/list ([l (in-list (string-split text "\n"))]
              [m (in-value (regexp-match rx l))]
              #:when m
              [raw (in-value (string->symbol (string-downcase (cadr m))))]
              #:unless (roundtrip-padding? raw))
    (normalize-mnemonic raw rewrites)))

;; The same sequence on the emitter's side: what it reported as it wrote each instruction,
;; oldest first, with the directives and the padding left out.
(define (emitted-mnemonics written)
  (for/list ([m (in-list written)] #:unless (or (eq? m '.directive) (roundtrip-padding? m)))
    (normalize-mnemonic m '())))

;; #f when the two sequences are equal, else (list INDEX WANT GOT) for the first place they
;; differ; a sequence that is a prefix of the other differs at its end.
(define (first-mnemonic-difference want got)
  (let loop ([w want] [g got] [i 0])
    (cond [(and (null? w) (null? g)) #f]
          [(null? w) (list i '|(nothing more)| (car g))]
          [(null? g) (list i (car w) '|(nothing more)|)]
          [(eq? (car w) (car g)) (loop (cdr w) (cdr g) (add1 i))]
          [else (list i (car w) (car g))])))

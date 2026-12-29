#lang racket/base
(require "wiring-x86.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)
;; rktasm/x86 driver: parse -> validate against the XED-derived spec -> emit GAS Intel .S
;;   racket driver/x86-as.rkt [-o out.S] [--roundtrip] [--dump-usedef] [--dump-alloc] [--abi NAME] [--format NAME]
;;                            [--also ABI:FORMAT]... [--suspicious CATEGORY=ACTION]... [--suspicious-in ABI:CATEGORY=ACTION]...
;;                            [--suspicious-default ACTION] [--sched] [--sched-only NAME,...] [--sched-model NAME] in.asm
;; The output holds one variant of the module per (calling convention, object format) pair:
;; --abi and --format give the first (default sysv and elf), each --also one more. The two are
;; independent choices (config/x86-abi.rktd, config/x86-object-formats.rktd); every variant is
;; allocated on its own and sits under the preprocessor condition of its format.
;; Suspicious records of the allocator (config/x86-diagnostics.rktd has the categories and their default actions): ACTION is
;; ignore, report (print to stderr, the output and the exit status are unchanged)
;; or error (print, write no output, exit 1). --suspicious-in gives the action for a category in
;; the variants of one calling convention only; it goes before --suspicious, which goes before
;; --suspicious-default, which goes before the data file.
;; --roundtrip assembles every variant with clang for the target of its object format (no
;; execution) and checks that the disassembler reads back the mnemonic sequence the emitter wrote.
(require racket/cmdline racket/string racket/list racket/match racket/port racket/system racket/file racket/path
         (only-in "wiring-x86.rkt" default-x86-schedule x86-schedule-from-environment
                  x86-schedule-selection-from-environment install-x86-system!)
         (only-in "../system/util/config.rkt" exn:fail:rktasm:config? x86-schedule-config-model-setting)
         (only-in "../x86/util/schedule.rkt" x86-schedule-function x86-schedule-model)
         "../x86/component/parse.rkt" "../x86/component/spec.rkt" "../x86/component/abi.rkt" "../x86/component/object-format.rkt" "../x86/component/diag.rkt" "../x86/util/diag-policy.rkt" racket/runtime-path "../x86/util/emit.rkt" "../x86/util/regalloc.rkt" "../x86/util/operand-check.rkt")

(define out-path (make-parameter #f))
(define roundtrip? (make-parameter #f))
(define dump-usedef? (make-parameter #f))
(define dump-alloc? (make-parameter #f))
(define abi-choice (make-parameter 'sysv))
(define format-name (make-parameter 'elf))
(define more-variants (make-parameter '()))   ; (abi-name . format-name), in command-line order
;; the data the conventions and the default actions are read from
(define-runtime-path x86-config-dir "../config")
;; the operation scheduler (x86/util/schedule.rkt): off unless a function says `.sched on`,
;; --sched (every function) or --sched-only names it. --sched-model picks the microarchitecture
;; model, data/latency-znver5.rktd by default.
(define scheduler-all? (make-parameter #f))
(define scheduler-only (make-parameter '()))
(define sched-model-name (make-parameter #f))
(define suspicious-default (make-parameter #f))   ; #f: each category's default from the data file
(define suspicious-overrides (make-parameter '()))
(define suspicious-overrides-in (make-parameter '()))   ; (abi-name category . action)
(define in-path
  (command-line
   #:once-each
   [("-o") file "output .S path" (out-path file)]
   [("--roundtrip") "assemble with clang --target=x86_64-unknown-linux-gnu and compare disassembly" (roundtrip? #t)]
   [("--dump-usedef") "print the use/def of every instruction" (dump-usedef? #t)]
   [("--dump-alloc") "print the virtual -> physical register mapping of every function" (dump-alloc? #t)]
   [("--abi") name "calling convention of the functions and of what they call (default: sysv)" (abi-choice (string->symbol name))]
   [("--format") name "object-file format of the output (default: elf)" (format-name (string->symbol name))]
   [("--sched") "schedule every function, not only the ones with .sched on" (scheduler-all? #t)]
   [("--sched-model") name "microarchitecture model of the scheduler, a name under data/ or a path (default: znver5)"
                      (sched-model-name name)]
   [("--suspicious-default") action "one action for every suspicious category (ignore, report or error) in place of the defaults of config/x86-diagnostics.rktd"
                             (suspicious-default (string->symbol action))]
   #:multi
   [("--sched-only") names "schedule these functions (comma-separated), whatever --sched says"
                     ;; the names are checked with the ones of ASMP_SCHED_ONLY, by the same rule
                     (scheduler-only (append (scheduler-only) (list names)))]
   [("--also") abi:format "one more variant of the module in the same output, e.g. win64:coff"
               (let ([m (regexp-match #rx"^([^:]+):([^:]+)$" abi:format)])
                 (unless m (eprintf "--also: expected ABI:FORMAT, got ~a\n" abi:format) (exit 1))
                 (more-variants (append (more-variants) (list (cons (string->symbol (cadr m)) (string->symbol (caddr m)))))))]
   [("--suspicious-in") abi:category=action "the action for one suspicious category in the variants of one calling convention, e.g. win64:physical-argument-moved=report"
                        (let ([m (regexp-match #rx"^([^:=]+):([^:=]+)=([^:=]+)$" abi:category=action)])
                          (unless m (eprintf "--suspicious-in: expected ABI:CATEGORY=ACTION, got ~a\n" abi:category=action) (exit 1))
                          (suspicious-overrides-in (append (suspicious-overrides-in)
                                                           (list (cons (string->symbol (cadr m)) (cons (string->symbol (caddr m)) (string->symbol (cadddr m))))))))]
   [("--suspicious") category=action "the action for one suspicious category, e.g. callee-saved-entry-read=ignore"
                     (let ([m (regexp-match #rx"^([^=]+)=([^=]+)$" category=action)])
                       (unless m (eprintf "--suspicious: expected CATEGORY=ACTION, got ~a\n" category=action) (exit 1))
                       (suspicious-overrides (append (suspicious-overrides) (list (cons (string->symbol (cadr m)) (string->symbol (caddr m)))))))]
   #:args (input) input))

;; ---- the scheduler's section config and the system that holds it
;; (the system is assembled once, here, so that the XED table is read once; the model file is
;; read by the scheduler component, and only when a function is actually scheduled)
(define (config-guarded thunk)
  (with-handlers ([exn:fail:rktasm:config? (lambda (e) (eprintf "~a\n" (exn-message e)) (exit 1))])
    (thunk)))
(define schedule-selection
  (config-guarded (lambda () (x86-schedule-selection-from-environment (scheduler-all?) (scheduler-only)))))
(define schedule-all? (car schedule-selection))
(define schedule-named (cdr schedule-selection))
(define schedule-config
  (config-guarded
   (lambda ()
     (x86-schedule-from-environment
      (default-x86-schedule (sched-model-name) (and (sched-model-name) "--sched-model"))))))
(install-x86-system! schedule-config)
;; A model named by hand - by --sched-model or by ASMP_SCHED_MODEL, which is why the test is on
;; the setting and not on the flag - is read now, whether or not anything is scheduled: the run
;; asked for that model, so a name that does not resolve is a mistake of this invocation, not of
;; the input. (The AArch64 side loads the model ASMP_SCHED_MODEL names at configuration time too,
;; driver/wiring.rkt.) The default model is left to the component's first use, so a run that does
;; not schedule reads no model file; x86/README.md says both halves of this.
(unless (equal? (x86-schedule-config-model-setting schedule-config) "x86-schedule.model")
  (void (config-guarded (lambda () (x86-schedule-model)))))

;; the variants asked for: (abi . object-format), the first from --abi and --format
(define the-variants
  (with-handlers ([exn:fail? (lambda (e) (eprintf "~a\n" (exn-message e)) (exit 1))])
    (for/list ([v (cons (cons (abi-choice) (format-name)) (more-variants))])
      (cons (load-x86-abi (build-path x86-config-dir "x86-abi.rktd") (car v))
            (load-x86-object-format (build-path x86-config-dir "x86-object-formats.rktd") (cdr v))))))
;; a message about one variant says which, when there is more than one
(define (variant-prefix abi) (if (null? (cdr the-variants)) "" (format "[~a] " (abi-name abi))))
(define current-variant-prefix (make-parameter ""))
;; one policy per calling convention among the variants: the overrides for all of them, then
;; the ones given for that convention (the last one for a category wins)
(define policies
  (with-handlers ([exn:fail? (lambda (e) (eprintf "~a\n" (exn-message e)) (exit 1))])
    (define table (load-diagnostic-table (build-path x86-config-dir "x86-diagnostics.rktd")))
    (define names (map (lambda (v) (abi-name (car v))) the-variants))
    (for ([o (suspicious-overrides-in)] #:unless (memq (car o) names))
      (error 'x86-diagnostics "--suspicious-in ~a:~a=~a: no variant of the output has the calling convention ~a (variants: ~a)"
             (car o) (cadr o) (cddr o) (car o) (string-join (map symbol->string names) " ")))
    (for/hasheq ([n (remove-duplicates names)])
      (values n (make-diagnostic-policy table (suspicious-default)
                                        (append (suspicious-overrides)
                                                (for/list ([o (suspicious-overrides-in)] #:when (eq? (car o) n)) (cdr o))))))))
;; A diagnosis of the input (from the parser or the allocator) is printed as one line; any
;; other exception is a defect of this program and is printed as one, with the stage it came from.
(define (report-failure stage e)
  (define m (exn-message e))
  ;; (the parser, the macro expander and the .for unroller raise plain errors under these names)
  (if (or (exn:fail:x86-alloc? e) (regexp-match? #rx"^(x86-parse|x86-macro|unroll): " m))
      (eprintf "~a~a: error: ~a\n~a" (current-variant-prefix) in-path m (if (exn:fail:x86-alloc? e) (diagnostic-note-line (exn:fail:x86-alloc-diagnostic e)) ""))
      (eprintf "~a: internal error while ~a (a defect of rktasm, not a diagnosis of the input): ~a\n" in-path stage m))
  (exit 1))
(define (guarded stage thunk)
  (with-handlers ([exn:fail? (lambda (e) (report-failure stage e))]) (thunk)))
;; whatever is raised outside a guarded stage
(uncaught-exception-handler
 (let ([old (uncaught-exception-handler)])
   (lambda (e) (if (exn:fail? e) (report-failure "checking the input" e) (old e)))))
;; (the system's message for a file error has several lines)
(define (one-line s) (regexp-replace* #px"\\s*\n\\s*" s "; "))
;; an input that cannot be read is a mistake of the command line, not a defect of this program
(define parsed-items    ; the scheduling pass below replaces the functions it reorders
  (guarded "parsing"
           (lambda ()
             (with-handlers ([exn:fail:filesystem?
                              (lambda (e) (eprintf "~a: error: cannot read the input file: ~a\n" in-path (one-line (exn-message e))) (exit 1))])
               (cond [(directory-exists? in-path) (raise (make-exn:fail:filesystem "it is a directory" (current-continuation-marks)))]
                     [(not (file-exists? in-path)) (raise (make-exn:fail:filesystem "no such file" (current-continuation-marks)))])
               (parse-file in-path)))))
(define items parsed-items)

;; ---- validation: every instruction must match a form; record use/def
(define errors 0)
(define (err line fmt . args)
  (set! errors (add1 errors))
  (eprintf "~a:~a: ~a\n" in-path line (apply format fmt args)))
(define jumps '(jmp jo jno jb jc jnae jae jnb jnc je jz jne jnz jbe jna ja jnbe js jns jp jpe jnp jpo jl jnge jge jnl jle jng jg jnle jrcxz jecxz loop loope loopne))
(for ([it items] #:when (fn? it))
  (define labels (for/list ([x (fn-body it)] #:when (label? x)) (label-name x)))
  (for ([x (fn-body it)] #:when (and (instr? x) (not (eq? (instr-mnemonic x) '.directive))))
    (define mn (instr-mnemonic x))
    (define ops (instr-ops x))
    (cond
      [(and (eq? mn 'call) (pair? ops) (eq? (car (car ops)) 'label)) (void)]   ; .call NAME(...), expanded by the allocator
      [(and (memq mn jumps) (= 1 (length ops)) (eq? (car (car ops)) 'label))
       (unless (memq (cadr (car ops)) labels) (err (instr-line x) "unknown label ~a" (cadr (car ops))))]
      [(null? (spec-forms mn)) (err (instr-line x) "unknown mnemonic ~a" mn)]
      [else
       (define f (match-form mn ops))
       (cond
         [(not f) (err (instr-line x) "no operand form of ~a matches ~a~a" mn (instr-text x)
                       (cond [(or (operand-width-problem mn ops) (decorator-problem mn ops) (memory-size-problem mn ops)) => (lambda (why) (format " (~a)" why))]
                             [else ""]))]
         [(dump-usedef?)
          (define-values (u d fr fw) (instr-use-def f ops))
          (printf "~a: ~a | isa ~a | uses ~a defs ~a flags-r ~a flags-w ~a\n" (instr-line x) (instr->text x) (form-isa-set f)
                  (map operand->text u) (map operand->text d) fr fw)])])))
(when (> errors 0) (eprintf "~a error(s)\n" errors) (exit 1))

;; ---- scheduling: reorders the instructions inside each region of a function, before
;; allocation and once for every variant (x86/util/schedule.rkt). A function is scheduled when
;; it says `.sched on`, or when --sched / --sched-only (ASMP_SCHED / ASMP_SCHED_ONLY) names it
;; and it does not say `.sched off`. Nothing is scheduled by default, so regenerated .S files
;; of kernels that do not ask for it stay byte-identical.
(for ([n schedule-named]
      #:unless (for/or ([it parsed-items]) (and (fn? it) (eq? (fn-name it) n))))
  (eprintf "~a: error: --sched-only ~a: this file has no function ~a\n" in-path n n)
  (set! errors (add1 errors)))
(when (> errors 0) (eprintf "~a error(s)\n" errors) (exit 1))
(define (schedule-function? f)
  (case (fn-schedule-request f)
    [(on) #t]
    [(off) #f]
    [else (or schedule-all? (and (memq (fn-name f) schedule-named) #t))]))
;; The model file is read here, before the pass runs: a missing or malformed model file is a
;; configuration error of this run (a file that did not get installed, a merge left over), not a
;; defect of rktasm, and inside `guarded` below it would be reported as one.
(when (for/or ([it parsed-items]) (and (fn? it) (schedule-function? it)))
  (void (config-guarded (lambda () (x86-schedule-model)))))
(set! parsed-items
      (for/list ([it parsed-items])
        (if (and (fn? it) (schedule-function? it))
            (guarded (format "scheduling ~a" (fn-name it)) (lambda () (x86-schedule-function it)))
            it)))

;; ---- register allocation (virtual -> physical); functions without vregs pass through unchanged
(define (allocate-items the-abi)
  (for/list ([it parsed-items])
    (cond
      [(fn? it)
       (define r (guarded (format "allocating registers for ~a" (fn-name it)) (lambda () (allocate-fn it the-abi))))
       (define in-path* (format "~a~a" (variant-prefix the-abi) in-path))
       (for ([d (alloc-result-diagnostics r)])
         (case (diagnostic-action (hash-ref policies (abi-name the-abi)) d)
           [(report) (eprintf "~a: suspicious: ~a\n" in-path* (diagnostic->string d))]
           [(error) (set! errors (add1 errors)) (eprintf "~a: error: ~a\n" in-path* (diagnostic->string d))]
           [else (void)]))
       (when (and (dump-alloc?) (pair? (alloc-result-mapping r)))
         (printf "~a: ~a\n" (fn-name it)
                 (string-join (for/list ([m (alloc-result-mapping r)]) (format "~a=~a" (car m) (cdr m))) " ")))
       (when (and (dump-alloc?) (pair? (alloc-result-spills r)))
         (printf "~a: spilled ~a\n" (fn-name it)
                 (string-join (for/list ([s (alloc-result-spills r)]) (format "~a@~a" (car s) (cdr s))) " ")))
       (define out (alloc-result-fn r))
       ;; registers 16-31 (from .simd avx512) need an EVEX form of the instruction
       (for ([x (fn-body out)] #:when (and (instr? x) (not (eq? (instr-mnemonic x) '.directive))))
         (define ops (instr-ops x))
         (when (and (operands-need-evex? ops) (not (memq (instr-mnemonic x) jumps)))
           (define f (match-form (instr-mnemonic x) ops))
           (unless (and f (form-evex? f))
             (err (instr-line x) "~a has no EVEX form for registers 16-31: ~a (use the AVX-512 mnemonic, e.g. vpxorq for vpxor)"
                  (instr-mnemonic x) (instr->text x)))))
       out]
      [else it])))
;; (items abi object-format) per variant
(define variants
  (for/list ([v the-variants])
    (list (parameterize ([current-variant-prefix (variant-prefix (car v))]) (allocate-items (car v))) (car v) (cdr v))))
(set! items (car (car variants)))   ; what --roundtrip reads back: the first variant
(when (> errors 0) (eprintf "~a error(s)\n" errors) (exit 1))

;; ---- emit
(define text (guarded "emitting" (lambda () (with-output-to-string (lambda () (emit-variants variants (current-output-port) #:provenance (format "source ~a" (let-values ([(b n d) (split-path in-path)]) n))))))))
(cond
  ;; an output that cannot be written is a mistake of the command line as well
  [(out-path) (with-handlers ([exn:fail:filesystem?
                               (lambda (e) (eprintf "~a: error: cannot write the output file ~a: ~a\n" in-path (out-path) (one-line (exn-message e))) (exit 1))])
                (when (directory-exists? (out-path)) (raise (make-exn:fail:filesystem "it is a directory" (current-continuation-marks))))
                (call-with-output-file (out-path) #:exists 'truncate (lambda (o) (display text o))))]
  [else (display text)])

;; ---- round trip
;; Every variant on its own: its text is assembled for the target of its object format
;; (config/x86-object-formats.rktd) and read back, and the mnemonics the disassembler shows
;; are compared with the ones the emitter wrote - all of them, the prologue and the epilogue
;; of the variant's calling convention included (the emitter reports each instruction as it
;; writes it). Padding (nop forms) is left out on both sides, and so is xchg, which is how
;; some paddings are shown. A variant that cannot be checked here - no assembler for its
;; target, no disassembler - is reported as not checked, and the exit status says so.
;; Exit status: 3 a variant differs, 2 the assembler refused a variant, 4 a variant was not
;; checked, 0 every variant was checked and agrees.
(when (roundtrip?)
  (define (label v) (if (null? (cdr variants)) "" (format "[~a/~a] " (abi-name (cadr v)) (object-format-name (caddr v)))))
  (define clang (find-executable-path "clang"))
  (define objdump (or (find-executable-path "llvm-objdump")
                      (let* ([xcrun (find-executable-path "xcrun")]
                             [p (if xcrun
                                    (string-trim (with-output-to-string
                                                   (lambda () (parameterize ([current-error-port (open-output-nowhere)]) (system* xcrun "--find" "llvm-objdump")))))
                                    "")])
                        (and (not (string=? p "")) (file-exists? p) p))
                      (find-executable-path "objdump")))
  (define (padding? m) (regexp-match? #rx"^(nop|data16|cs|xchg)" (symbol->string m)))
  (define (norm m)
    (string->symbol (regexp-replace #rx"^vpcmp(eq|lt|le|neq|nlt|nle)(u?)([bwdq])$"
                                    (regexp-replace #rx"^(j[a-z]+)$" (symbol->string (canonical-mnemonic m)) "jcc")
                                    "vpcmp\\2\\3")))
  (define results
    (for/list ([v variants])
      (define written '())
      (define vtext
        (parameterize ([current-instruction-listener (lambda (m) (set! written (cons m written)))])
          (with-output-to-string (lambda () (emit-variants (list v) (current-output-port))))))
      (define want (for/list ([m (reverse written)] #:unless (or (eq? m '.directive) (padding? m))) (norm m)))
      (define target (object-format-assembler-target (caddr v)))
      (cond
        [(not clang) (eprintf "roundtrip: ~aNOT CHECKED: no clang on this machine\n" (label v)) 'unchecked]
        [(not objdump) (eprintf "roundtrip: ~aNOT CHECKED: no llvm-objdump or objdump on this machine\n" (label v)) 'unchecked]
        [else
         (define tmp (make-temporary-file "rktasm-x86-~a.S"))
         (define obj (path-replace-extension tmp #".o"))
         (call-with-output-file tmp #:exists 'truncate (lambda (o) (display vtext o)))
         (define cerr (open-output-string))
         (define ok (parameterize ([current-error-port cerr])
                      (system* clang (string-append "--target=" target) "-c" (path->string tmp) "-o" (path->string obj))))
         (define result
           (cond
             [(and (not ok) (regexp-match? #rx"unknown target|No available targets|unable to create target|unsupported option '--target" (get-output-string cerr)))
              (eprintf "roundtrip: ~aNOT CHECKED: this clang has no assembler for ~a\n" (label v) target) 'unchecked]
             [(not ok) (eprintf "roundtrip: ~aclang rejected the output\n~a" (label v) (get-output-string cerr)) 'rejected]
             [else
              (define dis (with-output-to-string (lambda () (system* objdump "-d" "--x86-asm-syntax=intel" "--no-show-raw-insn" (path->string obj)))))
              (define got (for/list ([l (string-split dis "\n")]
                                     #:when (regexp-match #px"^\\s*[0-9a-f]+:\\s+\\S" l)
                                     #:unless (padding? (string->symbol (cadr (regexp-match #px"^\\s*[0-9a-f]+:\\s+(\\S+)" l)))))
                            (norm (string->symbol (cadr (regexp-match #px"^\\s*[0-9a-f]+:\\s+(\\S+)" l))))))
              (cond
                [(equal? want got) (eprintf "roundtrip: ~aOK (~a instructions assembled and read back)\n" (label v) (length want)) 'ok]
                [else
                 (eprintf "roundtrip: ~aMISMATCH emitted ~a vs read back ~a\n" (label v) (length want) (length got))
                 (for/first ([x want] [y got] [i (in-naturals)] #:unless (eq? x y)) (eprintf "  first difference at #~a: ~a vs ~a\n" i x y))
                 'mismatch])]))
         (when (file-exists? tmp) (delete-file tmp))
         (when (file-exists? obj) (delete-file obj))
         result])))
  (cond [(memq 'mismatch results) (exit 3)]
        [(memq 'rejected results) (exit 2)]
        [(memq 'unchecked results) (exit 4)]))

#lang racket/base
(require "wiring-x86.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)
;; rktasm/x86 driver: parse -> validate against the XED-derived spec -> emit GAS Intel .S
;;   racket driver/x86-as.rkt [-o out.S] [--roundtrip] [--assembler NAME] [--disassembler NAME]
;;                            [--tool-timeout SECONDS] [--dump-usedef] [--dump-alloc] [--abi NAME] [--format NAME]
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
;; --roundtrip assembles every variant for the target of its object format (no execution) and
;; checks that the disassembler reads back the mnemonic sequence the emitter wrote. The two
;; programs come from config/x86-toolchains.rktd and are chosen independently (clang + llvm-objdump
;; or gcc + GNU objdump, among what is installed); --assembler and --disassembler force one.
(require racket/cmdline racket/string racket/list racket/match racket/port
         (only-in "wiring-x86.rkt" default-x86-schedule x86-schedule-from-environment
                  x86-schedule-selection-from-environment install-x86-system!)
         (only-in "../system/util/config.rkt" exn:fail:rktasm:config? x86-schedule-config-model-setting)
         (only-in "../x86/util/schedule.rkt" x86-schedule-function x86-schedule-model)
         "../x86/component/parse.rkt" "../x86/component/spec.rkt" "../x86/component/abi.rkt" "../x86/component/object-format.rkt" "../x86/component/diag.rkt" "../x86/component/toolchain.rkt" "../x86/util/diag-policy.rkt" "../x86/util/emit.rkt" "../x86/util/regalloc.rkt" "../x86/util/operand-check.rkt" "../x86/util/data-file.rkt" "../x86/util/toolchain.rkt")

(define out-path (make-parameter #f))
(define roundtrip? (make-parameter #f))
(define assembler-choice (make-parameter #f))      ; #f: the first usable entry of the table
(define disassembler-choice (make-parameter #f))
(define tool-timeout-override (make-parameter #f)) ; #f: each entry's own `timeout`
(define dump-usedef? (make-parameter #f))
(define dump-alloc? (make-parameter #f))
(define abi-choice (make-parameter 'sysv))
(define format-name (make-parameter 'elf))
(define more-variants (make-parameter '()))   ; (abi-name . format-name), in command-line order
;; the data the conventions and the default actions are read from: the config directory the
;; wiring chose (ASMP_X86_CONFIG where set, config/ otherwise), the same one the components read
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
   [("--roundtrip") "assemble every variant for the target of its object format and compare the disassembly" (roundtrip? #t)]
   [("--assembler") name "which assembler of config/x86-toolchains.rktd --roundtrip uses (default: the first one installed)"
                    (assembler-choice (string->symbol name))]
   [("--disassembler") name "which disassembler of config/x86-toolchains.rktd --roundtrip uses (default: the first one installed)"
                       (disassembler-choice (string->symbol name))]
   [("--tool-timeout") seconds "seconds each program of --roundtrip gets, in place of the timeout of its entry"
                       (let ([n (string->number seconds)])
                         (unless (and n (real? n) (> n 0)) (eprintf "--tool-timeout: expected a positive number of seconds, got ~a\n" seconds) (exit 1))
                         (tool-timeout-override n))]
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

;; A file of the config directory the driver itself reads. A missing one is the same environment
;; failure the components report (x86/util/data-file.rkt): the directory ASMP_X86_CONFIG named
;; does not hold it, or the checkout is incomplete. Checked here because these are read before
;; anything of the input is, so there is no stage to blame.
(define (config-file name what)
  (define p (build-path x86-config-dir name))
  (unless (file-exists? p)
    (raise-x86-config-missing what p #:found (if (directory-exists? p) 'directory 'nothing)))
  p)
;; a failure while reading that data, before the input is touched: the data-file kind gets the
;; wording of the other drivers, the rest is the message of whoever raised it (a validation error
;; of the data, an unknown --abi, ...)
(define (fail-reading-config e)
  (if (exn:fail:x86-data? e)
      (eprintf "rktasm/x86: ~a\n" (exn-message e))
      (eprintf "~a\n" (exn-message e)))
  (exit 1))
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
  (with-handlers ([exn:fail? fail-reading-config])
    (for/list ([v (cons (cons (abi-choice) (format-name)) (more-variants))])
      (cons (load-x86-abi (config-file "x86-abi.rktd" "calling-convention table") (car v))
            (load-x86-object-format (config-file "x86-object-formats.rktd" "object-format table") (cdr v))))))
;; a message about one variant says which, when there is more than one
(define (variant-prefix abi) (if (null? (cdr the-variants)) "" (format "[~a] " (abi-name abi))))
(define current-variant-prefix (make-parameter ""))
;; one policy per calling convention among the variants: the overrides for all of them, then
;; the ones given for that convention (the last one for a category wins)
(define policies
  (with-handlers ([exn:fail? fail-reading-config])
    (define table (load-diagnostic-table (config-file "x86-diagnostics.rktd" "diagnostic table")))
    (define names (map (lambda (v) (abi-name (car v))) the-variants))
    (for ([o (suspicious-overrides-in)] #:unless (memq (car o) names))
      (error 'x86-diagnostics "--suspicious-in ~a:~a=~a: no variant of the output has the calling convention ~a (variants: ~a)"
             (car o) (cadr o) (cddr o) (car o) (string-join (map symbol->string names) " ")))
    (for/hasheq ([n (remove-duplicates names)])
      (values n (make-diagnostic-policy table (suspicious-default)
                                        (append (suspicious-overrides)
                                                (for/list ([o (suspicious-overrides-in)] #:when (eq? (car o) n)) (cdr o))))))))
;; Three kinds of failure, told apart by the type of the exception:
;;   a diagnosis of the input (parser, macro expander, .for unroller, allocator): one line that
;;     names the input file;
;;   a generated table that is not there (exn:fail:x86-data, x86/util/data-file.rkt): the
;;     checkout is incomplete, which is about the environment and not about the input, so the
;;     message names the file and the command that writes it and does not blame either side;
;;   anything else: a defect of this program, printed as one, with the stage it came from.
(define (report-failure stage e)
  (define m (exn-message e))
  ;; (the parser, the macro expander and the .for unroller raise plain errors under these names)
  (cond
    [(exn:fail:x86-data? e) (eprintf "rktasm/x86: ~a\n" m)]
    [(or (exn:fail:x86-alloc? e) (regexp-match? #rx"^(x86-parse|x86-macro|unroll): " m))
     (eprintf "~a~a: error: ~a\n~a" (current-variant-prefix) in-path m (if (exn:fail:x86-alloc? e) (diagnostic-note-line (exn:fail:x86-alloc-diagnostic e)) ""))]
    [else (eprintf "~a: internal error while ~a (a defect of rktasm, not a diagnosis of the input): ~a\n" in-path stage m)])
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
;; some paddings are shown. Condition codes are compared: both sides go through the one
;; spelling XED gives each condition (x86/util/spec.rkt), so a `je` read back as `jne` is a
;; difference and not a spelling.
;;
;; The two programs are data (config/x86-toolchains.rktd): the first entry of each kind whose
;; program is installed and answers for the right target, which is clang and llvm-objdump
;; unless --assembler / --disassembler say otherwise. They are chosen independently, so a
;; machine with gcc and GNU objdump and no clang runs the same check through those
;; (gcc has no --target: its own -dumpmachine has to be the variant's target, and a target
;; other than the machine's needs that target's cross gcc).
;;
;; A variant that cannot be checked - no program for its target, a program that has no back end
;; for it, a program cut off for passing its time limit, a disassembler that fails on the object -
;; is reported as not checked, with every candidate that was looked at and what it was, and the
;; exit status says so. It is never reported as agreeing.
;;
;; A program that warns about the emitted text and assembles it anyway keeps its exit status 0,
;; so nothing above shows it. What the two programs printed on the way to a success is reported
;; under the diagnostic level for possibly confusing code: printed with the program that said it,
;; and left out of the exit status, because the text did assemble and read back.
;; Exit status: 3 a variant differs, 2 the assembler refused a variant, 5 no variant was checked
;; at all (--roundtrip did nothing on this machine), 4 some variants were checked and some were
;; not, 0 every variant was checked and agrees. 5 is told apart from 4 because the caller may
;; decide that a partial check is enough for its machine (regen-x86.sh RT_UNCHECKED=warn, for a
;; machine whose gcc assembles for one of the two targets); no check at all is never enough, so
;; that decision must not be able to turn a run that checked nothing into a passing one.
(when (roundtrip?)
  (define (label v) (if (null? (cdr variants)) "" (format "[~a/~a] " (abi-name (cadr v)) (object-format-name (caddr v)))))
  (define tools
    (with-handlers ([exn:fail? fail-reading-config])
      (load-x86-toolchain-table (config-file "x86-toolchains.rktd" "round-trip toolchain table"))))
  ;; A name that is in no entry is a mistake on the command line, not a fact about this machine:
  ;; it is an error here and not one more variant reported as not checked, so a typo in the
  ;; kernel-maintenance script cannot turn the check off and still look like a missing program.
  (for ([choice (list (cons 'assembler (assembler-choice)) (cons 'disassembler (disassembler-choice)))]
        #:when (cdr choice))
    (define known (for/list ([t tools] #:when (eq? (tool-kind t) (car choice))) (symbol->string (tool-name t))))
    (unless (member (symbol->string (cdr choice)) known)
      (eprintf "--~a: config/x86-toolchains.rktd has no ~a named ~a (known: ~a)\n"
               (car choice) (car choice) (cdr choice) (string-join known " "))
      (exit 1)))
  (define (not-checked v why reasons)
    (eprintf "roundtrip: ~aNOT CHECKED: ~a\n" (label v) why)
    (for ([r reasons]) (eprintf "  ~a\n" r))
    'unchecked)
  (define results
    (for/list ([v variants])
      (define written '())
      (define vtext
        (parameterize ([current-instruction-listener (lambda (m) (set! written (cons m written)))])
          (with-output-to-string (lambda () (emit-variants (list v) (current-output-port))))))
      (define want (emitted-mnemonics (reverse written)))
      (define target (object-format-assembler-target (caddr v)))
      (define-values (asm asm-why) (select-x86-assembler tools target #:only (assembler-choice) #:timeout (tool-timeout-override)))
      (define-values (dis dis-why) (select-x86-disassembler tools target #:only (disassembler-choice) #:timeout (tool-timeout-override)))
      (cond
        [(not asm) (not-checked v (format "no assembler of config/x86-toolchains.rktd produces ~a on this machine" target) asm-why)]
        [(not dis) (not-checked v "no disassembler of config/x86-toolchains.rktd is on this machine" dis-why)]
        [else
         (define-values (outcome detail got) (x86-assemble-and-read asm dis target vtext #:timeout (tool-timeout-override)))
         (case outcome
           [(unsupported-target)
            (not-checked v (format "~a has no assembler for ~a" (chosen-tool-shown asm) target) (list (string-trim detail)))]
           [(timeout read-back-failed) (not-checked v detail '())]
           [(rejected)
            (eprintf "roundtrip: ~a~a rejected the output\n~a" (label v) (chosen-tool-shown asm) detail)
            'rejected]
           [(ok)
            (define diff (first-mnemonic-difference want got))
            (define verdict
              (cond
                [(not diff)
                 (eprintf "roundtrip: ~aOK (~a instructions assembled by ~a and read back by ~a)\n"
                          (label v) (length want) (chosen-tool-shown asm) (chosen-tool-shown dis))
                 'ok]
                [else
                 (eprintf "roundtrip: ~aMISMATCH emitted ~a vs read back ~a (assembled by ~a, read back by ~a)\n"
                          (label v) (length want) (length got) (chosen-tool-shown asm) (chosen-tool-shown dis))
                 (eprintf "  first difference at #~a: ~a vs ~a\n" (car diff) (cadr diff) (caddr diff))
                 'mismatch]))
            ;; What a program printed while still succeeding: a warning from the assembler leaves
            ;; its exit status 0, so nothing above would show it. It is not an error - the text
            ;; assembled and read back - but it is a program saying the emitted code may read as
            ;; something else than it is, which is the diagnostic level for possibly confusing
            ;; code: printed, named, and not folded into the exit status.
            (unless (string=? detail "")
              (eprintf "roundtrip: ~apossibly confusing code: a program printed this while accepting the output\n" (label v))
              (for ([l (string-split detail "\n")]) (eprintf "  ~a\n" l)))
            verdict]
           [else
            ;; x86-assemble-and-read answers with one of the above; a new answer is a change in
            ;; the component that this driver has not been taught, and saying so is better than
            ;; letting `case` give void and the variant count as one more that was not checked
            (error 'x86-as "internal error: the round trip of ~a~a answered ~s, which this driver does not know"
                   (label v) (object-format-name (caddr v)) outcome)])])))
  (cond [(memq 'mismatch results) (exit 3)]
        [(memq 'rejected results) (exit 2)]
        [(not (memq 'ok results))
         (eprintf "roundtrip: nothing was checked: not one of the ~a variant(s) could be assembled and read back here\n" (length results))
         (exit 5)]
        [(memq 'unchecked results) (exit 4)]))

#lang racket/base
(require "../../driver/wiring-x86.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)
;; Checks of the round trip's toolchain layer (x86/util/toolchain.rkt, x86/component/toolchain.rkt)
;; and of config/x86-toolchains.rktd:
;;   racket test/x86/roundtrip-tests.rkt
;; The pure part needs no outside program at all. Whether a program is found on this machine is
;; reported, not required: the point of the check below is that a machine without one is told so,
;; never that it passes.
(require rackunit racket/string racket/list racket/port racket/file racket/system racket/runtime-path
         "../../x86/util/toolchain.rkt" "../../x86/component/toolchain.rkt"
         "../../x86/component/object-format.rkt" "../../x86/component/spec.rkt")

(define failures 0)
(current-check-handler (let ([h (current-check-handler)]) (lambda (e) (set! failures (add1 failures)) (h e))))

(define config-dir x86-config-dir)
(define toolchains-file (build-path config-dir "x86-toolchains.rktd"))
(define formats-file (build-path config-dir "x86-object-formats.rktd"))

;; ---------------------------------------------------------------- the committed table
(define tools (load-x86-toolchain-table toolchains-file))
(check-true (>= (length (for/list ([t tools] #:when (eq? (tool-kind t) 'assembler)) t)) 2))
(check-true (>= (length (for/list ([t tools] #:when (eq? (tool-kind t) 'disassembler)) t)) 2))
;; the order of the file is the default preference, and it is the documented one
(check-equal? (for/list ([t tools] #:when (eq? (tool-kind t) 'assembler)) (tool-name t)) '(llvm gnu))
(check-equal? (for/list ([t tools] #:when (eq? (tool-kind t) 'disassembler)) (tool-name t)) '(llvm-objdump gnu-objdump))

;; clang takes the target as an argument, gcc does not: it has to be checked with -dumpmachine
(define (assembler-named n) (for/first ([t tools] #:when (and (eq? (tool-kind t) 'assembler) (eq? (tool-name t) n))) t))
(check-equal? (assembler-tool-target (assembler-named 'llvm)) 'argument)
(check-equal? (assembler-tool-target (assembler-named 'gnu)) 'program)
;; the GNU entry must not pass a target option to gcc, which has none
(check-false (for/or ([a (assembler-tool-args (assembler-named 'gnu))]) (string-contains? a "{target}")))

;; every target of the object-format table can be filled into every entry's program names and
;; arguments (a {target} that no entry fills would leave a placeholder in a command line)
(for* ([fmt '(elf coff)]
       [t tools])
  (define target (object-format-assembler-target (load-x86-object-format formats-file fmt)))
  (define cmd (if (assembler-tool? t)
                  (assembler-command t #:target target #:in "in.S" #:out "out.o")
                  (disassembler-command t #:obj "out.o")))
  (check-false (for/or ([a (append cmd (for/list ([n (tool-programs t)]) (fill-placeholders n (list (cons 'target target)))))])
                 (and (regexp-match? #rx"[{][a-z]+[}]" a) (format "~a ~a: ~a" (tool-kind t) (tool-name t) a)))))

;; ---------------------------------------------------------------- the check of the data
(define (reading d) (with-handlers ([exn:fail? exn-message]) (datum->x86-tool d) 'no-error))
(define good-asm '(assembler x (description "d") (program "p") (version "v") (args "-c" "{in}" "-o" "{out}") (target program) (unsupported-target "") (timeout 5)))
(check-equal? (reading good-asm) 'no-error)
(define (variant replace) (cons (car good-asm) (cons (cadr good-asm) (replace (cddr good-asm)))))
(define (without field) (variant (lambda (fs) (filter (lambda (f) (not (eq? (car f) field))) fs))))
(define (with-field f) (variant (lambda (fs) (cons f (filter (lambda (g) (not (eq? (car g) (car f)))) fs)))))
;; a missing field, an unknown field, a field twice
(check-regexp-match #rx"missing field version" (reading (without 'version)))
(check-regexp-match #rx"unknown field colour" (reading (with-field '(colour "red"))))
(check-regexp-match #rx"field args given twice" (reading (append good-asm '((args "{in}" "{out}")))))
;; the placeholders a command line has to carry, and the two ways of naming a target
(check-regexp-match #rx"[{]in[}]" (reading (with-field '(args "-c" "{out}"))))
(check-regexp-match #rx"[{]out[}]" (reading (with-field '(args "-c" "{in}"))))
(check-regexp-match #rx"[{]target[}] is not among the arguments"
                    (reading (with-field '(target argument))))
(check-regexp-match #rx"takes no target option"
                    (reading (variant (lambda (fs) (cons '(args "--target={target}" "-c" "{in}" "-o" "{out}") (filter (lambda (f) (not (eq? (car f) 'args))) fs))))))
(check-regexp-match #rx"expected argument or program" (reading (with-field '(target guess))))
(check-regexp-match #rx"positive number of seconds" (reading (with-field '(timeout 0))))
;; a pattern that does not compile is caught when the file is read, not when a program answers
(check-regexp-match #rx"is not a regular expression" (reading (with-field '(version "a(b"))))
;; a disassembler needs {obj} and a group for the mnemonic
(define good-dis '(disassembler y (description "d") (program "p") (version "v") (args "-d" "{obj}") (instruction-line "^(\\S+)") (mnemonic-rewrite) (timeout 5)))
(check-equal? (reading good-dis) 'no-error)
(check-regexp-match #rx"[{]obj[}]" (reading (list* (car good-dis) (cadr good-dis) '(args "-d") (filter (lambda (f) (not (eq? (car f) 'args))) (cddr good-dis)))))
(check-regexp-match #rx"no group for the mnemonic"
                    (reading (list* (car good-dis) (cadr good-dis) '(instruction-line "^\\S+") (filter (lambda (f) (not (eq? (car f) 'instruction-line))) (cddr good-dis)))))
(check-regexp-match #rx"expected [(]REGEX REPLACEMENT[)]"
                    (reading (list* (car good-dis) (cadr good-dis) '(mnemonic-rewrite (a b c)) (filter (lambda (f) (not (eq? (car f) 'mnemonic-rewrite))) (cddr good-dis)))))
;; the table as a whole: one kind missing is a mistake in the file, not one variant's problem
(check-regexp-match #rx"no disassembler entry"
                    (with-handlers ([exn:fail? exn-message]) (x86-tool-table-check (list (datum->x86-tool good-asm)) "t.rktd")))
(check-regexp-match #rx"assembler x is defined twice"
                    (with-handlers ([exn:fail? exn-message])
                      (x86-tool-table-check (list (datum->x86-tool good-asm) (datum->x86-tool good-asm) (datum->x86-tool good-dis)) "t.rktd")))

;; ---------------------------------------------------------------- target triples
;; the CPU and the system decide; the vendor and the environment tokens do not
(check-true (triples-agree? "x86_64-redhat-linux" "x86_64-unknown-linux-gnu"))
(check-true (triples-agree? "x86_64-pc-linux-gnu" "amd64-unknown-linux-musl"))
(check-true (triples-agree? "x86_64-w64-mingw32" "x86_64-pc-windows-gnu"))
;; a different system or a different CPU does not
(check-false (triples-agree? "x86_64-redhat-linux" "x86_64-pc-windows-gnu"))
(check-false (triples-agree? "arm64-apple-darwin27.2.0" "x86_64-unknown-linux-gnu"))
(check-false (triples-agree? "x86_64-apple-darwin24" "x86_64-unknown-linux-gnu"))
(check-false (triples-agree? "i686-pc-linux-gnu" "x86_64-unknown-linux-gnu"))
;; a system no token names is never guessed at: the answer is "no", and the caller reports it
(check-false (triple-system "x86_64-unknown-elfish"))
(check-false (triples-agree? "x86_64-unknown-elfish" "x86_64-unknown-linux-gnu"))
(check-regexp-match #rx"not named by any token" (triple-describe "x86_64-unknown-elfish"))
(check-equal? (triple-cpu "x86_64-unknown-linux-gnu") "x86-64")
(check-equal? (triple-system "arm64-apple-darwin27.2.0") 'darwin)

;; ---------------------------------------------------------------- mnemonic sequences
(define llvm-dis (for/first ([t tools] #:when (eq? (tool-name t) 'llvm-objdump)) t))
(define gnu-dis (for/first ([t tools] #:when (eq? (tool-name t) 'gnu-objdump)) t))
(define (mnemonics-of t text) (disassembly-mnemonics text t))
;; the layout both disassemblers print, with the headers and the symbol lines they put around it
(define sample "\nx.o:\tfile format elf64-x86-64\n\nDisassembly of section .text:\n\n0000000000000000 <f>:\n   0:\tpush   rbp\n   4:\tje     10 <f+0x10>\n   a:\tnop    WORD PTR [rax+rax*1+0x0]\n  10:\tret\n")
(check-equal? (mnemonics-of gnu-dis sample) '(push jz ret))     ; je = jz, the nop padding is dropped
(check-equal? (mnemonics-of llvm-dis sample) '(push jz ret))
;; a conditional jump keeps its condition: the old check collapsed every j* to one token, so a
;; je read back as jne looked the same
(check-not-equal? (mnemonics-of gnu-dis "   0:\tje 10\n") (mnemonics-of gnu-dis "   0:\tjne 10\n"))
;; the spellings that fold an imm8 into the mnemonic are the same instruction, and only those
(check-equal? (mnemonics-of llvm-dis "   0:\tvpcmpltuq k1,zmm8,zmm2\n") '(vpcmpuq))
(check-equal? (mnemonics-of gnu-dis "   0:\tvpcmpltuq k1,zmm8,zmm2\n") '(vpcmpuq))
(check-equal? (mnemonics-of gnu-dis "   0:\tvpclmullqlqdq zmm0,zmm1,zmm2\n") '(vpclmulqdq))
(check-equal? (mnemonics-of gnu-dis "   0:\tpclmulhqhqdq xmm0,xmm1\n") '(pclmulqdq))
;; vpcmpeqb and vpcmpgtb are instructions of their own and are not rewritten into vpcmpb/vpcmpgtb
(check-equal? (mnemonics-of gnu-dis "   0:\tvpcmpeqb xmm0,xmm1,xmm2\n") '(vpcmpeqb))
(check-equal? (mnemonics-of gnu-dis "   0:\tvpcmpgtb xmm0,xmm1,xmm2\n") '(vpcmpgtb))
;; what a rewrite may never do: name a mnemonic the emitter can write. Every rewritten spelling
;; of the committed table has to be one the instruction table does not know, or the rewrite could
;; turn a real instruction into another real one.
(let ([folded '(vpcmpltuq vpcmpleb vpcmpnequd vpcmpequb vpclmullqlqdq vpclmulhqhqdq pclmullqhqdq)])
  (for ([t (list llvm-dis gnu-dis)])
    (for ([m folded])
      (define out (mnemonics-of t (format "   0:\t~a x,y\n" m)))
      (check-true (or (equal? out (list m))                      ; this disassembler does not rewrite it
                      (null? (spec-forms m)))                    ; or the emitter cannot write it anyway
                  (format "~a rewrites ~a, which is a mnemonic of the instruction table" (tool-name t) m)))))

;; the emitter's side: directives and padding out, condition spelling in
(check-equal? (emitted-mnemonics '(push .directive jne nop xchg vpcmpuq ret)) '(push jnz vpcmpuq ret))

;; what a program printed while succeeding: nothing to report when it printed nothing, and the
;; program is named when it did
(check-equal? (program-notes "/usr/bin/gcc" "") "")
(check-equal? (program-notes "/usr/bin/gcc" "  \n ") "")
(check-equal? (program-notes "/usr/bin/gcc" "x.S: Assembler messages:\nx.S:3: Warning: stray\n")
              "/usr/bin/gcc printed:\nx.S: Assembler messages:\nx.S:3: Warning: stray\n")

;; where two sequences first differ, including one being shorter
(check-false (first-mnemonic-difference '(a b c) '(a b c)))
(check-equal? (first-mnemonic-difference '(a b c) '(a x c)) '(1 b x))
(check-equal? (car (first-mnemonic-difference '(a b) '(a b c))) 2)
(check-equal? (car (first-mnemonic-difference '(a b c) '(a b))) 2)

;; ---------------------------------------------------------------- choosing a program
;; What this machine has is reported, not required. A machine with no program must be told, and
;; the reasons must name every candidate that was looked at.
(define elf-target (object-format-assembler-target (load-x86-object-format formats-file 'elf)))
(define-values (asm asm-why) (select-x86-assembler tools elf-target))
(define-values (dis dis-why) (select-x86-disassembler tools elf-target))
(cond
  [(and asm dis)
   (printf "roundtrip-tests: this machine assembles ~a with ~a and reads it back with ~a\n"
           elf-target (chosen-tool-shown asm) (chosen-tool-shown dis))
   ;; end to end on a two-instruction module, through whatever was chosen
   (define-values (outcome detail got)
     (x86-assemble-and-read asm dis elf-target "        .intel_syntax noprefix\n        .text\n        .globl rt_probe\nrt_probe:\n        mov rax, rbx\n        ret\n"))
   (check-equal? outcome 'ok detail)
   (check-equal? got '(mov ret))
   ;; a text the assembler refuses is 'rejected and carries its message, never a difference
   (define-values (o2 d2 g2) (x86-assemble-and-read asm dis elf-target "        .intel_syntax noprefix\n        .text\n        not_an_instruction_at_all rax\n"))
   (check-equal? o2 'rejected)
   (check-true (> (string-length d2) 0))
   ;; a program that is given no time at all is killed and reported, not taken as agreement
   (define-values (o3 d3 g3) (x86-assemble-and-read asm dis elf-target "        .intel_syntax noprefix\n        .text\n        ret\n" #:timeout 0.001))
   (check-not-false (memq o3 '(timeout read-back-failed)) (format "~a ~a" o3 d3))
   ;; Two properties that need a program this test writes itself, around the one that was found.
   ;; A shell script, so only where there is a shell.
   (when (memq (system-type) '(unix macosx))
     (define (wrapper body)
       (define p (make-temporary-file "rktasm-x86-rt-wrap-~a.sh"))
       (display-to-file (format "#!/bin/sh\nif [ \"$1\" = --version ]; then exec ~s \"$@\"; fi\n~a\n"
                                (path->string (chosen-tool-program asm)) body)
                        p #:exists 'truncate)
       (file-or-directory-permissions p #o700)
       p)
     ;; 1. A program that warns and goes on keeps exit status 0, so the only trace of it is what
     ;; it printed. That is reported, not dropped: it is text about the emitted code.
     (define warner (wrapper (format "echo 'warning: a note of the round-trip test' >&2\nexec ~s \"$@\""
                                     (path->string (chosen-tool-program asm)))))
     (define-values (o4 d4 g4)
       (x86-assemble-and-read (chosen-tool (chosen-tool-tool asm) warner (chosen-tool-leading asm))
                              dis elf-target "        .intel_syntax noprefix\n        .text\n        ret\n"))
     (check-equal? o4 'ok d4)
     (check-regexp-match #rx"warning: a note of the round-trip test" d4)
     (delete-file warner)
     ;; 2. The time limit is a limit on the check, not only on the program that was started. The
     ;; pipes are inherited, so a program that leaves a child behind - gcc leaves `as` and `cc1` -
     ;; keeps the write end open after it is gone; waiting for EOF would wait for that child.
     (define lingerer (wrapper "( sleep 30 ) &\nsleep 30"))
     (define t0 (current-inexact-milliseconds))
     (define-values (o5 d5 g5)
       (x86-assemble-and-read (chosen-tool (chosen-tool-tool asm) lingerer (chosen-tool-leading asm))
                              dis elf-target "        .intel_syntax noprefix\n        .text\n        ret\n"
                              #:timeout 2))
     (define elapsed (/ (- (current-inexact-milliseconds) t0) 1000.0))
     (check-equal? o5 'timeout d5)
     (check-true (< elapsed 20) (format "the 2 s limit took ~a s, so the child's 30 s decided it" elapsed))
     (printf "roundtrip-tests: a 2 s limit on a program that leaves a child took ~a s\n" (/ (round (* 10 elapsed)) 10.0))
     (delete-file lingerer))]
  [else
   (printf "roundtrip-tests: this machine has no round-trip toolchain for ~a; the check says so:\n" elf-target)
   (for ([r (append asm-why dis-why)]) (printf "  ~a\n" r))
   (check-true (pair? (append asm-why dis-why)) "no program and no reason either")])

;; a name that is in no entry: the caller is told, with the names that are
(let-values ([(t why) (select-x86-assembler tools elf-target #:only 'nosuch)])
  (check-false t)
  (check-regexp-match #rx"no assembler named nosuch in the table \\(known: llvm gnu\\)" (car why)))

;; ---------------------------------------------------------------- the driver's exit status
;; The status has to tell apart "nothing was checked" (5) from "some variants were checked and
;; some were not" (4), because the layer above decides what to do with each and may accept a
;; partial check on its machine (regen-x86.sh RT_UNCHECKED=warn). No setting there may turn a run
;; with no round trip in it into a passing one, so the two statuses must not be the same one.
;; Fabricated with a config directory whose toolchain table names programs that are on no PATH,
;; so what this machine has installed does not change the answer. (4 itself needs a machine that
;; can assemble one of the two targets and not the other - a gcc-only x86-64 Linux host - and is
;; not reproducible here.)
(define-runtime-path rktasm-root "../..")
(define x86-driver (build-path rktasm-root "driver" "x86-as.rkt"))
(define racket-exe (let ([p (find-system-path 'exec-file)]) (if (absolute-path? p) p (find-executable-path p))))
(define (driver-run cfg-dir . args)
  (define err (open-output-string))
  (define code (parameterize ([current-error-port err] [current-output-port (open-output-nowhere)]
                              [current-environment-variables
                               (environment-variables-copy (current-environment-variables))])
                 (putenv "ASMP_X86_CONFIG" (if (path? cfg-dir) (path->string cfg-dir) cfg-dir))
                 (apply system*/exit-code racket-exe (path->string x86-driver) args)))
  (cons code (get-output-string err)))

(define fabricated-config (make-temporary-directory))
(for ([f (directory-list config-dir)]
      #:when (regexp-match? #rx"[.]rktd$" (path->string f)))
  (copy-file (build-path config-dir f) (build-path fabricated-config f) #t))
(display-to-file
 (string-append
  "(assembler llvm (description \"d\") (program \"rktasm-no-such-assembler\") (version \"x\")\n"
  "  (args \"--target={target}\" \"-c\" \"{in}\" \"-o\" \"{out}\") (target argument) (unsupported-target \"\") (timeout 5))\n"
  "(disassembler llvm-objdump (description \"d\") (program \"rktasm-no-such-disassembler\") (version \"x\")\n"
  "  (args \"-d\" \"{obj}\") (instruction-line \"^[ \\t]*[0-9a-f]+:[ \\t]+(\\\\S+)\") (mnemonic-rewrite) (timeout 5))\n")
 (build-path fabricated-config "x86-toolchains.rktd") #:exists 'truncate)
(define probe-asm (make-temporary-file "rktasm-x86-rt-~a.asm"))
(display-to-file ".function f export (\n  in: q.p\n  out: rax\n)\n  mov rax, q.p\n  ret\n.end\n" probe-asm #:exists 'truncate)

(let ([r (driver-run fabricated-config "--roundtrip" "--abi" "sysv" "--format" "elf" "-o" "/dev/null" (path->string probe-asm))])
  (check-equal? (car r) 5 (cdr r))
  (check-regexp-match #rx"NOT CHECKED" (cdr r))
  (check-regexp-match #rx"nothing was checked" (cdr r))
  (check-regexp-match #rx"rktasm-no-such-assembler is not on PATH" (cdr r))
  (check-false (regexp-match? #rx"OK \\(" (cdr r)) (cdr r)))
;; a name the table does not have is a mistake on the command line, not a fact about the machine:
;; it must not read as one more missing program, or a typo could switch the check off quietly
(let ([r (driver-run config-dir "--roundtrip" "--assembler" "nosuch" "--abi" "sysv" "--format" "elf" "-o" "/dev/null" (path->string probe-asm))])
  (check-equal? (car r) 1 (cdr r))
  (check-regexp-match #rx"has no assembler named nosuch \\(known: llvm gnu\\)" (cdr r)))
(let ([r (driver-run config-dir "--roundtrip" "--tool-timeout" "zero" "--abi" "sysv" "--format" "elf" "-o" "/dev/null" (path->string probe-asm))])
  (check-equal? (car r) 1 (cdr r))
  (check-regexp-match #rx"--tool-timeout: expected a positive number of seconds" (cdr r)))
;; without --roundtrip the table is not read at all, so a machine with no program is not stopped
;; from generating the kernels
(let ([r (driver-run fabricated-config "--abi" "sysv" "--format" "elf" "-o" "/dev/null" (path->string probe-asm))])
  (check-equal? (car r) 0 (cdr r)))
(delete-file probe-asm)
(for ([f (directory-list fabricated-config)]) (delete-file (build-path fabricated-config f)))
(delete-directory fabricated-config)

(printf "roundtrip-tests: ~a\n" (if (zero? failures) "passed" (format "~a failed" failures)))
(when (> failures 0) (exit 1))

;; The outside programs the round trip of the x86-64 back end runs (driver/x86-as.rkt
;; --roundtrip; read by x86/component/toolchain.rkt, checked by x86/util/toolchain.rkt).
;;
;; The round trip assembles each emitted variant and reads the object file back, to catch an
;; encoding that the assembler reads as a different instruction. It needs two programs, and they
;; are chosen independently, because an object file is a neutral interchange: clang's output may
;; be read back by GNU objdump and gcc's by llvm-objdump.
;;
;;   (assembler NAME
;;     (description LINE)
;;     (program NAME ...)         candidate program names, tried in the order written;
;;                                {target} is the variant's assembler-target triple
;;                                (config/x86-object-formats.rktd)
;;     (version REGEX)            a regexp `PROGRAM --version` has to match, so a program with
;;                                the right name from another toolchain is passed over instead of
;;                                being run with arguments it does not take
;;     (args ARG ...)             {target} (only with `target argument`), {in}, {out}
;;     (target argument|program)  argument: the program assembles for the target in args.
;;                                program:  the program assembles for its own target only; it is
;;                                read from `PROGRAM -dumpmachine` and has to name the same CPU
;;                                and the same system as the variant's target
;;     (unsupported-target REGEX) stderr that means "no assembler for that target": the variant is
;;                                reported as not checked, not as refused. "" when the program
;;                                cannot say that
;;     (timeout SECONDS)          how long this program gets, for a `--version` probe as well as
;;                                for a run, before it is cut off and the variant is reported as
;;                                not checked. It bounds the whole call, the reading of the
;;                                program's output included: the pipes are inherited, so a
;;                                program that leaves a child behind - gcc starts `as` and `cc1`
;;                                of its own - keeps them open after it is gone, and waiting for
;;                                EOF would wait for that child instead. A limit this layer puts
;;                                on the one above, so the driver's --tool-timeout overrides it.
;;   (disassembler NAME
;;     (description LINE)
;;     (program NAME ...)         as above, {target} filled in the same way
;;     (version REGEX)
;;     (args ARG ...)             {obj}
;;     (instruction-line REGEX)    one line of output that shows an instruction; group 1 is the
;;                                mnemonic
;;     (mnemonic-rewrite (REGEX REPLACEMENT) ...)
;;                                spellings this disassembler uses for an instruction the emitter
;;                                writes under another name, applied in order to the mnemonic it
;;                                prints. Each has to name the same instruction: a rewrite that
;;                                covered two different ones would hide what this check is for.
;;                                The condition-code spellings (je = jz, ...) are not written
;;                                here - x86/util/spec.rkt names each condition once and both
;;                                sides go through it, so a je read back as jne is a difference.
;;
;; THE DEFAULT, AND HOW TO CHANGE IT. The driver takes the first entry of each kind whose
;; program is installed and answers for the right target; --assembler NAME and --disassembler
;; NAME force one, and then a program that is not there is reported as such instead of the next
;; entry being taken. So the order below is the default preference, and `llvm` is first on
;; purpose: one clang assembles for every target of config/x86-object-formats.rktd on any host,
;; so a single installation checks the ELF variant and the COFF variant together, while the GNU
;; chain assembles for the target of the program alone (gcc has no --target) and needs a separate
;; cross toolchain - x86_64-w64-mingw32-gcc - before the COFF variant can be checked at all.
;; Neither chain is the stronger check where both apply: both assemble the same text and both
;; read the mnemonics back. What they differ in is reach, and in which assembler's reading of the
;; emitted syntax is being checked, which is a reason to run both and not to prefer one for ever.

(assembler llvm
  (description "clang with its integrated assembler; --target= selects the object format")
  (program "clang")
  (version "clang version")
  (args "--target={target}" "-c" "{in}" "-o" "{out}")
  (target argument)
  ;; clang with no back end for the target built in, and a clang old enough not to take --target
  (unsupported-target "unknown target|No available targets|unable to create target|unsupported option '--target")
  (timeout 60))

(assembler gnu
  (description "gcc driving GNU as; the target is the program, so a cross target needs that target's gcc")
  ;; `{target}-gcc` is the GNU name of a cross driver; `x86_64-w64-mingw32-gcc` is the name the
  ;; Windows cross toolchain is packaged under, whose triple is not the one LLVM writes for the
  ;; same target. Plain `gcc` comes last: it is the host's, and -dumpmachine decides whether the
  ;; host is the target.
  (program "{target}-gcc" "x86_64-w64-mingw32-gcc" "gcc")
  ;; "gcc (GCC) 14.3.1" / "gcc (Debian 12.2.0-14) 12.2.0"; Apple's /usr/bin/gcc is clang and says
  ;; "Apple clang version", so it does not match and is passed over
  (version "^[a-z0-9_.-]*gcc \\(")
  (args "-c" "{in}" "-o" "{out}")
  (target program)
  ;; gcc is built for one target; it never reports "no assembler for that target", so the
  ;; -dumpmachine check above is the only thing that keeps it off a target it cannot produce
  (unsupported-target "")
  (timeout 60))

(disassembler llvm-objdump
  (description "llvm-objdump; Intel syntax with --x86-asm-syntax=intel")
  ;; A Mac's /usr/bin/objdump is llvm-objdump, and the one in the Xcode toolchain is on no PATH
  ;; but is reached through xcrun; the version check keeps GNU's objdump out of this entry.
  (program "llvm-objdump" "objdump" "xcrun llvm-objdump")
  (version "LLVM")
  (args "-d" "--x86-asm-syntax=intel" "--no-show-raw-insn" "{obj}")
  (instruction-line "^[ \t]*[0-9a-f]+:[ \t]+(\\S+)")
  (mnemonic-rewrite
    ;; EVEX vpcmp{u}{b,w,d,q} takes the comparison as an imm8, and llvm-objdump prints the
    ;; predicate in the mnemonic instead: `vpcmpuq k1, zmm0, zmm1, 1` comes back as `vpcmpltuq`.
    ;; Same instruction, same operands; only the imm8 moved into the name, and this check compares
    ;; mnemonics and not immediates. The signed `eq` and the signed `gt` spellings are left alone,
    ;; because vpcmpeqb/vpcmpgtb are instructions of their own that the emitter can write.
    ("^vpcmp(lt|le|neq|nlt|nle)(u?)([bwdq])$" "vpcmp\\2\\3")
    ("^vpcmpequ([bwdq])$" "vpcmpu\\1"))
  (timeout 60))

(disassembler gnu-objdump
  (description "GNU objdump (binutils); Intel syntax with -M intel, which llvm-objdump spells differently")
  (program "{target}-objdump" "x86_64-w64-mingw32-objdump" "objdump")
  ;; "GNU objdump (GNU Binutils) 2.43.1"; a Mac's /usr/bin/objdump is llvm-objdump, says
  ;; "LLVM version", and is passed over - it would refuse -M intel
  (version "GNU objdump")
  (args "-d" "-M" "intel" "--no-show-raw-insn" "{obj}")
  (instruction-line "^[ \t]*[0-9a-f]+:[ \t]+(\\S+)")
  (mnemonic-rewrite
    ;; the same imm8-in-the-mnemonic spelling llvm-objdump uses for EVEX vpcmp{u}{b,w,d,q}
    ("^vpcmp(lt|le|neq|nlt|nle)(u?)([bwdq])$" "vpcmp\\2\\3")
    ("^vpcmpequ([bwdq])$" "vpcmpu\\1")
    ;; GNU objdump folds the imm8 of (V)PCLMULQDQ into the name as well, which llvm-objdump does
    ;; not: `vpclmulqdq zmm0, zmm1, zmm2, 0x0` comes back as `vpclmullqlqdq`. The two halves in
    ;; the name are the two the imm8 selects, so it is the same instruction with the same
    ;; operands (binutils opcodes/i386-dis.c, PCLMUL_Fixup: lqlq hqlq lqhq hqhq). An imm8 outside
    ;; those four is printed as pclmulqdq with the immediate, and matches without a rewrite.
    ("^(v?)pclmul(lq|hq)(lq|hq)dq$" "\\1pclmulqdq"))
  (timeout 60))

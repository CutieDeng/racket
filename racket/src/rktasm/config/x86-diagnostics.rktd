;; The suspicious categories of the x86-64 register allocator: what is done with a record of
;; each when the driver's command line says nothing (read by x86/component/diag.rkt).
;;   (CATEGORY ACTION "what the allocator found")      ACTION: ignore | report | error
;; The file has to list exactly the categories the allocator can note (x86/util/diag.rkt).
(value-independent-idiom   report "an instruction whose result does not depend on its register's old value is used on a physical register nothing has written")
(partial-write-wide-read   report "a register is read wider than the part that was written to it")
(undeclared-argument-read  report "the body reads an argument register the signature does not name")
(callee-saved-entry-read   report "the body reads the value the caller left in a callee-saved register")
(undeclared-result-write   report "a function without out: leaves a value it wrote in a result register")
(undefined-virtual-read    report "a virtual register is read on a path on which nothing has written it")
(direction-flag-set        report "the direction flag may still be set at a call or at ret")
(unreachable-code          report "no path from the function entry reaches this instruction")
(callee-saved-not-restored report "under .save none the function changes a callee-saved register")
(sse-avx-mix               report "an instruction without a VEX prefix in a function that uses ymm or zmm registers")
(immediate-semantic-range  report "an immediate the encoding holds but the processor treats differently from how it reads (a count it masks, or one that shifts every bit out or rotates by the remainder; an element index beyond the vector; reserved predicate bits)")
(physical-argument-moved   report "in: names a physical register for an argument the calling convention passes somewhere else; a move is put at the entry")
(hand-placed-call-arguments report "a call the body writes itself takes its arguments from registers the body loaded by hand, which are those of one calling convention")
(isa-beyond-simd-level     error  "an instruction form of an instruction set that is in no .simd level and is not a listed extension (config/x86-isa-levels.rktd)")

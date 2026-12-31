;; Object-file formats of the x86-64 back end's output (read by x86/component/object-format.rkt,
;; checked by x86/util/object-format.rkt; the driver picks one with --format NAME). What is
;; written here is everything in the emitted file that depends on the container and not on the
;; instructions: the calling convention is a separate choice (config/x86-abi.rktd), and any
;; convention can be emitted in any format.
;;
;;   (NAME
;;     (guard STRING)             preprocessor condition the output of this format is under
;;     (export-symbol LINE ...)   directives of an exported function, before its label
;;     (local-symbol LINE ...)    the same for a function that is not exported
;;     (function-end LINE ...)    directives after the last instruction of a function
;;     (rodata-section LINE)      the directive that opens the section of a constant block
;;     (call-suffix STRING)       what follows the name in a call of a function by name
;;     (trailer LINE ...)         directives at the end of the output of this format
;;     (unwind none|seh)          none: no unwind information is written. seh: the prologue
;;                                is described with .seh_* directives (a function that pushes
;;                                nothing and allocates nothing has none: a leaf), and the
;;                                body may not move rsp
;;     (assembler-target STRING)) target triple with which an assembler produces this format
;;                                from the output. The driver's --roundtrip assembles each
;;                                variant for this target and reads it back; which program it
;;                                runs, and how the target reaches it, is in
;;                                config/x86-toolchains.rktd - clang takes it as --target=STRING,
;;                                while gcc has no such option and is accepted for this variant
;;                                only when its own -dumpmachine names the same CPU and system
;;
;; LINE is the text after the indentation; {name} stands for the name of the function. Every
;; field is required; an unknown field is an error.

;; ELF (Linux, the BSDs). The call goes through the PLT, so the object can be linked into a
;; shared library; .note.GNU-stack marks the stack as not executable.
(elf
  (guard "defined(__x86_64__) && defined(__ELF__)")
  (export-symbol ".globl  {name}" ".type   {name}, @function")
  (local-symbol)
  (function-end ".size   {name}, .-{name}")
  (rodata-section ".section .rodata")
  (call-suffix "@PLT")
  (trailer ".section .note.GNU-stack,\"\",@progbits")
  (unwind none)
  (assembler-target "x86_64-unknown-linux-gnu"))

;; PE/COFF (Windows), as the LLVM assembler reads it (clang, zig cc). .def/.scl/.type/.endef
;; give the symbol its storage class (2 external, 3 static) and the function type (32). A
;; section's alignment in the object is the largest alignment asked for inside it (.p2align),
;; up to 8192; the linker keeps it.
(coff
  (guard "defined(__x86_64__) && defined(_WIN32)")
  (export-symbol ".def    {name}" ".scl    2" ".type   32" ".endef" ".globl  {name}")
  (local-symbol ".def    {name}" ".scl    3" ".type   32" ".endef")
  (function-end)
  (rodata-section ".section .rdata,\"dr\"")
  (call-suffix "")
  (trailer)
  (unwind seh)
  (assembler-target "x86_64-pc-windows-gnu"))

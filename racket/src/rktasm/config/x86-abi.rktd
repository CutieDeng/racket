;; Calling conventions of the x86-64 back end (read by x86/component/abi.rkt, checked by
;; x86/util/abi.rkt; the driver picks one with --abi NAME).
;;
;;   (NAME
;;     (int-args REG ...)        integer argument registers, in argument order
;;     (vec-args REG ...)        vector argument registers, in argument order
;;     (int-rets REG ...)        integer result registers, in result order
;;     (vec-rets REG ...)        vector result registers, in result order
;;     (vec-values vector|scalar)
;;                               what a vector argument or result register carries. vector: a
;;                               value of any vector width, by value. scalar: float and double
;;                               values only; a vector value is passed by reference instead (a
;;                               pointer in the integer register of its position). A signature
;;                               of the kernel language declares integer and vector values and
;;                               has no way to declare a float or a double, so under scalar a
;;                               vector register in in:, out: or inout: is refused
;;     (arg-slots separate|shared)
;;                               separate: integer and vector arguments each take the next
;;                               register of their own list; shared: the i-th argument takes the
;;                               i-th register of the list of its class, whatever the classes of
;;                               the arguments before it (the two lists then have one length)
;;     (stack-args #f|#t)        #t: an integer argument past the registers is read from the
;;                               stack, 8 bytes each in argument order, the first one right above
;;                               the return address and the shadow space; #f: such an argument
;;                               is refused
;;     (shadow-space N)          bytes above the return address that belong to the callee: a
;;                               function that calls keeps N bytes free at the bottom of its frame
;;     (callee-saved REG ...)    registers a function returns unchanged. General-purpose ones are
;;                               pushed by the prologue in this order; xmmN ones are stored in
;;                               the frame. A mask register is refused when the file is read.
;;     (callee-saved-vector-bits N|#f)
;;                               how many low bits of a callee-saved xmmN a function returns
;;                               unchanged (the bits above are a call's to change); 128 is what
;;                               the emitter saves, #f when no vector register is callee-saved
;;     (caller-saved REG ...)    registers a call may change
;;     (stack-align N)           rsp is a multiple of N at a call instruction
;;     (unprobed-frame-limit N|#f)
;;                               a prologue may move rsp down by less than N bytes in all (pushes
;;                               and frame) without touching the pages in between; a larger frame
;;                               needs a stack probe, which the emitter does not write: refused.
;;                               #f: no limit
;;     (variadic-count REG|#f)   register with the vector-argument count of a variadic call
;;     (static-chain REG|#f))    register with a static chain pointer
;;
;; Register names: 64-bit general-purpose names, xmmN for a vector register of any width, kN.
;; Every field is required; an unknown field or register name is an error. Checked as well:
;; every general-purpose register but rsp, xmm0-xmm31 and k0-k7 is in exactly one of
;; callee-saved and caller-saved; argument, result, variadic-count and static-chain registers
;; are caller-saved; vector arguments and results are among xmm0-xmm15; variadic-count and
;; static-chain are not integer argument registers and differ from each other; with shared
;; argument slots the integer and vector argument lists have the same length; shadow-space is a
;; multiple of 8.

;; System V AMD64 (Linux, the BSDs, macOS). Not described: arguments and results in memory,
;; x87 results (st0), the red zone.
(sysv
  (int-args rdi rsi rdx rcx r8 r9)
  (vec-args xmm0 xmm1 xmm2 xmm3 xmm4 xmm5 xmm6 xmm7)
  (int-rets rax rdx)
  (vec-rets xmm0 xmm1)
  (vec-values vector)
  (arg-slots separate)
  (stack-args #f)
  (shadow-space 0)
  (callee-saved rbx rbp r12 r13 r14 r15)
  (callee-saved-vector-bits #f)
  (caller-saved rax rcx rdx rsi rdi r8 r9 r10 r11
                xmm0 xmm1 xmm2 xmm3 xmm4 xmm5 xmm6 xmm7 xmm8 xmm9 xmm10 xmm11 xmm12 xmm13 xmm14 xmm15
                xmm16 xmm17 xmm18 xmm19 xmm20 xmm21 xmm22 xmm23 xmm24 xmm25 xmm26 xmm27 xmm28 xmm29 xmm30 xmm31
                k0 k1 k2 k3 k4 k5 k6 k7)
  (stack-align 16)
  (unprobed-frame-limit #f)
  (variadic-count rax)
  (static-chain r10))

;; Microsoft x64 (Windows). The i-th argument is in the i-th register of its class (rcx or
;; xmm0, rdx or xmm1, ...); from the fifth on, on the stack above the 32 bytes of shadow space
;; the caller leaves for the callee. xmm6-xmm15 are callee-saved in their low 128 bits; the
;; bits above, xmm16-xmm31 and k0-k7 are a call's to change. No red zone. A frame of a page or
;; more needs __chkstk. The xmm argument and result registers carry float and double values
;; only (vec-values scalar): __m128, __m128i, __m256 and __m512 arguments are passed by
;; reference, the pointer in the integer register of the position, and a vector result goes
;; through a hidden pointer (this is the plain convention, not __vectorcall). Not described:
;; arguments and results in memory (a 128-bit integer result goes through a hidden pointer:
;; there is one integer result register), scalar floating-point arguments on the stack,
;; variadic functions (a floating-point argument is then in both registers of its slot).
(win64
  (int-args rcx rdx r8 r9)
  (vec-args xmm0 xmm1 xmm2 xmm3)
  (int-rets rax)
  (vec-rets xmm0)
  (vec-values scalar)
  (arg-slots shared)
  (stack-args #t)
  (shadow-space 32)
  (callee-saved rbx rbp rdi rsi r12 r13 r14 r15
                xmm6 xmm7 xmm8 xmm9 xmm10 xmm11 xmm12 xmm13 xmm14 xmm15)
  (callee-saved-vector-bits 128)
  (caller-saved rax rcx rdx r8 r9 r10 r11
                xmm0 xmm1 xmm2 xmm3 xmm4 xmm5
                xmm16 xmm17 xmm18 xmm19 xmm20 xmm21 xmm22 xmm23 xmm24 xmm25 xmm26 xmm27 xmm28 xmm29 xmm30 xmm31
                k0 k1 k2 k3 k4 k5 k6 k7)
  (stack-align 16)
  (unprobed-frame-limit 4096)
  (variadic-count #f)
  (static-chain #f))

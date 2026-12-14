;; Calling conventions of the x86-64 back end (read by x86/component/abi.rkt, checked by
;; x86/util/abi.rkt; the driver picks one with --abi NAME).
;;
;;   (NAME
;;     (int-args REG ...)        integer argument registers, in argument order
;;     (vec-args REG ...)        vector argument registers, in argument order
;;     (int-rets REG ...)        integer result registers, in result order
;;     (vec-rets REG ...)        vector result registers, in result order
;;     (callee-saved REG ...)    registers a function returns unchanged, in the order the prologue
;;                               pushes them; general-purpose registers only (the emitter saves
;;                               with push/pop; anything else is refused when the file is read)
;;     (caller-saved REG ...)    registers a call may change
;;     (stack-align N)           rsp is a multiple of N at a call instruction
;;     (variadic-count REG|#f)   register with the vector-argument count of a variadic call
;;     (static-chain REG|#f))    register with a static chain pointer
;;
;; Register names: 64-bit general-purpose names, xmmN for a vector register of any width, kN.
;; Every field is required; an unknown field or register name is an error. Checked as well:
;; every general-purpose register but rsp, xmm0-xmm31 and k0-k7 is in exactly one of
;; callee-saved and caller-saved; argument, result, variadic-count and static-chain registers
;; are caller-saved; vector arguments and results are among xmm0-xmm15; variadic-count and
;; static-chain are not integer argument registers and differ from each other.

;; System V AMD64 (Linux, the BSDs, macOS). Not described: arguments and results in memory,
;; x87 results (st0), the red zone.
(sysv
  (int-args rdi rsi rdx rcx r8 r9)
  (vec-args xmm0 xmm1 xmm2 xmm3 xmm4 xmm5 xmm6 xmm7)
  (int-rets rax rdx)
  (vec-rets xmm0 xmm1)
  (callee-saved rbx rbp r12 r13 r14 r15)
  (caller-saved rax rcx rdx rsi rdi r8 r9 r10 r11
                xmm0 xmm1 xmm2 xmm3 xmm4 xmm5 xmm6 xmm7 xmm8 xmm9 xmm10 xmm11 xmm12 xmm13 xmm14 xmm15
                xmm16 xmm17 xmm18 xmm19 xmm20 xmm21 xmm22 xmm23 xmm24 xmm25 xmm26 xmm27 xmm28 xmm29 xmm30 xmm31
                k0 k1 k2 k3 k4 k5 k6 k7)
  (stack-align 16)
  (variadic-count rax)
  (static-chain r10))

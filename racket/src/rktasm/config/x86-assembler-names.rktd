;; Names the assemblers read as something other than a symbol where the emitter prints one.
;; The emitter (x86/util/emit.rkt) prints the name of a function, of a constant block and of a
;; call target as it is written (NAME:, .globl NAME, [rip + NAME], call NAME@PLT), in Intel
;; syntax, into a .S file that the C preprocessor reads first. A name of this file would be
;; read as a register, a keyword or a macro instead, so the parser refuses it
;; (x86/component/spec.rkt reads the file; the comparison ignores case).
;;   (GROUP "where the names come from" (KIND NAME ...) ...)
;; Every name of every group is refused; the kinds only say what the name is.
;;
;; llvm: written by driver/x86-asm-names-gen.rkt from an LLVM source tree (the header string
;; has the version; commit 6443e9b8a5bc of 2026-04-25). Replace the whole group when
;; regenerating. Checked against Apple clang 21.0.0 (x86_64-unknown-linux-gnu) on 2026-12-13:
;; of 2,070,417 candidate names - every name of 1 to 4 characters, every identifier-shaped
;; string of the clang binary and its suffixes, the names of this file with numbers and
;; width letters appended - the ones clang did not assemble as a plain symbol in all of the
;; places above are all in this file (or start with two underscores, which the parser
;; refuses by rule).
(llvm "LLVM 23 (X86RegisterInfo.td, AsmParser/X86AsmParser.cpp)"
 (registers
   ah al ax bh bl bp bpl bx ch cl cr0 cr1
   cr10 cr11 cr12 cr13 cr14 cr15 cr2 cr3 cr4 cr5 cr6 cr7
   cr8 cr9 cs cx dh di dil dirflag dl dr0 dr1 dr10
   dr11 dr12 dr13 dr14 dr15 dr2 dr3 dr4 dr5 dr6 dr7 dr8
   dr9 ds dx eax ebp ebx ecx edi edx eflags eip eiz
   es esi esp flags fp0 fp1 fp2 fp3 fp4 fp5 fp6 fp7
   fpcr fpsr fs gs ip k0 k1 k2 k3 k4 k5 k6
   k7 mm0 mm1 mm2 mm3 mm4 mm5 mm6 mm7 mxcsr r10 r10b
   r10d r10w r11 r11b r11d r11w r12 r12b r12d r12w r13 r13b
   r13d r13w r14 r14b r14d r14w r15 r15b r15d r15w r16 r16b
   r16d r16w r17 r17b r17d r17w r18 r18b r18d r18w r19 r19b
   r19d r19w r20 r20b r20d r20w r21 r21b r21d r21w r22 r22b
   r22d r22w r23 r23b r23d r23w r24 r24b r24d r24w r25 r25b
   r25d r25w r26 r26b r26d r26w r27 r27b r27d r27w r28 r28b
   r28d r28w r29 r29b r29d r29w r30 r30b r30d r30w r31 r31b
   r31d r31w r8 r8b r8d r8w r9 r9b r9d r9w rax rbp
   rbx rcx rdi rdx rflags rip riz rsi rsp si sil sp
   spl ss ssp st tmm0 tmm1 tmm2 tmm3 tmm4 tmm5 tmm6 tmm7
   tmmcfg xmm0 xmm1 xmm10 xmm11 xmm12 xmm13 xmm14 xmm15 xmm16 xmm17 xmm18
   xmm19 xmm2 xmm20 xmm21 xmm22 xmm23 xmm24 xmm25 xmm26 xmm27 xmm28 xmm29
   xmm3 xmm30 xmm31 xmm4 xmm5 xmm6 xmm7 xmm8 xmm9 ymm0 ymm1 ymm10
   ymm11 ymm12 ymm13 ymm14 ymm15 ymm16 ymm17 ymm18 ymm19 ymm2 ymm20 ymm21
   ymm22 ymm23 ymm24 ymm25 ymm26 ymm27 ymm28 ymm29 ymm3 ymm30 ymm31 ymm4
   ymm5 ymm6 ymm7 ymm8 ymm9 zmm0 zmm1 zmm10 zmm11 zmm12 zmm13 zmm14
   zmm15 zmm16 zmm17 zmm18 zmm19 zmm2 zmm20 zmm21 zmm22 zmm23 zmm24 zmm25
   zmm26 zmm27 zmm28 zmm29 zmm3 zmm30 zmm31 zmm4 zmm5 zmm6 zmm7 zmm8
   zmm9)
 (register-aliases
   db0 db1 db10 db11 db12 db13 db14 db15 db2 db3 db4 db5
   db6 db7 db8 db9)
 (operators
   and eq ge gt le lt mod ne not offset or shl
   shr xor)
 (inline-operators
   length lengthof size sizeof type)
 (size-keywords
   byte double dword float fword long mmword ptr qword tbyte word xmmword
   xword ymmword zmmword)
 )

;; gas: GNU as (binutils) names that the llvm group does not have. Written from knowledge of
;; opcodes/i386-reg.tbl and gas/config/tc-i386-intel.c, NOT from a source tree and not checked
;; against an assembler: no x86 GNU as was at hand. Regenerate from binutils when one is.
(gas "GNU as, from memory; unchecked"
 (registers
   flat tr0 tr1 tr2 tr3 tr4 tr5 tr6 tr7 bnd0 bnd1 bnd2 bnd3
   st0 st1 st2 st3 st4 st5 st6 st7)
 (operators dup high low this)
 (size-keywords oword tmmword near far short))

;; older: names earlier versions of this table refused; kept so that the table never accepts
;; a name it used to refuse (register numbers no assembler has today among them).
(older "rktasm, before this file"
 (registers
   st8 st9 st10 st11 st12 st13 st14 st15 mm8 mm9 mm10 mm11 mm12 mm13 mm14 mm15
   bnd4 bnd5 bnd6 bnd7 bnd8 bnd9 bnd10 bnd11 bnd12 bnd13 bnd14 bnd15
   tmm8 tmm9 tmm10 tmm11 tmm12 tmm13 tmm14 tmm15
   tr8 tr9 tr10 tr11 tr12 tr13 tr14 tr15))

;; preprocessor: macros a C compiler predefines for an x86-64 ELF target without a leading
;; underscore (gcc and clang in their default GNU mode). Names that start with two underscores,
;; or with an underscore and a capital letter, are reserved to the compiler as a whole and
;; are refused by rule, not listed.
(preprocessor "cpp predefined macros, x86-64 ELF targets"
 (macros linux unix i386))

#lang racket/base
;; LLVM source tree -> the (llvm ...) group of config/x86-assembler-names.rktd: the names the
;; X86 assembler of LLVM reads as something other than a symbol in an Intel-syntax operand.
;;   registers          every X86Reg<"name", ...> of llvm/lib/Target/X86/X86RegisterInfo.td
;;                      (the foreach Index = A-B templates expanded)
;;   register-aliases   db0-db15, which X86AsmParser::MatchRegisterByName maps to dr0-dr15
;;   operators          the words of ParseIntelNamedOperator and ParseMasmNamedOperator
;;   inline-operators   the words of IdentifyIntelInlineAsmOperator and IdentifyMasmOperator
;;   size-keywords      the words of ParseIntelMemoryOperandSize
;;                      (all three of llvm/lib/Target/X86/AsmParser/X86AsmParser.cpp)
;; Names that are not identifiers (st(1), fs.base) are left out: the DSL cannot spell them.
;; usage: racket driver/x86-asm-names-gen.rkt <llvm-project-dir>     (prints the group)
;; Nothing of LLVM is copied but the names.
(require racket/list racket/string racket/file)
(define root (vector-ref (current-command-line-arguments) 0))
(define x86 (build-path root "llvm" "lib" "Target" "X86"))
(define td (file->string (build-path x86 "X86RegisterInfo.td")))
(define cpp (file->string (build-path x86 "AsmParser" "X86AsmParser.cpp")))
(define plain (map cadr (regexp-match* #px"X86Reg<\"([^\"]+)\"\\s*," td #:match-select values)))
(define templated
  (for*/list ([m (regexp-match* #px"foreach\\s+Index\\s*=\\s*([0-9]+)-([0-9]+)\\s+in\\s*\\{[^}]*?X86Reg<\"([a-z]+)\"#Index" td #:match-select cdr)]
              [i (in-range (string->number (car m)) (add1 (string->number (cadr m))))])
    (format "~a~a" (caddr m) i)))
;; the text of the definition of X86AsmParser::name
(define (function-text name)
  (define m (regexp-match-positions (regexp (string-append "X86AsmParser::" name "\\(")) cpp))
  (unless m (error 'x86-asm-names-gen "X86AsmParser.cpp has no function ~a" name))
  (define end (regexp-match-positions #px"\n\\}\n" cpp (caar m)))
  (substring cpp (caar m) (cdar end)))
(define (words s) (map string-downcase (map cadr (regexp-match* #px"\"([A-Za-z_][A-Za-z0-9_]*)\"" s #:match-select values))))
(define (words-of . names) (remove-duplicates (append* (map (lambda (n) (words (function-text n))) names))))
(unless (regexp-match? #rx"RegName.starts_with\\(\"db\"\\)" (function-text "MatchRegisterByName"))
  (error 'x86-asm-names-gen "MatchRegisterByName no longer has the db alias: read it again"))
(define (identifier? s) (regexp-match? #px"^[a-z_][a-z0-9_]*$" s))
(define (show title names)
  (printf " (~a" title)
  (for ([n (sort (filter identifier? (remove-duplicates names)) string<?)] [i (in-naturals)])
    (when (zero? (modulo i 12)) (printf "\n  "))
    (printf " ~a" n))
  (printf ")\n"))
(define version
  (let ([m (regexp-match #px"set\\(LLVM_VERSION_MAJOR ([0-9]+)\\)" (file->string (build-path root "cmake" "Modules" "LLVMVersion.cmake")))])
    (if m (cadr m) "?")))
(printf "(llvm ~s\n" (format "LLVM ~a (X86RegisterInfo.td, AsmParser/X86AsmParser.cpp)" version))
(show "registers" (append plain templated))
(show "register-aliases" (for/list ([i 16]) (format "db~a" i)))
(show "operators" (words-of "ParseIntelNamedOperator" "ParseMasmNamedOperator"))
(show "inline-operators" (words-of "IdentifyIntelInlineAsmOperator" "IdentifyMasmOperator"))
(show "size-keywords" (words-of "ParseIntelMemoryOperandSize"))
(printf " )\n")

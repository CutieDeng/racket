#lang racket/base
;; Parsers for XED's datafile formats (x86/util/xed-data.rkt); needs no XED checkout:
;;   racket test/x86/xed-data-tests.rkt
(require rackunit "../../x86/util/xed-data.rkt")
(check-equal? (strip-comment "  MODE=2  # x") "MODE=2")
(let-values ([(nts stray) (parse-nt-lines '("A()::" "mode64 | EOSZ=3" "otherwise |" "B():: # c" "X=1 | Y=2"))])
  (check-equal? nts '(("A" (("mode64") ("EOSZ=3")) (("otherwise") ())) ("B" (("X=1") ("Y=2")))))
  (check-equal? stray '()))
(check-equal? (parse-isa-lines '("INSTRUCTIONS()::" "UDELETE : FOO" "{" "ICLASS : ADD" "PATTERN : 0x00" "}"))
              '((udelete "FOO") (block "INSTRUCTIONS" (("ICLASS" . "ADD") ("PATTERN" . "0x00")))))
(check-equal? (parse-width-lines '("v int 2 4 8" "b u8 1"))
              '(("v" "int" (2 4 8)) ("b" "u8" (1 1 1))))
(check-equal? (parse-map-lines '("legacy-map2  legacy  0x0F 0x38   2     yes  no   0     2       '0x0F 0x38'"))
              '(("legacy-map2" "legacy" 15 56 2 yes no 0 2)))

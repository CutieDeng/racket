#lang racket

;; ============================================================
;; semantic/component/public-abi.rkt - public ABI profile checks
;; ============================================================
;;
;; Public profiles describe what external callers observe. Internal ABI names
;; can still be used on private functions and IPA clones, but an explicitly
;; profiled public root should not directly claim a private managed ABI.

(require "../util/public-abi.rkt")   ; 纯定义 (P2b)
(require "../util/control-flow.rkt"
         "../../parser/util/ast.rkt"
         racket/intmap)

(provide
 (struct-out public-abi-error)
 (struct-out public-abi-profile-spec)
 public-abi-profile-specs
 public-abi-profile-spec-ref
 public-abi-manifest
 write-public-abi-manifest
 public-c-header
 write-public-c-header
 check-public-abi-profiles
 format-public-abi-error)

(define (write-public-abi-manifest manifest path)
  (call-with-output-file path
    (lambda (out)
      (write manifest out)
      (newline out))
    #:exists 'truncate/replace))

(define (write-public-c-header manifest path
                               #:guard [guard "ASMP_PUBLIC_ABI_H"]
                               #:body-prefix [body-prefix ""])
  (call-with-output-file path
    (lambda (out)
      (display (public-c-header manifest
                                #:guard guard
                                #:body-prefix body-prefix)
               out))
    #:exists 'truncate/replace))

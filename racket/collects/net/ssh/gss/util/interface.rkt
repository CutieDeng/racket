#lang racket/base
;; A GSS-API mechanism (RFC 2743) as far as SSH needs it. All procedures may block (a KDC is asked), so
;; the protocol engines never call them directly.

(provide (struct-out gss-mech)
         (struct-out gss-context))

;; oid: the mechanism's object identifier, DER with tag and length, as RFC 4462 §3.2 sends it
;; initiate: host -> gss-context, for the service "host" there; an exception when there are no credentials
;; accept: -> gss-context; #f for a mechanism that only initiates (and initiate may be #f likewise)
(struct gss-mech (oid initiate accept))

;; step: token-or-#f -> (values token-or-#f done?); an exception ends the context
;; mic: bytes -> bytes; verify-mic: bytes mic -> boolean; both only when done
;; peer: -> string, the name of the other side; for an acceptor only when done
(struct gss-context (step mic verify-mic peer))

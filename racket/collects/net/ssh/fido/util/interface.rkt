#lang racket/base
;; Security keys attached to this machine, as the FIDO client needs them.

(provide (struct-out fido-device)
         (struct-out fido-link)
         (struct-out exn:fail:fido))

;; name: string to show; open: -> fido-link; id: tells devices of the same name apart, compared with equal?
(struct fido-device (name open id))
;; send: 64-byte report -> void; receive-evt: event with the next 64-byte report, or eof when the device is gone;
;; close: -> void
(struct fido-link (send receive-evt close))
;; code: CTAP2 status, or a symbol: 'no-key (no device has it), 'no-device, 'timeout, 'transport, 'pin (needed and
;; not given); retries: how many wrong PINs the device still takes, or #f
(struct exn:fail:fido exn:fail (code retries))

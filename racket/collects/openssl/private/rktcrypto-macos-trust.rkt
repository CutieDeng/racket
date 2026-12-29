#lang racket/base

;; macOS: evaluate a presented certificate chain with the system's trust
;; settings (Security framework, SecTrustEvaluateWithError). This applies
;; what the system knows and an exported root list does not: roots and
;; trust settings at every scope (system, admin, user, including "Never
;; Trust"), and the certificates the system blocks or considers revoked
;; (trustd's local database of distrusted and revoked CAs).
;;
;; Network fetching is turned off: no intermediate certificates are
;; downloaded (AIA) and no revocation server is contacted, so an
;; evaluation is a local lookup of a few milliseconds and the result does
;; not depend on reachability. trustd updates its database on its own.
;; The host name is not given to the system policy; hostname matching
;; stays with check-hostname, as for the other trust sources.

(require ffi/unsafe)

(provide macos-trust-available?
         macos-trust-evaluate
         macos-trust-evaluate/code)

(define macos? (eq? 'macosx (system-type 'os*)))
(define cf (and macos? (ffi-lib "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")))
(define sec (and macos? (ffi-lib "/System/Library/Frameworks/Security.framework/Security")))
(define (cf-fn name type) (and cf (get-ffi-obj name cf type (lambda () #f))))
(define (sec-fn name type) (and sec (get-ffi-obj name sec type (lambda () #f))))

(define _CFIndex _long)
(define kCFStringEncodingUTF8 #x08000100)

(define CFRelease (cf-fn "CFRelease" (_fun _pointer -> _void)))
(define CFDataCreate (cf-fn "CFDataCreate" (_fun (_pointer = #f) _bytes _CFIndex -> _pointer)))
(define CFArrayCreate (cf-fn "CFArrayCreate" (_fun (_pointer = #f) _pointer _CFIndex _pointer -> _pointer)))
(define CFArrayGetCount (cf-fn "CFArrayGetCount" (_fun _pointer -> _CFIndex)))
(define CFArrayGetValueAtIndex (cf-fn "CFArrayGetValueAtIndex" (_fun _pointer _CFIndex -> _pointer)))
(define CFDataGetLength (cf-fn "CFDataGetLength" (_fun _pointer -> _CFIndex)))
(define CFDataGetBytePtr (cf-fn "CFDataGetBytePtr" (_fun _pointer -> _pointer)))
(define CFStringGetCString
  (cf-fn "CFStringGetCString" (_fun _pointer _bytes _CFIndex (_uint32 = kCFStringEncodingUTF8) -> _bool)))
(define CFErrorCopyDescription (cf-fn "CFErrorCopyDescription" (_fun _pointer -> _pointer)))
(define CFErrorGetCode (cf-fn "CFErrorGetCode" (_fun _pointer -> _CFIndex)))
(define kCFTypeArrayCallBacks (and cf (ffi-obj-ref "kCFTypeArrayCallBacks" cf (lambda () #f))))

(define SecCertificateCreateWithData
  (sec-fn "SecCertificateCreateWithData" (_fun (_pointer = #f) _pointer -> _pointer)))
(define SecCertificateCopyData (sec-fn "SecCertificateCopyData" (_fun _pointer -> _pointer)))
(define SecPolicyCreateSSL (sec-fn "SecPolicyCreateSSL" (_fun _bool (_pointer = #f) -> _pointer)))
(define SecTrustCreateWithCertificates
  (sec-fn "SecTrustCreateWithCertificates"
          (_fun _pointer _pointer (t : (_ptr o _pointer)) -> (r : _int32) -> (values r t))))
(define SecTrustSetNetworkFetchAllowed (sec-fn "SecTrustSetNetworkFetchAllowed" (_fun _pointer _bool -> _int32)))
(define SecTrustSetOCSPResponse (sec-fn "SecTrustSetOCSPResponse" (_fun _pointer _pointer -> _int32)))
(define SecTrustEvaluateWithError
  (sec-fn "SecTrustEvaluateWithError" (_fun _pointer (e : (_ptr o _pointer)) -> (ok : _bool) -> (values ok e))))
;; the evaluated chain: SecTrustCopyCertificateChain (macOS 12) or, before
;; that, SecTrustGetCertificateCount / SecTrustGetCertificateAtIndex
(define SecTrustCopyCertificateChain (sec-fn "SecTrustCopyCertificateChain" (_fun _pointer -> _pointer)))
(define SecTrustGetCertificateCount (sec-fn "SecTrustGetCertificateCount" (_fun _pointer -> _CFIndex)))
(define SecTrustGetCertificateAtIndex
  (sec-fn "SecTrustGetCertificateAtIndex" (_fun _pointer _CFIndex -> _pointer)))

(define macos-trust-available?
  (and CFRelease CFDataCreate CFArrayCreate kCFTypeArrayCallBacks SecCertificateCreateWithData
       SecCertificateCopyData SecPolicyCreateSSL SecTrustCreateWithCertificates
       SecTrustSetNetworkFetchAllowed SecTrustEvaluateWithError CFErrorCopyDescription
       (or SecTrustCopyCertificateChain (and SecTrustGetCertificateCount SecTrustGetCertificateAtIndex))
       #t))

(define (cfdata->bytes d)
  (define n (CFDataGetLength d))
  (define bs (make-bytes n))
  (memcpy bs (CFDataGetBytePtr d) n)
  bs)

(define (cfstring->string s)
  (define buf (make-bytes 1024))
  (if (CFStringGetCString s buf 1024)
      (bytes->string/utf-8 (car (regexp-match #rx#"^[^\0]*" buf)) #\?)
      "(no description)"))

;; ders: the chain as presented (DER, leaf first). purpose: 'server (we
;; check a server's certificate) or 'client. ocsp: a stapled OCSP response
;; (DER) or #f. Returns (values #t chain-ders) when the system trusts the
;; chain, chain-ders being the chain it built (leaf first, ending with the
;; trusted root), or (values #f message).
(define (macos-trust-evaluate ders #:purpose purpose #:ocsp [ocsp #f])
  (define-values (ok? result code) (macos-trust-evaluate/code ders #:purpose purpose #:ocsp ocsp))
  (values ok? result))

;; a third value: 'expired, 'not-yet-valid or 'revoked when that is the
;; system's reason (errSecCertificateExpired, errSecCertificateNotValidYet,
;; errSecCertificateRevoked in SecBase.h), else #f
(define (macos-trust-evaluate/code ders #:purpose purpose #:ocsp [ocsp #f])
  (unless macos-trust-available?
    (error 'macos-trust-evaluate "system trust evaluation is not available"))
  (define owned '())                              ; CF objects to release
  (define (own! p) (when p (set! owned (cons p owned))) p)
  (dynamic-wind
   void
   (lambda ()
     (define certs
       (for/list ([d (in-list ders)])
         (define data (own! (CFDataCreate d (bytes-length d))))
         (or (own! (SecCertificateCreateWithData data))
             (error 'macos-trust-evaluate "the system cannot parse a certificate"))))
     (define vec (malloc (* (ctype-sizeof _pointer) (max 1 (length certs))) 'raw))
     (for ([c (in-list certs)] [i (in-naturals)]) (ptr-set! vec _pointer i c))
     (define arr (own! (CFArrayCreate vec (length certs) kCFTypeArrayCallBacks)))
     (free vec)
     (define policy (own! (SecPolicyCreateSSL (eq? purpose 'server))))
     (define-values (status trust) (SecTrustCreateWithCertificates arr policy))
     (own! trust)
     (unless (zero? status) (error 'macos-trust-evaluate "SecTrustCreateWithCertificates: ~a" status))
     (SecTrustSetNetworkFetchAllowed trust #f)
     (when (and ocsp SecTrustSetOCSPResponse)
       (SecTrustSetOCSPResponse trust (own! (CFDataCreate ocsp (bytes-length ocsp)))))
     (define-values (ok? err) (SecTrustEvaluateWithError trust))
     (own! err)
     (cond
       [ok? (values #t (evaluated-chain trust own!) #f)]
       [else
        (values #f (if err
                       (let ([d (own! (CFErrorCopyDescription err))])
                         (format "~a (~a)" (if d (cfstring->string d) "rejected") (CFErrorGetCode err)))
                       "rejected")
                (and err
                     (case (CFErrorGetCode err)
                       [(-67818) 'expired]
                       [(-67819) 'not-yet-valid]
                       [(-67820) 'revoked]
                       [else #f])))]))
   (lambda () (for-each CFRelease owned))))

(define (evaluated-chain trust own!)
  (cond
    [SecTrustCopyCertificateChain
     (define arr (own! (SecTrustCopyCertificateChain trust)))
     (for/list ([i (in-range (if arr (CFArrayGetCount arr) 0))])
       (cfdata->bytes (own! (SecCertificateCopyData (CFArrayGetValueAtIndex arr i)))))]
    [else
     (for/list ([i (in-range (SecTrustGetCertificateCount trust))])
       (cfdata->bytes (own! (SecCertificateCopyData (SecTrustGetCertificateAtIndex trust i)))))]))

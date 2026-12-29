#lang racket/base
;; FIDO devices on USB: hidraw on Linux, IOKit on macOS. Windows gives access to them only through its own dialogs.

(require ffi/unsafe
         ffi/unsafe/atomic
         ffi/unsafe/custodian
         racket/file
         "../util/hid.rkt"
         "../util/interface.rkt")

(provide security-key-devices)

;; -> list of fido-device
(define (security-key-devices)
  (case (system-type 'os*)
    [(linux) (linux-devices)]
    [(macosx) (mac-devices)]
    [else '()]))

;; ================================ Linux

;; usage page 0xF1D0, usage 1, as the first items of the report descriptor
(define (fido-descriptor? bs) (regexp-match? #rx#"^\6\320\361\t\1" bs))
(define (linux-devices)
  (define base "/sys/class/hidraw")
  (for*/list ([d (if (directory-exists? base) (directory-list base) '())]
              [descriptor (in-value (build-path base d "device" "report_descriptor"))]
              #:when (with-handlers ([exn:fail:filesystem? (lambda (e) #f)]) (fido-descriptor? (file->bytes descriptor))))
    (define name
      (with-handlers ([exn:fail:filesystem? (lambda (e) (path->string d))])
        (define m (regexp-match #rx"HID_NAME=([^\n]*)" (file->string (build-path base d "device" "uevent"))))
        (if m (cadr m) (path->string d))))
    (fido-device name (lambda () (linux-open (build-path "/dev" d))) d)))
(define (linux-open path)
  (define-values (in out)
    (with-handlers ([exn:fail:filesystem? (lambda (e) (raise (exn:fail:fido (string-append "security key: cannot open the device: " (exn-message e)) (current-continuation-marks) 'transport #f)))])
      (open-input-output-file path #:exists 'update)))
  (file-stream-buffer-mode in 'none) (file-stream-buffer-mode out 'none)
  ;; each read takes one whole report
  (fido-link (lambda (r) (write-bytes (bytes-append #"\0" r) out) (void))
             (guard-evt (lambda () (handle-evt in (lambda (_) (with-handlers ([exn:fail? (lambda (e) eof)]) (define b (make-bytes REPORT-SIZE)) (define n (read-bytes-avail! b in)) (if (eof-object? n) eof (subbytes b 0 n)))))))
             (lambda () (close-input-port in) (close-output-port out))))

;; ================================ macOS

(define mac? (eq? (system-type 'os*) 'macosx))
(define iokit (and mac? (ffi-lib "/System/Library/Frameworks/IOKit.framework/IOKit")))
(define cf (and mac? (ffi-lib "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")))
(define-syntax-rule (define-io name type) (define name (and mac? (get-ffi-obj 'name iokit type))))
(define-syntax-rule (define-cf name type) (define name (and mac? (get-ffi-obj 'name cf type))))
(define-io IOHIDManagerCreate (_fun _pointer _uint32 -> _pointer))
(define-io IOHIDManagerSetDeviceMatching (_fun _pointer _pointer -> _void))
(define-io IOHIDManagerCopyDevices (_fun _pointer -> _pointer))
(define-io IOHIDDeviceGetProperty (_fun _pointer _pointer -> _pointer))
(define-io IOHIDDeviceOpen (_fun _pointer _uint32 -> _int32))
(define-io IOHIDDeviceClose (_fun _pointer _uint32 -> _int32))
(define-io IOHIDDeviceSetReport (_fun _pointer _int _long _bytes _long -> _int32))
(define-io IOHIDDeviceRegisterInputReportCallback (_fun _pointer _pointer _long _pointer _pointer -> _void))
(define-io IOHIDDeviceRegisterRemovalCallback (_fun _pointer _pointer _pointer -> _void))
(define-io IOHIDDeviceScheduleWithRunLoop (_fun _pointer _pointer _pointer -> _void))
(define-io IOHIDDeviceUnscheduleFromRunLoop (_fun _pointer _pointer _pointer -> _void))
(define-cf CFRelease (_fun _pointer -> _void))
(define-cf CFRetain (_fun _pointer -> _pointer))
(define-cf CFSetGetCount (_fun _pointer -> _long))
(define-cf CFSetGetValues (_fun _pointer _pointer -> _void))
(define-cf CFStringCreateWithCString (_fun (_pointer = #f) _bytes (_uint32 = #x08000100) -> _pointer))
(define-cf CFStringGetCString (_fun _pointer _bytes _long (_uint32 = #x08000100) -> _bool))
(define-cf CFNumberCreate (_fun (_pointer = #f) (_long = 3) (_ptr i _int32) -> _pointer))
(define-cf CFNumberGetValue (_fun _pointer (_long = 3) (v : (_ptr o _int32)) -> _bool -> v))
(define-cf CFDictionaryCreateMutable (_fun (_pointer = #f) (_long = 0) _pointer _pointer -> _pointer))
(define-cf CFDictionarySetValue (_fun _pointer _pointer _pointer -> _void))
(define-cf CFRunLoopGetCurrent (_fun -> _pointer))
(define-cf CFRunLoopRunInMode (_fun _pointer _double _bool -> _int32))
(define (cf-string s) (CFStringCreateWithCString (bytes-append (string->bytes/utf-8 s) #"\0")))

(define (mac-devices)
  (define manager (IOHIDManagerCreate #f 0))
  (define match (CFDictionaryCreateMutable (ffi-obj-ref "kCFTypeDictionaryKeyCallBacks" cf) (ffi-obj-ref "kCFTypeDictionaryValueCallBacks" cf)))
  (for ([k '("DeviceUsagePage" "DeviceUsage")] [v '(#xF1D0 1)])
    (define ks (cf-string k)) (define vn (CFNumberCreate v))
    (CFDictionarySetValue match ks vn) (CFRelease ks) (CFRelease vn))
  (IOHIDManagerSetDeviceMatching manager match)
  (CFRelease match)
  (define set (IOHIDManagerCopyDevices manager))
  (define n (if set (CFSetGetCount set) 0))
  (define refs (malloc 'atomic-interior (* 8 (max 1 n))))
  (when set (CFSetGetValues set refs))
  (define product (cf-string "Product"))
  (define location (cf-string "LocationID"))    ; number of the USB port
  (define l
    (for/list ([i n])
      (define d (CFRetain (ptr-ref refs _pointer i)))
      (define p (IOHIDDeviceGetProperty d product))
      (define b (make-bytes 256 0))
      (define name (if (and p (CFStringGetCString p b 256)) (bytes->string/utf-8 (car (regexp-match #rx#"^[^\0]*" b)) #\?) "security key"))
      (register-finalizer d CFRelease)
      (define where (IOHIDDeviceGetProperty d location))
      (fido-device name (lambda () (mac-open d)) (if where (CFNumberGetValue where) i))))
  (CFRelease product) (CFRelease location)
  (when set (CFRelease set))
  (CFRelease manager)
  l)

(define _report-callback (_fun #:atomic? #t #:keep #t _pointer _int32 _pointer _int _uint32 _pointer _long -> _void))
(define _removal-callback (_fun #:atomic? #t #:keep #t _pointer _int32 _pointer -> _void))
(define (mac-open d)
  (define r (IOHIDDeviceOpen d 0))
  (unless (zero? r) (raise (exn:fail:fido (format "security key: cannot open the device: error ~a" (number->string (bitwise-and r #xFFFFFFFF) 16)) (current-continuation-marks) 'transport #f)))
  ;; a mode for this link alone, so that running the loop here runs nobody else's callbacks
  (define mode (cf-string (symbol->string (gensym 'racket-ssh-fido))))
  (define buffer (malloc 'raw REPORT-SIZE))
  ;; the following are only touched in atomic mode
  (define queue '())                    ; newest first
  (define gone? #f)
  (define open? #t)
  (define loop #f)                      ; the run loop, once the device is in it
  (define on-report (function-ptr (lambda (context result sender type id report len)
                                    (define b (make-bytes len)) (memcpy b report len) (set! queue (cons b queue))) _report-callback))
  (define on-removal (function-ptr (lambda (context result sender) (set! gone? #t)) _removal-callback))
  (define-syntax-rule (atomically e ...) (begin (start-atomic) (begin0 (let () e ...) (end-atomic))))
  (define (close!)
    (atomically
     (when open?
       (set! open? #f)
       (when loop (IOHIDDeviceUnscheduleFromRunLoop d loop mode))
       (IOHIDDeviceRegisterInputReportCallback d buffer REPORT-SIZE #f #f)
       (IOHIDDeviceRegisterRemovalCallback d #f #f)
       (IOHIDDeviceClose d 0)
       (free buffer) (CFRelease mode)
       ;; keep the callbacks until here
       (void/reference-sink on-report on-removal))))
  (IOHIDDeviceRegisterInputReportCallback d buffer REPORT-SIZE on-report #f)
  (IOHIDDeviceRegisterRemovalCallback d on-removal #f)
  (define registration (register-custodian-shutdown close! (lambda (_) (close!))))
  (unless registration (close!) (raise (exn:fail:fido "security key: the custodian has been shut down" (current-continuation-marks) 'transport #f)))
  (define (finish) (close!) (unregister-custodian-shutdown close! registration))
  (define reports (make-channel))
  (define opener (current-thread))
  ;; The run loop belongs to the operating system's thread that runs this Racket thread, and nobody may wait in it. So
  ;; all that has to do with it happens in this thread, wherever the link is used.
  (define reader
    (thread (lambda ()
              (atomically (when open? (set! loop (CFRunLoopGetCurrent)) (IOHIDDeviceScheduleWithRunLoop d loop mode)))
              (define (give v) (not (eq? opener (sync (channel-put-evt reports v) opener))))
              (let next ()
                (define l (atomically (when open? (CFRunLoopRunInMode mode 0.0 #t)) (begin0 (reverse queue) (set! queue '()))))
                (define go-on?
                  (and (for/and ([b l]) (give b))
                       (if gone? (let loop () (and (give eof) (loop))) (not (thread-dead? opener)))))
                (cond [(not go-on?) (finish)]       ; whoever opened the device was killed
                      [else (when (null? l) (sleep 0.005)) (next)])))))
  (fido-link (lambda (report)
               (define r (atomically (if (and open? (not gone?)) (IOHIDDeviceSetReport d 1 0 report REPORT-SIZE) #f)))
               (unless r (raise (exn:fail:fido "security key: the device is gone" (current-continuation-marks) 'transport #f)))
               (unless (zero? r) (raise (exn:fail:fido "security key: cannot send to the device" (current-continuation-marks) 'transport #f))))
             reports
             (lambda () (kill-thread reader) (finish))))

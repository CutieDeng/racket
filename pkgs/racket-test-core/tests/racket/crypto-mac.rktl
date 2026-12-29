
(load-relative "loadtest.rktl")

(Section 'crypto-mac)

(require racket/crypto
         file/sha1)

;; ----------------------------------------
;; SipHash-2-4 (reference vectors: 16-byte key = 0..15, input byte i = i)

(define sip-key (list->bytes (for/list ([i (in-range 16)]) i)))
(define (sip-in len) (list->bytes (for/list ([i (in-range len)]) i)))
(define (sip24 len) (bytes->hex-string (siphash-2-4 sip-key (sip-in len))))

(test "310e0edd47db6f72" sip24 0)
(test "fd67dc93c539f874" sip24 1)
(test "5a4fa9d909806c0d" sip24 2)
(test "2d7efbd796666785" sip24 3)
(test "b7877127e09427cf" sip24 4)
(test "8da699cd64557618" sip24 5)
(test "cee3fe586e46c9cb" sip24 6)
(test "37d1018bf50002ab" sip24 7)

;; output is 8 bytes
(test 8 bytes-length (siphash-2-4 sip-key #"anything"))
;; region selection matches a copy
(test (siphash-2-4 sip-key (subbytes (bytes-append #"XX" (sip-in 3)) 2))
      values (siphash-2-4 sip-key (bytes-append #"XX" (sip-in 3)) #:start 2))

;; SipHash-1-3 differs from SipHash-2-4 and is deterministic
(test #f equal? (siphash-1-3 sip-key #"data") (siphash-2-4 sip-key #"data"))
(test (siphash-1-3 sip-key #"data") values (siphash-1-3 sip-key #"data"))
(test 8 bytes-length (siphash-1-3 sip-key #"data"))

;; different keys give different results
(test #f equal? (siphash-2-4 sip-key #"x") (siphash-2-4 (make-bytes 16 0) #"x"))

;; ----------------------------------------
;; Negative cases

;; key must be exactly 16 bytes
(err/rt-test (siphash-2-4 (make-bytes 8) #"x") exn:fail?)
(err/rt-test (siphash-2-4 (make-bytes 32) #"x") exn:fail?)
(err/rt-test (siphash-2-4 "not bytes" #"x") exn:fail:contract?)
(err/rt-test (siphash-2-4 sip-key "not bytes") exn:fail:contract?)

;; ----------------------------------------
;; BLAKE3 keyed mode

;; The official test vectors ("test_vectors.json" of the BLAKE3
;; reference implementation): input byte i is i modulo 251, and each
;; output is the 131-byte extended output, whose first 32 bytes are the
;; default output. The lengths cover one chunk, the chunk boundary and
;; trees of several levels.
(define (blake3-input n)
  (define bs (make-bytes n))
  (for ([i (in-range n)]) (bytes-set! bs i (modulo i 251)))
  bs)
(define (blake3-want v) (apply string-append (cdr v)))
(define blake3-key #"whats the Elvish word for friend")
(define blake3-keyed-vectors
  '(
    (0 "92b2b75604ed3c761f9d6f62392c8a9227ad0ea3f09573e783f1498a4ed60d26b18171a2f22a4b94822c701f"
     "107153dba24918c4bae4d2945c20ece13387627d3b73cbf97b797d5e59948c7ef788f54372df45e45e4293c7"
     "dc18c1d41144a9758be58960856be1eabbe22c2653190de560ca3b2ac4aa692a9210694254c371e851bc8f")
    (1 "6d7878dfff2f485635d39013278ae14f1454b8c0a3a2d34bc1ab38228a80c95b6568c0490609413006fbd428"
     "eb3fd14e7756d90f73a4725fad147f7bf70fd61c4e0cf7074885e92b0e3f125978b4154986d4fb202a3f331a"
     "3fb6cf349a3a70e49990f98fe4289761c8602c4e6ab1138d31d3b62218078b2f3ba9a88e1d08d0dd4cea11")
    (1023 "c951ecdf03288d0fcc96ee3413563d8a6d3589547f2c2fb36d9786470f1b9d6e890316d2e6d8b8c25b0a5b21"
     "80f94fb1a158ef508c3cde45e2966bd796a696d3e13efd86259d756387d9becf5c8bf1ce2192b87025152907"
     "b6d8cc33d17826d8b7b9bc97e38c3c85108ef09f013e01c229c20a83d9e8efac5b37470da28575fd755a10")
    (1024 "75c46f6f3d9eb4f55ecaaee480db732e6c2105546f1e675003687c31719c7ba4a78bc838c72852d4f49c864a"
     "cb7adafe2478e824afe51c8919d06168414c265f298a8094b1ad813a9b8614acabac321f24ce61c5a5346eb5"
     "19520d38ecc43e89b5000236df0597243e4d2493fd626730e2ba17ac4d8824d09d1a4a8f57b8227778e2de")
    (1025 "357dc55de0c7e382c900fd6e320acc04146be01db6a8ce7210b7189bd664ea69362396b77fdc0d2634a55297"
     "0843722066c3c15902ae5097e00ff53f1e116f1cd5352720113a837ab2452cafbde4d54085d9cf5d21ca6130"
     "71551b25d52e69d6c81123872b6f19cd3bc1333edf0c52b94de23ba772cf82636cff4542540a7738d5b930")
    (2049 "9f29700902f7c86e514ddc4df1e3049f258b2472b6dd5267f61bf13983b78dd5f9a88abfefdfa1e00b418971"
     "f2b39c64ca621e8eb37fceac57fd0c8fc8e117d43b81447be22d5d8186f8f5919ba6bcc6846bd7d50726c06d"
     "245672c2ad4f61702c646499ee1173daa061ffe15bf45a631e2946d616a4c345822f1151284712f76b2b0e")
    (3073 "68dede9bef00ba89e43f31a6825f4cf433389fedae75c04ee9f0cf16a427c95a96d6da3fe985054d3478865b"
     "e9a092250839a697bbda74e279e8a9e69f0025e4cfddd6cfb434b1cd9543aaf97c635d1b451a4386041e4bb1"
     "00f5e45407cbbc24fa53ea2de3536ccb329e4eb9466ec37093a42cf62b82903c696a93a50b702c80f3c3c5")
    (8193 "954a2a75420c8d6547e3ba5b98d963e6fa6491addc8c023189cc519821b4a1f5f03228648fd983aef045c2fa"
     "8290934b0866b615f585149587dda2299039965328835a2b18f1d63b7e300fc76ff260b571839fe44876a4ea"
     "e66cbac8c67694411ed7e09df51068a22c6e67d6d3dd2cca8ff12e3275384006c80f4db68023f24eebba57")
    (102400 "1c35d1a5811083fd7119f5d5d1ba027b4d01c0c6c49fb6ff2cf75393ea5db4a7f9dbdd3e1d81dcbca3ba241b"
     "b18760f207710b751846faaeb9dff8262710999a59b2aa1aca298a032d94eacfadf1aa192418eb54808db23b"
     "56e34213266aa08499a16b354f018fc4967d05f8b9d2ad87a7278337be9693fc638a3bfdbe314574ee6fc4")
    ))

(for ([v (in-list blake3-keyed-vectors)])
  (define n (car v))
  (define in (blake3-input n))
  (define want (blake3-want v))
  (test want `(blake3-mac ,n)
        (bytes->hex-string (blake3-mac-bytes blake3-key in #:length 131)))
  (test (substring want 0 64) `(blake3-mac-32 ,n)
        (bytes->hex-string (blake3-mac-bytes blake3-key in)))
  ;; the same input in three pieces
  (let ([m (make-blake3-mac blake3-key)]
        [a (quotient n 3)]
        [b (quotient (* 2 n) 3)])
    (blake3-mac-update! m in #:end a)
    (blake3-mac-update! m in #:start a #:end b)
    (blake3-mac-update! m in #:start b)
    (test want `(blake3-mac-incremental ,n)
          (bytes->hex-string (blake3-mac-final! m #:length 131))))
  ;; region selection matches a copy
  (test want `(blake3-mac-region ,n)
        (bytes->hex-string (blake3-mac-bytes blake3-key (bytes-append #"XX" in #"YYY")
                                             #:start 2 #:end (+ 2 n) #:length 131))))

(test #t blake3-mac? (make-blake3-mac blake3-key))
(test #f blake3-mac? (make-hmac 'sha256 blake3-key))
(test 32 bytes-length (blake3-mac-bytes blake3-key #"x"))
;; the three modes of BLAKE3 are separate functions of the same input
(test #f equal? (blake3-mac-bytes blake3-key #"x") (digest-bytes 'blake3 #"x"))
(test #f equal? (blake3-mac-bytes blake3-key #"x") (blake3-mac-bytes (make-bytes 32 1) #"x"))
;; a shorter tag is a prefix of a longer one
(test (subbytes (blake3-mac-bytes blake3-key #"msg") 0 16)
      values (blake3-mac-bytes blake3-key #"msg" #:length 16))

;; a copy after a prefix of more than one chunk: each branch is the MAC
;; of its own input
(let* ([prefix (blake3-input 3000)]
       [m (make-blake3-mac blake3-key)])
  (blake3-mac-update! m prefix)
  (define m2 (blake3-mac-copy m))
  (blake3-mac-update! m #"tail-a")
  (blake3-mac-update! m2 #"tail-b")
  (test (blake3-mac-bytes blake3-key (bytes-append prefix #"tail-a")) blake3-mac-final! m)
  (test (blake3-mac-bytes blake3-key (bytes-append prefix #"tail-b")) blake3-mac-final! m2)
  ;; a finished MAC cannot be used again, and neither can a copy of it
  (err/rt-test (blake3-mac-update! m #"x") exn:fail?)
  (err/rt-test (blake3-mac-final! m) exn:fail?)
  (err/rt-test (blake3-mac-final! (blake3-mac-copy m)) exn:fail?)
  (err/rt-test (blake3-mac-update! (blake3-mac-copy m) #"x") exn:fail?))

;; finishing clears the context, which holds the key; so does a failed finish
(let ([ctx-of (parameterize ([current-namespace (module->namespace 'racket/crypto/mac)])
                (eval 'blake3-mac-ctx))])
  (define m (make-blake3-mac blake3-key))
  (define ctx (ctx-of m))
  ;; the key words are in host byte order
  (unless (system-big-endian?)
    (test blake3-key subbytes ctx 0 32))
  (blake3-mac-update! m #"data")
  (blake3-mac-final! m)
  (test (make-bytes (bytes-length ctx) 0) values ctx)
  (let* ([m (make-blake3-mac blake3-key)]
         [ctx (ctx-of m)])
    ;; a damaged context makes the finish fail
    (bytes-set! ctx 32 #x20)
    (err/rt-test (blake3-mac-final! m) exn:fail?)
    (test (make-bytes (bytes-length ctx) 0) values ctx)
    (err/rt-test (blake3-mac-final! m) exn:fail?))
  ;; a length that cannot be allocated fails before the MAC is finished:
  ;; the MAC is still usable and still holds its state
  (let* ([m (make-blake3-mac blake3-key)]
         [ctx (ctx-of m)])
    (blake3-mac-update! m #"data")
    (err/rt-test (blake3-mac-final! m #:length (expt 2 62)) exn:fail?)
    (test #f equal? (make-bytes (bytes-length ctx) 0) ctx)
    (test (blake3-mac-bytes blake3-key #"data") blake3-mac-final! m)))

;; two threads that finish the same MAC: one gets the MAC and the other
;; an error. Without the claim in `blake3-mac-final!`, the second one
;; can finish the cleared context and get a value that depends on
;; neither the key nor the data
(let ([want (blake3-mac-bytes blake3-key #"data" #:length 4096)]
      [n 4000])
  (define macs (for/vector ([i (in-range n)])
                 (define m (make-blake3-mac blake3-key))
                 (blake3-mac-update! m #"data")
                 m))
  (define (finisher results)
    (thread (lambda ()
              (for ([i (in-range n)])
                (vector-set! results i
                             (with-handlers ([exn:fail? (lambda (e) 'error)])
                               (blake3-mac-final! (vector-ref macs i) #:length 4096)))))))
  (define r1 (make-vector n #f))
  (define r2 (make-vector n #f))
  (define t1 (finisher r1))
  (define t2 (finisher r2))
  (thread-wait t1)
  (thread-wait t2)
  (test n 'blake3-mac-one-finisher
        (for/sum ([a (in-vector r1)] [b (in-vector r2)])
          (if (or (and (equal? a want) (eq? b 'error))
                  (and (eq? a 'error) (equal? b want)))
              1
              0))))

;; the key is exactly 32 bytes
(err/rt-test (blake3-mac-bytes (make-bytes 31) #"x") exn:fail:contract?)
(err/rt-test (blake3-mac-bytes (make-bytes 33) #"x") exn:fail:contract?)
(err/rt-test (blake3-mac-bytes #"" #"x") exn:fail:contract?)
(err/rt-test (blake3-mac-bytes "whats the Elvish word for friend" #"x") exn:fail:contract?)
(err/rt-test (make-blake3-mac (make-bytes 16)) exn:fail:contract?)
;; a tag is at least 16 bytes
(err/rt-test (blake3-mac-bytes blake3-key #"x" #:length 15) exn:fail:contract?)
(err/rt-test (blake3-mac-bytes blake3-key #"x" #:length 0) exn:fail:contract?)
(err/rt-test (blake3-mac-final! (make-blake3-mac blake3-key) #:length 8) exn:fail:contract?)
(err/rt-test (blake3-mac-bytes blake3-key #"x" #:length 16.0) exn:fail:contract?)
(err/rt-test (blake3-mac-bytes blake3-key #"x" #:length (expt 2 62)) exn:fail?)
(test 16 bytes-length (blake3-mac-bytes blake3-key #"x" #:length 16))
;; a region outside the data
(err/rt-test (blake3-mac-bytes blake3-key #"abc" #:end 4) exn:fail:contract?)
(err/rt-test (blake3-mac-bytes blake3-key #"abc" #:start 2 #:end 1) exn:fail:contract?)
(err/rt-test (blake3-mac-update! (make-blake3-mac blake3-key) #"abc" #:start 4) exn:fail:contract?)
(err/rt-test (blake3-mac-update! (make-blake3-mac blake3-key) "abc") exn:fail:contract?)

;; the primitive: argument checks, and a context whose mode flag (the
;; 32-bit word after the 8 key words) is not one that a context has
(let ([k:blake3-init! (dynamic-require ''#%kernel 'crypto-blake3-init!)]
      [k:update! (dynamic-require ''#%kernel 'crypto-digest-update!)]
      [k:final! (dynamic-require ''#%kernel 'crypto-digest-final!)]
      [size ((dynamic-require ''#%kernel 'crypto-digest-ctx-size) 'blake3)])
  (define ctx (make-bytes size))
  (err/rt-test (k:blake3-init! 'keyed ctx #"") exn:fail?)
  (err/rt-test (k:blake3-init! 'keyed ctx (make-bytes 31)) exn:fail?)
  (err/rt-test (k:blake3-init! 'keyed ctx (make-bytes 33)) exn:fail?)
  (err/rt-test (k:blake3-init! 'hash ctx blake3-key) exn:fail:contract?)
  (err/rt-test (k:blake3-init! "keyed" ctx blake3-key) exn:fail:contract?)
  ;; a symbol that only starts like a mode name
  (err/rt-test (k:blake3-init! (string->symbol "keyed\0x") ctx blake3-key) exn:fail:contract?)
  (err/rt-test (k:blake3-init! (string->symbol "derive-key\0") ctx blake3-key) exn:fail:contract?)
  (err/rt-test (k:blake3-init! 'keyed (make-bytes (sub1 size)) blake3-key) exn:fail?)
  (err/rt-test (k:blake3-init! 'keyed (bytes->immutable-bytes ctx) blake3-key) exn:fail:contract?)
  (err/rt-test (k:blake3-init! 'keyed ctx "whats the Elvish word for friend") exn:fail:contract?)
  (err/rt-test (k:blake3-init! 'derive-key ctx 'context) exn:fail:contract?)
  ;; an immutable key and an empty context string are fine
  (test (void) k:blake3-init! 'keyed ctx #"whats the Elvish word for friend")
  (test (void) k:blake3-init! 'derive-key ctx #"")
  (for* ([mode (in-list '(keyed derive-key))]
         [flags (in-list '(#x20 #x80 #x30 #x50 #xffffffff))])
    (k:blake3-init! mode ctx blake3-key)
    (integer->integer-bytes flags 4 #f (system-big-endian?) ctx 32)
    (err/rt-test (k:update! 'blake3 ctx (make-bytes 2000 7)) exn:fail?)
    (err/rt-test (k:final! 'blake3 ctx (make-bytes 32)) exn:fail?)))

(report-errs)

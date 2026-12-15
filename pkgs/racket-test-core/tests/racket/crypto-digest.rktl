
(load-relative "loadtest.rktl")

(Section 'crypto-digest)

(require racket/crypto
         file/sha1)

(define (hx alg in) (bytes->hex-string (digest-bytes alg in)))

;; ----------------------------------------
;; SHA-2 (FIPS 180-4 vectors)

(test "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
      hx 'sha256 #"abc")
(test "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
      hx 'sha256 #"")
(test "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
      hx 'sha256 #"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")
(test "23097d223405d8228642a477bda255b32aadbce4bda0b3f7e36c9da7"
      hx 'sha224 #"abc")
(test (string-append "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a"
                     "2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f")
      hx 'sha512 #"abc")
(test "cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed8086072ba1e7cc2358baeca134c825a7"
      hx 'sha384 #"abc")
(test "53048e2681941ef99b2e29b76b4c7dabe4c2d0c634fc6d46e0e2f13107e7af23"
      hx 'sha512/256 #"abc")

;; ----------------------------------------
;; SHA-3 and SHAKE (FIPS 202 vectors)

(test "3a985da74fe225b2045c172d6bd390bd855f086e3e9d525b46bfe24511431532"
      hx 'sha3-256 #"abc")
(test "a7ffc6f8bf1ed76651c14756a061d662f580ff4de43b49fa82d80a4b80f8434a"
      hx 'sha3-256 #"")
(test (string-append "b751850b1a57168a5693cd924b6b096e08f621827444f70d884f5d0240d2712e"
                     "10e116e9192af3c91a7ec57647e3934057340b4cf408d5a56592f8274eec53f0")
      hx 'sha3-512 #"abc")
(test "e642824c3f8cf24ad09234ee7d3c766fc9a3a5168d0c94ad73b46fdf"
      hx 'sha3-224 #"abc")
(test "ec01498288516fc926459f58e2c6ad8df9b473cb0fc08c2596da7cf0e49be4b298d88cea927ac7f539f1edf228376d25"
      hx 'sha3-384 #"abc")
;; SHAKE XOF (empty input)
(test "7f9c2ba4e88f827d616045507605853ed73b8093f6efbc88eb1a6eacfa66ef26"
      values (bytes->hex-string (digest-bytes 'shake128 #"" #:length 32)))
(test (string-append "46b9dd2b0ba88d13233b3feb743eeb243fcd52ea62b81b82b50c27646ed5762f"
                     "d75dc4ddd8c0f200cb05019d67b592f6fc821c49479ab48640292eacb3b7c4be")
      values (bytes->hex-string (digest-bytes 'shake256 #"" #:length 64)))

;; ----------------------------------------
;; BLAKE2b (RFC 7693)

(test (string-append "ba80a53f981c4d0d6a2797b69f12f6e94c212f14685ac4b74b12bb6fdbffa2d1"
                     "7d87c5392aab792dc252d5de4533cc9518d38aa8dbf1925ab92386edd4009923")
      hx 'blake2b #"abc")

;; ----------------------------------------
;; BLAKE3 (official spec; default 32-byte output, also an XOF)

(test "6437b3ac38465133ffb63b75273a8db548c558465d79db03fd359c6cd5bd9d85"
      hx 'blake3 #"abc")
(test "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262"
      hx 'blake3 #"")
;; XOF: default length is 32, but longer is allowed and a prefix of it
(test (subbytes (digest-bytes 'blake3 #"abc" #:length 131) 0 32)
      values (digest-bytes 'blake3 #"abc"))
(test 32 digest-output-size 'blake3)
(test #t digest-xof? 'blake3)
;; multi-chunk input (2 KiB) incremental == one-shot
(let ([msg (make-bytes 2048 90)])
  (define d (make-digest 'blake3))
  (digest-update! d msg #:start 0 #:end 1000)
  (digest-update! d msg #:start 1000 #:end 2048)
  (test (digest-bytes 'blake3 msg) digest-final! d))

;; ----------------------------------------
;; Region selection (#:start / #:end)

(test (hx 'sha256 #"abc")
      values (bytes->hex-string (digest-bytes 'sha256 #"__abc__" #:start 2 #:end 5)))

;; ----------------------------------------
;; Incremental == one-shot, arbitrary chunking

(let ([msg #"the quick brown fox jumps over the lazy dog"])
  (for ([alg '(sha256 sha512 sha3-256 blake2b)])
    (define d (make-digest alg))
    (for ([i (in-range (bytes-length msg))])
      (digest-update! d msg #:start i #:end (add1 i)))
    (test (digest-bytes alg msg) digest-final! d)))

;; XOF incremental
(let ([d (make-digest 'shake256)])
  (digest-update! d #"abc")
  (test (digest-bytes 'shake256 #"abc" #:length 40)
        digest-final! d #:length 40))

;; ----------------------------------------
;; Context copy (fork) and peek

;; Fork at a non-block-boundary offset: both branches must match a
;; full one-shot recompute, for every algorithm.
(let ([prefix (make-bytes 100 65)]
      [sfx-a #"suffix one"]
      [sfx-b #"and a different, longer suffix two"])
  (for ([alg (in-list (digest-algorithms))])
    (define len (and (digest-xof? alg) 48))
    (define (one-shot suffix)
      (digest-bytes alg (bytes-append prefix suffix) #:length len))
    (define d (make-digest alg))
    (digest-update! d prefix)
    (define d2 (digest-copy d))
    (digest-update! d sfx-a)
    (digest-update! d2 sfx-b)
    (test (one-shot sfx-a) digest-final! d #:length len)
    (test (one-shot sfx-b) digest-final! d2 #:length len)))

;; BLAKE3 fork with a multi-chunk prefix (CV stack in play)
(let* ([prefix (make-bytes 3000 42)]
       [d (make-digest 'blake3)])
  (digest-update! d prefix)
  (define d2 (digest-copy d))
  (digest-update! d #"tail-a")
  (digest-update! d2 #"tail-b")
  (test (digest-bytes 'blake3 (bytes-append prefix #"tail-a")) digest-final! d)
  (test (digest-bytes 'blake3 (bytes-append prefix #"tail-b")) digest-final! d2))

;; peek returns the digest so far and leaves the context usable
(let ([d (make-digest 'sha256)])
  (digest-update! d #"hello ")
  (test (digest-bytes 'sha256 #"hello ") digest-peek d)
  (digest-update! d #"world")
  (test (digest-bytes 'sha256 #"hello world") digest-peek d)
  (test (digest-bytes 'sha256 #"hello world") digest-final! d))
;; XOF peek needs a length
(let ([d (make-digest 'shake128)])
  (digest-update! d #"abc")
  (test (digest-bytes 'shake128 #"abc" #:length 16) digest-peek d #:length 16))
;; a copy of a finalized digest is finalized too, and peek respects it
(err/rt-test (let ([d (make-digest 'sha256)])
               (digest-final! d)
               (digest-final! (digest-copy d)))
             exn:fail?)
(err/rt-test (let ([d (make-digest 'sha256)]) (digest-final! d) (digest-peek d))
             exn:fail?)

;; ----------------------------------------
;; Port input matches byte-string input

(test (digest-bytes 'sha256 #"hello world")
      values (digest-bytes 'sha256 (open-input-bytes #"hello world")))
(test (digest-bytes 'sha512 (make-bytes 100000 65))
      values (digest-bytes 'sha512 (open-input-bytes (make-bytes 100000 65))))

;; ----------------------------------------
;; Metadata

(test 32 digest-output-size 'sha256)
(test 64 digest-output-size 'sha512)
(test 64 digest-block-size 'sha256)
(test 136 digest-block-size 'sha3-256)
(test #t digest-xof? 'shake128)
(test #f digest-xof? 'sha256)
(test #t list? (member 'sha3-256 (digest-algorithms)))

;; ----------------------------------------
;; SHA-1 and MD5 (legacy, broken; vectors from FIPS 180-4 / RFC 1321)

(test "a9993e364706816aba3e25717850c26c9cd0d89d" hx 'sha1 #"abc")
(test "da39a3ee5e6b4b0d3255bfef95601890afd80709" hx 'sha1 #"")
(test "84983e441c3bd26ebaae4aa1f95129e5e54670f1"
      hx 'sha1 #"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")
(test "900150983cd24fb0d6963f7d28e17f72" hx 'md5 #"abc")
(test "d41d8cd98f00b204e9800998ecf8427e" hx 'md5 #"")
(test "9e107d9d372bb6826bd81d3542a419d6"
      hx 'md5 #"The quick brown fox jumps over the lazy dog")
(test 20 digest-output-size 'sha1)
(test 16 digest-output-size 'md5)

;; ----------------------------------------
;; Negative cases

(err/rt-test (digest-bytes 'sha999 #"x") exn:fail:contract?)       ; unknown alg
(err/rt-test (digest-bytes 'shake128 #"x") exn:fail:contract?)     ; XOF needs #:length
(err/rt-test (digest-output-size 'shake128) exn:fail:contract?)    ; XOF has no fixed size
(err/rt-test (digest-bytes 'sha256 "not bytes") exn:fail:contract?)
(err/rt-test (digest-bytes 'sha256 #"abc" #:length 0) exn:fail:contract?)
;; use after finalize
(err/rt-test (let ([d (make-digest 'sha256)]) (digest-final! d) (digest-update! d #"x"))
             exn:fail?)
(err/rt-test (let ([d (make-digest 'sha256)]) (digest-final! d) (digest-final! d))
             exn:fail?)

;; ----------------------------------------
;; HMAC (RFC 4231)

(define (hmac-hx alg key data) (bytes->hex-string (hmac-bytes alg key data)))

(test "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"
      hmac-hx 'sha256 (make-bytes 20 #x0b) #"Hi There")
(test "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
      hmac-hx 'sha256 #"Jefe" #"what do ya want for nothing?")
(test "773ea91e36800e46854db8ebd09181a72959098b3ef8c122d9635514ced565fe"
      hmac-hx 'sha256 (make-bytes 20 #xaa) (make-bytes 50 #xdd))
;; long key (> block size): hashed first
(test "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"
      hmac-hx 'sha256 (make-bytes 131 #xaa) #"Test Using Larger Than Block-Size Key - Hash Key First")
(test (string-append "164b7a7bfcf819e2e395fbe73b56e0a387bd64222e831fd610270cd7ea250554"
                     "9758bf75c05a994a6d034f65f8f0e6fdcaeab1a34d4a6b4b636e070a38bce737")
      hmac-hx 'sha512 #"Jefe" #"what do ya want for nothing?")

;; HMAC incremental == one-shot
(let ([h (make-hmac 'sha256 #"key")])
  (hmac-update! h #"The quick brown fox ")
  (hmac-update! h #"jumps over the lazy dog")
  (test (hmac-bytes 'sha256 #"key" #"The quick brown fox jumps over the lazy dog")
        hmac-final! h))

;; HMAC copy: many MACs from one primed context, and mid-stream forks
(let ([base (make-hmac 'sha256 #"key")])
  (define h1 (hmac-copy base))
  (hmac-update! h1 #"message one")
  (test (hmac-bytes 'sha256 #"key" #"message one") hmac-final! h1)
  (define h2 (hmac-copy base))
  (hmac-update! h2 #"message two")
  (test (hmac-bytes 'sha256 #"key" #"message two") hmac-final! h2)
  (hmac-update! base #"shared prefix ")
  (define h3 (hmac-copy base))
  (hmac-update! base #"left")
  (hmac-update! h3 #"right")
  (test (hmac-bytes 'sha256 #"key" #"shared prefix left") hmac-final! base)
  (test (hmac-bytes 'sha256 #"key" #"shared prefix right") hmac-final! h3))
;; long key (hashed to a key block) through the primed-midstate path
(let* ([key (make-bytes 200 7)]
       [h (make-hmac 'sha512 key)])
  (hmac-update! h #"data")
  (test (hmac-bytes 'sha512 key #"data") hmac-final! h))
(err/rt-test (let ([h (make-hmac 'sha256 #"k")])
               (hmac-final! h)
               (hmac-final! (hmac-copy h)))
             exn:fail?)

;; HMAC with a SHA-3 digest
(test #t bytes? (hmac-bytes 'sha3-256 #"k" #"data"))

;; Negative: XOF cannot key an HMAC; finalized reuse
(err/rt-test (hmac-bytes 'shake128 #"k" #"d") exn:fail:contract?)
(err/rt-test (let ([h (make-hmac 'sha256 #"k")]) (hmac-final! h) (hmac-final! h)) exn:fail?)

;; Kernel primitives: an out-len near the fixnum limit must be reported as
;; out of range, not wrap around the start+len check and write past `out`
(when (crypto-primitives-available?)
  (let ([huge (sub1 (expt 2 62))]
        [k:oneshot! (dynamic-require ''#%kernel 'crypto-digest-oneshot!)]
        [k:final! (dynamic-require ''#%kernel 'crypto-digest-final!)]
        [k:init! (dynamic-require ''#%kernel 'crypto-digest-init!)]
        [k:ctx-size (dynamic-require ''#%kernel 'crypto-digest-ctx-size)]
        [k:size (dynamic-require ''#%kernel 'crypto-digest-size)])
    (err/rt-test (k:oneshot! 'shake128 #"" 0 0 (make-bytes 100) 1 huge) exn:fail:contract?)
    (err/rt-test (let ([ctx (make-bytes (k:ctx-size 'shake128))])
                   (k:init! 'shake128 ctx)
                   (k:final! 'shake128 ctx (make-bytes 100) 1 huge))
                 exn:fail:contract?)
    ;; an uninterned symbol is not an algorithm name
    (err/rt-test (k:size (string->uninterned-symbol "sha256")) exn:fail:contract?)))

;; ----------------------------------------
;; The incremental context is a byte string that the caller holds, so
;; its content is checked on each use: a context whose position fields
;; are out of range is an error, not an out-of-bounds access.

(let ([k:init! (dynamic-require ''#%kernel 'crypto-digest-init!)]
      [k:update! (dynamic-require ''#%kernel 'crypto-digest-update!)]
      [k:final! (dynamic-require ''#%kernel 'crypto-digest-final!)]
      [k:ctx-size (dynamic-require ''#%kernel 'crypto-digest-ctx-size)]
      [k:size (dynamic-require ''#%kernel 'crypto-digest-size)]
      [algs '(sha224 sha256 sha384 sha512 sha512/256 sha3-224 sha3-256 sha3-384 sha3-512
              shake128 shake256 blake2b blake3 sha1 md5 md4 ripemd160 sm3 whirlpool)])
  (define (out-size alg) (let ([n (k:size alg)]) (if (and n (positive? n)) n 32)))
  ;; the position field of a SHA-3 context (after the 25-word state and the rate)
  (let ([ctx (make-bytes (k:ctx-size 'sha3-256))])
    (k:init! 'sha3-256 ctx)
    (integer->integer-bytes #x7fffffff0000 8 #t #f ctx 208)
    (err/rt-test (k:update! 'sha3-256 ctx #"x") exn:fail?)
    (err/rt-test (k:final! 'sha3-256 ctx (make-bytes 32)) exn:fail?))
  ;; a context that was never initialized, and one from another algorithm
  (err/rt-test (k:update! 'sha3-256 (make-bytes (k:ctx-size 'sha3-256) 0) #"x") exn:fail?)
  (let ([ctx (make-bytes (k:ctx-size 'sha256))])
    (k:init! 'sha256 ctx)
    (err/rt-test (k:update! 'shake128 ctx #"x") exn:fail?))
  ;; every algorithm, with every byte of the context set to each of
  ;; several values: the call returns or raises
  (for* ([alg (in-list algs)]
         [fill (in-list '(0 1 #x40 #x7f #x80 #xff))]
         [op (in-list '(update final))])
    (define ctx (make-bytes (k:ctx-size alg) fill))
    (test #t `(digest-context ,alg ,fill ,op)
          (with-handlers ([exn:fail? (lambda (e) #t)])
            (if (eq? op 'update)
                (k:update! alg ctx (make-bytes 300 7))
                (k:final! alg ctx (make-bytes (out-size alg))))
            #t)))
  ;; an initialized context with one field at a time overwritten
  (for* ([alg (in-list algs)])
    (define size (k:ctx-size alg))
    (for* ([off (in-range 0 (- size 7) 8)]
           [v (in-list '(-1 -4096 65 129 1025 #x7fffffff0000))])
      (define ctx (make-bytes size))
      (k:init! alg ctx)
      (k:update! alg ctx #"abc")
      (integer->integer-bytes v 8 #t #f ctx off)
      (with-handlers ([exn:fail? void])
        (k:update! alg ctx (make-bytes 2000 7))
        (k:final! alg ctx (make-bytes (out-size alg))))))
  (test #t 'digest-context-fields-done #t)
  ;; a BLAKE3 context with two fields overwritten so that they agree
  ;; with each other: the chunk count (8 bytes at offset 136) has 54
  ;; set bits, all at the top, and the stack length (1 byte at offset
  ;; 1904) is 54. The third chunk from there would be pushed past the
  ;; end of the stack. The offsets are those of a 64-bit build
  (when (eqv? 64 (system-type 'word))
    (for ([count+len (in-list (list (cons #xFFFFFFFFFFFFFC00 54)
                                    (cons (expt 2 54) 1)
                                    (cons (add1 (expt 2 63)) 2)))])
      (define ctx (make-bytes (k:ctx-size 'blake3)))
      (k:init! 'blake3 ctx)
      (integer->integer-bytes (car count+len) 8 #f (system-big-endian?) ctx 136)
      (bytes-set! ctx 1904 (cdr count+len))
      (err/rt-test (k:update! 'blake3 ctx (make-bytes 5000 7)) exn:fail?)
      (err/rt-test (k:final! 'blake3 ctx (make-bytes 32)) exn:fail?)))
  ;; contexts in normal use still work across block and chunk boundaries
  (for ([alg (in-list algs)])
    (define data (make-bytes 5000 #x5a))
    (define one (make-bytes (out-size alg)))
    (define inc (make-bytes (out-size alg)))
    (let ([ctx (make-bytes (k:ctx-size alg))])
      (k:init! alg ctx) (k:update! alg ctx data) (k:final! alg ctx one))
    (let ([ctx (make-bytes (k:ctx-size alg))])
      (k:init! alg ctx)
      (for ([i (in-range 0 5000 137)])
        (k:update! alg ctx data i (min 5000 (+ i 137)))
        (k:update! alg ctx #""))
      (k:final! alg ctx inc))
    (test one `(digest-incremental ,alg) inc)))

;; ----------------------------------------
;; BLAKE3 hash mode, inputs of more than one chunk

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
(define blake3-hash-vectors
  '(
    (0 "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262e00f03e7b69af26b7faaf09f"
     "cd333050338ddfe085b8cc869ca98b206c08243a26f5487789e8f660afe6c99ef9e0c52b92e7393024a80459"
     "cf91f476f9ffdbda7001c22e159b402631f277ca96f2defdf1078282314e763699a31c5363165421cce14d")
    (1 "2d3adedff11b61f14c886e35afa036736dcd87a74d27b5c1510225d0f592e213c3a6cb8bf623e20cdb535f8d"
     "1a5ffb86342d9c0b64aca3bce1d31f60adfa137b358ad4d79f97b47c3d5e79f179df87a3b9776ef8325f8329"
     "886ba42f07fb138bb502f4081cbcec3195c5871e6c23e2cc97d3c69a613eba131e5f1351f3f1da786545e5")
    (1023 "10108970eeda3eb932baac1428c7a2163b0e924c9a9e25b35bba72b28f70bd11a182d27a591b05592b156075"
     "00e1e8dd56bc6c7fc063715b7a1d737df5bad3339c56778957d870eb9717b57ea3d9fb68d1b55127bba6a906"
     "a4a24bbd5acb2d123a37b28f9e9a81bbaae360d58f85e5fc9d75f7c370a0cc09b6522d9c8d822f2f28f485")
    (1024 "42214739f095a406f3fc83deb889744ac00df831c10daa55189b5d121c855af71cf8107265ecdaf8505b95d8"
     "fcec83a98a6a96ea5109d2c179c47a387ffbb404756f6eeae7883b446b70ebb144527c2075ab8ab204c0086b"
     "b22b7c93d465efc57f8d917f0b385c6df265e77003b85102967486ed57db5c5ca170ba441427ed9afa684e")
    (1025 "d00278ae47eb27b34faecf67b4fe263f82d5412916c1ffd97c8cb7fb814b8444f4c4a22b4b399155358a994e"
     "52bf255de60035742ec71bd08ac275a1b51cc6bfe332b0ef84b409108cda080e6269ed4b3e2c3f7d722aa4cd"
     "c98d16deb554e5627be8f955c98e1d5f9565a9194cad0c4285f93700062d9595adb992ae68ff12800ab67a")
    (2049 "5f4d72f40d7a5f82b15ca2b2e44b1de3c2ef86c426c95c1af0b687952256303096de31d71d74103403822a2e"
     "0bc1eb193e7aecc9643a76b7bbc0c9f9c52e8783aae98764ca468962b5c2ec92f0c74eb5448d519713e09413"
     "719431c802f948dd5d90425a4ecdadece9eb178d80f26efccae630734dff63340285adec2aed3b51073ad3")
    (3073 "7124b49501012f81cc7f11ca069ec9226cecb8a2c850cfe644e327d22d3e1cd39a27ae3b79d68d89da9bf25b"
     "c27139ae65a324918a5f9b7828181e52cf373c84f35b639b7fccbb985b6f2fa56aea0c18f531203497b8bbd3"
     "a07ceb5926f1cab74d14bd66486d9a91eba99059a98bd1cd25876b2af5a76c3e9eed554ed72ea952b603bf")
    (8193 "bab6c09cb8ce8cf459261398d2e7aef35700bf488116ceb94a36d0f5f1b7bc3bb2282aa69be089359ea1154b"
     "9a9286c4a56af4de975a9aa4a5c497654914d279bea60bb6d2cf7225a2fa0ff5ef56bbe4b149f3ed15860f78"
     "b4e2ad04e158e375c1e0c0b551cd7dfc82f1b155c11b6b3ed51ec9edb30d133653bb5709d1dbd55f4e1ff6")
    (102400 "bc3e3d41a1146b069abffad3c0d44860cf664390afce4d9661f7902e7943e085e01c59dab908c04c3342b816"
     "941a26d69c2605ebee5ec5291cc55e15b76146e6745f0601156c3596cb75065a9c57f35585a52e1ac70f6913"
     "1c23d611ce11ee4ab1ec2c009012d236648e77be9295dd0426f29b764d65de58eb7d01dd42248204f45f8e")
    ))

(for ([v (in-list blake3-hash-vectors)])
  (define n (car v))
  (define want (blake3-want v))
  (test want `(blake3-hash ,n)
        (bytes->hex-string (digest-bytes 'blake3 (blake3-input n) #:length 131)))
  (test (substring want 0 64) `(blake3-hash-32 ,n)
        (bytes->hex-string (digest-bytes 'blake3 (blake3-input n)))))

(report-errs)

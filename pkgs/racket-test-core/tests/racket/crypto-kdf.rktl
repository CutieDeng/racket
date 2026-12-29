
(load-relative "loadtest.rktl")

(Section 'crypto-kdf)

(require racket/crypto
         file/sha1)

(define (hx bs) (bytes->hex-string bs))

;; ----------------------------------------
;; HKDF (RFC 5869 Test Case 1, SHA-256)

(define tc1-ikm (make-bytes 22 #x0b))
(define tc1-salt (list->bytes (for/list ([i (in-range 13)]) i)))
(define tc1-info (list->bytes (for/list ([i (in-range 10)]) (+ #xf0 i))))

(test "077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5"
      hx (hkdf-extract 'sha256 tc1-ikm #:salt tc1-salt))
(test "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865"
      hx (hkdf 'sha256 tc1-ikm #:salt tc1-salt #:info tc1-info #:length 42))

;; RFC 5869 Test Case 3 (zero-length salt and info)
(test "19ef24a32c717b167f33a91d6f648bdf96596776afdb6377ac434c1c293ccb04"
      hx (hkdf-extract 'sha256 (make-bytes 22 #x0b)))
(test "8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8"
      (lambda (v) v)
      (bytes->hex-string (hkdf 'sha256 (make-bytes 22 #x0b) #:length 42)))

;; default (empty) salt/info still works and is deterministic
(test #t bytes? (hkdf 'sha256 #"ikm" #:length 32))
(test (hkdf 'sha256 #"ikm" #:length 32)
      values (hkdf 'sha256 #"ikm" #:length 32 #:salt #"" #:info #""))

;; ----------------------------------------
;; PBKDF2-HMAC-SHA256 (known vectors)

(test "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b"
      hx (pbkdf2 'sha256 #"password" #"salt" #:iterations 1 #:length 32))
(test "ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43"
      hx (pbkdf2 'sha256 #"password" #"salt" #:iterations 2 #:length 32))
;; longer output than one block, crossing the hash-length boundary
(test 50 bytes-length (pbkdf2 'sha256 #"password" #"salt" #:iterations 3 #:length 50))

;; ----------------------------------------
;; Argon2id (RFC 9106 test vector)

(test "0d640df58d78766c08c037a34a8b53c9d01ef0452d75b65eb52520e96b01e659"
      hx (argon2id (make-bytes 32 1) (make-bytes 16 2)
                   #:secret (make-bytes 8 3) #:ad (make-bytes 12 4)
                   #:iterations 3 #:memory 32 #:parallelism 4 #:length 32))
;; Segments of three or more blocks (memory >= 12 * parallelism), where
;; the first segment of a lane starts at index 2 of its address block;
;; the tags are from an independent implementation
(test "0bfa4e44162570149e0b1d7815c3ee6bb929786e437400c84fa45af13a290038"
      hx (argon2id #"password" #"saltsaltsaltsalt" #:iterations 2 #:memory 4096 #:parallelism 1))
(test "17a7d7e53c1e496caa9e8be1d8573b1292c68ca897ce7121b5c9440d7f07454f"
      hx (argon2id #"password" #"saltsaltsaltsalt" #:iterations 1 #:memory 1024 #:parallelism 8))
(test "4fde6aed2db4e6d7fd588e078583990c842630c01b9ed69c1974c892ed205d3f"
      hx (argon2id #"password" #"saltsaltsaltsalt" #:iterations 2 #:memory 19456 #:parallelism 1))
;; default parameters produce a 32-byte tag; deterministic
(let ([h (argon2id #"password" #"saltsaltsaltsalt" #:iterations 1 #:memory 64 #:parallelism 1)])
  (test 32 bytes-length h)
  (test h argon2id #"password" #"saltsaltsaltsalt" #:iterations 1 #:memory 64 #:parallelism 1))
;; different salt -> different hash
(test #f equal?
      (argon2id #"pw" #"salt-one-16bytes" #:iterations 1 #:memory 32 #:parallelism 1)
      (argon2id #"pw" #"salt-two-16bytes" #:iterations 1 #:memory 32 #:parallelism 1))
;; custom output length
(test 64 bytes-length
      (argon2id #"pw" #"saltsaltsaltsalt" #:iterations 1 #:memory 32 #:parallelism 1 #:length 64))
;; negative: non-positive parameters
(err/rt-test (argon2id #"p" #"s" #:iterations 0) exn:fail:contract?)
(err/rt-test (argon2id #"p" #"s" #:length 0) exn:fail:contract?)
(err/rt-test (argon2id "not bytes" #"s") exn:fail:contract?)

;; ----------------------------------------
;; Negative cases

(err/rt-test (hkdf 'shake128 #"ikm" #:length 32) exn:fail:contract?)   ; XOF not allowed
(err/rt-test (hkdf 'sha256 #"ikm" #:length 0) exn:fail:contract?)      ; length must be positive
(err/rt-test (hkdf-expand 'sha256 #"prk" (* 256 32)) exn:fail?)        ; too long
(err/rt-test (pbkdf2 'sha256 #"p" #"s" #:iterations 0 #:length 16) exn:fail:contract?)
(err/rt-test (pbkdf2 'sha256 "not bytes" #"s" #:iterations 1 #:length 16) exn:fail:contract?)

;; Argon2id parameters out of the range of RFC 9106 are errors (a
;; lane count of 2^29 or more used to wrap in 32-bit arithmetic)
(err/rt-test (argon2id #"pw" #"salt-one-16bytes" #:iterations 1 #:memory 64 #:parallelism (expt 2 29)) exn:fail?)
(err/rt-test (argon2id #"pw" #"salt-one-16bytes" #:iterations 1 #:memory 64 #:parallelism (expt 2 30)) exn:fail?)
(err/rt-test (argon2id #"pw" #"salt-one-16bytes" #:iterations 1 #:memory 64 #:parallelism (expt 2 24)) exn:fail?)
(err/rt-test (argon2id #"pw" #"salt-one-16bytes" #:iterations (expt 2 32) #:memory 64 #:parallelism 1) exn:fail?)

;; ----------------------------------------
;; BLAKE3 key derivation mode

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
(define blake3-context "BLAKE3 2019-12-27 16:29:52 test vectors context")
(define blake3-derive-vectors
  '(
    (0 "2cc39783c223154fea8dfb7c1b1660f2ac2dcbd1c1de8277b0b0dd39b7e50d7d905630c8be290dfcf3e6842f"
     "13bddd573c098c3f17361f1f206b8cad9d088aa4a3f746752c6b0ce6a83b0da81d59649257cdf8eb3e9f7d49"
     "98e41021fac119deefb896224ac99f860011f73609e6e0e4540f93b273e56547dfd3aa1a035ba6689d89a0")
    (1 "b3e2e340a117a499c6cf2398a19ee0d29cca2bb7404c73063382693bf66cb06c5827b91bf889b6b97c5477f5"
     "35361caefca0b5d8c4746441c57617111933158950670f9aa8a05d791daae10ac683cbef8faf897c84e6114a"
     "59d2173c3f417023a35d6983f2c7dfa57e7fc559ad751dbfb9ffab39c2ef8c4aafebc9ae973a64f0c76551")
    (1023 "74a16c1c3d44368a86e1ca6df64be6a2f64cce8f09220787450722d85725dea59c413264404661e9e4d95540"
     "9dfe4ad3aa487871bcd454ed12abfe2c2b1eb7757588cf6cb18d2eccad49e018c0d0fec323bec82bf1644c63"
     "25717d13ea712e6840d3e6e730d35553f59eff5377a9c350bcc1556694b924b858f329c44ee64b884ef00d")
    (1024 "7356cd7720d5b66b6d0697eb3177d9f8d73a4a5c5e968896eb6a6896843027066c23b601d3ddfb391e90d5c8"
     "eccdef4ae2a264bce9e612ba15e2bc9d654af1481b2e75dbabe615974f1070bba84d56853265a34330b4766f"
     "8e75edd1f4a1650476c10802f22b64bd3919d246ba20a17558bc51c199efdec67e80a227251808d8ce5bad")
    (1025 "effaa245f065fbf82ac186839a249707c3bddf6d3fdda22d1b95a3c970379bcb5d31013a167509e9066273ab"
     "6e2123bc835b408b067d88f96addb550d96b6852dad38e320b9d940f86db74d398c770f462118b35d2724efa"
     "13da97194491d96dd37c3c09cbef665953f2ee85ec83d88b88d11547a6f911c8217cca46defa2751e7f3ad")
    (2049 "2ea477c5515cc3dd606512ee72bb3e0e758cfae7232826f35fb98ca1bcbdf27316d8e9e79081a80b046b60f6"
     "a263616f33ca464bd78d79fa18200d06c7fc9bffd808cc4755277a7d5e09da0f29ed150f6537ea9bed946227"
     "ff184cc66a72a5f8c1e4bd8b04e81cf40fe6dc4427ad5678311a61f4ffc39d195589bdbc670f63ae70f4b6")
    (3073 "72613c9ec9ff7e40f8f5c173784c532ad852e827dba2bf85b2ab4b76f7079081576288e552647a9d86481c2c"
     "ae75c2dd4e7c5195fb9ada1ef50e9c5098c249d743929191441301c69e1f48505a4305ec1778450ee48b8e69"
     "dc23a25960fe33070ea549119599760a8a2d28aeca06b8c5e9ba58bc19e11fe57b6ee98aa44b2a8e6b14a5")
    (8193 "af1e0346e389b17c23200270a64aa4e1ead98c61695d917de7d5b00491c9b0f12f20a01d6d622edf3de026a4"
     "db4e4526225debb93c1237934d71c7340bb5916158cbdafe9ac3225476b6ab57a12357db3abbad7a26c6e662"
     "90e44034fb08a20a8d0ec264f309994d2810c49cfba6989d7abb095897459f5425adb48aba07c5fb3c83c0")
    (102400 "4652cff7a3f385a6103b5c260fc1593e13c778dbe608efb092fe7ee69df6e9c6d83a3e041bc3a48df2879f4a"
     "0a3ed40e7c961c73eff740f3117a0504c2dff4786d44fb17f1549eb0ba585e40ec29bf7732f0b7e286ff8acd"
     "dc4cb1e23b87ff5d824a986458dcc6a04ac83969b80637562953df51ed1a7e90a7926924d2763778be8560")
    ))

(for ([v (in-list blake3-derive-vectors)])
  (define n (car v))
  (define in (blake3-input n))
  (define want (blake3-want v))
  (test want `(blake3-derive-key ,n)
        (hx (blake3-derive-key blake3-context in #:length 131)))
  (test (substring want 0 64) `(blake3-derive-key-32 ,n)
        (hx (blake3-derive-key blake3-context in)))
  ;; a byte-string context
  (test want `(blake3-derive-key-bytes ,n)
        (hx (blake3-derive-key (string->bytes/utf-8 blake3-context) in #:length 131))))

(test 32 bytes-length (blake3-derive-key "context" #"material"))
;; a string context is its UTF-8 encoding
(test (blake3-derive-key (string->bytes/utf-8 "\u4E0A\u4E0B\u6587 \u03BB") #"material")
      blake3-derive-key "\u4E0A\u4E0B\u6587 \u03BB" #"material")
;; the context separates keys, the length does not
(test #f equal? (blake3-derive-key "context a" #"material") (blake3-derive-key "context b" #"material"))
(test (subbytes (blake3-derive-key "context" #"material" #:length 64) 0 32)
      values (blake3-derive-key "context" #"material"))
;; separate from the other two modes
(test #f equal? (blake3-derive-key "" #"material") (digest-bytes 'blake3 #"material"))
(test #f equal? (blake3-derive-key (make-bytes 32 1) #"material")
      (blake3-mac-bytes (make-bytes 32 1) #"material"))
;; an empty context and empty key material are allowed
(test 32 bytes-length (blake3-derive-key "" #""))
(test 1 bytes-length (blake3-derive-key "context" #"material" #:length 1))

(err/rt-test (blake3-derive-key 'context #"material") exn:fail:contract?)
(err/rt-test (blake3-derive-key "context" "material") exn:fail:contract?)
(err/rt-test (blake3-derive-key "context" #"material" #:length 0) exn:fail:contract?)
(err/rt-test (blake3-derive-key "context" #"material" #:length -1) exn:fail:contract?)
(err/rt-test (blake3-derive-key "context" #"material" #:length 1.5) exn:fail:contract?)

(report-errs)

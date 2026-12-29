#ifndef __RKTCRYPTO_H__
#define __RKTCRYPTO_H__ 1

/*

The rktcrypto library is Racket's built-in cryptography subsystem. It
is a static library parallel to rktio, linked into the Racket
executable for both the CS and BC backends, with bindings generated
by "../rktio/parse.rkt" (which recognizes the RKTCRYPTO_ macro
vocabulary in addition to RKTIO_).

Conventions:

 - All functions are stateless or use only internal, thread-safe
   state; any function can be called concurrently with anything else.
   No `rktio_t`-style context is needed.

 - Buffer arguments follow the rktio SHA convention: a byte-string
   pointer plus `start` and `end` offsets, so callers can pass Racket
   byte strings without copying.

 - Functions never allocate memory that the caller must free.

 - A return type `int` used as a boolean is 1 for success/true and 0
   for failure/false; no further error information is available,
   deliberately, so that failures cannot be distinguished by callers
   (or by timing).

 - Functions that operate on secret data are constant-time with
   respect to the secret contents: no data-dependent branches or
   memory indexing. Constant-time discipline is with respect to
   buffer *contents*; buffer *lengths* are not treated as secrets.

*/

#include <stdint.h>
#include <stddef.h>

#ifndef RKTCRYPTO_EXTERN
# define RKTCRYPTO_EXTERN extern
#endif

#define RKTCRYPTO_EXTERN_NOERR RKTCRYPTO_EXTERN

/*************************************************/
/* System entropy                                */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_system_random(unsigned char *buf, intptr_t start, intptr_t end);
/* Fills `buf[start..end)` with cryptographically secure random bytes
   from the operating system (getentropy, getrandom, BCryptGenRandom,
   or /dev/urandom as a last resort). Returns 1 on success, 0 on
   failure; on failure, the buffer contents are unspecified and must
   not be used. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_random_bytes(unsigned char *buf, intptr_t start, intptr_t end);
/* Like rktcrypto_system_random, but served from a per-thread ChaCha20
   generator seeded from the OS: much faster for frequent small
   requests, forward-secret (each request re-keys), and reseeded after
   fork() so a parent and child never share state. This is the default
   source for `crypto-random-bytes`. On Windows it is the same as
   rktcrypto_system_random, whose generator already runs in the process.
   Returns 1 on success, 0 on a seeding failure. */

/*************************************************/
/* Constant-time utilities                       */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_ct_bytes_equal(const unsigned char *a, intptr_t a_start, const unsigned char *b, intptr_t b_start, intptr_t len);
/* Compares `a[a_start..a_start+len)` and `b[b_start..b_start+len)`
   in constant time with respect to the buffer contents. Returns 1 if
   equal, 0 otherwise. `len` is not treated as a secret. */

RKTCRYPTO_EXTERN_NOERR void rktcrypto_secure_clear(unsigned char *buf, intptr_t start, intptr_t end);
/* Zeroes `buf[start..end)` in a way that will not be elided by
   compiler optimization (memset_s, explicit_bzero,
   SecureZeroMemory, or a volatile fallback). */

/*************************************************/
/* Message digests                               */

/* Algorithm ids. These become Racket-side constants via parse.rkt. */
#define RKTCRYPTO_SHA224      1
#define RKTCRYPTO_SHA256      2
#define RKTCRYPTO_SHA384      3
#define RKTCRYPTO_SHA512      4
#define RKTCRYPTO_SHA512_256  5
#define RKTCRYPTO_SHA3_224    6
#define RKTCRYPTO_SHA3_256    7
#define RKTCRYPTO_SHA3_384    8
#define RKTCRYPTO_SHA3_512    9
#define RKTCRYPTO_SHAKE128   10
#define RKTCRYPTO_SHAKE256   11
#define RKTCRYPTO_BLAKE2B    12
#define RKTCRYPTO_BLAKE3     13
#define RKTCRYPTO_SHA1       14   /* legacy, broken; compatibility only */
#define RKTCRYPTO_MD5        15   /* legacy, broken; compatibility only */
#define RKTCRYPTO_RIPEMD160  16   /* legacy 160-bit; interop (HASH160, PGP) */
#define RKTCRYPTO_SM3        17   /* GB/T 32905 (Chinese national standard) */
#define RKTCRYPTO_MD4        18   /* legacy, broken; compatibility only */
#define RKTCRYPTO_WHIRLPOOL  19   /* ISO/IEC 10118-3 512-bit */

/* Upper bound on the incremental context size across all algorithms;
   Racket allocates a byte string of at least this many bytes to hold
   a digest context. (BLAKE3's CV stack dominates.) */
#define RKTCRYPTO_DIGEST_CTX_MAXSIZE 2048

RKTCRYPTO_EXTERN_NOERR intptr_t rktcrypto_digest_ctx_size(int alg);
/* Bytes needed to hold a context for `alg`, or 0 if `alg` is unknown. */

RKTCRYPTO_EXTERN_NOERR intptr_t rktcrypto_digest_size(int alg);
/* Default output size in bytes, or 0 for extendable-output functions
   (SHAKE), or -1 if `alg` is unknown. */

RKTCRYPTO_EXTERN_NOERR intptr_t rktcrypto_digest_block_size(int alg);
/* Input block size in bytes (for HMAC), or -1 if `alg` is unknown. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_digest_is_xof(int alg);
/* 1 if `alg` is an extendable-output function, else 0. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_digest_init(int alg, unsigned char *ctx, intptr_t ctx_len, intptr_t outlen);
/* Initialize `ctx` for `alg`. `outlen` sets the output length for
   BLAKE2b and the default for SHAKE; ignored for fixed-size hashes.
   BLAKE3 starts in hash mode; rktcrypto_blake3_init starts its keyed
   and derive-key modes. Returns 1 on success, 0 on bad algorithm/size. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_digest_update(int alg, unsigned char *ctx, intptr_t ctx_len,
                                                   const unsigned char *data, intptr_t start, intptr_t end);
/* Absorb data[start..end). Returns 1 on success, 0 on bad arguments. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_digest_final(int alg, unsigned char *ctx, intptr_t ctx_len,
                                                  unsigned char *out, intptr_t out_start, intptr_t out_len);
/* Write out_len output bytes to out[out_start..]. For fixed-size
   hashes out_len must equal the digest size; for SHAKE it may be any
   length. Returns 1 on success, 0 on bad arguments. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_digest_oneshot(int alg,
                                                    const unsigned char *data, intptr_t start, intptr_t end,
                                                    unsigned char *out, intptr_t out_start, intptr_t out_len);
/* One-shot init/update/final. Returns 1 on success, 0 on bad arguments. */

#define RKTCRYPTO_BLAKE3_MODE_KEYED       1
#define RKTCRYPTO_BLAKE3_MODE_DERIVE_KEY  2

RKTCRYPTO_EXTERN_NOERR int rktcrypto_blake3_init(unsigned char *ctx, intptr_t ctx_len, int mode,
                                                 const unsigned char *param, intptr_t start, intptr_t end);
/* Initialize `ctx` as a BLAKE3 digest context in `mode`. For KEYED,
   param[start,end) is the key and must be exactly 32 bytes. For
   DERIVE_KEY, param[start,end) is the context string; the context is
   then ready to absorb key material. The result is a context for
   rktcrypto_digest_update and rktcrypto_digest_final with the
   algorithm RKTCRYPTO_BLAKE3. Returns 1, or 0 on an unknown mode, a
   key that is not 32 bytes, end < start, or a ctx_len that is too
   small. */

/*************************************************/
/* Authenticated encryption (AEAD)               */

#define RKTCRYPTO_AEAD_CHACHA20_POLY1305   1
#define RKTCRYPTO_AEAD_XCHACHA20_POLY1305  2
#define RKTCRYPTO_AEAD_AES256_GCM          3
#define RKTCRYPTO_AEAD_AES128_GCM          4
#define RKTCRYPTO_AEAD_AES256_CCM          5
#define RKTCRYPTO_AEAD_AES128_CCM          6

RKTCRYPTO_EXTERN_NOERR intptr_t rktcrypto_aead_key_size(int alg);
RKTCRYPTO_EXTERN_NOERR intptr_t rktcrypto_aead_expanded_key_size(int alg);
/* Size of an expanded key for alg: the key schedule and whatever the algorithm precomputes per
   key (for AES-GCM the hash key and, where the fused x86 kernel runs, its table). 0 when there
   is nothing to precompute; then the raw key is used as is. */
RKTCRYPTO_EXTERN_NOERR int rktcrypto_aead_expand_key(int alg,
                                                     const unsigned char *key, intptr_t key_len,
                                                     unsigned char *out, intptr_t out_len);
/* Writes the expanded form of key (key_len = key size) to out (out_len >= expanded size).
   rktcrypto_aead_seal/open accept an expanded key in place of the raw key when key_len equals
   the expanded size. Returns 1, or 0 on a size mismatch. */
/* Key size in bytes, or -1 if `alg` is unknown. */

RKTCRYPTO_EXTERN_NOERR intptr_t rktcrypto_aead_nonce_size(int alg);
/* Nonce size in bytes, or -1 if `alg` is unknown. */

RKTCRYPTO_EXTERN_NOERR intptr_t rktcrypto_aead_tag_size(int alg);
/* Authentication tag size in bytes, or -1 if `alg` is unknown. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_aead_seal(int alg,
                                               const unsigned char *key, intptr_t key_len,
                                               const unsigned char *nonce, intptr_t nonce_len,
                                               const unsigned char *aad, intptr_t aad_start, intptr_t aad_end,
                                               const unsigned char *pt, intptr_t pt_start, intptr_t pt_end,
                                               unsigned char *out, intptr_t out_start);
/* Encrypts and authenticates; writes ciphertext followed by the tag
   to out[out_start..]. `out` must hold (pt_len + tag_size) bytes.
   Returns 1 on success, 0 on bad algorithm/key/nonce size. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_aead_open(int alg,
                                               const unsigned char *key, intptr_t key_len,
                                               const unsigned char *nonce, intptr_t nonce_len,
                                               const unsigned char *aad, intptr_t aad_start, intptr_t aad_end,
                                               const unsigned char *ct, intptr_t ct_start, intptr_t ct_end,
                                               unsigned char *out, intptr_t out_start);
/* Verifies and decrypts ct[ct_start..ct_end) (ciphertext followed by
   tag) to out[out_start..]. Returns 1 on success, 0 if authentication
   fails or on bad arguments. On authentication failure no valid plaintext
   is released -- `out` is either left unwritten or zeroed. */

/*************************************************/
/* Argon2id password hashing                     */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_argon2id(const unsigned char *pwd, intptr_t pwdlen,
                                              const unsigned char *salt, intptr_t saltlen,
                                              const unsigned char *secret, intptr_t secretlen,
                                              const unsigned char *ad, intptr_t adlen,
                                              intptr_t t_cost, intptr_t m_cost, intptr_t parallelism,
                                              unsigned char *out, intptr_t outlen);
/* Argon2id (RFC 9106). `secret` and `ad` may be NULL with length 0.
   t_cost is the iteration count, m_cost the memory in kibibytes,
   parallelism the number of lanes. Returns 1 on success, 0 on invalid
   parameters or allocation failure. */

/*************************************************/
/* PBKDF2 and scrypt password KDFs               */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_pbkdf2(int alg,
                                            const unsigned char *pw, intptr_t pwlen,
                                            const unsigned char *salt, intptr_t saltlen,
                                            uint32_t iterations,
                                            unsigned char *dk, intptr_t dklen);
/* PBKDF2-HMAC-<alg> (RFC 8018) for any fixed-size built-in digest.
   Returns 1 on success, 0 on bad algorithm or zero iterations. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_scrypt(const unsigned char *pw, intptr_t pwlen,
                                            const unsigned char *salt, intptr_t saltlen,
                                            uint32_t N, uint32_t r, uint32_t p,
                                            unsigned char *dk, intptr_t dklen);
/* scrypt (RFC 7914). N must be a power of two > 1; r, p > 0. Allocates
   128*r*(N+p) bytes. Returns 1 on success, 0 on invalid parameters or
   allocation failure. */

/*************************************************/
/* HMAC, HKDF, and misc KDFs over the digests    */

RKTCRYPTO_EXTERN_NOERR void rktcrypto_hmac(int alg, const unsigned char *key, intptr_t keylen,
                                           const unsigned char *msg, intptr_t msglen, unsigned char *out);
/* One-shot HMAC-<alg>; out receives digest_size(alg) bytes. */

RKTCRYPTO_EXTERN int rktcrypto_umac(int bits, const unsigned char *key, intptr_t keylen,
                                   const unsigned char *nonce, intptr_t noncelen,
                                   const unsigned char *msg, intptr_t msglen, unsigned char *out);
/* UMAC (RFC 4418) with AES-128: bits is 32, 64, 96 or 128, key is 16 bytes, nonce 1 to 16 bytes, and
   out receives bits/8 bytes. SSH's umac-64 and umac-128 take the packet's 8-byte sequence number as
   the nonce. Returns 1, or 0 for an argument it will not take. */

RKTCRYPTO_EXTERN_NOERR void rktcrypto_hkdf_extract(int alg, const unsigned char *ikm, intptr_t ikmlen,
                                                   const unsigned char *salt, intptr_t saltlen, unsigned char *prk);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_hkdf_expand(int alg, const unsigned char *prk, intptr_t prklen,
                                                 const unsigned char *info, intptr_t infolen,
                                                 unsigned char *out, intptr_t outlen);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_hkdf(int alg, const unsigned char *ikm, intptr_t ikmlen,
                                          const unsigned char *salt, intptr_t saltlen,
                                          const unsigned char *info, intptr_t infolen,
                                          unsigned char *out, intptr_t outlen);
/* HKDF (RFC 5869). Expand returns 0 if outlen > 255*digest_size. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_tls13_expand_label(int alg, const unsigned char *secret, intptr_t secretlen,
                                                        const unsigned char *label, intptr_t labellen,
                                                        const unsigned char *context, intptr_t contextlen,
                                                        unsigned char *out, intptr_t outlen);
/* TLS 1.3 HKDF-Expand-Label (RFC 8446); prepends "tls13 " to label. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_kbkdf_hmac(int alg, const unsigned char *key, intptr_t keylen,
                                                const unsigned char *label, intptr_t labellen,
                                                const unsigned char *context, intptr_t contextlen,
                                                unsigned char *out, intptr_t outlen);
/* SP 800-108 counter-mode KBKDF with HMAC (OpenSSL's fixed-input layout). */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_sskdf(int alg, const unsigned char *z, intptr_t zlen,
                                           const unsigned char *info, intptr_t infolen,
                                           unsigned char *out, intptr_t outlen);
/* SP 800-56C one-step KDF, hash variant. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_x963kdf(int alg, const unsigned char *z, intptr_t zlen,
                                             const unsigned char *info, intptr_t infolen,
                                             unsigned char *out, intptr_t outlen);
/* ANSI X9.63 KDF (hash). */

/*************************************************/
/* TLS 1.3 protocol core (RFC 8446)              */
/* Key schedule, traffic-key derivation, Finished, and the AEAD record layer,
   built on the HKDF/HMAC/digest/AEAD primitives above. `alg` is the handshake
   hash (RKTCRYPTO_SHA256 / _SHA384). Verified byte-for-byte against the RFC
   8448 test vectors by rktcrypto_tls13_selftest(). */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_tls13_transcript_hash(int alg, const unsigned char *msgs,
                                                           intptr_t start, intptr_t end, unsigned char *out);
/* Transcript-Hash(messages) = Hash(msgs[start..end)). */

RKTCRYPTO_EXTERN_NOERR void rktcrypto_tls13_extract(int alg, const unsigned char *salt, intptr_t saltlen,
                                                    const unsigned char *ikm, intptr_t ikmlen, unsigned char *prk);
/* HKDF-Extract in TLS order (salt = prior secret, ikm = PSK/(EC)DHE); a NULL
   salt or ikm means Hash.length zero bytes. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_tls13_derive_secret(int alg, const unsigned char *secret,
                                                         const unsigned char *label, intptr_t llen,
                                                         const unsigned char *thash, unsigned char *out);
/* Derive-Secret(Secret, Label, Messages); thash = Transcript-Hash(Messages). */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_tls13_traffic_keys(int alg, const unsigned char *secret,
                                                        unsigned char *key, intptr_t key_len,
                                                        unsigned char *iv, intptr_t iv_len);
/* key = Expand-Label(secret,"key",...); iv = Expand-Label(secret,"iv",...). */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_tls13_finished_key(int alg, const unsigned char *base_key, unsigned char *out);
RKTCRYPTO_EXTERN_NOERR void rktcrypto_tls13_verify_data(int alg, const unsigned char *finished_key,
                                                        const unsigned char *thash, unsigned char *out);
/* finished_key = Expand-Label(base_key,"finished",...); verify_data =
   HMAC(finished_key, Transcript-Hash(handshake up to this Finished)). */

RKTCRYPTO_EXTERN_NOERR void rktcrypto_tls13_record_nonce(const unsigned char *iv, intptr_t iv_len,
                                                         uint64_t seq, unsigned char *nonce);
/* Per-record nonce = static IV XOR left-padded 64-bit sequence number. */

RKTCRYPTO_EXTERN_NOERR intptr_t rktcrypto_tls13_record_seal(int aead, const unsigned char *key, intptr_t key_len,
                                                            const unsigned char *iv, intptr_t iv_len, uint64_t seq,
                                                            const unsigned char *inner, intptr_t inner_len,
                                                            unsigned char *out);
RKTCRYPTO_EXTERN_NOERR intptr_t rktcrypto_tls13_record_open(int aead, const unsigned char *key, intptr_t key_len,
                                                            const unsigned char *iv, intptr_t iv_len, uint64_t seq,
                                                            const unsigned char *rec, intptr_t rec_len,
                                                            unsigned char *out);
/* AEAD-protect / recover one TLSCiphertext record (5-byte header AAD, trailing
   content-type in the inner plaintext). seal returns record length or 0; open
   returns inner-plaintext length or -1 on auth failure. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_tls13_selftest(void);
/* Returns 0 if the RFC 8448 key-schedule vectors and a record round-trip all
   pass, else a nonzero step index. */

/*************************************************/
/* QUIC packet protection (RFC 9001)             */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_quic_hp_mask(int aead_alg, const unsigned char *hp_key, intptr_t key_len,
                                                  const unsigned char *sample, unsigned char *mask);
/* Header-protection mask (RFC 9001 5.4): 5 mask bytes from a 16-byte sample.
   For AES-128-GCM, AES-256-GCM and AES-128-CCM the first 5 bytes of
   AES-ECB(hp_key, sample); for ChaCha20-Poly1305 the first 5 bytes of the
   ChaCha20 keystream with counter = sample[0..3] (little endian) and nonce =
   sample[4..15]. key_len must be the AEAD's key size. Returns 1, or 0 on
   another algorithm or a wrong key size.
   The packet keys ("quic key", "quic iv", "quic hp", "quic ku") come from
   rktcrypto_tls13_expand_label; the payload is protected with
   rktcrypto_aead_seal / rktcrypto_aead_open. */

/*************************************************/
/* Finite-field Diffie-Hellman (RFC 7919 named groups and explicit (p, g)),
   used by the TLS engine in collects/openssl through the in-process FFI.
   Declared here as well as in rktcrypto_ffc.h so that the generated keep
   table (rktcrypto.inc) links them into the executable and the export
   list (rktcrypto.def) carries them: a static-library member nothing
   references is dropped by the linker. */

RKTCRYPTO_EXTERN_NOERR intptr_t rktcrypto_ffdhe_size(int group);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_ffdhe_keygen(int group, unsigned char *priv_out, intptr_t *privlen,
                                                  unsigned char *pub_out);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_ffdhe_derive(int group, const unsigned char *priv, intptr_t privlen,
                                                  const unsigned char *peer, intptr_t peerlen,
                                                  unsigned char *out);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_dh_keygen(const unsigned char *p, intptr_t plen,
                                               const unsigned char *g, intptr_t glen, int privbits,
                                               unsigned char *priv_out, intptr_t *privlen,
                                               unsigned char *pub_out);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_dh_derive(const unsigned char *p, intptr_t plen,
                                               const unsigned char *priv, intptr_t privlen,
                                               const unsigned char *peer, intptr_t peerlen,
                                               unsigned char *out);

/*************************************************/
/* Block-cipher modes used by collects/openssl through the in-process FFI:
   AES-CBC (TLS 1.2 CBC cipher suites, encrypted PKCS#8 keys, PKCS#12
   PBES2) and the legacy 3DES-CBC and RC2-CBC (PKCS#12 PBE). Declared here
   as well as in rktcrypto_cipher.h, for the same reason as the
   Diffie-Hellman entry points above: without an entry in the keep table
   (rktcrypto.inc) the linker drops the archive members that define them,
   and the in-process lookup fails where the executable does not take the
   whole archive (Linux; the macOS framework is linked with -all_load). */

RKTCRYPTO_EXTERN_NOERR void rktcrypto_aes_cbc_encrypt(const unsigned char *key, intptr_t keylen,
                                                      const unsigned char *iv,
                                                      const unsigned char *in, unsigned char *out,
                                                      intptr_t len);
RKTCRYPTO_EXTERN_NOERR void rktcrypto_aes_cbc_decrypt(const unsigned char *key, intptr_t keylen,
                                                      const unsigned char *iv,
                                                      const unsigned char *in, unsigned char *out,
                                                      intptr_t len);
RKTCRYPTO_EXTERN_NOERR void rktcrypto_des3_cbc(const unsigned char *key, const unsigned char *iv,
                                               const unsigned char *in, unsigned char *out,
                                               intptr_t nblk, int encrypt);
RKTCRYPTO_EXTERN_NOERR void rktcrypto_rc2_cbc(const unsigned char *key, intptr_t keylen, intptr_t effbits,
                                              const unsigned char *iv,
                                              const unsigned char *in, unsigned char *out,
                                              intptr_t nblk, int encrypt);

/* AES-CTR (SP 800-38A), 128/192/256-bit keys: xors the keystream that
   starts at counter block `iv` (16 bytes, incremented as a 128-bit
   big-endian number) into in[0..len). Used by SSH (RFC 4344) and by
   encrypted OpenSSH private keys. */
RKTCRYPTO_EXTERN_NOERR void rktcrypto_aes_ctr(const unsigned char *key, intptr_t keylen,
                                              const unsigned char *iv,
                                              const unsigned char *in, unsigned char *out,
                                              intptr_t len);

/*************************************************/
/* SSH                                           */

RKTCRYPTO_EXTERN_NOERR void rktcrypto_ssh_chachapoly_length(const unsigned char *key, uint32_t seq,
                                                            const unsigned char *in, intptr_t in_start,
                                                            unsigned char *out);
/* chacha20-poly1305@openssh.com: decrypts the 4-byte packet length at
   in[in_start] into out[0..4), before the packet can be authenticated.
   key is 64 bytes; seq is the packet sequence number. */
RKTCRYPTO_EXTERN_NOERR int rktcrypto_ssh_chachapoly_seal(const unsigned char *key, uint32_t seq,
                                                         const unsigned char *in, intptr_t in_start, intptr_t in_end,
                                                         unsigned char *out, intptr_t out_start);
/* Encrypts the packet in[in_start..in_end), its 4-byte length field
   included, and appends the 16-byte tag. Returns 1, or 0 for a packet
   shorter than its length field. */
RKTCRYPTO_EXTERN_NOERR int rktcrypto_ssh_chachapoly_open(const unsigned char *key, uint32_t seq,
                                                         const unsigned char *in, intptr_t in_start, intptr_t in_end,
                                                         unsigned char *out, intptr_t out_start);
/* The inverse, over the encrypted length, encrypted body and tag. Writes
   the body only (in_end - in_start - 20 bytes). Returns 0, writing
   nothing, if authentication fails. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_bcrypt_pbkdf(const unsigned char *pass, intptr_t passlen,
                                                  const unsigned char *salt, intptr_t saltlen, int rounds,
                                                  unsigned char *out, intptr_t outlen);
/* OpenBSD's bcrypt_pbkdf. outlen is 1..1024, saltlen 1..1024, passlen and
   rounds at least 1. Returns 1, or 0 on bad arguments. */

/*************************************************/
/* X25519 key exchange (RFC 7748)                */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_x25519(unsigned char *out,
                                            const unsigned char *scalar,
                                            const unsigned char *point);
/* Computes the X25519 shared secret out = scalar * point on
   Curve25519. out, scalar, and point are all 32 bytes. Constant-time
   in the scalar. Returns 1 on success, 0 if the result is all-zero
   (a low-order input point), in which case the output must be
   rejected. */

/*************************************************/
/* X448 key exchange (RFC 7748)                  */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_x448(unsigned char *out, const unsigned char *scalar,
                                          const unsigned char *point);
/* X448 shared secret out = scalar*point on Curve448. All three are 56
   bytes. Returns 1, or 0 if the result is all-zero (low-order point). */
RKTCRYPTO_EXTERN_NOERR int rktcrypto_x448_pubkey(unsigned char *out, const unsigned char *scalar);
/* Public key = X448(scalar, 5); out and scalar are 56 bytes. */

/*************************************************/
/* Ed448 signatures (RFC 8032), pure mode        */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_ed448_pubkey(unsigned char *pk, const unsigned char *sk);
/* 57-byte public key from a 57-byte secret key. Returns 1. */
RKTCRYPTO_EXTERN_NOERR int rktcrypto_ed448_sign(unsigned char *sig,
                                                const unsigned char *msg, intptr_t msglen,
                                                const unsigned char *sk,
                                                const unsigned char *pk);
/* Deterministic 114-byte Ed448 signature (pure mode, empty context). Returns 1.
   pk = the signer's 57-byte public key (skips re-deriving A = s*G each sign, the
   standard cached-public-key model); pass NULL to derive A from sk alone. */
RKTCRYPTO_EXTERN_NOERR int rktcrypto_ed448_verify(const unsigned char *sig,
                                                  const unsigned char *msg, intptr_t msglen,
                                                  const unsigned char *pk);
/* Verifies a 114-byte Ed448 signature. Returns 1 if valid, 0 otherwise. */

/*************************************************/
/* Ed25519 signatures (RFC 8032)                 */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_ed25519_pubkey(unsigned char *pk, const unsigned char *seed);
/* Derives the 32-byte public key from a 32-byte seed (private key). */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_ed25519_sign(unsigned char *sig,
                                                  const unsigned char *msg, intptr_t msglen,
                                                  const unsigned char *seed);
/* Signs msg[0..msglen) with the 32-byte seed, writing a 64-byte
   signature to sig. Constant-time in the secret. Returns 1. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_ed25519_expand(unsigned char *sk, const unsigned char *seed);
/* Writes the 64-byte expanded private key seed || public key to sk. Returns 1. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_ed25519_sign_expanded(unsigned char *sig,
                                                           const unsigned char *msg, intptr_t msglen,
                                                           const unsigned char *sk);
/* Like rktcrypto_ed25519_sign with the 64-byte expanded key: the public key is taken from it
   instead of being recomputed (half the signing work). Returns 1. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_ed25519_verify(const unsigned char *sig,
                                                    const unsigned char *msg, intptr_t msglen,
                                                    const unsigned char *pk);
/* Verifies a 64-byte signature over msg under the 32-byte public key.
   Returns 1 if valid, 0 otherwise. */

/*************************************************/
/* NIST P-256 (secp256r1)                        */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_p256_pubkey(unsigned char *out65, const unsigned char *priv);
/* Public key (65-byte uncompressed 0x04||x||y) from a 32-byte private
   scalar. Returns 1, or 0 for a degenerate key. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_p256_ecdh(unsigned char *out, const unsigned char *scalar,
                                               const unsigned char *point65);
/* ECDH: writes the 32-byte x-coordinate of scalar*point to out.
   Returns 1, or 0 on a bad point or point at infinity. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_p256_ecdsa_sign(unsigned char *sig,
                                                     const unsigned char *msg, intptr_t msglen,
                                                     const unsigned char *priv);
/* ECDSA-with-SHA-256: writes a 64-byte r||s signature. Uses a random
   nonce from the built-in CSPRNG. Returns 1, or 0 on failure. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_p256_ecdsa_verify(const unsigned char *sig,
                                                       const unsigned char *msg, intptr_t msglen,
                                                       const unsigned char *pub65);
/* Verifies a 64-byte ECDSA signature. Returns 1 if valid, 0 otherwise. */

/*************************************************/
/* NIST P-384 (secp384r1) and P-521 (secp521r1)  */
/* Uncompressed points 0x04||x||y; ECDSA uses SHA-384 (P-384) / SHA-512
   (P-521). priv/coord widths: P-384 = 48 bytes, P-521 = 66 bytes. */
RKTCRYPTO_EXTERN_NOERR int rktcrypto_p384_pubkey(unsigned char *out97, const unsigned char *priv);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_p384_ecdh(unsigned char *out48, const unsigned char *scalar, const unsigned char *point97);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_p384_ecdsa_sign(unsigned char *sig96, const unsigned char *msg, intptr_t msglen, const unsigned char *priv);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_p384_ecdsa_verify(const unsigned char *sig96, const unsigned char *msg, intptr_t msglen, const unsigned char *pub97);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_p521_pubkey(unsigned char *out133, const unsigned char *priv);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_p521_ecdh(unsigned char *out66, const unsigned char *scalar, const unsigned char *point133);
/* brainpoolP256r1 (RFC 5639): 65-byte uncompressed points, 32-byte scalars/secrets. */
RKTCRYPTO_EXTERN_NOERR int rktcrypto_brainpoolP256_pubkey(unsigned char *out65, const unsigned char *priv);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_brainpoolP256_ecdh(unsigned char *out32, const unsigned char *scalar, const unsigned char *point65);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_brainpoolP384_pubkey(unsigned char *out97, const unsigned char *priv);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_brainpoolP384_ecdh(unsigned char *out48, const unsigned char *scalar, const unsigned char *point97);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_brainpoolP512_pubkey(unsigned char *out129, const unsigned char *priv);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_brainpoolP512_ecdh(unsigned char *out64, const unsigned char *scalar, const unsigned char *point129);
/* brainpool ECDSA: signature is raw r||s (2*coord bytes = 64/96/128); the hash
   is SHA-256 (P256r1) / SHA-384 (P384r1) / SHA-512 (P512r1). */
RKTCRYPTO_EXTERN_NOERR int rktcrypto_brainpoolP256_ecdsa_sign(unsigned char *sig64, const unsigned char *msg, intptr_t msglen, const unsigned char *priv);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_brainpoolP256_ecdsa_verify(const unsigned char *sig64, const unsigned char *msg, intptr_t msglen, const unsigned char *pub65);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_brainpoolP384_ecdsa_sign(unsigned char *sig96, const unsigned char *msg, intptr_t msglen, const unsigned char *priv);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_brainpoolP384_ecdsa_verify(const unsigned char *sig96, const unsigned char *msg, intptr_t msglen, const unsigned char *pub97);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_brainpoolP512_ecdsa_sign(unsigned char *sig128, const unsigned char *msg, intptr_t msglen, const unsigned char *priv);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_brainpoolP512_ecdsa_verify(const unsigned char *sig128, const unsigned char *msg, intptr_t msglen, const unsigned char *pub129);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_p521_ecdsa_sign(unsigned char *sig132, const unsigned char *msg, intptr_t msglen, const unsigned char *priv);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_p521_ecdsa_verify(const unsigned char *sig132, const unsigned char *msg, intptr_t msglen, const unsigned char *pub133);

/* ECDSA verification from a precomputed digest (20..64 bytes), for X.509
   chains whose signature digest does not match the curve's TLS pairing. */
RKTCRYPTO_EXTERN_NOERR int rktcrypto_p256_ecdsa_verify_h(const unsigned char *sig64, const unsigned char *h, intptr_t hlen, const unsigned char *pub65);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_p384_ecdsa_verify_h(const unsigned char *sig96, const unsigned char *h, intptr_t hlen, const unsigned char *pub97);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_p521_ecdsa_verify_h(const unsigned char *sig132, const unsigned char *h, intptr_t hlen, const unsigned char *pub133);

/*************************************************/
/* TLS signature schemes over RSA                */
/* pss = 0 for RSASSA-PKCS1-v1_5, 1 for RSASSA-PSS (MGF1 over the same
   digest). alg is RKTCRYPTO_SHA256/384/512. The message is hashed
   internally. Public keys are raw big-endian (n, e); private keys are
   PKCS#1 RSAPrivateKey DER. The modulus has 1024 to 16384 bits
   (RKTCRYPTO_RSA_MAX_BYTES bytes), other sizes are refused; above 4096
   bits a public exponent has at most 64 bits. */
#define RKTCRYPTO_RSA_MAX_BYTES 2048

RKTCRYPTO_EXTERN_NOERR int rktcrypto_rsa_oaep_encrypt_pub(const unsigned char *n, intptr_t nlen,
                                                          const unsigned char *e, intptr_t elen,
                                                          const unsigned char *msg, intptr_t mlen,
                                                          unsigned char *out);
/* RSAES-OAEP-SHA256 encrypt with a public key (n,e). out = ciphertext (modulus
   length); returns that length or 0. For CMS EnvelopedData key transport. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_rsa_verify_msg(int pss, int alg,
                                                    const unsigned char *n, intptr_t nlen,
                                                    const unsigned char *e, intptr_t elen,
                                                    const unsigned char *msg, intptr_t msglen,
                                                    const unsigned char *sig, intptr_t siglen);
/* Returns 1 iff `sig` is a valid signature over `msg`. */
RKTCRYPTO_EXTERN_NOERR intptr_t rktcrypto_rsa_sign_msg(int pss, int alg,
                                                       const unsigned char *key_der, intptr_t key_der_len,
                                                       const unsigned char *msg, intptr_t msglen,
                                                       unsigned char *sig);
/* Signs `msg`; writes modulus-size signature to `sig` and returns its
   length, or 0 on failure. `sig` must have room for the modulus, which is
   up to RKTCRYPTO_RSA_MAX_BYTES. PSS uses a fresh hLen salt. The private
   operation is constant-time and blinded with rktcrypto_random_bytes (no
   randomness: failure), and its result is checked before it is written. */

/*************************************************/
/* SipHash keyed PRF                             */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_siphash(const unsigned char *key, intptr_t key_len,
                                             int crounds, int drounds,
                                             const unsigned char *data, intptr_t start, intptr_t end,
                                             unsigned char *out, intptr_t out_start);
/* Computes SipHash-crounds-drounds of data[start..end) under a 16-byte
   key, writing 8 little-endian bytes to out[out_start..]. Use (2,4)
   for SipHash-2-4 and (1,3) for SipHash-1-3. Returns 1, or 0 on a bad
   key length or range. */

/*************************************************/
/* ML-KEM-512 / 1024 (Kyber), FIPS 203           */

#define RKTCRYPTO_MLKEM512_PUBLICKEYBYTES   800
#define RKTCRYPTO_MLKEM512_SECRETKEYBYTES  1632
#define RKTCRYPTO_MLKEM512_CIPHERTEXTBYTES  768
#define RKTCRYPTO_MLKEM512_BYTES             32
#define RKTCRYPTO_MLKEM1024_PUBLICKEYBYTES  1568
#define RKTCRYPTO_MLKEM1024_SECRETKEYBYTES  3168
#define RKTCRYPTO_MLKEM1024_CIPHERTEXTBYTES 1568
#define RKTCRYPTO_MLKEM1024_BYTES             32

/* Same API shape as ML-KEM-768 below; derand keygen takes 64 coins (d||z),
   enc_derand a 32-byte message. Returns 1, or 0 on RNG failure. */
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mlkem512_keypair(unsigned char *pk, unsigned char *sk);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mlkem512_encaps(unsigned char *ct, unsigned char *ss, const unsigned char *pk);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mlkem512_decaps(unsigned char *ss, const unsigned char *ct, const unsigned char *sk);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mlkem512_keypair_derand(unsigned char *pk, unsigned char *sk, const unsigned char *coins);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mlkem512_enc_derand(unsigned char *ct, unsigned char *ss, const unsigned char *pk, const unsigned char *m);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mlkem1024_keypair(unsigned char *pk, unsigned char *sk);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mlkem1024_encaps(unsigned char *ct, unsigned char *ss, const unsigned char *pk);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mlkem1024_decaps(unsigned char *ss, const unsigned char *ct, const unsigned char *sk);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mlkem1024_keypair_derand(unsigned char *pk, unsigned char *sk, const unsigned char *coins);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mlkem1024_enc_derand(unsigned char *ct, unsigned char *ss, const unsigned char *pk, const unsigned char *m);

/*************************************************/
/* ML-KEM-768 (Kyber), FIPS 203                  */

#define RKTCRYPTO_MLKEM768_PUBLICKEYBYTES  1184
#define RKTCRYPTO_MLKEM768_SECRETKEYBYTES  2400
#define RKTCRYPTO_MLKEM768_CIPHERTEXTBYTES 1088
#define RKTCRYPTO_MLKEM768_BYTES           32

RKTCRYPTO_EXTERN_NOERR int rktcrypto_mlkem768_keypair(unsigned char *pk, unsigned char *sk);
/* Generates an ML-KEM-768 keypair using the built-in CSPRNG. pk is
   1184 bytes, sk is 2400 bytes. Returns 1, or 0 on RNG failure. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_mlkem768_encaps(unsigned char *ct, unsigned char *ss,
                                                     const unsigned char *pk);
/* Encapsulates to public key pk, writing a 1088-byte ciphertext to ct
   and the 32-byte shared secret to ss, drawing the message from the
   built-in CSPRNG. Returns 1, or 0 on RNG failure. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_mlkem768_decaps(unsigned char *ss,
                                                     const unsigned char *ct,
                                                     const unsigned char *sk);
/* Decapsulates ciphertext ct with secret key sk, writing the 32-byte
   shared secret to ss. Uses implicit rejection (FO transform), so a
   malformed ciphertext yields a pseudorandom secret rather than an
   error. Constant-time in the secret. Returns 1. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_mlkem768_keypair_derand(unsigned char *pk, unsigned char *sk,
                                                             const unsigned char *coins);
/* Deterministic keygen from 64 bytes of coins (d||z), for known-answer
   tests. Returns 1. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_mlkem768_enc_derand(unsigned char *ct, unsigned char *ss,
                                                         const unsigned char *pk,
                                                         const unsigned char *m);
/* Deterministic encapsulation from a 32-byte message m, for
   known-answer tests. Returns 1. */

/*************************************************/
/* sntrup761 (Streamlined NTRU Prime)            */

#define RKTCRYPTO_SNTRUP761_PUBLICKEYBYTES  1158
#define RKTCRYPTO_SNTRUP761_SECRETKEYBYTES  1763
#define RKTCRYPTO_SNTRUP761_CIPHERTEXTBYTES 1039
#define RKTCRYPTO_SNTRUP761_BYTES           32

RKTCRYPTO_EXTERN_NOERR int rktcrypto_sntrup761_keypair(unsigned char *pk, unsigned char *sk);
/* Generates an sntrup761 keypair using the built-in CSPRNG. pk is 1158
   bytes, sk is 1763 bytes. Returns 1, or 0 on RNG failure. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_sntrup761_encaps(unsigned char *ct, unsigned char *ss,
                                                      const unsigned char *pk);
/* Encapsulates to public key pk, writing a 1039-byte ciphertext to ct
   and the 32-byte shared secret to ss. Any 1158 bytes are accepted as
   pk. Returns 1, or 0 on RNG failure. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_sntrup761_decaps(unsigned char *ss,
                                                      const unsigned char *ct,
                                                      const unsigned char *sk);
/* Decapsulates ciphertext ct with secret key sk, writing the 32-byte
   shared secret to ss. Uses implicit rejection, so a malformed
   ciphertext yields a pseudorandom secret rather than an error.
   Constant-time in the secret. Returns 1. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_sntrup761_keypair_derand(unsigned char *pk, unsigned char *sk,
                                                              const unsigned char *coins, intptr_t coins_len);
/* Deterministic keygen from coins, for known-answer tests: 3044 bytes
   for g, 3044 for f, 191 for rho, and 3044 more for each retry (needed
   only if g is not invertible, which no known input causes). Returns 1,
   or 0 if the coins run out. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_sntrup761_enc_derand(unsigned char *ct, unsigned char *ss,
                                                          const unsigned char *pk,
                                                          const unsigned char *coins);
/* Deterministic encapsulation from 3044 bytes of coins, for
   known-answer tests. Returns 1. */

/*************************************************/
/* ML-DSA-65 (Dilithium), FIPS 204               */

#define RKTCRYPTO_MLDSA44_PUBLICKEYBYTES 1312
#define RKTCRYPTO_MLDSA44_SECRETKEYBYTES 2560
#define RKTCRYPTO_MLDSA44_SIGBYTES       2420
#define RKTCRYPTO_MLDSA87_PUBLICKEYBYTES 2592
#define RKTCRYPTO_MLDSA87_SECRETKEYBYTES 4896
#define RKTCRYPTO_MLDSA87_SIGBYTES       4627

/* Same API shape as ML-DSA-65 below; derand keygen takes a 32-byte seed,
   sign_derand uses a zero randomizer (for known-answer tests). */
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mldsa44_keypair(unsigned char *pk, unsigned char *sk);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mldsa44_sign(unsigned char *sig, const unsigned char *m, intptr_t mlen, const unsigned char *sk);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mldsa44_verify(const unsigned char *sig, const unsigned char *m, intptr_t mlen, const unsigned char *pk);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mldsa44_keypair_derand(unsigned char *pk, unsigned char *sk, const unsigned char *seed);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mldsa44_sign_derand(unsigned char *sig, const unsigned char *m, intptr_t mlen, const unsigned char *sk);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mldsa87_keypair(unsigned char *pk, unsigned char *sk);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mldsa87_sign(unsigned char *sig, const unsigned char *m, intptr_t mlen, const unsigned char *sk);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mldsa87_verify(const unsigned char *sig, const unsigned char *m, intptr_t mlen, const unsigned char *pk);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mldsa87_keypair_derand(unsigned char *pk, unsigned char *sk, const unsigned char *seed);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mldsa87_sign_derand(unsigned char *sig, const unsigned char *m, intptr_t mlen, const unsigned char *sk);

/* With a context string (FIPS 204, 5.2) of ctxlen bytes, at most 255; the functions without one
   use the empty context. 1 on success, 0 when it is too long or the signature is invalid. */
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mldsa44_sign_ctx(unsigned char *sig, const unsigned char *m, intptr_t mlen, const unsigned char *ctx, intptr_t ctxlen, const unsigned char *sk);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mldsa44_verify_ctx(const unsigned char *sig, const unsigned char *m, intptr_t mlen, const unsigned char *ctx, intptr_t ctxlen, const unsigned char *pk);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mldsa65_sign_ctx(unsigned char *sig, const unsigned char *m, intptr_t mlen, const unsigned char *ctx, intptr_t ctxlen, const unsigned char *sk);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mldsa65_verify_ctx(const unsigned char *sig, const unsigned char *m, intptr_t mlen, const unsigned char *ctx, intptr_t ctxlen, const unsigned char *pk);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mldsa87_sign_ctx(unsigned char *sig, const unsigned char *m, intptr_t mlen, const unsigned char *ctx, intptr_t ctxlen, const unsigned char *sk);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_mldsa87_verify_ctx(const unsigned char *sig, const unsigned char *m, intptr_t mlen, const unsigned char *ctx, intptr_t ctxlen, const unsigned char *pk);

#define RKTCRYPTO_MLDSA65_PUBLICKEYBYTES 1952
#define RKTCRYPTO_MLDSA65_SECRETKEYBYTES 4032
#define RKTCRYPTO_MLDSA65_SIGBYTES       3309

RKTCRYPTO_EXTERN_NOERR int rktcrypto_mldsa65_keypair(unsigned char *pk, unsigned char *sk);
/* Generates an ML-DSA-65 keypair using the built-in CSPRNG. pk is 1952
   bytes, sk is 4032 bytes. Returns 1, or 0 on RNG failure. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_mldsa65_sign(unsigned char *sig,
                                                  const unsigned char *m, intptr_t mlen,
                                                  const unsigned char *sk);
/* Signs m[0..mlen) with secret key sk (pure ML-DSA, empty context),
   writing a 3309-byte signature to sig. Hedged: draws 32 random bytes
   from the CSPRNG, so signatures vary. Returns 1, or 0 on RNG failure. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_mldsa65_verify(const unsigned char *sig,
                                                    const unsigned char *m, intptr_t mlen,
                                                    const unsigned char *pk);
/* Verifies a 3309-byte signature over m under public key pk. Returns 1
   if valid, 0 otherwise. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_mldsa65_keypair_derand(unsigned char *pk, unsigned char *sk,
                                                            const unsigned char *seed);
/* Deterministic keygen from a 32-byte seed, for known-answer tests.
   Returns 1. */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_mldsa65_sign_derand(unsigned char *sig,
                                                         const unsigned char *m, intptr_t mlen,
                                                         const unsigned char *sk);
/* Deterministic signing (zero randomizer), for known-answer tests.
   Returns 1. */

/*************************************************/
/* SLH-DSA-SHAKE-128s (FIPS 205)                 */

#define RKTCRYPTO_SLHDSA_128S_PUBLICKEYBYTES 32
#define RKTCRYPTO_SLHDSA_128S_SECRETKEYBYTES 64
#define RKTCRYPTO_SLHDSA_128S_SIGBYTES       7856

RKTCRYPTO_EXTERN_NOERR int rktcrypto_slhdsa_shake_128s_keygen(unsigned char *pk, unsigned char *sk);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_slhdsa_shake_128s_keygen_derand(unsigned char *pk, unsigned char *sk, const unsigned char *seed48);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_slhdsa_shake_128s_sign(unsigned char *sig,
                                                            const unsigned char *msg, intptr_t msglen,
                                                            const unsigned char *sk);
RKTCRYPTO_EXTERN_NOERR int rktcrypto_slhdsa_shake_128s_verify(const unsigned char *sig, intptr_t siglen,
                                                              const unsigned char *msg, intptr_t msglen,
                                                              const unsigned char *pk);
/* SLH-DSA-SHAKE-128s (pure mode, empty context). keygen_derand takes 48
   seed bytes (SK.seed||SK.prf||PK.seed). Deterministic signing. */

/*************************************************/
/* PEM / DER / X.509 parsing                     */

RKTCRYPTO_EXTERN_NOERR intptr_t rktcrypto_base64_decode(const unsigned char *in, intptr_t inlen, unsigned char *out);
/* Decodes base64 (whitespace/'=' ignored). Returns byte count, or -1. out
   needs at most inlen*3/4 bytes. */
RKTCRYPTO_EXTERN_NOERR intptr_t rktcrypto_pem_to_der(const unsigned char *pem, intptr_t pemlen, unsigned char *out);
/* Extracts and base64-decodes the first PEM block's body. Returns DER length,
   or -1. */
RKTCRYPTO_EXTERN_NOERR int rktcrypto_x509_verify_selfsigned(const unsigned char *der, intptr_t derlen);
/* Parses an X.509 certificate (DER) and verifies its own signature under the
   embedded public key. Handles RSA PKCS#1 v1.5 SHA-256 and ECDSA-P-256
   SHA-256. Returns 1 if the signature is valid, 0 otherwise. */
RKTCRYPTO_EXTERN_NOERR int rktcrypto_cms_verify(const unsigned char *der, intptr_t derlen);
/* Verifies a CMS SignedData message (DER, RSA/SHA-256, embedded content, one
   signer): checks the signer's signature under the embedded certificate's key
   and that the messageDigest signed attribute equals SHA-256 of the
   encapsulated content. Returns 1 if valid, 0 otherwise. */

/*************************************************/
/* Self-test                                     */

RKTCRYPTO_EXTERN_NOERR int rktcrypto_selftest_core(void);
/* Runs known-answer tests for the core utilities. Returns 1 if all
   pass, 0 otherwise. Cheap enough to run at startup or first use. */

#endif

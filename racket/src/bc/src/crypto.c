/*
  Racket BC: the `crypto-*` kernel primitives over librktcrypto
  (racket/src/crypto), the built-in cryptography subsystem.

  The CS runtime defines these primitives in Racket, in
  racket/src/io/crypto/main.rkt, over the `#%rktcrypto` FFI table;
  BC's io layer is C, so the same primitives, with the same argument
  checks, error messages and results, are defined here directly over
  the library.  `racket/crypto` and `racket/private/crypto-core` import
  them from `#%kernel`.

  librktcrypto is part of a Windows build only when the build found
  `zig` to compile it (its C needs a 128-bit integer type and other
  non-MSVC features; see "../build.zuo"), which the build tells with
  RACKET_USE_RKTCRYPTO. Without the library every primitive raises
  and `crypto-primitives-available?` reports #f, as on CS.
*/

#include "schpriv.h"

#if (defined(WIN32) || defined(_WIN32)) && !defined(RACKET_USE_RKTCRYPTO)
# define RKTCRYPTO_UNAVAILABLE
#endif

#ifndef RKTCRYPTO_UNAVAILABLE
/* librktcrypto makes no callbacks, so no GC. */
# define RKTCRYPTO_EXTERN XFORM_NONGCING extern
# include "rktcrypto.h"
#endif

/* ---------- argument checks ---------- */

#define MUTABLE_BYTES_CONTRACT "(and/c bytes? (not/c immutable?))"

static void check_bytes(const char *who, int argc, Scheme_Object **argv, int pos)
{
  if (!SCHEME_BYTE_STRINGP(argv[pos]))
    scheme_wrong_contract(who, "bytes?", pos, argc, argv);
}

static void check_mutable_bytes(const char *who, int argc, Scheme_Object **argv, int pos)
{
  if (!SCHEME_MUTABLE_BYTE_STRINGP(argv[pos]))
    scheme_wrong_contract(who, MUTABLE_BYTES_CONTRACT, pos, argc, argv);
}

/* an exact nonnegative integer that fits a machine word; a larger one
   is out of any byte string's range, so it is reported through the
   range check that follows, which is why `max` is returned for it */
static intptr_t checked_nonneg(const char *who, int argc, Scheme_Object **argv, int pos)
{
  intptr_t v;

  if (!SCHEME_EXACT_INTEGERP(argv[pos])
      || (SCHEME_INTP(argv[pos]) ? (SCHEME_INT_VAL(argv[pos]) < 0) : !SCHEME_BIGPOS(argv[pos]))) {
    scheme_wrong_contract(who, "exact-nonnegative-integer?", pos, argc, argv);
    return 0;
  }
  if (!scheme_get_int_val(argv[pos], &v))
    return -1; /* a bignum: beyond every range below */
  return v;
}

/* start/end positions at `spos`/`epos` within the byte string at
   `bpos` (check-start/end in the CS layer); returned through pointers */
static void check_start_end(const char *who, int argc, Scheme_Object **argv, int bpos, int spos, int epos,
                            intptr_t *_start, intptr_t *_end)
{
  intptr_t len, start, end;

  len = SCHEME_BYTE_STRLEN_VAL(argv[bpos]);
  start = checked_nonneg(who, argc, argv, spos);
  end = checked_nonneg(who, argc, argv, epos);
  if ((start < 0) || (start > len))
    scheme_out_of_range(who, "byte string", "starting ", argv[spos], argv[bpos], 0, len);
  if ((end < 0) || (end < start) || (end > len))
    scheme_out_of_range(who, "byte string", "ending ", argv[epos], argv[bpos], start, len);
  *_start = start;
  *_end = end;
}

static unsigned char *bytes_ptr(Scheme_Object *bstr)
{
  return (unsigned char *)SCHEME_BYTE_STR_VAL(bstr);
}

static void fail_op(const char *who, const char *what)
{
  scheme_raise_exn(MZEXN_FAIL, "%s: %s", who, what);
}

static Scheme_Object *fresh_bytes(intptr_t n)
{
  return scheme_alloc_byte_string(n, 0);
}

#ifdef RKTCRYPTO_UNAVAILABLE

static Scheme_Object *unavailable(int argc, Scheme_Object **argv)
{
  scheme_raise_exn(MZEXN_FAIL, "crypto: the rktcrypto subsystem is not part of this build");
  return NULL;
}

static Scheme_Object *crypto_primitives_unavailable_p(int argc, Scheme_Object **argv)
{
  return scheme_false;
}

#else

/* ---------- utilities ---------- */

/* (crypto-random-bytes! bstr [start 0] [end (bytes-length bstr)]) */
static Scheme_Object *crypto_random_bytes_bang(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-random-bytes!";
  intptr_t start = 0, end, len;
  unsigned char *p;
  int r;

  check_mutable_bytes(who, argc, argv, 0);
  len = SCHEME_BYTE_STRLEN_VAL(argv[0]);
  end = len;
  if (argc > 1) {
    start = checked_nonneg(who, argc, argv, 1);
    if ((start < 0) || (start > len))
      scheme_out_of_range(who, "byte string", "starting ", argv[1], argv[0], 0, len);
  }
  if (argc > 2) {
    end = checked_nonneg(who, argc, argv, 2);
    if ((end < 0) || (end < start) || (end > len))
      scheme_out_of_range(who, "byte string", "ending ", argv[2], argv[0], start, len);
  }
  p = bytes_ptr(argv[0]);
  r = rktcrypto_random_bytes(p, start, end);
  if (r != 1)
    fail_op(who, "system entropy source is unavailable");
  return scheme_void;
}

/* (crypto-bytes=? a b): constant time in the contents; lengths are not secret */
static Scheme_Object *crypto_bytes_eq(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-bytes=?";
  intptr_t len;
  unsigned char *a, *b;
  int r;

  check_bytes(who, argc, argv, 0);
  check_bytes(who, argc, argv, 1);
  len = SCHEME_BYTE_STRLEN_VAL(argv[0]);
  if (len != SCHEME_BYTE_STRLEN_VAL(argv[1]))
    return scheme_false;
  a = bytes_ptr(argv[0]);
  b = bytes_ptr(argv[1]);
  r = rktcrypto_ct_bytes_equal(a, 0, b, 0, len);
  return (r == 1) ? scheme_true : scheme_false;
}

/* (crypto-bytes-clear! bstr [start 0] [end (bytes-length bstr)]) */
static Scheme_Object *crypto_bytes_clear_bang(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-bytes-clear!";
  intptr_t start = 0, end, len;
  unsigned char *p;

  check_mutable_bytes(who, argc, argv, 0);
  len = SCHEME_BYTE_STRLEN_VAL(argv[0]);
  end = len;
  if (argc > 1) {
    start = checked_nonneg(who, argc, argv, 1);
    if ((start < 0) || (start > len))
      scheme_out_of_range(who, "byte string", "starting ", argv[1], argv[0], 0, len);
  }
  if (argc > 2) {
    end = checked_nonneg(who, argc, argv, 2);
    if ((end < 0) || (end < start) || (end > len))
      scheme_out_of_range(who, "byte string", "ending ", argv[2], argv[0], start, len);
  }
  p = bytes_ptr(argv[0]);
  rktcrypto_secure_clear(p, start, end);
  return scheme_void;
}

static Scheme_Object *crypto_primitives_available_p(int argc, Scheme_Object **argv)
{
  return scheme_true;
}

static Scheme_Object *crypto_subsystem_self_test_p(int argc, Scheme_Object **argv)
{
  int r;

  r = rktcrypto_selftest_core();
  return (r == 1) ? scheme_true : scheme_false;
}

/* ---------- message digests ---------- */

static int digest_alg_id(const char *who, int argc, Scheme_Object **argv, int pos)
{
  Scheme_Object *alg = argv[pos];
  const char *s;

  if (SCHEME_SYMBOLP(alg) && !SCHEME_SYM_WEIRDP(alg)) {
    s = SCHEME_SYM_VAL(alg);
    if (!strcmp(s, "sha224")) return RKTCRYPTO_SHA224;
    if (!strcmp(s, "sha256")) return RKTCRYPTO_SHA256;
    if (!strcmp(s, "sha384")) return RKTCRYPTO_SHA384;
    if (!strcmp(s, "sha512")) return RKTCRYPTO_SHA512;
    if (!strcmp(s, "sha512/256")) return RKTCRYPTO_SHA512_256;
    if (!strcmp(s, "sha3-224")) return RKTCRYPTO_SHA3_224;
    if (!strcmp(s, "sha3-256")) return RKTCRYPTO_SHA3_256;
    if (!strcmp(s, "sha3-384")) return RKTCRYPTO_SHA3_384;
    if (!strcmp(s, "sha3-512")) return RKTCRYPTO_SHA3_512;
    if (!strcmp(s, "shake128")) return RKTCRYPTO_SHAKE128;
    if (!strcmp(s, "shake256")) return RKTCRYPTO_SHAKE256;
    if (!strcmp(s, "blake2b")) return RKTCRYPTO_BLAKE2B;
    if (!strcmp(s, "blake3")) return RKTCRYPTO_BLAKE3;
    if (!strcmp(s, "sha1")) return RKTCRYPTO_SHA1;
    if (!strcmp(s, "md5")) return RKTCRYPTO_MD5;
    if (!strcmp(s, "ripemd160")) return RKTCRYPTO_RIPEMD160;
    if (!strcmp(s, "sm3")) return RKTCRYPTO_SM3;
    if (!strcmp(s, "md4")) return RKTCRYPTO_MD4;
    if (!strcmp(s, "whirlpool")) return RKTCRYPTO_WHIRLPOOL;
  }
  scheme_wrong_contract(who, "crypto-digest-algorithm/c", pos, argc, argv);
  return 0;
}

static Scheme_Object *crypto_digest_ctx_size(int argc, Scheme_Object **argv)
{
  int id;
  intptr_t n;

  id = digest_alg_id("crypto-digest-ctx-size", argc, argv, 0);
  n = rktcrypto_digest_ctx_size(id);
  return scheme_make_integer_value(n);
}

static Scheme_Object *crypto_digest_size(int argc, Scheme_Object **argv)
{
  int id;
  intptr_t n;

  id = digest_alg_id("crypto-digest-size", argc, argv, 0);
  n = rktcrypto_digest_size(id);
  return scheme_make_integer_value(n);
}

static Scheme_Object *crypto_digest_block_size(int argc, Scheme_Object **argv)
{
  int id;
  intptr_t n;

  id = digest_alg_id("crypto-digest-block-size", argc, argv, 0);
  n = rktcrypto_digest_block_size(id);
  return scheme_make_integer_value(n);
}

static Scheme_Object *crypto_digest_xof_p(int argc, Scheme_Object **argv)
{
  int id, r;

  id = digest_alg_id("crypto-digest-xof?", argc, argv, 0);
  r = rktcrypto_digest_is_xof(id);
  return (r == 1) ? scheme_true : scheme_false;
}

/* the context at `pos`: a mutable byte string of at least the context size */
static unsigned char *checked_ctx(const char *who, int argc, Scheme_Object **argv, int pos, int id)
{
  intptr_t need, len;

  check_mutable_bytes(who, argc, argv, pos);
  need = rktcrypto_digest_ctx_size(id);
  len = SCHEME_BYTE_STRLEN_VAL(argv[pos]);
  if (len < need) {
    scheme_contract_error(who, "digest context byte string is too small",
                          "given", 1, scheme_make_integer_value(len),
                          "required", 1, scheme_make_integer_value(need),
                          NULL);
    return NULL;
  }
  return bytes_ptr(argv[pos]);
}

/* (crypto-digest-init! alg ctx [outlen 0]) */
static Scheme_Object *crypto_digest_init_bang(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-digest-init!";
  int id, r;
  unsigned char *ctx;
  intptr_t ctx_len, outlen = 0;

  id = digest_alg_id(who, argc, argv, 0);
  ctx = checked_ctx(who, argc, argv, 1, id);
  ctx_len = SCHEME_BYTE_STRLEN_VAL(argv[1]);
  if (argc > 2) {
    outlen = checked_nonneg(who, argc, argv, 2);
    if (outlen < 0)
      scheme_wrong_contract(who, "exact-nonnegative-integer?", 2, argc, argv);
  }
  r = rktcrypto_digest_init(id, ctx, ctx_len, outlen);
  if (r != 1)
    fail_op(who, "digest operation failed");
  return scheme_void;
}

/* (crypto-digest-update! alg ctx data [start 0] [end (bytes-length data)]) */
static Scheme_Object *crypto_digest_update_bang(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-digest-update!";
  int id, r;
  unsigned char *ctx, *data;
  intptr_t ctx_len, start = 0, end, len;

  id = digest_alg_id(who, argc, argv, 0);
  ctx = checked_ctx(who, argc, argv, 1, id);
  ctx_len = SCHEME_BYTE_STRLEN_VAL(argv[1]);
  check_bytes(who, argc, argv, 2);
  len = SCHEME_BYTE_STRLEN_VAL(argv[2]);
  end = len;
  if (argc > 3) {
    start = checked_nonneg(who, argc, argv, 3);
    if ((start < 0) || (start > len))
      scheme_out_of_range(who, "byte string", "starting ", argv[3], argv[2], 0, len);
  }
  if (argc > 4) {
    end = checked_nonneg(who, argc, argv, 4);
    if ((end < 0) || (end < start) || (end > len))
      scheme_out_of_range(who, "byte string", "ending ", argv[4], argv[2], start, len);
  }
  data = bytes_ptr(argv[2]);
  r = rktcrypto_digest_update(id, ctx, ctx_len, data, start, end);
  if (r != 1)
    fail_op(who, "digest operation failed");
  return scheme_void;
}

/* out-start/out-len at `spos`/`lpos` within the byte string at `bpos`,
   checked as the range [out-start, out-start+out-len) */
static void check_out_range(const char *who, int argc, Scheme_Object **argv, int bpos, int spos, int lpos,
                            intptr_t *_start, intptr_t *_len)
{
  intptr_t len, start, n;

  len = SCHEME_BYTE_STRLEN_VAL(argv[bpos]);
  start = checked_nonneg(who, argc, argv, spos);
  n = checked_nonneg(who, argc, argv, lpos);
  if ((start < 0) || (start > len))
    scheme_out_of_range(who, "byte string", "starting ", argv[spos], argv[bpos], 0, len);
  /* `start <= len` holds here, so `len - start` cannot overflow, while
     `start + n` could for a huge `n` */
  if (n < 0)
    scheme_out_of_range(who, "byte string", "ending ", argv[lpos], argv[bpos], start, len);
  if (n > len - start) {
    Scheme_Object *end_obj;
    end_obj = scheme_make_integer_value(start + n);
    scheme_out_of_range(who, "byte string", "ending ", end_obj, argv[bpos], start, len);
  }
  *_start = start;
  *_len = n;
}

/* (crypto-digest-final! alg ctx out [out-start 0] [out-len (- (bytes-length out) out-start)]) */
static Scheme_Object *crypto_digest_final_bang(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-digest-final!";
  int id, r;
  unsigned char *ctx, *out;
  intptr_t ctx_len, out_start = 0, out_len, len;

  id = digest_alg_id(who, argc, argv, 0);
  ctx = checked_ctx(who, argc, argv, 1, id);
  ctx_len = SCHEME_BYTE_STRLEN_VAL(argv[1]);
  check_mutable_bytes(who, argc, argv, 2);
  len = SCHEME_BYTE_STRLEN_VAL(argv[2]);
  if (argc > 3) {
    out_start = checked_nonneg(who, argc, argv, 3);
    if ((out_start < 0) || (out_start > len))
      scheme_out_of_range(who, "byte string", "starting ", argv[3], argv[2], 0, len);
  }
  out_len = len - out_start;
  if (argc > 4) {
    out_len = checked_nonneg(who, argc, argv, 4);
    if (out_len < 0)
      scheme_out_of_range(who, "byte string", "ending ", argv[4], argv[2], out_start, len);
    if (out_len > len - out_start) {
      Scheme_Object *end_obj;
      end_obj = scheme_make_integer_value(out_start + out_len);
      scheme_out_of_range(who, "byte string", "ending ", end_obj, argv[2], out_start, len);
    }
  }
  out = bytes_ptr(argv[2]);
  r = rktcrypto_digest_final(id, ctx, ctx_len, out, out_start, out_len);
  if (r != 1)
    fail_op(who, "digest operation failed");
  return scheme_void;
}

/* (crypto-digest-oneshot! alg data data-start data-end out out-start out-len) */
static Scheme_Object *crypto_digest_oneshot_bang(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-digest-oneshot!";
  int id, r;
  unsigned char *data, *out;
  intptr_t start, end, out_start, out_len;

  id = digest_alg_id(who, argc, argv, 0);
  check_bytes(who, argc, argv, 1);
  check_start_end(who, argc, argv, 1, 2, 3, &start, &end);
  check_mutable_bytes(who, argc, argv, 4);
  check_out_range(who, argc, argv, 4, 5, 6, &out_start, &out_len);
  data = bytes_ptr(argv[1]);
  out = bytes_ptr(argv[4]);
  r = rktcrypto_digest_oneshot(id, data, start, end, out, out_start, out_len);
  if (r != 1)
    fail_op(who, "digest operation failed");
  return scheme_void;
}

/* (crypto-blake3-init! mode ctx param): keyed mode with the 32-byte
   key `param`, or derive-key mode with the context string `param` */
static Scheme_Object *crypto_blake3_init_bang(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-blake3-init!";
  int mode = 0, r;
  unsigned char *ctx, *param;
  intptr_t ctx_len, param_len;

  /* the length is compared as well: a symbol can hold a NUL character,
     where `strcmp` stops */
  if (SCHEME_SYMBOLP(argv[0]) && !SCHEME_SYM_WEIRDP(argv[0])) {
    if ((SCHEME_SYM_LEN(argv[0]) == 5) && !strcmp(SCHEME_SYM_VAL(argv[0]), "keyed"))
      mode = RKTCRYPTO_BLAKE3_MODE_KEYED;
    else if ((SCHEME_SYM_LEN(argv[0]) == 10) && !strcmp(SCHEME_SYM_VAL(argv[0]), "derive-key"))
      mode = RKTCRYPTO_BLAKE3_MODE_DERIVE_KEY;
  }
  if (!mode) {
    scheme_wrong_contract(who, "(or/c 'keyed 'derive-key)", 0, argc, argv);
    return NULL;
  }
  ctx = checked_ctx(who, argc, argv, 1, RKTCRYPTO_BLAKE3);
  ctx_len = SCHEME_BYTE_STRLEN_VAL(argv[1]);
  check_bytes(who, argc, argv, 2);
  param_len = SCHEME_BYTE_STRLEN_VAL(argv[2]);
  if ((mode == RKTCRYPTO_BLAKE3_MODE_KEYED) && (param_len != 32)) {
    scheme_contract_error(who, "key is not 32 bytes long",
                          "key length", 1, scheme_make_integer_value(param_len),
                          NULL);
    return NULL;
  }
  param = bytes_ptr(argv[2]);
  r = rktcrypto_blake3_init(ctx, ctx_len, mode, param, 0, param_len);
  if (r != 1)
    fail_op(who, "digest operation failed");
  return scheme_void;
}

/* ---------- AEAD ---------- */

static int aead_alg_id(const char *who, int argc, Scheme_Object **argv, int pos)
{
  Scheme_Object *alg = argv[pos];
  const char *s;

  if (SCHEME_SYMBOLP(alg) && !SCHEME_SYM_WEIRDP(alg)) {
    s = SCHEME_SYM_VAL(alg);
    if (!strcmp(s, "chacha20-poly1305")) return RKTCRYPTO_AEAD_CHACHA20_POLY1305;
    if (!strcmp(s, "xchacha20-poly1305")) return RKTCRYPTO_AEAD_XCHACHA20_POLY1305;
    if (!strcmp(s, "aes-256-gcm")) return RKTCRYPTO_AEAD_AES256_GCM;
    if (!strcmp(s, "aes-256-ccm")) return RKTCRYPTO_AEAD_AES256_CCM;
    if (!strcmp(s, "aes-128-ccm")) return RKTCRYPTO_AEAD_AES128_CCM;
  }
  scheme_wrong_contract(who, "crypto-aead-algorithm/c", pos, argc, argv);
  return 0;
}

static Scheme_Object *crypto_aead_key_size(int argc, Scheme_Object **argv)
{
  int id;
  intptr_t n;

  id = aead_alg_id("crypto-aead-key-size", argc, argv, 0);
  n = rktcrypto_aead_key_size(id);
  return scheme_make_integer_value(n);
}

static Scheme_Object *crypto_aead_nonce_size(int argc, Scheme_Object **argv)
{
  int id;
  intptr_t n;

  id = aead_alg_id("crypto-aead-nonce-size", argc, argv, 0);
  n = rktcrypto_aead_nonce_size(id);
  return scheme_make_integer_value(n);
}

static Scheme_Object *crypto_aead_tag_size(int argc, Scheme_Object **argv)
{
  int id;
  intptr_t n;

  id = aead_alg_id("crypto-aead-tag-size", argc, argv, 0);
  n = rktcrypto_aead_tag_size(id);
  return scheme_make_integer_value(n);
}

/* key (raw or expanded, told apart by length) at `kpos`, nonce at `npos` */
static void check_aead_key_nonce(const char *who, int argc, Scheme_Object **argv, int id, int kpos, int npos)
{
  intptr_t klen, nlen, key_size, xkey_size, nonce_size;

  check_bytes(who, argc, argv, kpos);
  check_bytes(who, argc, argv, npos);
  klen = SCHEME_BYTE_STRLEN_VAL(argv[kpos]);
  nlen = SCHEME_BYTE_STRLEN_VAL(argv[npos]);
  key_size = rktcrypto_aead_key_size(id);
  xkey_size = rktcrypto_aead_expanded_key_size(id);
  if (!((klen == key_size) || ((xkey_size > 0) && (klen == xkey_size)))) {
    scheme_contract_error(who, "wrong key size",
                          "given", 1, scheme_make_integer_value(klen),
                          "required", 1, scheme_make_integer_value(key_size),
                          NULL);
  }
  nonce_size = rktcrypto_aead_nonce_size(id);
  if (nlen != nonce_size) {
    scheme_contract_error(who, "wrong nonce size",
                          "given", 1, scheme_make_integer_value(nlen),
                          "required", 1, scheme_make_integer_value(nonce_size),
                          NULL);
  }
}

/* (crypto-aead-seal! alg key nonce aad pt out) */
static Scheme_Object *crypto_aead_seal_bang(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-aead-seal!";
  int id, r;
  intptr_t tag_size, need, out_len;
  unsigned char *key, *nonce, *aad, *pt, *out;

  id = aead_alg_id(who, argc, argv, 0);
  check_aead_key_nonce(who, argc, argv, id, 1, 2);
  check_bytes(who, argc, argv, 3);
  check_bytes(who, argc, argv, 4);
  check_mutable_bytes(who, argc, argv, 5);
  tag_size = rktcrypto_aead_tag_size(id);
  need = SCHEME_BYTE_STRLEN_VAL(argv[4]) + tag_size;
  out_len = SCHEME_BYTE_STRLEN_VAL(argv[5]);
  if (out_len < need) {
    scheme_contract_error(who, "output byte string is too small",
                          "given", 1, scheme_make_integer_value(out_len),
                          "required", 1, scheme_make_integer_value(need),
                          NULL);
  }
  key = bytes_ptr(argv[1]);
  nonce = bytes_ptr(argv[2]);
  aad = bytes_ptr(argv[3]);
  pt = bytes_ptr(argv[4]);
  out = bytes_ptr(argv[5]);
  r = rktcrypto_aead_seal(id, key, SCHEME_BYTE_STRLEN_VAL(argv[1]), nonce, SCHEME_BYTE_STRLEN_VAL(argv[2]),
                          aad, 0, SCHEME_BYTE_STRLEN_VAL(argv[3]),
                          pt, 0, SCHEME_BYTE_STRLEN_VAL(argv[4]), out, 0);
  if (r != 1)
    fail_op(who, "digest operation failed");
  return scheme_void;
}

/* (crypto-aead-expand-key alg key) */
static Scheme_Object *crypto_aead_expand_key(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-aead-expand-key";
  int id, r;
  intptr_t klen, key_size, n;
  Scheme_Object *out;
  unsigned char *key, *outp;

  id = aead_alg_id(who, argc, argv, 0);
  check_bytes(who, argc, argv, 1);
  klen = SCHEME_BYTE_STRLEN_VAL(argv[1]);
  key_size = rktcrypto_aead_key_size(id);
  if (klen != key_size) {
    scheme_contract_error(who, "wrong key size",
                          "given", 1, scheme_make_integer_value(klen),
                          "required", 1, scheme_make_integer_value(key_size),
                          NULL);
  }
  n = rktcrypto_aead_expanded_key_size(id);
  if (n == 0) {
    key = bytes_ptr(argv[1]);
    return scheme_make_sized_byte_string((char *)key, klen, 1);
  }
  out = fresh_bytes(n);
  key = bytes_ptr(argv[1]);
  outp = bytes_ptr(out);
  r = rktcrypto_aead_expand_key(id, key, klen, outp, n);
  if (r != 1)
    fail_op(who, "digest operation failed");
  return out;
}

/* (crypto-aead-open! alg key nonce aad ct out) -> #t, or #f when authentication fails */
static Scheme_Object *crypto_aead_open_bang(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-aead-open!";
  int id, r;
  intptr_t tag_size, ct_len, need, out_len;
  unsigned char *key, *nonce, *aad, *ct, *out;

  id = aead_alg_id(who, argc, argv, 0);
  check_aead_key_nonce(who, argc, argv, id, 1, 2);
  check_bytes(who, argc, argv, 3);
  check_bytes(who, argc, argv, 4);
  check_mutable_bytes(who, argc, argv, 5);
  tag_size = rktcrypto_aead_tag_size(id);
  ct_len = SCHEME_BYTE_STRLEN_VAL(argv[4]);
  if (ct_len < tag_size)
    return scheme_false;
  need = ct_len - tag_size;
  out_len = SCHEME_BYTE_STRLEN_VAL(argv[5]);
  if (out_len < need) {
    scheme_contract_error(who, "output byte string is too small",
                          "given", 1, scheme_make_integer_value(out_len),
                          "required", 1, scheme_make_integer_value(need),
                          NULL);
  }
  key = bytes_ptr(argv[1]);
  nonce = bytes_ptr(argv[2]);
  aad = bytes_ptr(argv[3]);
  ct = bytes_ptr(argv[4]);
  out = bytes_ptr(argv[5]);
  r = rktcrypto_aead_open(id, key, SCHEME_BYTE_STRLEN_VAL(argv[1]), nonce, SCHEME_BYTE_STRLEN_VAL(argv[2]),
                          aad, 0, SCHEME_BYTE_STRLEN_VAL(argv[3]),
                          ct, 0, ct_len, out, 0);
  return (r == 1) ? scheme_true : scheme_false;
}

/* ---------- SipHash ---------- */

/* (crypto-siphash-c-d key data [start 0] [end (bytes-length data)]) -> 8 bytes */
static Scheme_Object *do_siphash(const char *who, int crounds, int drounds, int argc, Scheme_Object **argv)
{
  intptr_t klen, start = 0, end, len;
  Scheme_Object *out;
  unsigned char *key, *data, *outp;

  check_bytes(who, argc, argv, 0);
  klen = SCHEME_BYTE_STRLEN_VAL(argv[0]);
  if (klen != 16) {
    scheme_contract_error(who, "key must be 16 bytes",
                          "given", 1, scheme_make_integer_value(klen),
                          NULL);
  }
  check_bytes(who, argc, argv, 1);
  len = SCHEME_BYTE_STRLEN_VAL(argv[1]);
  end = len;
  if (argc > 2) {
    start = checked_nonneg(who, argc, argv, 2);
    if ((start < 0) || (start > len))
      scheme_out_of_range(who, "byte string", "starting ", argv[2], argv[1], 0, len);
  }
  if (argc > 3) {
    end = checked_nonneg(who, argc, argv, 3);
    if ((end < 0) || (end < start) || (end > len))
      scheme_out_of_range(who, "byte string", "ending ", argv[3], argv[1], start, len);
  }
  out = fresh_bytes(8);
  key = bytes_ptr(argv[0]);
  data = bytes_ptr(argv[1]);
  outp = bytes_ptr(out);
  (void)rktcrypto_siphash(key, 16, crounds, drounds, data, start, end, outp, 0);
  return out;
}

static Scheme_Object *crypto_siphash_2_4(int argc, Scheme_Object **argv)
{
  return do_siphash("crypto-siphash-2-4", 2, 4, argc, argv);
}

static Scheme_Object *crypto_siphash_1_3(int argc, Scheme_Object **argv)
{
  return do_siphash("crypto-siphash-1-3", 1, 3, argc, argv);
}

/* ---------- Argon2id ---------- */

static intptr_t checked_positive(const char *who, int argc, Scheme_Object **argv, int pos)
{
  intptr_t v;

  if (!SCHEME_EXACT_INTEGERP(argv[pos])
      || (SCHEME_INTP(argv[pos]) ? (SCHEME_INT_VAL(argv[pos]) <= 0) : !SCHEME_BIGPOS(argv[pos]))
      || !scheme_get_int_val(argv[pos], &v)) {
    scheme_wrong_contract(who, "exact-positive-integer?", pos, argc, argv);
    return 0;
  }
  return v;
}

/* (crypto-argon2id pwd salt secret ad t-cost m-cost parallelism outlen) -> tag */
static Scheme_Object *crypto_argon2id(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-argon2id";
  intptr_t t_cost, m_cost, par, outlen;
  Scheme_Object *out;
  unsigned char *pwd, *salt, *secret, *ad, *outp;
  int r;

  check_bytes(who, argc, argv, 0);
  check_bytes(who, argc, argv, 1);
  check_bytes(who, argc, argv, 2);
  check_bytes(who, argc, argv, 3);
  t_cost = checked_positive(who, argc, argv, 4);
  m_cost = checked_positive(who, argc, argv, 5);
  par = checked_positive(who, argc, argv, 6);
  outlen = checked_positive(who, argc, argv, 7);
  out = fresh_bytes(outlen);
  pwd = bytes_ptr(argv[0]);
  salt = bytes_ptr(argv[1]);
  secret = bytes_ptr(argv[2]);
  ad = bytes_ptr(argv[3]);
  outp = bytes_ptr(out);
  r = rktcrypto_argon2id(pwd, SCHEME_BYTE_STRLEN_VAL(argv[0]),
                         salt, SCHEME_BYTE_STRLEN_VAL(argv[1]),
                         secret, SCHEME_BYTE_STRLEN_VAL(argv[2]),
                         ad, SCHEME_BYTE_STRLEN_VAL(argv[3]),
                         t_cost, m_cost, par,
                         outp, outlen);
  if (r != 1)
    fail_op(who, "Argon2id failed (bad parameters)");
  return out;
}

/* ---------- X25519 / Ed25519 ---------- */

static void check_bytes_len(const char *who, int argc, Scheme_Object **argv, int pos, intptr_t n, const char *msg)
{
  intptr_t len;

  check_bytes(who, argc, argv, pos);
  len = SCHEME_BYTE_STRLEN_VAL(argv[pos]);
  if (len != n) {
    scheme_contract_error(who, msg,
                          "given", 1, scheme_make_integer_value(len),
                          NULL);
  }
}

/* (crypto-x25519 scalar point) -> 32 bytes, or #f for an all-zero result */
static Scheme_Object *crypto_x25519(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-x25519";
  Scheme_Object *out;
  unsigned char *scalar, *point, *outp;
  int r;

  check_bytes(who, argc, argv, 0);
  check_bytes(who, argc, argv, 1);
  check_bytes_len(who, argc, argv, 0, 32, "scalar must be 32 bytes");
  check_bytes_len(who, argc, argv, 1, 32, "point must be 32 bytes");
  out = fresh_bytes(32);
  scalar = bytes_ptr(argv[0]);
  point = bytes_ptr(argv[1]);
  outp = bytes_ptr(out);
  r = rktcrypto_x25519(outp, scalar, point);
  return (r == 1) ? out : scheme_false;
}

/* a 32-byte seed or its 64-byte expanded form (seed || public key) */
static intptr_t checked_ed25519_private(const char *who, int argc, Scheme_Object **argv, int pos)
{
  intptr_t len;

  check_bytes(who, argc, argv, pos);
  len = SCHEME_BYTE_STRLEN_VAL(argv[pos]);
  if ((len != 32) && (len != 64)) {
    scheme_contract_error(who, "private key must be 32 or 64 bytes",
                          "given", 1, scheme_make_integer_value(len),
                          NULL);
  }
  return len;
}

static Scheme_Object *crypto_ed25519_public_key(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-ed25519-public-key";
  intptr_t len;
  Scheme_Object *pk;
  unsigned char *seed, *pkp;

  len = checked_ed25519_private(who, argc, argv, 0);
  if (len == 64) {
    /* the public half of an expanded key, copied out (no pointer
       arithmetic on the byte string, for xform) */
    return scheme_make_sized_offset_byte_string(SCHEME_BYTE_STR_VAL(argv[0]), 32, 32, 1);
  }
  pk = fresh_bytes(32);
  seed = bytes_ptr(argv[0]);
  pkp = bytes_ptr(pk);
  (void)rktcrypto_ed25519_pubkey(pkp, seed);
  return pk;
}

static Scheme_Object *crypto_ed25519_sign(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-ed25519-sign";
  intptr_t len;
  Scheme_Object *sig;
  unsigned char *seed, *msg, *sigp;

  check_bytes(who, argc, argv, 1);
  len = checked_ed25519_private(who, argc, argv, 0);
  sig = fresh_bytes(64);
  seed = bytes_ptr(argv[0]);
  msg = bytes_ptr(argv[1]);
  sigp = bytes_ptr(sig);
  if (len == 64)
    (void)rktcrypto_ed25519_sign_expanded(sigp, msg, SCHEME_BYTE_STRLEN_VAL(argv[1]), seed);
  else
    (void)rktcrypto_ed25519_sign(sigp, msg, SCHEME_BYTE_STRLEN_VAL(argv[1]), seed);
  return sig;
}

static Scheme_Object *crypto_ed25519_verify(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-ed25519-verify";
  unsigned char *pk, *msg, *sig;
  int r;

  check_bytes(who, argc, argv, 0);
  check_bytes(who, argc, argv, 1);
  check_bytes(who, argc, argv, 2);
  if ((SCHEME_BYTE_STRLEN_VAL(argv[0]) != 32) || (SCHEME_BYTE_STRLEN_VAL(argv[2]) != 64))
    return scheme_false;
  pk = bytes_ptr(argv[0]);
  msg = bytes_ptr(argv[1]);
  sig = bytes_ptr(argv[2]);
  r = rktcrypto_ed25519_verify(sig, msg, SCHEME_BYTE_STRLEN_VAL(argv[1]), pk);
  return (r == 1) ? scheme_true : scheme_false;
}

/* ---------- P-256 ---------- */

static Scheme_Object *crypto_p256_public_key(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-p256-public-key";
  Scheme_Object *pub;
  unsigned char *priv, *pubp;
  int r;

  check_bytes_len(who, argc, argv, 0, 32, "private key must be 32 bytes");
  pub = fresh_bytes(65);
  priv = bytes_ptr(argv[0]);
  pubp = bytes_ptr(pub);
  r = rktcrypto_p256_pubkey(pubp, priv);
  return (r == 1) ? pub : scheme_false;
}

static Scheme_Object *crypto_p256_ecdh(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-p256-ecdh";
  Scheme_Object *out;
  unsigned char *priv, *peer, *outp;
  int r;

  check_bytes(who, argc, argv, 0);
  check_bytes(who, argc, argv, 1);
  check_bytes_len(who, argc, argv, 0, 32, "private key must be 32 bytes");
  if (SCHEME_BYTE_STRLEN_VAL(argv[1]) != 65)
    return scheme_false;
  out = fresh_bytes(32);
  priv = bytes_ptr(argv[0]);
  peer = bytes_ptr(argv[1]);
  outp = bytes_ptr(out);
  r = rktcrypto_p256_ecdh(outp, priv, peer);
  return (r == 1) ? out : scheme_false;
}

static Scheme_Object *crypto_p256_ecdsa_sign(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-p256-ecdsa-sign";
  Scheme_Object *sig;
  unsigned char *priv, *msg, *sigp;
  int r;

  check_bytes(who, argc, argv, 0);
  check_bytes(who, argc, argv, 1);
  check_bytes_len(who, argc, argv, 0, 32, "private key must be 32 bytes");
  sig = fresh_bytes(64);
  priv = bytes_ptr(argv[0]);
  msg = bytes_ptr(argv[1]);
  sigp = bytes_ptr(sig);
  r = rktcrypto_p256_ecdsa_sign(sigp, msg, SCHEME_BYTE_STRLEN_VAL(argv[1]), priv);
  if (r != 1)
    fail_op(who, "signing failed");
  return sig;
}

static Scheme_Object *crypto_p256_ecdsa_verify(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-p256-ecdsa-verify";
  unsigned char *pub, *msg, *sig;
  int r;

  check_bytes(who, argc, argv, 0);
  check_bytes(who, argc, argv, 1);
  check_bytes(who, argc, argv, 2);
  if ((SCHEME_BYTE_STRLEN_VAL(argv[0]) != 65) || (SCHEME_BYTE_STRLEN_VAL(argv[2]) != 64))
    return scheme_false;
  pub = bytes_ptr(argv[0]);
  msg = bytes_ptr(argv[1]);
  sig = bytes_ptr(argv[2]);
  r = rktcrypto_p256_ecdsa_verify(sig, msg, SCHEME_BYTE_STRLEN_VAL(argv[1]), pub);
  return (r == 1) ? scheme_true : scheme_false;
}

/* ---------- ML-KEM-768 ---------- */

static Scheme_Object *crypto_mlkem768_keypair(int argc, Scheme_Object **argv)
{
  Scheme_Object *pk, *sk, *vals[2];
  unsigned char *pkp, *skp;
  int r;

  pk = fresh_bytes(1184);
  sk = fresh_bytes(2400);
  pkp = bytes_ptr(pk);
  skp = bytes_ptr(sk);
  r = rktcrypto_mlkem768_keypair(pkp, skp);
  if (r != 1)
    return scheme_false;
  vals[0] = pk;
  vals[1] = sk;
  return scheme_values(2, vals);
}

static Scheme_Object *crypto_mlkem768_encaps(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-mlkem768-encaps";
  Scheme_Object *ct, *ss, *vals[2];
  unsigned char *pk, *ctp, *ssp;
  int r;

  check_bytes(who, argc, argv, 0);
  if (SCHEME_BYTE_STRLEN_VAL(argv[0]) != 1184)
    return scheme_false;
  ct = fresh_bytes(1088);
  ss = fresh_bytes(32);
  pk = bytes_ptr(argv[0]);
  ctp = bytes_ptr(ct);
  ssp = bytes_ptr(ss);
  r = rktcrypto_mlkem768_encaps(ctp, ssp, pk);
  if (r != 1)
    return scheme_false;
  vals[0] = ct;
  vals[1] = ss;
  return scheme_values(2, vals);
}

static Scheme_Object *crypto_mlkem768_decaps(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-mlkem768-decaps";
  Scheme_Object *ss;
  unsigned char *ct, *sk, *ssp;
  int r;

  check_bytes(who, argc, argv, 0);
  check_bytes(who, argc, argv, 1);
  if ((SCHEME_BYTE_STRLEN_VAL(argv[0]) != 1088) || (SCHEME_BYTE_STRLEN_VAL(argv[1]) != 2400))
    return scheme_false;
  ss = fresh_bytes(32);
  ct = bytes_ptr(argv[0]);
  sk = bytes_ptr(argv[1]);
  ssp = bytes_ptr(ss);
  r = rktcrypto_mlkem768_decaps(ssp, ct, sk);
  return (r == 1) ? ss : scheme_false;
}

/* ---------- ML-DSA-65 ---------- */

static Scheme_Object *crypto_mldsa65_keypair(int argc, Scheme_Object **argv)
{
  Scheme_Object *pk, *sk, *vals[2];
  unsigned char *pkp, *skp;
  int r;

  pk = fresh_bytes(1952);
  sk = fresh_bytes(4032);
  pkp = bytes_ptr(pk);
  skp = bytes_ptr(sk);
  r = rktcrypto_mldsa65_keypair(pkp, skp);
  if (r != 1)
    return scheme_false;
  vals[0] = pk;
  vals[1] = sk;
  return scheme_values(2, vals);
}

static Scheme_Object *crypto_mldsa65_sign(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-mldsa65-sign";
  Scheme_Object *sig;
  unsigned char *sk, *msg, *sigp;
  int r;

  check_bytes(who, argc, argv, 0);
  check_bytes(who, argc, argv, 1);
  check_bytes_len(who, argc, argv, 0, 4032, "secret key must be 4032 bytes");
  sig = fresh_bytes(3309);
  sk = bytes_ptr(argv[0]);
  msg = bytes_ptr(argv[1]);
  sigp = bytes_ptr(sig);
  r = rktcrypto_mldsa65_sign(sigp, msg, SCHEME_BYTE_STRLEN_VAL(argv[1]), sk);
  if (r != 1)
    fail_op(who, "signing failed");
  return sig;
}

static Scheme_Object *crypto_mldsa65_verify(int argc, Scheme_Object **argv)
{
  const char *who = "crypto-mldsa65-verify";
  unsigned char *pk, *msg, *sig;
  int r;

  check_bytes(who, argc, argv, 0);
  check_bytes(who, argc, argv, 1);
  check_bytes(who, argc, argv, 2);
  if ((SCHEME_BYTE_STRLEN_VAL(argv[0]) != 1952) || (SCHEME_BYTE_STRLEN_VAL(argv[2]) != 3309))
    return scheme_false;
  pk = bytes_ptr(argv[0]);
  msg = bytes_ptr(argv[1]);
  sig = bytes_ptr(argv[2]);
  r = rktcrypto_mldsa65_verify(sig, msg, SCHEME_BYTE_STRLEN_VAL(argv[1]), pk);
  return (r == 1) ? scheme_true : scheme_false;
}

/* ---------- FFI entry points ---------- */

/* The collection libraries reach librktcrypto through `(ffi-lib #f)`,
   which finds only the functions that are linked into the executable.
   A static link takes just the archive members that something refers
   to, and the primitives above refer to a subset. Referring to every
   entry of the FFI table here makes the linker keep them all. */

#ifdef MZ_PRECISE_GC
START_XFORM_SKIP;
#endif

#define Sforeign_symbol(name, addr) if (!strcmp(name, want)) return addr
void *scheme_rktcrypto_ffi_entry(const char *want)
{
# include "rktcrypto.inc"
  return NULL;
}
#undef Sforeign_symbol

#ifdef MZ_PRECISE_GC
END_XFORM_SKIP;
#endif

#endif /* RKTCRYPTO_UNAVAILABLE */

/* ---------- registration ---------- */

#ifdef RKTCRYPTO_UNAVAILABLE
# define CRYPTO_PRIM(name, proc, mina, maxa) \
  scheme_addto_prim_instance(name, scheme_make_prim_w_arity(unavailable, name, mina, maxa), env)
# define CRYPTO_PRIM2(name, proc, mina, maxa, minr, maxr) \
  scheme_addto_prim_instance(name, scheme_make_prim_w_arity2(unavailable, name, mina, maxa, minr, maxr), env)
#else
# define CRYPTO_PRIM(name, proc, mina, maxa) \
  scheme_addto_prim_instance(name, scheme_make_prim_w_arity(proc, name, mina, maxa), env)
/* for primitives that return more than one value (`minr`..`maxr` results) */
# define CRYPTO_PRIM2(name, proc, mina, maxa, minr, maxr) \
  scheme_addto_prim_instance(name, scheme_make_prim_w_arity2(proc, name, mina, maxa, minr, maxr), env)
#endif

/* registered after every other kernel primitive, so the positions of
   the existing primitives in compiled code do not move; the 37
   procedures raise EXPECTED_PRIM_COUNT in "schminc.h" by 37. A new
   one goes at the end of the list for the same reason */
void scheme_init_crypto(Scheme_Startup_Env *env)
{
#ifdef RKTCRYPTO_UNAVAILABLE
  scheme_addto_prim_instance("crypto-primitives-available?",
                             scheme_make_prim_w_arity(crypto_primitives_unavailable_p,
                                                      "crypto-primitives-available?", 0, 0),
                             env);
#else
  CRYPTO_PRIM("crypto-primitives-available?", crypto_primitives_available_p, 0, 0);
#endif
  CRYPTO_PRIM("crypto-random-bytes!", crypto_random_bytes_bang, 1, 3);
  CRYPTO_PRIM("crypto-bytes=?", crypto_bytes_eq, 2, 2);
  CRYPTO_PRIM("crypto-bytes-clear!", crypto_bytes_clear_bang, 1, 3);
  CRYPTO_PRIM("crypto-subsystem-self-test?", crypto_subsystem_self_test_p, 0, 0);
  CRYPTO_PRIM("crypto-digest-ctx-size", crypto_digest_ctx_size, 1, 1);
  CRYPTO_PRIM("crypto-digest-size", crypto_digest_size, 1, 1);
  CRYPTO_PRIM("crypto-digest-block-size", crypto_digest_block_size, 1, 1);
  CRYPTO_PRIM("crypto-digest-xof?", crypto_digest_xof_p, 1, 1);
  CRYPTO_PRIM("crypto-digest-init!", crypto_digest_init_bang, 2, 3);
  CRYPTO_PRIM("crypto-digest-update!", crypto_digest_update_bang, 3, 5);
  CRYPTO_PRIM("crypto-digest-final!", crypto_digest_final_bang, 3, 5);
  CRYPTO_PRIM("crypto-digest-oneshot!", crypto_digest_oneshot_bang, 7, 7);
  CRYPTO_PRIM("crypto-aead-key-size", crypto_aead_key_size, 1, 1);
  CRYPTO_PRIM("crypto-aead-nonce-size", crypto_aead_nonce_size, 1, 1);
  CRYPTO_PRIM("crypto-aead-tag-size", crypto_aead_tag_size, 1, 1);
  CRYPTO_PRIM("crypto-aead-seal!", crypto_aead_seal_bang, 6, 6);
  CRYPTO_PRIM("crypto-aead-open!", crypto_aead_open_bang, 6, 6);
  CRYPTO_PRIM("crypto-aead-expand-key", crypto_aead_expand_key, 2, 2);
  CRYPTO_PRIM("crypto-siphash-2-4", crypto_siphash_2_4, 2, 4);
  CRYPTO_PRIM("crypto-siphash-1-3", crypto_siphash_1_3, 2, 4);
  CRYPTO_PRIM("crypto-argon2id", crypto_argon2id, 8, 8);
  CRYPTO_PRIM("crypto-x25519", crypto_x25519, 2, 2);
  CRYPTO_PRIM("crypto-ed25519-public-key", crypto_ed25519_public_key, 1, 1);
  CRYPTO_PRIM("crypto-ed25519-sign", crypto_ed25519_sign, 2, 2);
  CRYPTO_PRIM("crypto-ed25519-verify", crypto_ed25519_verify, 3, 3);
  CRYPTO_PRIM("crypto-p256-public-key", crypto_p256_public_key, 1, 1);
  CRYPTO_PRIM("crypto-p256-ecdh", crypto_p256_ecdh, 2, 2);
  CRYPTO_PRIM("crypto-p256-ecdsa-sign", crypto_p256_ecdsa_sign, 2, 2);
  CRYPTO_PRIM("crypto-p256-ecdsa-verify", crypto_p256_ecdsa_verify, 3, 3);
  CRYPTO_PRIM2("crypto-mlkem768-keypair", crypto_mlkem768_keypair, 0, 0, 2, 2);
  CRYPTO_PRIM("crypto-mlkem768-encaps", crypto_mlkem768_encaps, 1, 1);
  CRYPTO_PRIM("crypto-mlkem768-decaps", crypto_mlkem768_decaps, 2, 2);
  CRYPTO_PRIM2("crypto-mldsa65-keypair", crypto_mldsa65_keypair, 0, 0, 2, 2);
  CRYPTO_PRIM("crypto-mldsa65-sign", crypto_mldsa65_sign, 2, 2);
  CRYPTO_PRIM("crypto-mldsa65-verify", crypto_mldsa65_verify, 3, 3);
  CRYPTO_PRIM("crypto-blake3-init!", crypto_blake3_init_bang, 3, 3);
}

/* Digest dispatch for the rktcrypto subsystem.

   Presents one algorithm-id-indexed API over the per-family cores.
   The incremental context lives in a Racket byte string; to stay
   correct under a moving garbage collector and without alignment
   assumptions on byte-string data, each call copies the context into
   an aligned local union, operates, and copies it back. */

#include "rktcrypto_digest.h"
#include <string.h>

union digest_ctx {
  rktcrypto_sha256_ctx_t sha256;
  rktcrypto_sha512_ctx_t sha512;
  rktcrypto_keccak_ctx_t keccak;
  rktcrypto_blake2b_ctx_t blake2b;
  rktcrypto_blake3_ctx_t blake3;
  rktcrypto_sha1_ctx_t sha1;
  rktcrypto_md5_ctx_t md5;
  rktcrypto_md4_ctx_t md4;
  rktcrypto_rmd160_ctx_t rmd160;
  rktcrypto_sm3_ctx_t sm3;
  rktcrypto_whirlpool_ctx_t whirlpool;
};

/* callers hold a context in an array of RKTCRYPTO_DIGEST_CTX_MAXSIZE bytes */
typedef char rktcrypto_digest_ctx_fits[(sizeof(union digest_ctx) <= RKTCRYPTO_DIGEST_CTX_MAXSIZE) ? 1 : -1];

/* Family selector plus fixed parameters for each algorithm id. */
enum family { F_SHA256, F_SHA512, F_KECCAK, F_BLAKE2B, F_BLAKE3, F_SHA1, F_MD5,
              F_MD4, F_RMD160, F_SM3, F_WHIRLPOOL, F_NONE };

struct alg_info {
  enum family family;
  intptr_t digest_size;   /* 0 for XOF */
  intptr_t block_size;
  int is_xof;
};

static struct alg_info info_for(int alg)
{
  struct alg_info a;
  a.family = F_NONE; a.digest_size = -1; a.block_size = -1; a.is_xof = 0;
  switch (alg) {
    case RKTCRYPTO_SHA224:     a.family = F_SHA256;  a.digest_size = 28; a.block_size = 64;  break;
    case RKTCRYPTO_SHA256:     a.family = F_SHA256;  a.digest_size = 32; a.block_size = 64;  break;
    case RKTCRYPTO_SHA384:     a.family = F_SHA512;  a.digest_size = 48; a.block_size = 128; break;
    case RKTCRYPTO_SHA512:     a.family = F_SHA512;  a.digest_size = 64; a.block_size = 128; break;
    case RKTCRYPTO_SHA512_256: a.family = F_SHA512;  a.digest_size = 32; a.block_size = 128; break;
    case RKTCRYPTO_SHA3_224:   a.family = F_KECCAK;  a.digest_size = 28; a.block_size = 144; break;
    case RKTCRYPTO_SHA3_256:   a.family = F_KECCAK;  a.digest_size = 32; a.block_size = 136; break;
    case RKTCRYPTO_SHA3_384:   a.family = F_KECCAK;  a.digest_size = 48; a.block_size = 104; break;
    case RKTCRYPTO_SHA3_512:   a.family = F_KECCAK;  a.digest_size = 64; a.block_size = 72;  break;
    case RKTCRYPTO_SHAKE128:   a.family = F_KECCAK;  a.digest_size = 0;  a.block_size = 168; a.is_xof = 1; break;
    case RKTCRYPTO_SHAKE256:   a.family = F_KECCAK;  a.digest_size = 0;  a.block_size = 136; a.is_xof = 1; break;
    case RKTCRYPTO_BLAKE2B:    a.family = F_BLAKE2B; a.digest_size = 64; a.block_size = 128; break;
    /* BLAKE3 has a 32-byte default output but is also an XOF. */
    case RKTCRYPTO_BLAKE3:     a.family = F_BLAKE3;  a.digest_size = 32; a.block_size = 64; a.is_xof = 1; break;
    case RKTCRYPTO_SHA1:       a.family = F_SHA1;    a.digest_size = 20; a.block_size = 64;  break;
    case RKTCRYPTO_MD5:        a.family = F_MD5;     a.digest_size = 16; a.block_size = 64;  break;
    case RKTCRYPTO_MD4:        a.family = F_MD4;     a.digest_size = 16; a.block_size = 64;  break;
    case RKTCRYPTO_RIPEMD160:  a.family = F_RMD160;  a.digest_size = 20; a.block_size = 64;  break;
    case RKTCRYPTO_SM3:        a.family = F_SM3;     a.digest_size = 32; a.block_size = 64;  break;
    case RKTCRYPTO_WHIRLPOOL:  a.family = F_WHIRLPOOL; a.digest_size = 64; a.block_size = 64; break;
    default: break;
  }
  return a;
}

/* The context is a byte string that the caller holds between calls, so its content is
   not trusted: the cores index their buffers by the position fields. This checks, for
   the family of `a`, every field that a core uses as an index or a length. `absorbing`
   is 1 for an update. */
static int popcount64(uint64_t v) { int n = 0; while (v) { v &= v - 1; n++; } return n; }
static int ctx_valid(const struct alg_info *a, const union digest_ctx *u, int absorbing)
{
  switch (a->family) {
    case F_SHA256:    return u->sha256.buf_len >= 0 && u->sha256.buf_len < 64;
    case F_SHA1:      return u->sha1.buf_len >= 0 && u->sha1.buf_len < 64;
    case F_MD5:       return u->md5.buf_len >= 0 && u->md5.buf_len < 64;
    case F_MD4:       return u->md4.buf_len >= 0 && u->md4.buf_len < 64;
    case F_RMD160:    return u->rmd160.buf_len >= 0 && u->rmd160.buf_len < 64;
    case F_SM3:       return u->sm3.buf_len >= 0 && u->sm3.buf_len < 64;
    case F_WHIRLPOOL: return u->whirlpool.buf_len >= 0 && u->whirlpool.buf_len < 64;
    case F_SHA512:    return u->sha512.buf_len >= 0 && u->sha512.buf_len < 128;
    case F_KECCAK:
      /* after a squeeze that ends on a block boundary, pos equals rate */
      return u->keccak.rate == a->block_size && u->keccak.pos >= 0
             && (absorbing ? u->keccak.pos < u->keccak.rate : u->keccak.pos <= u->keccak.rate);
    case F_BLAKE2B:
      return u->blake2b.buf_len >= 0 && u->blake2b.buf_len <= 128
             && u->blake2b.outlen >= 1 && u->blake2b.outlen <= 64;
    case F_BLAKE3:
      /* a chunk holds at most 1024 bytes; the stack has one entry for each set bit of
         the count of finished chunks. The count is below 2^54 (an input of 2^64 bytes),
         and it must be checked as well as its number of set bits: the stack has
         RKTCRYPTO_BLAKE3_MAX_DEPTH + 1 entries, and a count such as 0xFFFFFFFFFFFFFC00
         has 54 set bits now and 56 three chunks later. One update adds fewer than 2^53
         chunks, so the count stays below 2^55 and the stack within its 55 entries.
         The mode flag is no index; the check rejects a damaged context and keeps
         DERIVE_KEY_CONTEXT, which only rktcrypto_blake3_context_key uses, out. */
      return (u->blake3.flags == 0
              || u->blake3.flags == RKTCRYPTO_BLAKE3_KEYED_HASH
              || u->blake3.flags == RKTCRYPTO_BLAKE3_DERIVE_KEY_MATERIAL)
             && u->blake3.block_len <= 64
             && (intptr_t)u->blake3.blocks_compressed * 64 + u->blake3.block_len <= 1024
             && (u->blake3.chunk_counter >> RKTCRYPTO_BLAKE3_MAX_DEPTH) == 0
             && u->blake3.cv_stack_len <= RKTCRYPTO_BLAKE3_MAX_DEPTH
             && u->blake3.cv_stack_len == popcount64(u->blake3.chunk_counter);
    default: return 0;
  }
}

/* In the keyed and derive-key modes of BLAKE3 the local copy of a context holds the
   key words, or buffered key material and state derived from it, so it is cleared on
   the way out. The stack below is scrubbed as well. */
/* Overwrites the part of the stack that the core functions just used. The message
   words and the state of the compression function are not cleared there, and the
   compiler also saves registers that hold such words into frames of its own
   choosing. This function is called where the core function was called, so its frame
   covers the same addresses. The size is an estimate, not a bound that the language
   gives: on arm64 macOS the words found without the scrub were 600 to 830 bytes
   below the caller's frame. It is called through a volatile pointer so that it is
   not inlined into its caller's frame. */
#define BLAKE3_STACK_SCRUB_SIZE 2048

static void scrub_stack(void)
{
  unsigned char dead[BLAKE3_STACK_SCRUB_SIZE];
  rktcrypto_secure_clear(dead, 0, (intptr_t)sizeof(dead));
}

static void (*volatile scrub_stack_ptr)(void) = scrub_stack;

static void clear_keyed(const struct alg_info *a, union digest_ctx *u)
{
  if (a->family == F_BLAKE3 && u->blake3.flags != 0) {
    rktcrypto_secure_clear((unsigned char *)u, 0, (intptr_t)sizeof(*u));
    scrub_stack_ptr();
  }
}

intptr_t rktcrypto_digest_ctx_size(int alg)
{
  return (info_for(alg).family == F_NONE) ? 0 : (intptr_t)sizeof(union digest_ctx);
}

intptr_t rktcrypto_digest_size(int alg)      { return info_for(alg).digest_size; }
intptr_t rktcrypto_digest_block_size(int alg){ return info_for(alg).block_size; }
int rktcrypto_digest_is_xof(int alg)         { return info_for(alg).is_xof; }

static const uint32_t *sha256_iv_for(int alg)
{
  return (alg == RKTCRYPTO_SHA224) ? rktcrypto_sha224_iv : rktcrypto_sha256_iv;
}

static const uint64_t *sha512_iv_for(int alg)
{
  switch (alg) {
    case RKTCRYPTO_SHA384:     return rktcrypto_sha384_iv;
    case RKTCRYPTO_SHA512_256: return rktcrypto_sha512_256_iv;
    default:                   return rktcrypto_sha512_iv;
  }
}

int rktcrypto_digest_init(int alg, unsigned char *ctx, intptr_t ctx_len, intptr_t outlen)
{
  union digest_ctx u;
  struct alg_info a = info_for(alg);

  if (a.family == F_NONE) return 0;
  if (ctx_len < (intptr_t)sizeof(union digest_ctx)) return 0;

  memset(&u, 0, sizeof(u));
  switch (a.family) {
    case F_SHA256:
      rktcrypto_sha256_core_init(&u.sha256, sha256_iv_for(alg));
      break;
    case F_SHA512:
      rktcrypto_sha512_core_init(&u.sha512, sha512_iv_for(alg));
      break;
    case F_KECCAK:
      rktcrypto_keccak_core_init(&u.keccak, a.block_size, a.is_xof ? 0x1f : 0x06);
      break;
    case F_BLAKE2B:
      /* M1 exposes the fixed 512-bit output; keyed and variable-length
         BLAKE2b are available in the core for a later revision. */
      (void)outlen;
      rktcrypto_blake2b_core_init(&u.blake2b, 64, 0, 0);
      break;
    case F_BLAKE3:
      rktcrypto_blake3_core_init(&u.blake3);
      break;
    case F_SHA1:
      rktcrypto_sha1_core_init(&u.sha1);
      break;
    case F_MD5:
      rktcrypto_md5_core_init(&u.md5);
      break;
    case F_MD4:
      rktcrypto_md4_core_init(&u.md4);
      break;
    case F_RMD160:
      rktcrypto_rmd160_core_init(&u.rmd160);
      break;
    case F_SM3:
      rktcrypto_sm3_core_init(&u.sm3);
      break;
    case F_WHIRLPOOL:
      rktcrypto_whirlpool_core_init(&u.whirlpool);
      break;
    default: return 0;
  }
  memcpy(ctx, &u, sizeof(u));
  return 1;
}

int rktcrypto_digest_update(int alg, unsigned char *ctx, intptr_t ctx_len,
                            const unsigned char *data, intptr_t start, intptr_t end)
{
  union digest_ctx u;
  struct alg_info a = info_for(alg);
  intptr_t len = end - start;
  int r = 0;

  if (a.family == F_NONE) return 0;
  if (ctx_len < (intptr_t)sizeof(union digest_ctx)) return 0;
  if (len < 0) return 0;
  memcpy(&u, ctx, sizeof(u));
  if (!ctx_valid(&a, &u, 1)) goto done;
  if (len == 0) { r = 1; goto done; }
  switch (a.family) {
    case F_SHA256:  rktcrypto_sha256_core_update(&u.sha256, data + start, len); break;
    case F_SHA512:  rktcrypto_sha512_core_update(&u.sha512, data + start, len); break;
    case F_KECCAK:  rktcrypto_keccak_core_update(&u.keccak, data + start, len); break;
    case F_BLAKE2B: rktcrypto_blake2b_core_update(&u.blake2b, data + start, len); break;
    case F_BLAKE3:  rktcrypto_blake3_core_update(&u.blake3, data + start, len); break;
    case F_SHA1:    rktcrypto_sha1_core_update(&u.sha1, data + start, len); break;
    case F_MD5:     rktcrypto_md5_core_update(&u.md5, data + start, len); break;
    case F_MD4:     rktcrypto_md4_core_update(&u.md4, data + start, len); break;
    case F_RMD160:  rktcrypto_rmd160_core_update(&u.rmd160, data + start, len); break;
    case F_SM3:     rktcrypto_sm3_core_update(&u.sm3, data + start, len); break;
    case F_WHIRLPOOL: rktcrypto_whirlpool_core_update(&u.whirlpool, data + start, len); break;
    default: goto done;
  }
  memcpy(ctx, &u, sizeof(u));
  r = 1;
 done:
  clear_keyed(&a, &u);
  return r;
}

int rktcrypto_digest_final(int alg, unsigned char *ctx, intptr_t ctx_len,
                           unsigned char *out, intptr_t out_start, intptr_t out_len)
{
  union digest_ctx u;
  struct alg_info a = info_for(alg);
  int r = 0;

  if (a.family == F_NONE) return 0;
  if (ctx_len < (intptr_t)sizeof(union digest_ctx)) return 0;
  if (out_len < 0) return 0;
  if (!a.is_xof && out_len != a.digest_size) return 0;
  memcpy(&u, ctx, sizeof(u));
  if (!ctx_valid(&a, &u, 0)) goto done;
  if (a.is_xof && out_len == 0) { r = 1; goto done; }
  switch (a.family) {
    case F_SHA256:  rktcrypto_sha256_core_final(&u.sha256, out + out_start, out_len); break;
    case F_SHA512:  rktcrypto_sha512_core_final(&u.sha512, out + out_start, out_len); break;
    case F_KECCAK:  rktcrypto_keccak_core_final(&u.keccak, out + out_start, out_len); break;
    case F_BLAKE2B: rktcrypto_blake2b_core_final(&u.blake2b, out + out_start, out_len); break;
    case F_BLAKE3:  rktcrypto_blake3_core_final(&u.blake3, out + out_start, out_len); break;
    case F_SHA1:    rktcrypto_sha1_core_final(&u.sha1, out + out_start, out_len); break;
    case F_MD5:     rktcrypto_md5_core_final(&u.md5, out + out_start, out_len); break;
    case F_MD4:     rktcrypto_md4_core_final(&u.md4, out + out_start, out_len); break;
    case F_RMD160:  rktcrypto_rmd160_core_final(&u.rmd160, out + out_start, out_len); break;
    case F_SM3:     rktcrypto_sm3_core_final(&u.sm3, out + out_start, out_len); break;
    case F_WHIRLPOOL: rktcrypto_whirlpool_core_final(&u.whirlpool, out + out_start, out_len); break;
    default: goto done;
  }
  memcpy(ctx, &u, sizeof(u));
  r = 1;
 done:
  clear_keyed(&a, &u);
  return r;
}

int rktcrypto_blake3_init(unsigned char *ctx, intptr_t ctx_len, int mode,
                          const unsigned char *param, intptr_t start, intptr_t end)
{
  union digest_ctx u;
  uint32_t kw[8];
  intptr_t len = end - start;
  uint32_t flags;
  int i;

  if (ctx_len < (intptr_t)sizeof(union digest_ctx)) return 0;
  if (len < 0) return 0;

  if (mode == RKTCRYPTO_BLAKE3_MODE_KEYED) {
    const unsigned char *k = param + start;
    if (len != 32) return 0;
    for (i = 0; i < 8; i++)
      kw[i] = ((uint32_t)k[4*i]) | ((uint32_t)k[4*i+1] << 8)
            | ((uint32_t)k[4*i+2] << 16) | ((uint32_t)k[4*i+3] << 24);
    flags = RKTCRYPTO_BLAKE3_KEYED_HASH;
  } else if (mode == RKTCRYPTO_BLAKE3_MODE_DERIVE_KEY) {
    rktcrypto_blake3_context_key(param + start, len, kw);
    flags = RKTCRYPTO_BLAKE3_DERIVE_KEY_MATERIAL;
  } else
    return 0;

  memset(&u, 0, sizeof(u));
  rktcrypto_blake3_core_init_mode(&u.blake3, kw, flags);
  memcpy(ctx, &u, sizeof(u));
  rktcrypto_secure_clear((unsigned char *)&u, 0, (intptr_t)sizeof(u));
  rktcrypto_secure_clear((unsigned char *)kw, 0, (intptr_t)sizeof(kw));
  scrub_stack_ptr();
  return 1;
}

int rktcrypto_digest_oneshot(int alg,
                             const unsigned char *data, intptr_t start, intptr_t end,
                             unsigned char *out, intptr_t out_start, intptr_t out_len)
{
  unsigned char ctx[sizeof(union digest_ctx)];
  intptr_t clen = (intptr_t)sizeof(ctx);
  intptr_t outlen_hint = (info_for(alg).is_xof) ? out_len : 0;

  if (!rktcrypto_digest_init(alg, ctx, clen, outlen_hint)) return 0;
  if (!rktcrypto_digest_update(alg, ctx, clen, data, start, end)) return 0;
  return rktcrypto_digest_final(alg, ctx, clen, out, out_start, out_len);
}

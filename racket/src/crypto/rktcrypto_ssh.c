/* The cryptography that only SSH uses: chacha20-poly1305@openssh.com, the
   packet cipher of OpenSSH (PROTOCOL.chacha20poly1305), and bcrypt_pbkdf,
   the key derivation of encrypted OpenSSH private keys (at the end).

   The packet cipher differs from the RFC 8439 AEAD: the key is two ChaCha20 keys (the
   first 32 bytes encrypt the packet body, the last 32 the packet length);
   the nonce is the 64-bit packet sequence number; the length field is
   encrypted separately, so that it can be read before the rest of the
   packet arrives; and the Poly1305 tag covers exactly the encrypted length
   and the encrypted body, with no padding and no length block. Because the
   MAC input starts with 4 bytes, the body is never aligned to the MAC's
   blocks and the fused ChaCha20-Poly1305 kernels do not apply. */

#include "rktcrypto.h"
#include "rktcrypto_cipher.h"
#include <string.h>

/* The 64-bit nonce of the original ChaCha20 is the last 8 bytes of the
   RFC 8439 nonce; the 4 bytes before it are the high half of the original
   64-bit block counter, which stays 0. SSH sequence numbers are 32 bits. */
static void ssh_nonce(unsigned char nonce[12], uint32_t seq)
{
  memset(nonce, 0, 8);
  nonce[8] = (unsigned char)(seq >> 24);
  nonce[9] = (unsigned char)(seq >> 16);
  nonce[10] = (unsigned char)(seq >> 8);
  nonce[11] = (unsigned char)seq;
}

static void ssh_tag(const unsigned char *key, const unsigned char nonce[12],
                    const unsigned char *msg, intptr_t len, unsigned char tag[16])
{
  unsigned char block[64];
  rktcrypto_poly1305_ctx_t poly;
  rktcrypto_chacha20_block(key, nonce, 0, block);
  rktcrypto_poly1305_init(&poly, block);
  rktcrypto_poly1305_update(&poly, msg, len);
  rktcrypto_poly1305_final(&poly, tag);
  rktcrypto_secure_clear(block, 0, (intptr_t)sizeof block);
  rktcrypto_secure_clear((unsigned char *)&poly, 0, (intptr_t)sizeof poly);
}

void rktcrypto_ssh_chachapoly_length(const unsigned char *key, uint32_t seq,
                                     const unsigned char *in, intptr_t in_start,
                                     unsigned char *out)
{
  unsigned char nonce[12];
  ssh_nonce(nonce, seq);
  rktcrypto_chacha20_xor(key + 32, nonce, 0, in + in_start, out, 4);
}

int rktcrypto_ssh_chachapoly_seal(const unsigned char *key, uint32_t seq,
                                  const unsigned char *in, intptr_t in_start, intptr_t in_end,
                                  unsigned char *out, intptr_t out_start)
{
  unsigned char nonce[12];
  intptr_t len = in_end - in_start;
  if (in_start < 0 || out_start < 0 || len < 4) return 0;
  in += in_start;
  out += out_start;
  ssh_nonce(nonce, seq);
  rktcrypto_chacha20_xor(key + 32, nonce, 0, in, out, 4);
  rktcrypto_chacha20_xor(key, nonce, 1, in + 4, out + 4, len - 4);
  ssh_tag(key, nonce, out, len, out + len);
  return 1;
}

int rktcrypto_ssh_chachapoly_open(const unsigned char *key, uint32_t seq,
                                  const unsigned char *in, intptr_t in_start, intptr_t in_end,
                                  unsigned char *out, intptr_t out_start)
{
  unsigned char nonce[12], tag[16];
  intptr_t len = in_end - in_start - 16;
  if (in_start < 0 || out_start < 0 || len < 4) return 0;
  in += in_start;
  ssh_nonce(nonce, seq);
  ssh_tag(key, nonce, in, len, tag);
  if (!rktcrypto_ct_bytes_equal(tag, 0, in, len, 16)) return 0;
  rktcrypto_chacha20_xor(key, nonce, 1, in + 4, out + out_start, len - 4);
  return 1;
}

/* ---- bcrypt_pbkdf (OpenBSD) ---- */

int rktcrypto_bcrypt_pbkdf(const unsigned char *pass, intptr_t passlen,
                           const unsigned char *salt, intptr_t saltlen, int rounds,
                           unsigned char *out, intptr_t outlen)
{
  enum { MAX_SALT = 1024, MAX_OUT = 1024 };
  unsigned char hpass[64], hsalt[64], t[32], acc[32], sbuf[MAX_SALT + 4];
  uint32_t work[RKTCRYPTO_BCRYPT_WORK];
  intptr_t stride, count, i;
  int r, k, ok = 0;

  if (passlen <= 0 || saltlen <= 0 || saltlen > MAX_SALT
      || outlen <= 0 || outlen > MAX_OUT || rounds < 1)
    return 0;
  stride = (outlen + 31) / 32;   /* the number of 32-byte hash outputs */
  memcpy(sbuf, salt, (size_t)saltlen);
  if (!rktcrypto_digest_oneshot(RKTCRYPTO_SHA512, pass, 0, passlen, hpass, 0, 64)) goto done;
  /* the bytes of hash output number `count` go to count-1, count-1+stride, ... */
  for (count = 1; count <= stride; count++) {
    sbuf[saltlen] = sbuf[saltlen + 1] = sbuf[saltlen + 2] = 0;
    sbuf[saltlen + 3] = (unsigned char)count;
    if (!rktcrypto_digest_oneshot(RKTCRYPTO_SHA512, sbuf, 0, saltlen + 4, hsalt, 0, 64)) goto done;
    rktcrypto_bcrypt_hash(work, hpass, hsalt, t);
    memcpy(acc, t, 32);
    for (r = 1; r < rounds; r++) {
      if (!rktcrypto_digest_oneshot(RKTCRYPTO_SHA512, t, 0, 32, hsalt, 0, 64)) goto done;
      rktcrypto_bcrypt_hash(work, hpass, hsalt, t);
      for (k = 0; k < 32; k++) acc[k] ^= t[k];
    }
    for (i = 0; i < 32; i++) {
      intptr_t dest = i * stride + (count - 1);
      if (dest < outlen) out[dest] = acc[i];
    }
  }
  ok = 1;
 done:
  rktcrypto_secure_clear(hpass, 0, (intptr_t)sizeof hpass);
  rktcrypto_secure_clear(hsalt, 0, (intptr_t)sizeof hsalt);
  rktcrypto_secure_clear(t, 0, (intptr_t)sizeof t);
  rktcrypto_secure_clear(acc, 0, (intptr_t)sizeof acc);
  rktcrypto_secure_clear((unsigned char *)work, 0, (intptr_t)sizeof work);
  return ok;
}

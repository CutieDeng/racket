#include "rkttls_x509.h"
#include "rktcrypto.h"
#include "rkttls_alloc.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <arpa/inet.h>
#include <strings.h>

// ---------------------------------------------------------------- DER
int der_tlv(der_t *d, int *tag, const uint8_t **cp, const uint8_t **ce) {
    const uint8_t *p = d->p; size_t len; int first;
    if (d->end - p < 2) return 0;
    *tag = *p++; first = *p++;
    if (first < 0x80) len = (size_t)first;
    else { int nb = first & 0x7f; len = 0; if (nb < 1 || nb > 4 || d->end - p < nb) return 0; while (nb--) len = (len << 8) | *p++; }
    if ((size_t)(d->end - p) < len) return 0;
    *cp = p; *ce = p + len; d->p = p + len; return 1;
}
int der_into(der_t *d, int wanttag, der_t *sub) {
    int tag; const uint8_t *cp, *ce; if (!der_tlv(d, &tag, &cp, &ce)) return 0;
    if (wanttag >= 0 && tag != wanttag) return 0;
    sub->p = cp; sub->end = ce; return 1;
}
int der_skip(der_t *d) { int tag; const uint8_t *cp, *ce; return der_tlv(d, &tag, &cp, &ce); }
int der_peek(const der_t *d) { return d->p < d->end ? *d->p : -1; }
static void trim_int(const uint8_t **p, size_t *len) { while (*len > 1 && (*p)[0] == 0) { (*p)++; (*len)--; } }

// ---------------------------------------------------------------- OIDs
#define OID(name, ...) static const uint8_t name[] = { __VA_ARGS__ }
OID(OID_EC_PUBKEY,   0x2a,0x86,0x48,0xce,0x3d,0x02,0x01);
OID(OID_P256,        0x2a,0x86,0x48,0xce,0x3d,0x03,0x01,0x07);
OID(OID_P384,        0x2b,0x81,0x04,0x00,0x22);
OID(OID_P521,        0x2b,0x81,0x04,0x00,0x23);
OID(OID_RSA,         0x2a,0x86,0x48,0x86,0xf7,0x0d,0x01,0x01,0x01);
OID(OID_RSA_SHA256,  0x2a,0x86,0x48,0x86,0xf7,0x0d,0x01,0x01,0x0b);
OID(OID_RSA_SHA384,  0x2a,0x86,0x48,0x86,0xf7,0x0d,0x01,0x01,0x0c);
OID(OID_RSA_SHA512,  0x2a,0x86,0x48,0x86,0xf7,0x0d,0x01,0x01,0x0d);
OID(OID_RSA_PSS,     0x2a,0x86,0x48,0x86,0xf7,0x0d,0x01,0x01,0x0a);
OID(OID_ECDSA_SHA256,0x2a,0x86,0x48,0xce,0x3d,0x04,0x03,0x02);
OID(OID_ECDSA_SHA384,0x2a,0x86,0x48,0xce,0x3d,0x04,0x03,0x03);
OID(OID_ECDSA_SHA512,0x2a,0x86,0x48,0xce,0x3d,0x04,0x03,0x04);
OID(OID_SAN,         0x55,0x1d,0x11);
OID(OID_BASIC_CONSTRAINTS, 0x55,0x1d,0x13);
OID(OID_KEY_USAGE,   0x55,0x1d,0x0f);
OID(OID_EXT_KEY_USAGE, 0x55,0x1d,0x25);
OID(OID_NAME_CONSTRAINTS, 0x55,0x1d,0x1e);
OID(OID_SKI,         0x55,0x1d,0x0e);
OID(OID_AKI,         0x55,0x1d,0x23);
OID(OID_CERT_POLICIES, 0x55,0x1d,0x20);
OID(OID_CRL_DP,      0x55,0x1d,0x1f);
OID(OID_AIA,         0x2b,0x06,0x01,0x05,0x05,0x07,0x01,0x01);
OID(OID_EKU_SERVER,  0x2b,0x06,0x01,0x05,0x05,0x07,0x03,0x01);
OID(OID_EKU_ANY,     0x55,0x1d,0x25,0x00);
OID(OID_SHA256,      0x60,0x86,0x48,0x01,0x65,0x03,0x04,0x02,0x01);
OID(OID_SHA384,      0x60,0x86,0x48,0x01,0x65,0x03,0x04,0x02,0x02);
OID(OID_SHA512,      0x60,0x86,0x48,0x01,0x65,0x03,0x04,0x02,0x03);
#define OIDEQ(p, n, o) ((n) == sizeof(o) && memcmp((p), (o), sizeof(o)) == 0)

int sig_alg_hash(int s) {
    switch (s) {
    case SIG_ECDSA_SHA256: case SIG_RSA_PKCS1_SHA256: case SIG_RSA_PSS_SHA256: return RKTCRYPTO_SHA256;
    case SIG_ECDSA_SHA384: case SIG_RSA_PKCS1_SHA384: case SIG_RSA_PSS_SHA384: return RKTCRYPTO_SHA384;
    case SIG_ECDSA_SHA512: case SIG_RSA_PKCS1_SHA512: case SIG_RSA_PSS_SHA512: return RKTCRYPTO_SHA512;
    default: return 0;
    }
}
// AlgorithmIdentifier for a signature: SEQUENCE { OID, params }
static int parse_sig_alg(der_t *seq) {
    int tag; const uint8_t *cp, *ce;
    if (!der_tlv(seq, &tag, &cp, &ce) || tag != 0x06) return SIG_NONE;
    size_t n = (size_t)(ce - cp);
    if (OIDEQ(cp, n, OID_ECDSA_SHA256)) return SIG_ECDSA_SHA256;
    if (OIDEQ(cp, n, OID_ECDSA_SHA384)) return SIG_ECDSA_SHA384;
    if (OIDEQ(cp, n, OID_ECDSA_SHA512)) return SIG_ECDSA_SHA512;
    if (OIDEQ(cp, n, OID_RSA_SHA256)) return SIG_RSA_PKCS1_SHA256;
    if (OIDEQ(cp, n, OID_RSA_SHA384)) return SIG_RSA_PKCS1_SHA384;
    if (OIDEQ(cp, n, OID_RSA_SHA512)) return SIG_RSA_PKCS1_SHA512;
    if (OIDEQ(cp, n, OID_RSA_PSS)) {
        // RSASSA-PSS-params ::= SEQUENCE { [0] hashAlgorithm, [1] mgf, [2] saltLength, [3] trailer }
        der_t params, h, hoid; int alg = SIG_RSA_PSS_SHA256;   // default sha1 is not accepted by TLS 1.3; assume sha256 if absent
        if (der_into(seq, 0x30, &params) && der_into(&params, 0xA0, &h) && der_into(&h, 0x30, &hoid)) {
            int t2; const uint8_t *hp, *he;
            if (der_tlv(&hoid, &t2, &hp, &he) && t2 == 0x06) {
                size_t hn = (size_t)(he - hp);
                if (OIDEQ(hp, hn, OID_SHA384)) alg = SIG_RSA_PSS_SHA384; else if (OIDEQ(hp, hn, OID_SHA512)) alg = SIG_RSA_PSS_SHA512;
                else if (!OIDEQ(hp, hn, OID_SHA256)) return SIG_NONE;
            }
        }
        return alg;
    }
    return SIG_NONE;
}
// ---------------------------------------------------------------- time
static int64_t days_from_civil(int y, int m, int d) {
    y -= m <= 2; int64_t era = (y >= 0 ? y : y - 399) / 400; int64_t yoe = y - era * 400;
    int64_t doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1; int64_t doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + doe - 719468;
}
static int64_t parse_time(int tag, const uint8_t *p, size_t n) {
    int y, m, d, hh, mm, ss = 0; size_t i = 0;
    #define D2(v) do { if (i + 2 > n) return -1; v = (p[i]-'0')*10 + (p[i+1]-'0'); i += 2; } while (0)
    if (tag == 0x17) { D2(y); y += y < 50 ? 2000 : 1900; } else if (tag == 0x18) { int y1; D2(y1); D2(y); y = y1 * 100 + y; } else return -1;
    D2(m); D2(d); D2(hh); D2(mm); if (i < n && p[i] != 'Z') D2(ss);
    return days_from_civil(y, m, d) * 86400 + hh * 3600 + mm * 60 + ss;
}
// ---------------------------------------------------------------- certificate
int x509_parse(x509_cert *c, const uint8_t *der, size_t len) {
    memset(c, 0, sizeof *c); c->der = der; c->der_len = len; c->path_len = -1;
    der_t top = { der, der + len }, cert, tbs, algid; int tag; const uint8_t *cp, *ce;
    if (!der_into(&top, 0x30, &cert)) return 0;
    c->tbs = cert.p;
    if (!der_tlv(&cert, &tag, &cp, &ce) || tag != 0x30) return 0;
    c->tbs_len = (size_t)(ce - c->tbs); tbs.p = cp; tbs.end = ce;
    if (!der_into(&cert, 0x30, &algid)) return 0;
    c->sig_alg = parse_sig_alg(&algid);
    if (!der_tlv(&cert, &tag, &cp, &ce) || tag != 0x03 || ce - cp < 2) return 0;
    c->sig = cp + 1; c->sig_len = (size_t)(ce - cp) - 1;
    // TBSCertificate
    c->version = 1;                                                     // version [0] EXPLICIT INTEGER, default v1
    if (der_peek(&tbs) == 0xA0) { der_t v; int vt; const uint8_t *vp, *ve;
        if (!der_into(&tbs, 0xA0, &v) || !der_tlv(&v, &vt, &vp, &ve) || vt != 0x02 || ve - vp != 1 || vp[0] > 2) return 0;
        c->version = vp[0] + 1; }
    if (!der_skip(&tbs)) return 0;                                      // serial
    if (!der_skip(&tbs)) return 0;                                      // signature algid
    c->issuer = tbs.p; if (!der_tlv(&tbs, &tag, &cp, &ce) || tag != 0x30) return 0; c->issuer_len = (size_t)(ce - c->issuer);
    { der_t v; if (!der_into(&tbs, 0x30, &v)) return 0;                 // validity
      if (!der_tlv(&v, &tag, &cp, &ce)) return 0;
      c->not_before = parse_time(tag, cp, (size_t)(ce - cp));
      if (!der_tlv(&v, &tag, &cp, &ce)) return 0;
      c->not_after = parse_time(tag, cp, (size_t)(ce - cp)); }
    c->subject = tbs.p; if (!der_tlv(&tbs, &tag, &cp, &ce) || tag != 0x30) return 0; c->subject_len = (size_t)(ce - c->subject);
    { der_t spki, alg; if (!der_into(&tbs, 0x30, &spki) || !der_into(&spki, 0x30, &alg)) return 0;
      if (!der_tlv(&alg, &tag, &cp, &ce) || tag != 0x06) return 0;
      size_t n = (size_t)(ce - cp);
      if (OIDEQ(cp, n, OID_EC_PUBKEY)) {
          if (!der_tlv(&alg, &tag, &cp, &ce) || tag != 0x06) return 0;
          n = (size_t)(ce - cp);
          if (OIDEQ(cp, n, OID_P256)) c->key_type = KEY_EC_P256; else if (OIDEQ(cp, n, OID_P384)) c->key_type = KEY_EC_P384;
          else if (OIDEQ(cp, n, OID_P521)) c->key_type = KEY_EC_P521; else return 0;
          if (!der_tlv(&spki, &tag, &cp, &ce) || tag != 0x03 || ce - cp < 2) return 0;
          c->pub = cp + 1; c->pub_len = (size_t)(ce - cp) - 1;
          size_t want = c->key_type == KEY_EC_P256 ? 65 : c->key_type == KEY_EC_P384 ? 97 : 133;
          if (c->pub_len != want || c->pub[0] != 4) return 0;
      } else if (OIDEQ(cp, n, OID_RSA)) {
          c->key_type = KEY_RSA;
          if (!der_tlv(&spki, &tag, &cp, &ce) || tag != 0x03 || ce - cp < 2) return 0;
          der_t bits = { cp + 1, ce }, rk;
          if (!der_into(&bits, 0x30, &rk)) return 0;
          if (!der_tlv(&rk, &tag, &cp, &ce) || tag != 0x02) return 0;
          c->rsa_n = cp; c->rsa_n_len = (size_t)(ce - cp); trim_int(&c->rsa_n, &c->rsa_n_len);
          if (!der_tlv(&rk, &tag, &cp, &ce) || tag != 0x02) return 0;
          c->rsa_e = cp; c->rsa_e_len = (size_t)(ce - cp); trim_int(&c->rsa_e, &c->rsa_e_len);
      } else return 0;
    }
    // optional issuerUniqueID [1], subjectUniqueID [2], extensions [3]
    while (tbs.p < tbs.end) {
        int t = der_peek(&tbs);
        if (t == 0xA3) {
            der_t exts_wrap, exts; if (!der_into(&tbs, 0xA3, &exts_wrap) || !der_into(&exts_wrap, 0x30, &exts)) return 0;
            while (exts.p < exts.end) {
                der_t ext; if (!der_into(&exts, 0x30, &ext)) return 0;
                if (!der_tlv(&ext, &tag, &cp, &ce) || tag != 0x06) return 0;
                const uint8_t *oid = cp; size_t on = (size_t)(ce - cp);
                int critical = 0;
                if (der_peek(&ext) == 0x01) { int t2; const uint8_t *bp, *be; if (!der_tlv(&ext, &t2, &bp, &be)) return 0; critical = be > bp && bp[0] != 0; }
                if (!der_tlv(&ext, &tag, &cp, &ce) || tag != 0x04) return 0;
                der_t val = { cp, ce };
                if (OIDEQ(oid, on, OID_SAN)) { der_t names; if (!der_into(&val, 0x30, &names)) return 0; c->san = names.p; c->san_len = (size_t)(names.end - names.p); }
                else if (OIDEQ(oid, on, OID_BASIC_CONSTRAINTS)) {
                    der_t bc; int t2; const uint8_t *bp, *be;
                    if (der_into(&val, 0x30, &bc)) {
                        if (der_peek(&bc) == 0x01 && der_tlv(&bc, &t2, &bp, &be) && be > bp) c->is_ca = bp[0] != 0;
                        if (der_peek(&bc) == 0x02 && der_tlv(&bc, &t2, &bp, &be) && be > bp && be - bp <= 2 && !(bp[0] & 0x80))
                            c->path_len = be - bp == 1 ? bp[0] : bp[0] << 8 | bp[1];
                    }
                }
                else if (OIDEQ(oid, on, OID_KEY_USAGE)) {   // BIT STRING: unused-bits byte, then bits most significant first
                    int t2; const uint8_t *bp, *be;
                    if (!der_tlv(&val, &t2, &bp, &be) || t2 != 0x03 || be - bp < 1) return 0;
                    c->has_ku = 1;
                    for (int b = 0; b < 16 && 1 + b / 8 < be - bp; b++) if (bp[1 + b / 8] >> (7 - b % 8) & 1) c->ku |= 1u << b;
                }
                else if (OIDEQ(oid, on, OID_EXT_KEY_USAGE)) {
                    der_t seq; if (!der_into(&val, 0x30, &seq)) return 0;
                    c->has_eku = 1;
                    while (seq.p < seq.end) {
                        int t2; const uint8_t *op, *oe; if (!der_tlv(&seq, &t2, &op, &oe) || t2 != 0x06) return 0;
                        size_t ol = (size_t)(oe - op);
                        if (OIDEQ(op, ol, OID_EKU_SERVER)) c->eku_server = 1; else if (OIDEQ(op, ol, OID_EKU_ANY)) c->eku_any = 1;
                    }
                }
                else if (OIDEQ(oid, on, OID_NAME_CONSTRAINTS)) { der_t nc; if (!der_into(&val, 0x30, &nc)) return 0; c->nc = nc.p; c->nc_len = (size_t)(nc.end - nc.p); }
                else if (critical && !OIDEQ(oid, on, OID_SKI) && !OIDEQ(oid, on, OID_AKI) && !OIDEQ(oid, on, OID_CERT_POLICIES)
                         && !OIDEQ(oid, on, OID_CRL_DP) && !OIDEQ(oid, on, OID_AIA))
                    c->unknown_critical = 1;   // RFC 5280 §4.2: an unrecognized critical extension makes the certificate unusable
            }
        } else if (!der_skip(&tbs)) return 0;
    }
    // An unsupported signature algorithm (e.g. sha1WithRSAEncryption) does not make the certificate
    // unusable: it matters only when this certificate's own signature is verified, and
    // x509_verify_signature rejects SIG_NONE. A trust anchor's self-signature is never checked, so
    // SHA-1 self-signed roots stay usable as anchors (31 of the 160 macOS system roots are).
    return 1;
}
int x509_name_eq(const x509_cert *a, const x509_cert *b) {
    return a->subject_len == b->issuer_len && memcmp(a->subject, b->issuer, a->subject_len) == 0;
}
int ecdsa_der_to_fixed(const uint8_t *der, size_t len, uint8_t *out, size_t coord) {
    der_t d = { der, der + len }, seq; int tag; const uint8_t *cp, *ce;
    if (!der_into(&d, 0x30, &seq)) return 0;
    memset(out, 0, 2 * coord);
    for (int i = 0; i < 2; i++) {
        if (!der_tlv(&seq, &tag, &cp, &ce) || tag != 0x02) return 0;
        size_t n = (size_t)(ce - cp); trim_int(&cp, &n);
        if (n > coord) return 0;
        memcpy(out + i * coord + (coord - n), cp, n);
    }
    return 1;
}
static size_t der_int(const uint8_t *v, size_t n, uint8_t *out) {
    while (n > 1 && v[0] == 0) { v++; n--; }
    int pad = (v[0] & 0x80) != 0; size_t len = n + pad;
    out[0] = 0x02; size_t h = 1;
    if (len < 128) out[h++] = (uint8_t)len; else { out[h++] = 0x81; out[h++] = (uint8_t)len; }
    if (pad) out[h++] = 0;
    memcpy(out + h, v, n); return h + n;
}
size_t ecdsa_fixed_to_der(const uint8_t *rs, size_t coord, uint8_t *out) {
    uint8_t body[2 * 70 + 8]; size_t bl = der_int(rs, coord, body); bl += der_int(rs + coord, coord, body + bl);
    size_t h = 0; out[h++] = 0x30; if (bl < 128) out[h++] = (uint8_t)bl; else { out[h++] = 0x81; out[h++] = (uint8_t)bl; }
    memcpy(out + h, body, bl); return h + bl;
}
int x509_verify_signature(const x509_cert *s, const x509_cert *iss) {
    int halg = sig_alg_hash(s->sig_alg); if (!halg) return 0;
    switch (s->sig_alg) {
    case SIG_ECDSA_SHA256: case SIG_ECDSA_SHA384: case SIG_ECDSA_SHA512: {
        uint8_t h[64]; intptr_t hl = rktcrypto_digest_size(halg);
        rktcrypto_digest_oneshot(halg, s->tbs, 0, (intptr_t)s->tbs_len, h, 0, hl);
        uint8_t fixed[132];
        if (iss->key_type == KEY_EC_P256) return ecdsa_der_to_fixed(s->sig, s->sig_len, fixed, 32) && rktcrypto_p256_ecdsa_verify_h(fixed, h, hl, iss->pub);
        if (iss->key_type == KEY_EC_P384) return ecdsa_der_to_fixed(s->sig, s->sig_len, fixed, 48) && rktcrypto_p384_ecdsa_verify_h(fixed, h, hl, iss->pub);
        if (iss->key_type == KEY_EC_P521) return ecdsa_der_to_fixed(s->sig, s->sig_len, fixed, 66) && rktcrypto_p521_ecdsa_verify_h(fixed, h, hl, iss->pub);
        return 0; }
    default: {
        if (iss->key_type != KEY_RSA) return 0;
        int pss = s->sig_alg >= SIG_RSA_PSS_SHA256;
        return rktcrypto_rsa_verify_msg(pss, halg, iss->rsa_n, (intptr_t)iss->rsa_n_len, iss->rsa_e, (intptr_t)iss->rsa_e_len,
                                        s->tbs, (intptr_t)s->tbs_len, s->sig, (intptr_t)s->sig_len); }
    }
}
int x509_time_valid(const x509_cert *c, int64_t now) { return c->not_before >= 0 && c->not_after >= 0 && now >= c->not_before && now <= c->not_after; }
static int dns_match(const uint8_t *pat, size_t pn, const char *host) {
    size_t hn = strlen(host);
    if (pn >= 2 && pat[0] == '*' && pat[1] == '.') {   // wildcard: one leftmost label
        const char *dot = strchr(host, '.'); if (!dot) return 0;
        size_t rest = hn - (size_t)(dot - host);
        return rest == pn - 1 && strncasecmp((const char *)pat + 1, dot, rest) == 0;
    }
    return pn == hn && strncasecmp((const char *)pat, host, hn) == 0;
}
// ---------------------------------------------------------------- name constraints, key size (R6)
static int ci_eq(const uint8_t *a, const uint8_t *b, size_t n) {
    for (size_t i = 0; i < n; i++) { int x = a[i], y = b[i]; if (x >= 'A' && x <= 'Z') x += 32; if (y >= 'A' && y <= 'Z') y += 32; if (x != y) return 0; }
    return 1;
}
// RFC 5280 §4.2.1.10: "example.com" covers itself and every subdomain; ".example.com" only subdomains
static int dns_in_subtree(const uint8_t *name, size_t nl, const uint8_t *base, size_t bl) {
    if (bl == 0) return 1;
    if (base[0] == '.') return nl > bl && ci_eq(name + nl - bl, base, bl);
    if (nl == bl) return ci_eq(name, base, bl);
    return nl > bl && name[nl - bl - 1] == '.' && ci_eq(name + nl - bl, base, bl);
}
static int ip_in_subtree(const uint8_t *ip, size_t il, const uint8_t *base, size_t bl) {   // base = address || mask
    if (bl != 2 * il) return 0;
    for (size_t i = 0; i < il; i++) if ((ip[i] & base[il + i]) != (base[i] & base[il + i])) return 0;
    return 1;
}
int x509_name_constraints_ok(const x509_cert *ca, const x509_cert *leaf, char *why, size_t why_len) {
    if (!ca->nc || !leaf->san) return 1;
    der_t names = { leaf->san, leaf->san + leaf->san_len }; int tag; const uint8_t *np, *ne;
    while (names.p < names.end) {
        if (!der_tlv(&names, &tag, &np, &ne)) { snprintf(why, why_len, "malformed subjectAltName"); return 0; }
        if (tag != 0x82 && tag != 0x87) continue;   // dNSName, iPAddress
        size_t nl = (size_t)(ne - np); int permitted_seen = 0, permitted_hit = 0;
        der_t nc = { ca->nc, ca->nc + ca->nc_len };
        while (nc.p < nc.end) {
            int st; const uint8_t *sp, *se;
            if (!der_tlv(&nc, &st, &sp, &se)) { snprintf(why, why_len, "malformed nameConstraints"); return 0; }
            if (st != 0xA0 && st != 0xA1) continue;   // [0] permittedSubtrees, [1] excludedSubtrees
            der_t subtrees = { sp, se };
            while (subtrees.p < subtrees.end) {
                der_t gs; int bt; const uint8_t *bp, *be;
                if (!der_into(&subtrees, 0x30, &gs) || !der_tlv(&gs, &bt, &bp, &be)) { snprintf(why, why_len, "malformed nameConstraints"); return 0; }
                if (bt != tag) continue;   // a constraint on another name type
                int in = tag == 0x82 ? dns_in_subtree(np, nl, bp, (size_t)(be - bp)) : ip_in_subtree(np, nl, bp, (size_t)(be - bp));
                if (st == 0xA1 && in) {
                    if (tag == 0x82) snprintf(why, why_len, "name constraints exclude %.*s", (int)(nl < 80 ? nl : 80), np); else snprintf(why, why_len, "name constraints exclude an IP address");
                    return 0;
                }
                if (st == 0xA0) { permitted_seen = 1; if (in) permitted_hit = 1; }
            }
        }
        if (permitted_seen && !permitted_hit) {
            if (tag == 0x82) snprintf(why, why_len, "name %.*s not permitted by name constraints", (int)(nl < 80 ? nl : 80), np); else snprintf(why, why_len, "IP address not permitted by name constraints");
            return 0;
        }
    }
    return 1;
}
int x509_rsa_bits(const x509_cert *c) {
    if (c->key_type != KEY_RSA || !c->rsa_n_len) return 0;
    int bits = (int)c->rsa_n_len * 8; uint8_t top = c->rsa_n[0];
    while (bits > 0 && !(top & 0x80)) { top = (uint8_t)(top << 1); bits--; }
    return bits;
}
int x509_ip_literal(const char *host, uint8_t out[16]) {   // inet_pton accepts only the complete literal
    if (!host) return 0;
    if (inet_pton(AF_INET, host, out) == 1) return 4;
    if (inet_pton(AF_INET6, host, out) == 1) return 16;
    return 0;
}
// an IP literal is compared with the iPAddress entries of the same length only, a name with the dNSName entries
int x509_hostname_match(const x509_cert *c, const char *host) {
    if (!host || !c->san) return 0;
    uint8_t ip[16]; int iplen = x509_ip_literal(host, ip);
    der_t names = { c->san, c->san + c->san_len }; int tag; const uint8_t *cp, *ce;
    while (names.p < names.end) {
        if (!der_tlv(&names, &tag, &cp, &ce)) return 0;
        if (tag == 0x82 && !iplen && dns_match(cp, (size_t)(ce - cp), host)) return 1;
        if (tag == 0x87 && iplen && ce - cp == iplen && memcmp(cp, ip, (size_t)iplen) == 0) return 1;
    }
    return 0;
}
// ---------------------------------------------------------------- PEM files
static uint8_t *read_file(const char *path, size_t *n) {
    FILE *f = fopen(path, "rb"); if (!f) return NULL;
    fseek(f, 0, SEEK_END); long sz = ftell(f); fseek(f, 0, SEEK_SET);
    if (sz < 0) { fclose(f); return NULL; }
    uint8_t *b = RK_MALLOC((size_t)sz + 1); if (!b) { fclose(f); return NULL; }
    if (fread(b, 1, (size_t)sz, f) != (size_t)sz) { fclose(f); free(b); return NULL; }
    fclose(f); b[sz] = 0; *n = (size_t)sz; return b;
}
// find next "-----BEGIN <label>-----" ... "-----END"; returns DER (malloc) and advances *cur
// *oom is set when the DER buffer cannot be allocated: NULL then means "out of memory", not "no more blocks".
// A block whose body does not decode is counted in *bad and skipped; the search goes on with the next block.
static uint8_t *pem_next(const char **cur, const char *label_want, size_t *der_len, char *label_out, size_t label_cap, int *oom, long *bad) {
    for (;;) {
        const char *b = strstr(*cur, "-----BEGIN "); if (!b) return NULL;
        const char *l0 = b + 11, *l1 = strstr(l0, "-----"); if (!l1) return NULL;
        size_t ln = (size_t)(l1 - l0); if (label_out) { size_t k = ln < label_cap - 1 ? ln : label_cap - 1; memcpy(label_out, l0, k); label_out[k] = 0; }
        const char *e = strstr(l1 + 5, "-----END "); if (!e) return NULL;   // after the BEGIN line, so e >= l1 + 5
        const char *e2 = strstr(e + 9, "-----"); *cur = e2 ? e2 + 5 : e + 9;
        if (label_want && (ln != strlen(label_want) || strncmp(l0, label_want, ln))) continue;
        size_t blen = (size_t)(e - (l1 + 5));
        uint8_t *der = RK_MALLOC(blen ? blen : 1); if (!der) { *oom = 1; return NULL; }
        intptr_t n = rktcrypto_base64_decode((const uint8_t *)(l1 + 5), (intptr_t)blen, der);
        if (n <= 0) { free(der); if (bad) (*bad)++; continue; }
        *der_len = (size_t)n; return der;
    }
}
// all CERTIFICATE blocks of a NUL-terminated PEM text; unparsable ones are counted in *skipped
static long pem_certs(const char *text, cert_entry **out, long *skipped) {
    const char *cur = text; cert_entry *arr = NULL; long n = 0, cap = 0; int oom = 0;
    for (;;) {
        size_t dl; uint8_t *der = pem_next(&cur, "CERTIFICATE", &dl, NULL, 0, &oom, skipped); if (!der) break;
        if (n == cap) { long nc = cap ? cap * 2 : 8; cert_entry *na = RK_REALLOC(arr, (size_t)nc * sizeof *arr);
                        if (!na) { free(der); oom = 1; break; } arr = na; cap = nc; }
        arr[n].der = der; arr[n].der_len = dl;
        if (!x509_parse(&arr[n].cert, der, dl)) { free(der); (*skipped)++; continue; }   // e.g. unsupported key or signature type
        n++;
    }
    if (oom) { cert_entries_free(arr, n); return -1; }
    *out = arr; return n;
}
long pem_read_certs(const char *path, cert_entry **out, long *skipped) {
    size_t fn; uint8_t *f = read_file(path, &fn); if (!f) return -1;
    long n = pem_certs((const char *)f, out, skipped); free(f); return n;
}
long pem_parse_certs(const char *pem, size_t len, cert_entry **out, long *skipped) {
    char *text = RK_MALLOC(len + 1); if (!text) return -1;   // the input need not be NUL-terminated
    memcpy(text, pem, len); text[len] = 0;
    long n = pem_certs(text, out, skipped); free(text); return n;
}
int der_cert_entry(const uint8_t *der, size_t len, cert_entry *e) {
    uint8_t *copy = RK_MALLOC(len ? len : 1); if (!copy) return -1;
    memcpy(copy, der, len);
    if (!x509_parse(&e->cert, copy, len)) { free(copy); return 0; }
    e->der = copy; e->der_len = len; return 1;
}
void cert_entries_free(cert_entry *e, long n) { for (long i = 0; i < n; i++) free(e[i].der); free(e); }

// ---------------------------------------------------------------- private keys
static int parse_sec1(priv_key *k, const uint8_t *der, size_t len, const uint8_t *curve_oid, size_t curve_oid_len) {
    der_t d = { der, der + len }, seq; int tag; const uint8_t *cp, *ce;
    if (!der_into(&d, 0x30, &seq)) return 0;
    if (!der_tlv(&seq, &tag, &cp, &ce) || tag != 0x02) return 0;             // version 1
    if (!der_tlv(&seq, &tag, &cp, &ce) || tag != 0x04) return 0;             // privateKey
    size_t pl = (size_t)(ce - cp); const uint8_t *pk = cp;
    if (!curve_oid && der_peek(&seq) == 0xA0) {                             // [0] parameters { OID }
        der_t ps; if (!der_into(&seq, 0xA0, &ps)) return 0;
        if (!der_tlv(&ps, &tag, &cp, &ce) || tag != 0x06) return 0;
        curve_oid = cp; curve_oid_len = (size_t)(ce - cp);
    }
    if (!curve_oid) return 0;
    size_t want;
    if (OIDEQ(curve_oid, curve_oid_len, OID_P256)) { k->type = KEY_EC_P256; want = 32; }
    else if (OIDEQ(curve_oid, curve_oid_len, OID_P384)) { k->type = KEY_EC_P384; want = 48; }
    else if (OIDEQ(curve_oid, curve_oid_len, OID_P521)) { k->type = KEY_EC_P521; want = 66; }
    else return 0;
    if (pl > want) { trim_int(&pk, &pl); } if (pl > want) return 0;
    memset(k->ec_priv, 0, sizeof k->ec_priv); memcpy(k->ec_priv + (want - pl), pk, pl); k->ec_len = want;
    return 1;
}
// the first private key in a NUL-terminated PEM text; the caller clears and frees the text
static int priv_key_from_text(priv_key *k, const char *text) {
    memset(k, 0, sizeof *k);
    const char *cur = text; char label[64]; size_t dl = 0; int ok = 0, oom = 0;
    uint8_t *der = pem_next(&cur, NULL, &dl, label, sizeof label, &oom, NULL);
    if (der) {
        if (!strcmp(label, "EC PRIVATE KEY")) ok = parse_sec1(k, der, dl, NULL, 0);
        else if (!strcmp(label, "RSA PRIVATE KEY")) { k->type = KEY_RSA; k->rsa_pkcs1 = der; k->rsa_pkcs1_len = dl; der = NULL; ok = 1; }
        else if (!strcmp(label, "PRIVATE KEY")) {   // PKCS#8
            der_t d = { der, der + dl }, seq, alg; int tag; const uint8_t *cp, *ce;
            if (der_into(&d, 0x30, &seq) && der_skip(&seq) && der_into(&seq, 0x30, &alg) && der_tlv(&alg, &tag, &cp, &ce) && tag == 0x06) {
                const uint8_t *aoid = cp; size_t an = (size_t)(ce - cp); const uint8_t *coid = NULL; size_t cn = 0;
                if (OIDEQ(aoid, an, OID_EC_PUBKEY) && der_tlv(&alg, &tag, &cp, &ce) && tag == 0x06) { coid = cp; cn = (size_t)(ce - cp); }
                if (der_tlv(&seq, &tag, &cp, &ce) && tag == 0x04) {
                    if (coid) ok = parse_sec1(k, cp, (size_t)(ce - cp), coid, cn);
                    else if (OIDEQ(aoid, an, OID_RSA)) { k->type = KEY_RSA; k->rsa_pkcs1_len = (size_t)(ce - cp); k->rsa_pkcs1 = RK_MALLOC(k->rsa_pkcs1_len); if (k->rsa_pkcs1) { memcpy(k->rsa_pkcs1, cp, k->rsa_pkcs1_len); ok = 1; } }
                }
            }
        }
    }
    // the DER holds the private key (ROADMAP §2 #2); the text is cleared by the caller
    if (der) { rktcrypto_secure_clear(der, 0, (intptr_t)dl); free(der); }
    if (!ok) { priv_key_free(k); k->type = KEY_NONE; }
    return ok;
}
int priv_key_load(priv_key *k, const char *path) {
    memset(k, 0, sizeof *k);
    size_t fn; uint8_t *f = read_file(path, &fn); if (!f) return 0;
    int ok = priv_key_from_text(k, (const char *)f);
    rktcrypto_secure_clear(f, 0, (intptr_t)fn); free(f);   // the file contents hold the private key
    return ok;
}
int priv_key_parse(priv_key *k, const char *pem, size_t len) {
    memset(k, 0, sizeof *k);
    char *text = RK_MALLOC(len + 1); if (!text) return 0;   // the input need not be NUL-terminated
    memcpy(text, pem, len); text[len] = 0;
    int ok = priv_key_from_text(k, text);
    rktcrypto_secure_clear((uint8_t *)text, 0, (intptr_t)len + 1); free(text);
    return ok;
}
void priv_key_free(priv_key *k) {
    if (k->rsa_pkcs1) { rktcrypto_secure_clear(k->rsa_pkcs1, 0, (intptr_t)k->rsa_pkcs1_len); free(k->rsa_pkcs1); }
    rktcrypto_secure_clear((unsigned char *)k, 0, (intptr_t)sizeof *k);   // memset before free can be elided (ROADMAP §2 #3)
}

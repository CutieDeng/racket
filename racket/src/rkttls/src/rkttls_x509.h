// rkttls_x509.h -- minimal DER / X.509 / private-key handling for the TLS layer
#pragma once
#include <stddef.h>
#include <stdint.h>

typedef struct { const uint8_t *p, *end; } der_t;
int der_tlv(der_t *d, int *tag, const uint8_t **cp, const uint8_t **ce);
int der_into(der_t *d, int wanttag, der_t *sub);
int der_skip(der_t *d);
int der_peek(const der_t *d);

enum { KEY_NONE = 0, KEY_EC_P256, KEY_EC_P384, KEY_EC_P521, KEY_RSA };
enum { SIG_NONE = 0, SIG_ECDSA_SHA256, SIG_ECDSA_SHA384, SIG_ECDSA_SHA512,
       SIG_RSA_PKCS1_SHA256, SIG_RSA_PKCS1_SHA384, SIG_RSA_PKCS1_SHA512,
       SIG_RSA_PSS_SHA256, SIG_RSA_PSS_SHA384, SIG_RSA_PSS_SHA512 };

typedef struct x509_cert {
    const uint8_t *der; size_t der_len;
    const uint8_t *tbs; size_t tbs_len;
    const uint8_t *issuer; size_t issuer_len;     // Name, full TLV
    const uint8_t *subject; size_t subject_len;
    int64_t not_before, not_after;                // unix seconds
    int key_type;
    const uint8_t *pub; size_t pub_len;           // EC: 0x04||x||y
    const uint8_t *rsa_n; size_t rsa_n_len; const uint8_t *rsa_e; size_t rsa_e_len;
    int sig_alg;
    const uint8_t *sig; size_t sig_len;
    const uint8_t *san; size_t san_len;           // GeneralNames content (NULL if absent)
    int version;                                  // 1, 2 or 3
    int is_ca;
    int path_len;                                 // basicConstraints pathLenConstraint, -1 if absent
    int has_ku; unsigned ku;                      // keyUsage present; bit i = RFC 5280 bit i (X509_KU_*)
    int has_eku, eku_server, eku_any;             // extKeyUsage present; lists serverAuth / anyExtendedKeyUsage
    const uint8_t *nc; size_t nc_len;             // nameConstraints: content of the NameConstraints SEQUENCE (NULL if absent)
    int unknown_critical;                         // a critical extension this parser does not recognize
} x509_cert;
enum { X509_KU_DIGITAL_SIGNATURE = 1u << 0, X509_KU_KEY_CERT_SIGN = 1u << 5 };

int  x509_parse(x509_cert *c, const uint8_t *der, size_t len);
int  x509_verify_signature(const x509_cert *subject, const x509_cert *issuer);   // 1 valid
int  x509_hostname_match(const x509_cert *c, const char *host);                  // 1 match
// the whole of host is an IPv4 or IPv6 literal: its address into out, return 4 or 16; else 0
int  x509_ip_literal(const char *host, uint8_t out[16]);
int  x509_time_valid(const x509_cert *c, int64_t now);
int  x509_name_eq(const x509_cert *a_subject_of, const x509_cert *b_issuer_of); // a.subject == b.issuer
// 1 when every dNSName and iPAddress in leaf's subjectAltName is allowed by ca's nameConstraints
// (RFC 5280 §4.2.1.10); 0 with the reason in why. Constraints on other name types are not evaluated.
int  x509_name_constraints_ok(const x509_cert *ca, const x509_cert *leaf, char *why, size_t why_len);
int  x509_rsa_bits(const x509_cert *c);                                          // modulus length, 0 if not RSA

typedef struct { uint8_t *der; size_t der_len; x509_cert cert; } cert_entry;
// all CERTIFICATE blocks in a PEM file; returns count (>=0) or -1. caller frees entries' der + array
long pem_read_certs(const char *path, cert_entry **out, long *skipped);             // count, or -1 (unreadable / out of memory)
long pem_parse_certs(const char *pem, size_t len, cert_entry **out, long *skipped); // same, from memory
int  der_cert_entry(const uint8_t *der, size_t len, cert_entry *e);                 // 1 parsed (der copied) | 0 unparsable | -1 out of memory
void cert_entries_free(cert_entry *e, long n);

typedef struct { int type; uint8_t ec_priv[66]; size_t ec_len; uint8_t *rsa_pkcs1; size_t rsa_pkcs1_len; } priv_key;
int  priv_key_load(priv_key *k, const char *pem_path);
int  priv_key_parse(priv_key *k, const char *pem, size_t len);   // same, from memory
void priv_key_free(priv_key *k);

// ECDSA DER <-> fixed r||s
int ecdsa_der_to_fixed(const uint8_t *der, size_t len, uint8_t *out, size_t coord);
size_t ecdsa_fixed_to_der(const uint8_t *rs, size_t coord, uint8_t *out /* >= 2*coord+9 */);
// hash helpers
int sig_alg_hash(int sig_alg);          // RKTCRYPTO_SHA256/384/512

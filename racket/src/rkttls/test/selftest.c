#include "rkttls.h"
#include "rkttls_x509.h"
#include "rktcrypto.h"
#include <stdio.h>
#include <string.h>
#include <time.h>
static int fails;
#define CHECK(c) do { if (!(c)) { printf("FAIL %d: %s\n", __LINE__, #c); fails++; } else printf("  ok: %s\n", #c); } while (0)
int main(int argc, char **argv) {
    if (argc < 4) { fprintf(stderr, "usage: selftest server.crt ca.crt server.key\n"); return 2; }
    printf("rktcrypto_tls13_selftest() = %d\n", rktcrypto_tls13_selftest());
    printf("rktcrypto_selftest_core()  = %d\n", rktcrypto_selftest_core());
    CHECK(rkttls_selftest());
    cert_entry *leaf, *ca; long sk = 0, nl = pem_read_certs(argv[1], &leaf, &sk), nc = pem_read_certs(argv[2], &ca, &sk);
    CHECK(nl == 1 && nc == 1);
    if (nl == 1 && nc == 1) {
        CHECK(leaf[0].cert.key_type == KEY_EC_P256 && leaf[0].cert.sig_alg == SIG_ECDSA_SHA256);
        CHECK(leaf[0].cert.san != NULL);
        CHECK(x509_hostname_match(&leaf[0].cert, "localhost"));
        CHECK(x509_hostname_match(&leaf[0].cert, "127.0.0.1"));
        CHECK(!x509_hostname_match(&leaf[0].cert, "example.com"));
        CHECK(x509_time_valid(&leaf[0].cert, (int64_t)time(NULL)));
        CHECK(x509_name_eq(&ca[0].cert, &leaf[0].cert));
        CHECK(ca[0].cert.is_ca);
        CHECK(x509_verify_signature(&leaf[0].cert, &ca[0].cert));
        CHECK(!x509_verify_signature(&leaf[0].cert, &leaf[0].cert));
        CHECK(x509_verify_signature(&ca[0].cert, &ca[0].cert));       // self-signed root
        CHECK(rktcrypto_x509_verify_selfsigned(ca[0].der, (intptr_t)ca[0].der_len));
    }
    priv_key k; CHECK(priv_key_load(&k, argv[3]) && k.type == KEY_EC_P256);
    if (k.type == KEY_EC_P256 && nl == 1) { uint8_t pub[65]; CHECK(rktcrypto_p256_pubkey(pub, k.ec_priv) && memcmp(pub, leaf[0].cert.pub, 65) == 0); }
    // ECDSA DER round trip
    uint8_t rs[64]; for (int i = 0; i < 64; i++) rs[i] = (uint8_t)(i * 7 + 1); rs[0] = 0x80; uint8_t der[80]; size_t dl = ecdsa_fixed_to_der(rs, 32, der); uint8_t back[64];
    CHECK(ecdsa_der_to_fixed(der, dl, back, 32) && memcmp(rs, back, 64) == 0);
    rkttls_ctx *sc = rkttls_ctx_new_server(argv[1], argv[3], "http/1.1"); CHECK(sc && !rkttls_ctx_error(sc));
    rkttls_ctx *cc = rkttls_ctx_new_client(argv[2], 1, "http/1.1"); CHECK(cc && !rkttls_ctx_error(cc));
    rkttls_ctx_free(sc); rkttls_ctx_free(cc);
    printf(fails ? "selftest: %d FAILURES\n" : "selftest: all ok\n", fails);
    return fails != 0;
}

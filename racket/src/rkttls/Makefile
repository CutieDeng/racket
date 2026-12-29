# rkttls -- TLS 1.3 on librktcrypto
# In-tree defaults: this directory is racket/src/rkttls, so ../.. is racket/.
# librktcrypto.a comes from a Racket build of this tree; override RKTC_LIB to use another build.
RKT      ?= $(abspath ../..)
RKTC_INC ?= $(RKT)/src/crypto
RKTC_LIB ?= $(RKT)/src/build/cs/c/rktcrypto/librktcrypto.a
CFLAGS   := -O2 -g -Wall -Wextra -Wno-unused-parameter -std=gnu11 -D_DARWIN_C_SOURCE -Iinclude -Isrc -I$(RKTC_INC)
B        := build
CERTS    ?= test/certs
OPENSSL  ?= /opt/homebrew/opt/openssl@3/bin/openssl

LIB  := $(B)/librkttls.a
# record-layer kernels: assembled on AArch64/Apple (rkttls_rec_asm.S), C elsewhere (rkttls_rec.c);
# each file compiles to nothing on the targets the other one covers
REC  := $(B)/rkttls_rec.o $(B)/rkttls_rec_asm.o
OBJS := $(B)/rkttls.o $(B)/rkttls_x509.o $(B)/rkttls_udp.o $(REC)

all: $(LIB) $(B)/selftest $(B)/loopback $(B)/tlscat $(B)/tlsserve

$(B):
	mkdir -p $(B)
$(B)/%.o: src/%.c include/rkttls.h src/rkttls_x509.h src/rkttls_alloc.h | $(B)
	$(CC) $(CFLAGS) -c $< -o $@
$(B)/rkttls_rec_asm.o: src/rkttls_rec_asm.S | $(B)
	$(CC) -c $< -o $@
$(LIB): $(OBJS)
	ar rcs $@ $^
$(B)/%: test/%.c $(LIB) $(RKTC_LIB)
	$(CC) $(CFLAGS) $< $(LIB) $(RKTC_LIB) -o $@
$(RKTC_LIB):
	@echo "librktcrypto.a not found at $(RKTC_LIB): build racket in this tree, or pass RKTC_LIB=/path/to/librktcrypto.a" >&2; exit 1

test: all
	./$(B)/selftest $(CERTS)/server.crt $(CERTS)/ca.crt $(CERTS)/server.key
	./$(B)/loopback $(CERTS)/server.crt $(CERTS)/server.key $(CERTS)/ca.crt
	./$(B)/loopback $(CERTS)/rsa8192.crt $(CERTS)/rsa8192.key $(CERTS)/rsa8192.crt
# fault injection: a second copy of the library whose allocation and randomness calls go through
# the hooks in test/faultinject.c (src/rkttls_alloc.h), with ASan/UBSan; see test/faultinject.c
FI      := $(B)/fi
FIFLAGS := -O1 -fsanitize=address,undefined -fno-omit-frame-pointer -DRKTTLS_FAULT_INJECTION
$(FI):
	mkdir -p $(FI)
$(FI)/rkttls.o $(FI)/rkttls_x509.o: $(FI)/%.o: src/%.c include/rkttls.h src/rkttls_x509.h src/rkttls_alloc.h | $(FI)
	$(CC) $(CFLAGS) $(FIFLAGS) -c $< -o $@
$(FI)/librkttls.a: $(FI)/rkttls.o $(FI)/rkttls_x509.o $(REC)
	ar rcs $@ $^
$(B)/faultinject: test/faultinject.c $(FI)/librkttls.a $(RKTC_LIB)
	$(CC) $(CFLAGS) $(FIFLAGS) $< $(FI)/librkttls.a $(RKTC_LIB) -o $@
faulttest: $(B)/faultinject
	./$(B)/faultinject $(CERTS)/server.crt $(CERTS)/server.key $(CERTS)/ca.crt
# negative tests: a copy of the library with the test-only entry points (-DRKTTLS_TESTING),
# with ASan/UBSan; see test/negative.c
NEG      := $(B)/neg
NEGFLAGS := -O1 -fsanitize=address,undefined -fno-omit-frame-pointer -DRKTTLS_TESTING
$(NEG):
	mkdir -p $(NEG)
$(NEG)/rkttls.o $(NEG)/rkttls_x509.o $(NEG)/rkttls_udp.o: $(NEG)/%.o: src/%.c include/rkttls.h src/rkttls_x509.h src/rkttls_alloc.h | $(NEG)
	$(CC) $(CFLAGS) $(NEGFLAGS) -c $< -o $@
$(NEG)/librkttls.a: $(NEG)/rkttls.o $(NEG)/rkttls_x509.o $(NEG)/rkttls_udp.o $(REC)
	ar rcs $@ $^
$(B)/negative: test/negative.c $(NEG)/librkttls.a $(RKTC_LIB)
	$(CC) $(CFLAGS) $(NEGFLAGS) $< $(NEG)/librkttls.a $(RKTC_LIB) -o $@
# test PKI for the certificate-path cases (cross-signed and expired intermediates, long chains)
$(B)/pki/stamp: test/mkpki.sh $(CERTS)/server.crt $(CERTS)/ca.crt
	OPENSSL=$(OPENSSL) sh test/mkpki.sh $(CERTS) $(B)/pki
negtest: $(B)/negative $(B)/pki/stamp
	./$(B)/negative $(CERTS) $(B)/pki
# thread safety: a copy of the library built with ThreadSanitizer; see test/threads.c
TSAN      := $(B)/tsan
TSANFLAGS := -O1 -fsanitize=thread -fno-omit-frame-pointer
$(TSAN):
	mkdir -p $(TSAN)
$(TSAN)/rkttls.o $(TSAN)/rkttls_x509.o: $(TSAN)/%.o: src/%.c include/rkttls.h src/rkttls_x509.h src/rkttls_alloc.h | $(TSAN)
	$(CC) $(CFLAGS) $(TSANFLAGS) -c $< -o $@
$(TSAN)/librkttls.a: $(TSAN)/rkttls.o $(TSAN)/rkttls_x509.o $(REC)
	ar rcs $@ $^
$(B)/threads: test/threads.c $(TSAN)/librkttls.a $(RKTC_LIB)
	$(CC) $(CFLAGS) $(TSANFLAGS) $< $(TSAN)/librkttls.a $(RKTC_LIB) -o $@
tsantest: $(B)/threads
	./$(B)/threads $(CERTS)/server.crt $(CERTS)/server.key $(CERTS)/ca.crt 8 20
# writing after the peer closed must fail, not raise SIGPIPE; see test/sigpipe.c
sigpipetest: $(B)/sigpipe
	./$(B)/sigpipe $(CERTS)/server.crt $(CERTS)/server.key $(CERTS)/ca.crt
# engine mode over in-memory wires, with ASan/UBSan (the -DRKTTLS_TESTING copy); see test/engine.c
$(B)/engine: test/engine.c $(NEG)/librkttls.a $(RKTC_LIB)
	$(CC) $(CFLAGS) $(NEGFLAGS) $< $(NEG)/librkttls.a $(RKTC_LIB) -o $@
engtest: $(B)/engine
	./$(B)/engine $(CERTS)/server.crt $(CERTS)/server.key $(CERTS)/ca.crt

# UDP sockets for QUIC (src/rkttls_udp.c) over loopback, with ASan/UBSan; see test/udp.c
$(B)/udp: test/udp.c $(NEG)/librkttls.a $(RKTC_LIB)
	$(CC) $(CFLAGS) $(NEGFLAGS) $< $(NEG)/librkttls.a $(RKTC_LIB) -o $@
udptest: $(B)/udp
	$(B)/udp
# QUIC mode (R10) between two endpoints over in-memory CRYPTO streams, with ASan/UBSan; see test/quic.c
$(B)/quic: test/quic.c $(NEG)/librkttls.a $(RKTC_LIB)
	$(CC) $(CFLAGS) $(NEGFLAGS) $< $(NEG)/librkttls.a $(RKTC_LIB) -o $@
quictest: $(B)/quic
	./$(B)/quic $(CERTS)/server.crt $(CERTS)/server.key $(CERTS)/ca.crt
# QUIC mode against OpenSSL's TLS for third-party QUIC stacks (SSL_set_quic_tls_cbs, OpenSSL >= 3.5;
# with an older OpenSSL the program reports a skip); OSSL_PREFIX is the OpenSSL install with include/ and lib/
OSSL_PREFIX ?= $(patsubst %/bin/openssl,%,$(OPENSSL))
$(B)/quic-openssl: test/quic-openssl.c $(NEG)/librkttls.a $(RKTC_LIB)
	$(CC) $(CFLAGS) $(NEGFLAGS) -I$(OSSL_PREFIX)/include $< $(NEG)/librkttls.a $(RKTC_LIB) -L$(OSSL_PREFIX)/lib -lssl -lcrypto -o $@
quicinterop: $(B)/quic-openssl
	DYLD_LIBRARY_PATH=$(OSSL_PREFIX)/lib LD_LIBRARY_PATH=$(OSSL_PREFIX)/lib ./$(B)/quic-openssl $(CERTS)/server.crt $(CERTS)/server.key $(CERTS)/ca.crt
# shared library for loading into a running Racket: rktcrypto_* resolve against the racket
# executable, which exports them (collects/openssl/private/rktcrypto-ffi.rkt)
$(B)/librkttls.dylib: $(OBJS)
	$(CC) -dynamiclib -undefined dynamic_lookup $(OBJS) -o $@
# engine mode driven from Racket against a public server (network access); see test/racket-engine.rkt
RACKET    ?= racket
SMOKEHOST ?= openrouter.ai
SMOKEPATH ?= /api/v1/videos/models
racketsmoke: $(B)/librkttls.dylib
	$(RACKET) test/racket-engine.rkt $(B)/librkttls.dylib keychain $(SMOKEHOST) $(SMOKEPATH)
# the assembled kernels against the portable C versions
$(B)/rec: test/rec.c src/rkttls_rec.c $(B)/rkttls_rec_asm.o
	$(CC) $(CFLAGS) -DRKTTLS_REC_PORTABLE_NAMES test/rec.c src/rkttls_rec.c $(B)/rkttls_rec_asm.o -o $@
rectest: $(B)/rec
	./$(B)/rec
# the library with the C kernels only (what targets other than AArch64/Apple build), through loopback
PORT := $(B)/portable
$(PORT):
	mkdir -p $(PORT)
$(PORT)/%.o: src/%.c include/rkttls.h src/rkttls_x509.h src/rkttls_alloc.h | $(PORT)
	$(CC) $(CFLAGS) -DRKTTLS_REC_C -c $< -o $@
$(PORT)/librkttls.a: $(PORT)/rkttls.o $(PORT)/rkttls_x509.o $(PORT)/rkttls_rec.o
	ar rcs $@ $^
$(PORT)/loopback: test/loopback.c $(PORT)/librkttls.a $(RKTC_LIB)
	$(CC) $(CFLAGS) $< $(PORT)/librkttls.a $(RKTC_LIB) -o $@
porttest: $(PORT)/loopback
	./$(PORT)/loopback $(CERTS)/server.crt $(CERTS)/server.key $(CERTS)/ca.crt
# src/rkttls_rec_asm.S is the generator output (rktasm, needs racket on PATH) inside a target guard
asmcheck: | $(B)
	./rktasm.sh asm/rkttls_rec.asm $(B)/rkttls_rec.s
	grep -v '^;' $(B)/rkttls_rec.s > $(B)/rec.generated
	sed -n '/^#if /,/^#endif/p' src/rkttls_rec_asm.S | sed '1d;$$d' > $(B)/rec.committed
	diff $(B)/rec.generated $(B)/rec.committed
# rkttls.inc: Sforeign_symbol entries for every function in include/rkttls.h, included by
# cs/c/boot.c so that (ffi-lib #f) finds them in the racket executable; committed, regenerate after
# changing the header (`make inccheck` fails when it is stale)
INCGEN := perl -ne 'print "Sforeign_symbol(\"$$1\", (void *)$$1);\n" if /^[A-Za-z].*?\b(rkttls_[a-z0-9_]+)\s*\(/'
inc:
	{ echo '/* Generated from include/rkttls.h by `make inc` in racket/src/rkttls; do not edit */'; $(INCGEN) include/rkttls.h; } > rkttls.inc
inccheck: | $(B)
	{ echo '/* Generated from include/rkttls.h by `make inc` in racket/src/rkttls; do not edit */'; $(INCGEN) include/rkttls.h; } > $(B)/rkttls.inc
	diff $(B)/rkttls.inc rkttls.inc
# Racket ports over rkttls (collects/openssl/rkttls.rkt), run by the racket built from this tree, which
# links librkttls in; racketports-net adds badssl.com refusals and an HTTP GET (network access)
RKT_INTREE ?= $(RKT)/bin/racket
racketports: $(B)/pki/stamp
	$(RKT_INTREE) test/racket-ports.rkt $(CERTS) $(B)/pki
# QUIC mode (R10) through the Racket FFI bindings (collects/openssl/private/rkttls-ffi.rkt); see test/racket-quic.rkt
racketquic:
	$(RKT_INTREE) test/racket-quic.rkt $(CERTS)
racketports-net: $(B)/pki/stamp
	$(RKT_INTREE) test/racket-ports.rkt $(CERTS) $(B)/pki --network $(SMOKEHOST) $(SMOKEPATH)
interop: all
	./test/interop.sh
clean:
	rm -rf $(B)
.PHONY: all test interop faulttest negtest tsantest sigpipetest engtest quictest quicinterop racketquic udptest rectest porttest asmcheck inc inccheck racketsmoke racketports racketports-net clean

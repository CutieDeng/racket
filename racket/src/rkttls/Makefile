# rkttls -- TLS 1.3 on librktcrypto
# In-tree defaults: this directory is racket/src/rkttls, so ../.. is racket/.
# librktcrypto.a comes from a Racket build of this tree; override RKTC_LIB to use another build.
RKT      ?= $(abspath ../..)
RKTC_INC ?= $(RKT)/src/crypto
RKTC_LIB ?= $(RKT)/src/build/cs/c/rktcrypto/librktcrypto.a
CC       := clang
CFLAGS   := -O2 -g -Wall -Wextra -Wno-unused-parameter -std=c11 -D_DARWIN_C_SOURCE -Iinclude -Isrc -I$(RKTC_INC)
B        := build
CERTS    ?= test/certs
OPENSSL  ?= /opt/homebrew/opt/openssl@3/bin/openssl

LIB  := $(B)/librkttls.a
OBJS := $(B)/rkttls.o $(B)/rkttls_x509.o $(B)/rkttls_rec.o

all: $(LIB) $(B)/selftest $(B)/loopback $(B)/tlscat $(B)/tlsserve

$(B):
	mkdir -p $(B)
$(B)/%.o: src/%.c include/rkttls.h src/rkttls_x509.h src/rkttls_alloc.h | $(B)
	$(CC) $(CFLAGS) -c $< -o $@
$(B)/%.s: asm/%.asm | $(B)
	./rktasm.sh $< $@
$(B)/%.o: $(B)/%.s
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
# fault injection: a second copy of the library whose allocation and randomness calls go through
# the hooks in test/faultinject.c (src/rkttls_alloc.h), with ASan/UBSan; see test/faultinject.c
FI      := $(B)/fi
FIFLAGS := -O1 -fsanitize=address,undefined -fno-omit-frame-pointer -DRKTTLS_FAULT_INJECTION
$(FI):
	mkdir -p $(FI)
$(FI)/rkttls.o $(FI)/rkttls_x509.o: $(FI)/%.o: src/%.c include/rkttls.h src/rkttls_x509.h src/rkttls_alloc.h | $(FI)
	$(CC) $(CFLAGS) $(FIFLAGS) -c $< -o $@
$(FI)/librkttls.a: $(FI)/rkttls.o $(FI)/rkttls_x509.o $(B)/rkttls_rec.o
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
$(NEG)/rkttls.o $(NEG)/rkttls_x509.o: $(NEG)/%.o: src/%.c include/rkttls.h src/rkttls_x509.h src/rkttls_alloc.h | $(NEG)
	$(CC) $(CFLAGS) $(NEGFLAGS) -c $< -o $@
$(NEG)/librkttls.a: $(NEG)/rkttls.o $(NEG)/rkttls_x509.o $(B)/rkttls_rec.o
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
$(TSAN)/librkttls.a: $(TSAN)/rkttls.o $(TSAN)/rkttls_x509.o $(B)/rkttls_rec.o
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
# shared library for loading into a running Racket: rktcrypto_* resolve against the racket
# executable, which exports them (collects/openssl/private/rktcrypto-ffi.rkt)
$(B)/librkttls.dylib: $(OBJS)
	$(CC) -dynamiclib -undefined dynamic_lookup $(OBJS) -o $@
# engine mode driven from Racket against a public server (network access); see test/racket-engine.rkt
RACKET    ?= racket
SMOKEHOST ?= openrouter.ai
SMOKEPATH ?= /api/v1/videos/models
racketsmoke: $(B)/librkttls.dylib
	$(RACKET) test/racket-engine.rkt $(B)/librkttls.dylib /etc/ssl/cert.pem $(SMOKEHOST) $(SMOKEPATH)
interop: all
	./test/interop.sh
clean:
	rm -rf $(B)
.PRECIOUS: $(B)/%.s
.PHONY: all test interop faulttest negtest tsantest sigpipetest engtest racketsmoke clean

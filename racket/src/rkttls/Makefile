# rkttls -- TLS 1.3 on librktcrypto
RKT      := /Users/cutiedeng/Y2026/M11/D02/racket-rgc-new/racket
RKTC_INC := $(RKT)/src/crypto
RKTC_LIB := $(RKT)/src/build/cs/c/rktcrypto/librktcrypto.a
CC       := clang
CFLAGS   := -O2 -g -Wall -Wextra -Wno-unused-parameter -std=c11 -D_DARWIN_C_SOURCE -Iinclude -Isrc -I$(RKTC_INC)
B        := build
CERTS    := /Users/cutiedeng/Y2026/M11/D02/corotine-design/certs

LIB  := $(B)/librkttls.a
OBJS := $(B)/rkttls.o $(B)/rkttls_x509.o $(B)/rkttls_rec.o

all: $(LIB) $(B)/selftest $(B)/loopback $(B)/tlscat $(B)/tlsserve

$(B):
	mkdir -p $(B)
$(B)/%.o: src/%.c include/rkttls.h src/rkttls_x509.h | $(B)
	$(CC) $(CFLAGS) -c $< -o $@
$(B)/%.s: asm/%.asm | $(B)
	./rktasm.sh $< $@
$(B)/%.o: $(B)/%.s
	$(CC) -c $< -o $@
$(LIB): $(OBJS)
	ar rcs $@ $^
$(B)/%: test/%.c $(LIB)
	$(CC) $(CFLAGS) $< $(LIB) $(RKTC_LIB) -o $@

test: all
	./$(B)/selftest $(CERTS)/server.crt $(CERTS)/ca.crt $(CERTS)/server.key
	./$(B)/loopback $(CERTS)/server.crt $(CERTS)/server.key $(CERTS)/ca.crt
interop: all
	./test/interop.sh
clean:
	rm -rf $(B)
.PRECIOUS: $(B)/%.s
.PHONY: all test interop clean

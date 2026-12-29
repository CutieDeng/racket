// rkttls_alloc.h -- the allocation and randomness entry points the library calls.
// Normal builds map them to libc and rktcrypto. A build with -DRKTTLS_FAULT_INJECTION routes
// them to hooks defined by test/faultinject.c, which fail the N-th call so that every error
// path can be driven (ROADMAP §2 #1, #4).
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#ifdef RKTTLS_FAULT_INJECTION
void *rkttls_fi_malloc(size_t n);
void *rkttls_fi_calloc(size_t k, size_t n);
void *rkttls_fi_realloc(void *p, size_t n);
char *rkttls_fi_strdup(const char *s);
int   rkttls_fi_random(unsigned char *buf, intptr_t start, intptr_t end);
#define RK_MALLOC  rkttls_fi_malloc
#define RK_CALLOC  rkttls_fi_calloc
#define RK_REALLOC rkttls_fi_realloc
#define RK_STRDUP  rkttls_fi_strdup
#define RK_RANDOM  rkttls_fi_random
#else
#define RK_MALLOC  malloc
#define RK_CALLOC  calloc
#define RK_REALLOC realloc
#define RK_STRDUP  strdup
#define RK_RANDOM  rktcrypto_random_bytes
#endif

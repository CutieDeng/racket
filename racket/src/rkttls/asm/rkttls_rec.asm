// rkttls_rec.asm -- record-layer helpers for rkttls (rktasm, AArch64)

// int rkttls_ct_eq(const void *a, const void *b, size_t n)  -- 1 if equal; no data-dependent branches
.asmp.function rkttls_ct_eq abi=naked export
rkttls_ct_eq:
  mov w3, #0
  cbz x2, done
loop:
  ldrb w4, [x0], #1
  ldrb w5, [x1], #1
  eor w4, w4, w5
  orr w3, w3, w4
  subs x2, x2, #1
  b.ne loop
done:
  cmp w3, #0
  cset w0, eq
  ret
.asmp.end_function

// long rkttls_inner_strip(const uint8_t *inner, size_t n) -- index of the last non-zero byte, -1 if none
.asmp.function rkttls_inner_strip abi=naked export
rkttls_inner_strip:
  cbz x1, none
scan:
  sub x1, x1, #1
  ldrb w2, [x0, x1]
  cbnz w2, found
  cbnz x1, scan
none:
  movn x0, #0
  ret
found:
  mov x0, x1
  ret
.asmp.end_function

// uint32_t rkttls_rec_hdr(const uint8_t *p) -- (type << 16) | length
.asmp.function rkttls_rec_hdr abi=naked export
rkttls_rec_hdr:
  ldrb w1, [x0]
  ldrb w2, [x0, #3]
  ldrb w3, [x0, #4]
  orr w0, w3, w2, lsl #8
  orr w0, w0, w1, lsl #16
  ret
.asmp.end_function

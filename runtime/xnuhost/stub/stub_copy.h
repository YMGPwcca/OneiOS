// SPDX-License-Identifier: MIT
// Freestanding, exact, non-overlapping signal-state copy. No SIMD register
// use, libc, unaligned scalar accesses, or reads/writes outside [0,n).
#ifndef XNUHOST_STUB_COPY_H
#define XNUHOST_STUB_COPY_H
#include <stdint.h>
#include <stddef.h>

// The source/destination may be register structs, uint64_t arrays, or raw
// kernel signal-frame bytes. These alias types keep strict-aliasing valid.
typedef uint64_t xs_copy_u64 __attribute__((__may_alias__));
typedef uint32_t xs_copy_u32 __attribute__((__may_alias__));

static inline void xs_copy_state(void *to, const void *from, size_t n)
{
  volatile unsigned char *d = to;
  const volatile unsigned char *s = from;
  if (!(((uintptr_t)d | (uintptr_t)s) & 7u)) {
    // The register arrays (248-byte GPR and 512-byte FPSIMD) are copied
    // in both directions on every real trap. Use four scalar registers
    // per block, without touching guest SIMD state or widening alignment.
    while (n >= 32) {
#if defined(__aarch64__)
      uint64_t a, b, c, e;
      __asm__ volatile("ldp %0, %1, [%4]\n\t"
                       "ldp %2, %3, [%4, #16]\n\t"
                       "stp %0, %1, [%5]\n\t"
                       "stp %2, %3, [%5, #16]"
                       : "=&r"(a), "=&r"(b), "=&r"(c), "=&r"(e)
                       : "r"(s), "r"(d) : "memory");
#else
      for (unsigned i = 0; i < 4; ++i)
        ((volatile xs_copy_u64 *)d)[i] = ((const volatile xs_copy_u64 *)s)[i];
#endif
      d += 32; s += 32; n -= 32;
    }
    while (n >= 8) {
      *(volatile xs_copy_u64 *)d = *(const volatile xs_copy_u64 *)s;
      d += 8; s += 8; n -= 8;
    }
  }
  if (!(((uintptr_t)d | (uintptr_t)s) & 3u)) {
    while (n >= 4) {
      *(volatile xs_copy_u32 *)d = *(const volatile xs_copy_u32 *)s;
      d += 4; s += 4; n -= 4;
    }
  }
  while (n) { *d++ = *s++; --n; }
}
#endif

/* libatomic for the AE350, a single core with no interrupt handler that
 * touches shared data: plain loads and stores are atomic enough.
 *
 * The OCaml runtime wants 64-bit atomics, which rv32 has no instructions for,
 * and the hard core's real atomics (AMO, LR/SC) only work on lines that are in
 * its data cache, so the runtime is built for rv32imc, without the A
 * extension, and every atomic comes here instead. */
#include <stdint.h>
#include <stdbool.h>

#define DEFINE(N, T)                                                              \
  T __atomic_load_##N(const volatile void *p, int m) { (void)m; return *(const volatile T *)p; } \
  void __atomic_store_##N(volatile void *p, T v, int m) { (void)m; *(volatile T *)p = v; }     \
  T __atomic_exchange_##N(volatile void *p, T v, int m) { (void)m; T o = *(volatile T *)p; *(volatile T *)p = v; return o; } \
  bool __atomic_compare_exchange_##N(volatile void *p, void *e, T d, bool w, int s, int f) \
  { (void)w; (void)s; (void)f; T o = *(volatile T *)p; if (o == *(T *)e) { *(volatile T *)p = d; return true; } *(T *)e = o; return false; } \
  T __atomic_fetch_add_##N(volatile void *p, T v, int m) { (void)m; T o = *(volatile T *)p; *(volatile T *)p = o + v; return o; } \
  T __atomic_fetch_sub_##N(volatile void *p, T v, int m) { (void)m; T o = *(volatile T *)p; *(volatile T *)p = o - v; return o; } \
  T __atomic_fetch_and_##N(volatile void *p, T v, int m) { (void)m; T o = *(volatile T *)p; *(volatile T *)p = o & v; return o; } \
  T __atomic_fetch_or_##N(volatile void *p, T v, int m)  { (void)m; T o = *(volatile T *)p; *(volatile T *)p = o | v; return o; } \
  T __atomic_fetch_xor_##N(volatile void *p, T v, int m) { (void)m; T o = *(volatile T *)p; *(volatile T *)p = o ^ v; return o; }

DEFINE(1, uint8_t)
DEFINE(2, uint16_t)
DEFINE(4, uint32_t)
DEFINE(8, uint64_t)

bool __atomic_is_lock_free(unsigned long n, void *p) { (void)p; return n == 1 || n == 2 || n == 4 || n == 8; }

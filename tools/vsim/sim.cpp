// Verilator harness for Machine: backing memory here, host calls in the
// OCaml process on the other end of stdin/stdout.
#include "Vzmachine.h"
#include "verilated.h"
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <vector>
#include <algorithm>

static Vzmachine *t;
static std::vector<uint32_t> mem(1u << 25, 0);
static uint64_t cycles = 0, instructions = 0;
static uint32_t code_end = 0;
struct Entry { uint64_t i; uint32_t pc, op, accu, env, sp, heap; };
static const int RING = 4000;
static Entry ring[RING];
static const uint32_t CODE_BASE = 1u << 24;

// backing memory: line requests, a few cycles each
static int st = 0, cnt = 0; static uint32_t word = 0;
static void backing() {
  t->mem_ready = 0; t->mem_rvalid = 0;
  switch (st) {
  case 0: if (t->mem_valid) { st = 1; cnt = 4; } break;
  case 1:
    if (cnt > 0) { cnt--; break; }
    t->mem_ready = 1; word = 8 * t->mem_addr;
    if (t->mem_we) { for (int n = 0; n < 8; n++) mem[(word + n) & 0x1ffffff] = t->mem_wdata[n]; st = 0; }
    else { st = 2; cnt = 4; }
    break;
  case 2:
    if (cnt > 0) { cnt--; break; }
    t->mem_rvalid = 1;
    for (int n = 0; n < 8; n++) t->mem_rdata[n] = mem[(word + n) & 0x1ffffff];
    st = 0; break;
  }
}
static void cycle() {
  backing();
  t->clock = 0; t->eval();
  t->clock = 1; t->eval();
  cycles++;
}
static void idle() { while (t->busy) cycle(); }
static uint32_t peek(uint32_t a) {
  idle(); t->peek_re = 1; t->peek_addr = a; cycle(); t->peek_re = 0; idle();
  return t->peek_data;
}
static void poke(uint32_t a, uint32_t v) {
  idle(); t->load_data_we = 1; t->load_data_addr = a; t->load_data_data = v;
  cycle(); t->load_data_we = 0; idle();
}
static void poke_code(uint32_t a, uint32_t v) {
  idle(); t->load_code_we = 1; t->load_code_addr = a; t->load_code_data = v;
  cycle(); t->load_code_we = 0; idle();
  if (a + 1 > code_end) code_end = a + 1;
}
static void dump() {
  uint64_t from = instructions > RING ? instructions - RING : 0;
  for (uint64_t k = from; k < instructions; k++) {
    Entry &e = ring[k % RING];
    fprintf(stderr, "i=%llu pc=%u op=%u accu=%#x env=%#x sp=%u heap=%u\n",
            (unsigned long long)e.i, e.pc, e.op, e.accu, e.env, e.sp, e.heap);
  }
  fflush(stderr);
}
static void stop(const char *why) {
  dump();
  printf("X %s pc=%u op=%u instructions=%llu cycles=%llu\n", why, t->core_pc,
         t->core_opcode, (unsigned long long)instructions, (unsigned long long)cycles);
  fflush(stdout);
}
// run to the next host call; false when the machine has stopped
static bool run() {
  uint64_t limit = cycles + 3000000000ull, next_report = cycles + 20000000;
  while (cycles < limit) {
    cycle();
    if (t->core_at_instruction) {
      uint32_t pc = t->core_pc;
      ring[instructions % RING] = {instructions + 1, pc, t->core_opcode, t->core_accu,
                                   t->core_env, t->core_sp, t->core_heap};
      instructions++;
      if (pc >= code_end) { stop("wild-pc"); return false; }
    }
    if (t->core_host_call) return true;
    if (t->core_halted) { stop("halted"); return false; }
    if (t->core_uncaught) { stop("uncaught"); return false; }
    if (t->core_unimplemented) { stop("unimplemented"); return false; }
    if (t->core_out_of_memory) { stop("out-of-memory"); return false; }
    if (cycles >= next_report) {
      fprintf(stderr, "[progress] cycles=%llu instructions=%llu pc=%u heap=%u\n",
              (unsigned long long)cycles, (unsigned long long)instructions,
              t->core_pc, t->core_heap);
      next_report += 20000000;
    }
  }
  stop("cycle-limit"); return false;
}
static void pulse(uint8_t &signal) { signal = 1; cycle(); signal = 0; }

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  t = new Vzmachine;
  static char line[256];
  while (fgets(line, sizeof line, stdin)) {
    unsigned a = 0, b = 0, c = 0, d = 0, e = 0;
    switch (line[0]) {
    case 'M': sscanf(line + 2, "%u %u", &a, &b); mem[a] = b; break;
    case 'S':
      sscanf(line + 2, "%u %u %u %u %u", &a, &b, &c, &d, &e);
      code_end = e;
      t->clear = 1; cycle(); t->clear = 0;
      t->init_sp = a; t->init_heap = b; t->init_env = c; t->init_globals = d;
      pulse(t->start);
      goto go;
    case 'r': sscanf(line + 2, "%u", &a); printf("%u\n", peek(a)); fflush(stdout); break;
    case 'w': sscanf(line + 2, "%u %u", &a, &b); poke(a, b); break;
    case 'c': sscanf(line + 2, "%u %u", &a, &b); poke_code(a, b); break;
    case 'G': sscanf(line + 2, "%u", &a); t->host_result = a; pulse(t->host_set_globals); break;
    case 'C': case 'R': case 'T':
      sscanf(line + 2, "%u %u", &a, &b);
      idle();
      t->host_result = a; t->host_heap = b;
      pulse(line[0] == 'C' ? t->host_continue : line[0] == 'R' ? t->host_raise : t->host_retry);
      goto go;
    case 'Q': return 0;
    }
    continue;
  go:
    if (run()) {
      printf("H %u %u %u %u %u %u %u\n", t->core_pc, t->core_accu, t->core_sp,
             t->core_heap, t->core_host_reserved, t->core_globals, t->core_collections);
      fflush(stdout);
    }
  }
  return 0;
}

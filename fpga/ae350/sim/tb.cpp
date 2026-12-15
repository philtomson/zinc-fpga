// A fake DDR3 IP, and two random masters: the OCaml machine's bridge (cache
// lines, in the low addresses) and the AE350's AHB port (bytes, half words,
// words and double words, in the window at 256 MiB). Each master checks what
// it reads against its own copy of its own memory; both run at once, with the
// IP's ready signals dropping at random and reads taking a variable time.
//
//   tb [seed] [ready%] [cycles]
#include "Vtb_top.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <map>
#include <vector>
#include <array>
#include <cstdint>

using Line = std::array<uint8_t, 32>;
static uint64_t rng_state = 1;
static uint32_t rnd() {
  rng_state ^= rng_state << 13; rng_state ^= rng_state >> 7; rng_state ^= rng_state << 17;
  return (uint32_t)(rng_state >> 16);
}
static bool chance(int pct) { return (int)(rnd() % 100) < pct; }
static void get_wide(const uint32_t *w, int bytes, uint8_t *out) {
  for (int i = 0; i < bytes; i++) out[i] = (w[i / 4] >> (8 * (i % 4))) & 0xff;
}
static void set_wide(uint32_t *w, int bytes, const uint8_t *in) {
  for (int i = 0; i < bytes / 4; i++)
    w[i] = in[4*i] | (in[4*i+1] << 8) | (in[4*i+2] << 16) | ((uint32_t)in[4*i+3] << 24);
}

static const uint32_t B_BASE_LINE = (0x04000000u >> 3);  // B_BASE_WORDS / 8 words per line
static const int A_LINES = 300, B_BYTES = 8192;

int main(int argc, char **argv) {
  uint64_t seed = argc > 1 ? atoll(argv[1]) : 1;
  int ready_pct = argc > 2 ? atoi(argv[2]) : 70;
  long cycles = argc > 3 ? atol(argv[3]) : 6000000;
  rng_state = seed * 2654435761u + 88172645463325252ull;
  Verilated::commandArgs(argc, argv);
  Vtb_top *t = new Vtb_top;

  std::map<uint32_t, Line> ip;                    // the IP's memory, by line
  struct Resp { long due; Line data; };
  std::deque<Resp> resp;
  long errors = 0, a_ops = 0, b_ops = 0, a_reads = 0, b_reads = 0, both_cycles = 0, b_cycles = 0;
  long rd_issued = 0, rd_returned = 0;

  // master A
  std::map<uint32_t, Line> a_ref;
  { Line p; for (int i = 0; i < 32; i += 4) { p[i] = 0x5A; p[i+1] = 0x3C; p[i+2] = 0xC3; p[i+3] = 0xA5; } a_ref[0] = p; }  // the bridge's primer is left in line 0
  bool a_busy = false, a_we = false, a_wait_data = false; uint32_t a_line = 0; Line a_wdata{};
  // master B
  std::vector<uint8_t> b_ref(B_BYTES, 0);
  struct Xfer { bool wr; uint32_t addr; int size; uint64_t data; };
  bool b_cur_valid = false; Xfer b_cur{};

  t->rst = 1; t->dram_clk = 0; t->core_clk = 0; t->calib = 0;
  t->mem_valid = 0; t->mem_we = 0; t->mem_addr = 0; t->htrans = 0; t->haddr = 0;
  t->hwrite = 0; t->hsize = 0; t->hwdata = 0; t->cmd_ready = 1; t->wr_data_rdy = 1;
  t->rd_data_valid = 0;
  memset(t->rd_data.data(), 0, 32);
  memset(t->mem_wdata.data(), 0, 32);
  for (int i = 0; i < 4; i++) { t->eval(); t->dram_clk = !t->dram_clk; t->eval(); t->dram_clk = !t->dram_clk; }
  t->rst = 0;

  for (long cyc = 0; cyc < cycles; cyc++) {
    if (cyc == 100) t->calib = 1;
    bool core_edge = (cyc % 8) == 7;                   // 12.5 MHz against 100
    // ---- the IP's inputs for this cycle
    t->cmd_ready = chance(ready_pct);
    t->wr_data_rdy = chance(ready_pct);
    if (!resp.empty() && resp.front().due <= cyc) {
      t->rd_data_valid = 1; set_wide(t->rd_data.data(), 32, resp.front().data.data());
    } else {
      t->rd_data_valid = 0;
      uint8_t junk[32]; for (auto &b : junk) b = rnd(); set_wide(t->rd_data.data(), 32, junk);
    }
    bool deliver = t->rd_data_valid;
    // ---- master A: only on the core's clock edge
    if (core_edge) {
      if (a_busy) {
        if (t->mem_ready) {
          if (a_we) { a_busy = false; t->mem_valid = 0; a_ops++; }
          else a_wait_data = true;
          t->mem_valid = 0;
        }
      }
    }
    // A's read data comes the cycle after mem_ready (checked at the core edge)
    // ---- master B (the AHB side runs at the dram clock)
    bool hready = t->hready;
    bool take_next = false;
    if (b_cur_valid && hready && !(t->htrans & 2 && false)) {
      // the data phase of b_cur ends in this cycle (it began after its address phase)
    }
    // We keep it simple: a transfer's data phase is the cycle after its address
    // phase, and it ends when hready is high again.
    static int b_phase = 0;                            // 0 none, 1 address given, 2 in data phase
    if (b_phase == 2 && hready) {
      if (!b_cur.wr) {
        uint64_t got = t->hrdata; int off = b_cur.addr & 7; uint64_t exp = 0;
        for (int k = 0; k < b_cur.size; k++) exp |= (uint64_t)b_ref[(b_cur.addr & ~7u) + off + k] << (8 * (off + k));
        uint64_t mask = 0; for (int k = 0; k < b_cur.size; k++) mask |= 0xffull << (8 * (off + k));
        b_reads++;
        if ((got & mask) != (exp & mask)) {
          if (errors++ < 10) printf("B read %08x size %d: got %016llx want %016llx (cycle %ld)\n",
            b_cur.addr, b_cur.size, (unsigned long long)(got & mask), (unsigned long long)(exp & mask), cyc);
        }
      }
      b_ops++; b_phase = 0;
    }
    if (b_phase == 1) { b_phase = 2; }
    t->htrans = 0; t->hwrite = 0;
    if (b_phase == 2) {
      if (b_cur.wr) t->hwdata = b_cur.data;
    }
    bool issuing = cyc < cycles - 4000;                // then drain, so the memories can be compared
    if (b_phase == 0 && hready && issuing && chance(60)) {
      static const int sizes[4] = {1, 2, 4, 8};
      int lg = rnd() % 4; int size = sizes[lg];
      uint32_t a = (rnd() % (B_BYTES / size)) * size;
      // concentrate on a few lines now and then, to hit the read buffer
      if (chance(40)) a = (a & ~0x1fu) % B_BYTES;
      b_cur = {chance(45), a, size, 0};
      if (b_cur.wr) {
        int off = a & 7; uint64_t d = 0;
        for (int k = 0; k < size; k++) { uint8_t v = rnd(); b_ref[(a & ~7u) + off + k] = v; d |= (uint64_t)v << (8 * (off + k)); }
        b_cur.data = d;
      }
      t->htrans = 2; t->haddr = a; t->hwrite = b_cur.wr; t->hsize = lg;
      b_phase = 1;
    }
    // (the write data is set in the cycle after the address phase: see b_phase == 2 above)
    // ---- master A's request, on the core clock
    if (core_edge && !a_busy && !a_wait_data && issuing && chance(50)) {
      a_line = rnd() % A_LINES; a_we = chance(45);
      if (a_we) { for (auto &b : a_wdata) b = rnd(); a_ref[a_line] = a_wdata;
        uint8_t tmp[32]; memcpy(tmp, a_wdata.data(), 32); set_wide(t->mem_wdata.data(), 32, tmp); }
      t->mem_valid = 1; t->mem_we = a_we; t->mem_addr = a_line; a_busy = true;
    }
    // ---- settle, sample the command the IP will take at this edge
    t->eval();
    bool en = t->cmd_en, wen = t->wr_data_en; uint32_t cmd = t->cmd; uint32_t addr = t->addr;
    uint8_t wd[32], mask[4]; get_wide(t->wr_data.data(), 32, wd); { uint32_t m = t->wr_data_mask; for (int i = 0; i < 4; i++) mask[i] = (m >> (8*i)) & 0xff; }
    if (en && !t->cmd_ready) { if (errors++ < 10) printf("cmd_en with cmd_ready low (cycle %ld)\n", cyc); }
    if (wen && !(en && t->wr_data_rdy)) { if (errors++ < 10) printf("wr_data_en without cmd_en/wr_data_rdy (cycle %ld)\n", cyc); }
    if (en && cmd == 0 && !wen) { if (errors++ < 10) printf("write command without data (cycle %ld)\n", cyc); }
    if ((addr & 7) != 0 && en) { if (errors++ < 10) printf("unaligned address %x (cycle %ld)\n", addr, cyc); }
    bool b_own = t->b_owns; if (b_own) b_cycles++;
    // A's read data: the cycle after mem_ready, i.e. when mem_rvalid is high
    if (core_edge && a_wait_data && t->mem_rvalid) {
      uint8_t got[32]; get_wide(t->mem_rdata.data(), 32, got);
      Line exp = a_ref.count(a_line) ? a_ref[a_line] : Line{};
      a_reads++; a_ops++;
      if (memcmp(got, exp.data(), 32) != 0) { if (errors++ < 10) printf("A read line %u wrong (cycle %ld)\n", a_line, cyc); }
      a_wait_data = false; a_busy = false;
    }
    // ---- the clock edges
    t->dram_clk = 1;
    if (core_edge) t->core_clk = 1;
    t->eval();
    t->dram_clk = 0; t->core_clk = 0; t->eval();
    // ---- the IP takes the command
    if (deliver) { resp.pop_front(); rd_returned++; }
    if (en) {
      uint32_t line = addr >> 3;
      if (cmd == 0) {
        Line &l = ip[line];
        for (int i = 0; i < 32; i++) if (!((mask[i / 8] >> (i % 8)) & 1)) l[i] = wd[i];
      } else {
        Line l = ip.count(line) ? ip[line] : Line{};
        long due = cyc + 1 + 24 + rnd() % 14;
        if (!resp.empty() && due <= resp.back().due) due = resp.back().due + 1;
        resp.push_back({due, l}); rd_issued++;
      }
    }
  }
  // the memories agree with the references
  long bad = 0;
  for (auto &kv : a_ref) { Line l = ip.count(kv.first) ? ip[kv.first] : Line{}; if (l != kv.second) bad++; }
  for (int a = 0; a < B_BYTES; a++) {
    uint32_t line = B_BASE_LINE + (a >> 5);
    uint8_t got = ip.count(line) ? ip[line][a & 31] : 0;
    if (got != b_ref[a]) bad++;
  }
  // nothing leaked outside the two windows
  for (auto &kv : ip) {
    bool in_a = kv.first < (uint32_t)A_LINES;
    bool in_b = kv.first >= B_BASE_LINE && kv.first < B_BASE_LINE + (B_BYTES >> 5);
    if (!in_a && !in_b) bad++;
  }
  printf("seed %llu ready %d%%: A %ld ops (%ld reads), B %ld ops (%ld reads), B held the grant %ld cycles, "
         "IP reads %ld/%ld, errors %ld, memory mismatches %ld\n",
         (unsigned long long)seed, ready_pct, a_ops, a_reads, b_ops, b_reads, b_cycles, rd_returned, rd_issued, errors, bad);
  bool ok = errors == 0 && bad == 0 && a_ops > 100 && b_ops > 100;
  puts(ok ? "PASS" : "FAIL");
  delete t;
  return ok ? 0 : 1;
}

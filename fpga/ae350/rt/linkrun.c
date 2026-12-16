/* linkrun.c -- the AE350 loads and runs a program on the ZINC machine over the
 * byte link, with no computer: the packets `zinc image` wrote (reset, code,
 * data, registers, go) are inside this image, which goes in the DDR3 through
 * the boot ROM's LOAD! (rt/load.py) like any program. It sends them, then
 * does what zinc.exe does while the program runs: waits for the machine to
 * stop (the "await" packet), answers its host calls, and prints the output on
 * its own UART. Only the primitives hello-sized programs need are here, in C;
 * the rest will be zinc's own OCaml (host/host_calls.ml) on this core.
 *
 *   zinc image PROG.byte PROG.pk && rt/build-linkrun.sh PROG.pk OUT.bin
 *   rt/load.py OUT.bin
 */
#define main alive_main
#include "../alive.c"
#undef main

extern const uint8_t prog_start[], prog_end[];

void platform_init(void)
{
    uart_init();
}

void exit(int code)
{
    (void)code;
    while (!(UREG(LSR) & 0x40)) ;           /* transmitter empty */
    __asm__ volatile ("csrw 0x7cc, 6");     /* leave the caches empty, then off (see platform.c) */
    __asm__ volatile(".word 0x0000100f");   /* fence.i */
    __asm__ volatile("csrci 0x7ca, 3");
    ((void (*)(void))0x80000000u)();        /* back to the boot ROM */
    for (;;) ;
}

#include "prims.h"      /* generated from PROG.pk.prims: pc, number of arguments and name of each C call */

static int streq(const char *a, const char *b)
{
    while (*a && *a == *b) { a++; b++; }
    return *a == *b;
}

static int link_recv_t(uint32_t cycles)             /* -1 after this many cycles */
{
    uint32_t t = CSR(mcycle);
    do {
        uint32_t v = LINK_DATA;
        if (v & 0x100) return (int)(v & 0xFF);
    } while (CSR(mcycle) - t < cycles);
    return -1;
}

static uint32_t be32(const uint8_t *p)
{
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

static void fail(const char *msg)
{
    puts_("\n[linkrun] "); puts_(msg); puts_("\n");
    LINK_CTL = 0;
    exit(1);
}

/* The machine's data memory, by word address. */
static uint32_t mem_read(uint32_t w)
{
    uint32_t r;
    if (link_query('M', w, 0, &r)) fail("no answer to a memory read");
    return r;
}
static void mem_write(uint32_t w, uint32_t v) { link_packet('D', w, v); }

/* Values (host/host_calls.ml, isa/layout.ml). */
#define VAL_INT(n)   (((uint32_t)(n) << 1) | 1u)
#define VAL_UNIT     VAL_INT(0)
#define INT_OF(v)    ((int32_t)(v) >> 1)
#define WORD_OF(v)   ((v) >> 2)
#define HEADER(size, tag) (((uint32_t)(size) << 10) | (tag))
#define DOUBLE_TAG   253u
#define CUSTOM_TAG   255u
#define CUSTOM_CHANNEL VAL_INT('c')

/* The heap for the host call being answered: it may allocate up to hlimit. */
static uint32_t hp, hstart, hlimit, need;

static uint32_t alloc(uint32_t tag, int n, const uint32_t *f)
{
    if (hp + 1 + n > hlimit) {
        if (hp + 1 + n - hstart > need) need = hp + 1 + n - hstart;
        return 0;
    }
    uint32_t block = hp;
    mem_write(block, HEADER(n, tag));
    for (int i = 0; i < n; i++) mem_write(block + 1 + i, f[i]);
    hp = block + 1 + n;
    return (block + 1) * 4;
}

static uint32_t channel(int fd)
{
    uint32_t f[3] = { CUSTOM_CHANNEL, VAL_INT(fd), VAL_INT(1) };
    return alloc(CUSTOM_TAG, 3, f);
}

static void out_bytes(uint32_t str, uint32_t ofs, uint32_t len)
{
    uint32_t w = WORD_OF(str);
    uint32_t size = mem_read(w - 1) >> 10;
    uint32_t last = mem_read(w + size - 1) >> 24;
    uint32_t n = size * 4 - 1 - last;
    if (ofs + len > n) len = n > ofs ? n - ofs : 0;
    uint32_t cur = 0xFFFFFFFFu, curw = 0;
    for (uint32_t i = ofs; i < ofs + len; i++) {
        if (i / 4 != curw || cur == 0xFFFFFFFFu) { curw = i / 4; cur = mem_read(w + curw); }
        char c = (char)(cur >> (8 * (i % 4)));
        if (c == '\n') putch('\r');
        putch(c);
    }
}

enum { RETURN, RETRY, EXIT, UNSUPPORTED };

/* Answer one host call; the result is in *value, or the exit code. */
static int host_call(const char *name, const uint32_t *a, uint32_t *value)
{
    if (streq(name, "caml_register_named_value")) {
        uint32_t pair[2] = { a[0], a[1] };
        uint32_t p = alloc(0, 2, pair);
        uint32_t cell[2] = { p, mem_read(1) };
        uint32_t c = alloc(0, 2, cell);
        if (need) return RETRY;
        mem_write(1, c);
        *value = VAL_UNIT;
    } else if (streq(name, "caml_int64_float_of_bits")) {
        uint32_t f[2] = { mem_read(WORD_OF(a[0]) + 1), mem_read(WORD_OF(a[0]) + 2) };
        *value = alloc(DOUBLE_TAG, 2, f);
    } else if (streq(name, "caml_ml_open_descriptor_in") || streq(name, "caml_ml_open_descriptor_out")) {
        *value = channel(INT_OF(a[0]));
    } else if (streq(name, "caml_ml_out_channels_list")) {
        uint32_t err = channel(2), out = channel(1);
        uint32_t tail[2] = { err, VAL_INT(0) };
        uint32_t t = alloc(0, 2, tail);
        uint32_t head[2] = { out, t };
        *value = alloc(0, 2, head);
    } else if (streq(name, "caml_ml_flush")) {
        *value = VAL_UNIT;
    } else if (streq(name, "caml_ml_output") || streq(name, "caml_ml_output_bytes")) {
        if (need) return RETRY;
        out_bytes(a[1], (uint32_t)INT_OF(a[2]), (uint32_t)INT_OF(a[3]));
        *value = VAL_UNIT;
    } else if (streq(name, "caml_ml_output_char")) {
        char c = (char)INT_OF(a[1]);
        if (c == '\n') putch('\r');
        putch(c);
        *value = VAL_UNIT;
    } else if (streq(name, "caml_sys_exit")) {
        *value = (uint32_t)INT_OF(a[0]);
        return EXIT;
    } else {
        puts_("\n[linkrun] unsupported primitive "); puts_(name); puts_("\n");
        return UNSUPPORTED;
    }
    return need ? RETRY : RETURN;
}

int main(void)
{
    uint8_t s[54];
    uint32_t r;
    puts_("linkrun\n");
    LINK_CTL = LINK_ON | LINK_CLR;
    link_resync();                                  /* the pin may have fed the machine noise: let it drop that */
    if (link_query('P', 0, 0, &r) || r != 0x5A494E43u) { puts_("no ZINC\n"); return 1; }

    uint32_t t0 = CSR(mcycle);
    for (const uint8_t *p = prog_start; p < prog_end; p++) link_send(*p);
    while (LINK_CTL & 1) ;
    uint32_t t1 = CSR(mcycle);

    int calls = 0, code = -1;
    link_packet('A', 0, 0);                         /* answered when the core next stops, or after half a second */
    for (;;) {
        int i;
        for (i = 0; i < 54; i++) {
            int c = link_recv_t(1200000000u);
            if (c < 0) break;
            s[i] = (uint8_t)c;
        }
        if (i < 54) fail("no answer to await");
        if (s[0] & 0x20) {                          /* a host call */
            uint32_t pc = be32(s + 2), accu = be32(s + 6), sp = be32(s + 26);
            uint32_t heap = be32(s + 30), reserved = be32(s + 34);
            const char *name = 0;
            uint32_t nargs = 0;
            for (unsigned k = 0; k < NPRIMS; k++)
                if (prims[k].pc == pc) { name = prims[k].name; nargs = prims[k].nargs; }
            if (!name) fail("host call at an unknown pc");
            uint32_t a[8];
            a[0] = accu;
            for (uint32_t k = 1; k < nargs && k < 8; k++)
                a[k] = k <= 4 ? be32(s + 38 + 4 * (k - 1)) : mem_read(sp + k - 1);
            hp = hstart = heap; hlimit = heap + reserved; need = 0;
            uint32_t value = 0;
            int how = host_call(name, a, &value);
            calls++;
            if (how == UNSUPPORTED) fail("stopping");
            if (how == EXIT) { code = (int)value; break; }
            if (how == RETRY) link_packet('K', 2, need > 2 * reserved ? need : 2 * reserved);
            else { link_packet('R', 5, hp); link_packet('K', 0, value); }
        }
        else if (!(s[0] & 1)) break;                /* stopped */
        link_packet('A', 0, 0);
    }
    uint32_t t2 = CSR(mcycle);
    puts_("\n[linkrun] "); puthex((uint32_t)calls); puts_(" host calls");
    if (code >= 0) { puts_(", exit "); puthex((uint32_t)code); }
    else {
        puts_(", flags "); puthex(s[0]); puts_(" pc "); puthex(be32(s + 2));
        puts_((s[0] & 2) ? " HALTED" : " NOT HALTED");
    }
    puts_("\n steps "); puthex(be32(s + 10)); puts_(" cycles "); puthex(be32(s + 14));
    puts_(" load mcycles "); puthex(t1 - t0); puts_(" run mcycles "); puthex(t2 - t1); puts_("\n");
    LINK_CTL = 0;
    return 0;
}

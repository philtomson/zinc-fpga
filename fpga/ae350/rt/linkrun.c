/* linkrun.c -- the AE350 loads and runs a program on the ZINC machine over the
 * byte link, with no computer: the packets `zinc image` wrote (reset, code,
 * data, registers, go) are inside this image, which goes in the DDR3 through
 * the boot ROM's LOAD! (rt/load.py) like any program. It sends them, polls the
 * machine's status until it stops, and prints what it found.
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
    __asm__ volatile("csrci 0x7ca, 3");     /* crt0_ddr.S turned the caches on; the fabric window wants them off */
    uart_init();
}

void exit(int code)
{
    (void)code;
    while (!(UREG(LSR) & 0x40)) ;           /* transmitter empty */
    ((void (*)(void))0x80000000u)();        /* back to the boot ROM */
    for (;;) ;
}

/* The status packet's 38 bytes, or -1. */
static int status(uint8_t s[38])
{
    while (LINK_DATA & 0x100) ;
    link_packet('S', 0, 0);
    for (int i = 0; i < 38; i++) {
        int c = link_recv(300000);
        if (c < 0) return -1;
        s[i] = (uint8_t)c;
    }
    return 0;
}

static uint32_t be32(const uint8_t *p)
{
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

int main(void)
{
    uint8_t s[38];
    uint32_t r;
    puts_("linkrun\n");
    LINK_CTL = LINK_ON | LINK_CLR;
    if (link_query('P', 0, 0, &r) || r != 0x5A494E43u) { puts_("no ZINC\n"); return 1; }

    uint32_t t0 = CSR(mcycle);
    for (const uint8_t *p = prog_start; p < prog_end; p++) link_send(*p);
    while (LINK_CTL & 1) ;
    uint32_t t1 = CSR(mcycle);
    puts_("sent "); puthex((uint32_t)(prog_end - prog_start));
    puts_(" bytes, mcycles "); puthex(t1 - t0); puts_("\n");

    /* The machine reads its packets as they arrive, so by the time its status
     * answers it has them all. Poll until it stops. */
    int polls = 0;
    for (;; polls++) {
        if (status(s)) { puts_("no status\n"); return 1; }
        if (!(s[0] & 1) || polls > 100000) break;
    }
    uint32_t t2 = CSR(mcycle);
    puts_("flags "); puthex(s[0]); puts_(" opcode "); puthex(s[1]);
    puts_(" pc "); puthex(be32(s + 2)); puts_(" accu "); puthex(be32(s + 6));
    puts_("\nsteps "); puthex(be32(s + 10)); puts_(" cycles "); puthex(be32(s + 14));
    puts_(" gcs "); puthex(be32(s + 18)); puts_(" globals "); puthex(be32(s + 22));
    puts_("\npolls "); puthex((uint32_t)polls); puts_(" run mcycles "); puthex(t2 - t1);
    puts_((s[0] & 2) ? " HALTED\n" : " NOT HALTED\n");
    LINK_CTL = 0;
    return 0;
}

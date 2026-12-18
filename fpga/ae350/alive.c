/* alive.c -- proof that the AE350 is running: asked with the bytes "AE350?" on
 * the board's serial port (115200 8N1, see ask.sh), it prints its ISA and a
 * count that has gone out to the FPGA's logic and back. At power-up it boots
 * the SD card (sdboot.h) unless it gets Ctrl-C within two seconds. "LOAD!"
 * and a 4-byte little-endian length, then that many bytes, loads a program
 * into the DDR3 at address 0 and runs it (rt/load.py); the program comes back
 * here by jumping to the ROM when it is done. "LINK?" pings the machine over
 * the byte link (ae350_link.v) and reads a word of its memory, which is the
 * machine's own serial protocol (host/protocol.ml) with no computer in between.
 * Adapted from hello.c in c_parser_hotwright.
 */
#include <stdint.h>

#ifndef UART_CLK
#define UART_CLK 50000000u
#endif
#define BAUD     115200u

#define UART1    0xF0200000u
#define UREG(o)  (*(volatile uint32_t *)(UART1 + (o)))
#define THR      0x20           /* write: transmit; DLAB=1: divisor low */
#define DLM      0x24           /* DLAB=1: divisor high */
#define FCR      0x28
#define LCR      0x2C
#define LSR      0x34
#define RBR      0x20           /* read: receive */
#define LSR_DR   0x01
#define LSR_THRE 0x20

#define LEDS     (*(volatile uint32_t *)0xE8000000u)

static void uart_init(void)
{
    uint32_t div = (UART_CLK + 8u * BAUD) / (16u * BAUD);   /* rounded */
    UREG(LCR) = 0x80;                   /* DLAB */
    UREG(THR) = div & 0xFF;
    UREG(DLM) = div >> 8;
    UREG(LCR) = 0x03;                   /* 8N1 */
    UREG(FCR) = 0x07;                   /* FIFOs on, both reset */
}

static void putch(char c)
{
    while (!(UREG(LSR) & LSR_THRE))
        ;
    UREG(THR) = (uint8_t)c;
}

static __attribute__((unused)) int getch(void)                  /* -1 when nothing has arrived */
{
    return (UREG(LSR) & LSR_DR) ? (int)(UREG(RBR) & 0xFF) : -1;
}

static void puts_(const char *s)
{
    for (; *s; s++) {
        if (*s == '\n')
            putch('\r');
        putch(*s);
    }
}

static void puthex(uint32_t v)
{
    for (int i = 28; i >= 0; i -= 4)
        putch("0123456789abcdef"[(v >> i) & 15]);
}

#define CSR(name) ({ uint32_t v_; __asm__ volatile ("csrr %0, " #name : "=r"(v_)); v_; })

/* The byte link to the machine (ae350_link.v). */
#define LINK_DATA (*(volatile uint32_t *)0xE8002000u)   /* write: send; read: bit 8 valid, 7:0 byte */
#define LINK_CTL  (*(volatile uint32_t *)0xE8002004u)   /* read: bit 0 sending, 1 waiting, 2 overrun */
#define LINK_ON   1u                                    /* write: select the link */
#define LINK_CLR  2u                                    /* write: clear the overrun */

static void link_send(uint8_t b)
{
    while (LINK_CTL & 1) ;
    LINK_DATA = b;
}

static int link_recv(uint32_t spins)                    /* -1 after about spins reads */
{
    while (spins--) {
        uint32_t v = LINK_DATA;
        if (v & 0x100) return (int)(v & 0xFF);
    }
    return -1;
}

/* One packet of the machine's protocol: a command letter, a big-endian
 * address and a big-endian datum. */
static void link_packet(char cmd, uint32_t addr, uint32_t data)
{
    link_send((uint8_t)cmd);
    for (int i = 24; i >= 0; i -= 8) link_send((uint8_t)(addr >> i));
    for (int i = 24; i >= 0; i -= 8) link_send((uint8_t)(data >> i));
}

/* Wait for the machine to drop a partly received packet (it gives up on one
 * after a while: the pin it shared with the computer may have fed it noise),
 * and discard anything still arriving. */
static void link_resync(void)
{
    uint32_t t;
    __asm__ volatile("csrr %0, mcycle" : "=r"(t));
    for (;;) {
        uint32_t now;
        while (LINK_DATA & 0x100) ;
        __asm__ volatile("csrr %0, mcycle" : "=r"(now));
        if (now - t > 400000000u) break;                /* 0.5 s at 800 MHz */
    }
}

/* A query with a four-byte reply (it changes nothing, so it can be asked
 * again after a resync); returns 0 and the reply as a big-endian word, or -1
 * if it didn't arrive. */
static int link_query(char cmd, uint32_t addr, uint32_t data, uint32_t *reply)
{
    for (int attempt = 0; attempt < 3; attempt++) {
        uint32_t v = 0;
        int i;
        while (LINK_DATA & 0x100) ;                     /* drop anything old */
        link_packet(cmd, addr, data);
        for (i = 0; i < 4; i++) {
            int c = link_recv(300000);
            if (c < 0) break;
            v = (v << 8) | (uint32_t)c;
        }
        if (i == 4) { *reply = v; return 0; }
        link_resync();
    }
    return -1;
}

static void link_test(void)
{
    uint32_t r;
    LINK_CTL = LINK_ON | LINK_CLR;
    puts_("LINK ping ");
    if (link_query('P', 0, 0, &r)) puts_("none");
    else { puthex(r); puts_(r == 0x5A494E43u ? " ZINC" : " WRONG"); }
    puts_(" mem0 ");
    if (link_query('M', 0, 0, &r)) puts_("none");
    else puthex(r);
    puts_(" status "); puthex(LINK_CTL);
    puts_("\n");
    LINK_CTL = 0;
}

static uint32_t count;                  /* in .bss: checks crt0 cleared it */

static int getch_wait(void)
{
    int c;
    while ((c = getch()) < 0)
        ;
    return c;
}

/* The DDR3 window starts at address 0: put the bytes there, and go. The caches
 * are off at reset and the loaded program turns them on itself. */
static void load_and_run(void)
{
    uint32_t n = 0, w = 0;
    volatile uint32_t *m = (volatile uint32_t *)0;
    for (int i = 0; i < 4; i++) n |= (uint32_t)getch_wait() << (8 * i);
    for (uint32_t i = 0; i < n; i++) {
        w |= (uint32_t)getch_wait() << (8 * (i & 3));
        if ((i & 3) == 3 || i == n - 1) { m[i >> 2] = w; w = 0; }
    }
    puts_("LOADED "); puthex(n); puts_("\n");
    while (!(UREG(LSR) & 0x40))                    /* sent before the program starts */
        ;
    __asm__ volatile (".word 0x0000100f");         /* fence.i */
    ((void (*)(void))0)();
}

#include "sdboot.h"

/* Set once the ROM has started, in the fabric RAM above the stack (link.ld); it
 * is zero only after the bitstream is loaded. So the card is booted at power-up,
 * and a program that exits comes back to the commands below. */
#define BOOTED      (*(volatile uint32_t *)0xE8001FFCu)
#define BOOTED_MARK 0x5A424F4Fu

/* Two seconds in which Ctrl-C on the serial port keeps the ROM from booting the card. */
static int interrupted(void)
{
    uint32_t t0 = CSR(0xb00);
    while (CSR(0xb00) - t0 < 1600000000u)       /* mcycle: 800 MHz */
        if (getch() == 3)
            return 1;
    return 0;
}

/* The line is shared with the machine, whose traffic arrives here too, as
 * noise at the wrong baud rate: ignore everything but the six bytes "AE350?". */
int main(void)
{
    static const char token[] = "AE350?", token4[] = "LOAD!", token5[] = "LINK?";
    int matched = 0, matched4 = 0, matched5 = 0;
    uint32_t spin = 0;

    uart_init();
    if (BOOTED != BOOTED_MARK) {
        BOOTED = BOOTED_MARK;
        if (!interrupted())
            sd_boot();                          /* back here (from the start) if there is no card */
    }
    for (;;) {
        int c = getch();
        if (c >= 0) {
            matched = (c == token[matched]) ? matched + 1 : (c == token[0]);
            matched4 = (c == token4[matched4]) ? matched4 + 1 : (c == token4[0]);
            matched5 = (c == token5[matched5]) ? matched5 + 1 : (c == token5[0]);
            if (matched5 == 5) { matched5 = 0; link_test(); }
            if (matched4 == 5) { matched4 = 0; load_and_run(); }
            if (matched == 6) {
                matched = 0;
                puts_("AE350 alive, misa "); puthex(CSR(misa));
                puts_(" count "); puthex(LEDS);    /* read back from the fabric */
                puts_("\n");
            }
        }
        if (++spin == 1000000) {                   /* a count out through the window */
            spin = 0;
            LEDS = ++count;
        }
    }
}

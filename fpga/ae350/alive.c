/* alive.c -- proof that the AE350 is running: asked with the bytes "AE350?" on
 * the board's serial port (115200 8N1, see ask.sh), it prints its ISA and a
 * count that has gone out to the FPGA's logic and come back.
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

static uint32_t count;                  /* in .bss: checks crt0 cleared it */

/* The line is shared with the machine, whose traffic arrives here too, as
 * noise at the wrong baud rate: ignore everything but the six bytes "AE350?". */
int main(void)
{
    static const char token[] = "AE350?";
    int matched = 0;
    uint32_t spin = 0;

    uart_init();
    for (;;) {
        int c = getch();
        if (c >= 0) {
            matched = (c == token[matched]) ? matched + 1 : (c == token[0]);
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

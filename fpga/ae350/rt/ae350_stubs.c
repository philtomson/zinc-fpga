/* ae350_stubs.c -- OCaml primitives for the AE350's fabric window: the byte link to
 * the ZINC machine (ae350_link.v) and the console UART. Linked into a program's
 * image by build-image.sh when it uses them (gen_prims.py adds them to the
 * runtime's primitive table). */
#include <stdint.h>
#include <caml/mlvalues.h>

#define LINK_DATA (*(volatile uint32_t *)0xE8002000u)   /* write: send; read: bit 8 valid, 7:0 byte */
#define LINK_CTL  (*(volatile uint32_t *)0xE8002004u)   /* read: bit 0 sending; write: 1 selects the link */
#define UART1     0xF0200000u
#define UREG(o)   (*(volatile uint32_t *)(UART1 + (o)))

static inline uint32_t mcycle(void)
{
    uint32_t v;
    __asm__ volatile("csrr %0, mcycle" : "=r"(v));
    return v;
}

value ae350_link_send(value b)
{
    while (LINK_CTL & 1) ;
    LINK_DATA = (uint32_t)Long_val(b);
    return Val_unit;
}

/* The next byte from the machine, or -1 after [mega] million cycles (800 MHz). */
value ae350_link_recv(value mega)
{
    uint32_t t = mcycle(), limit = (uint32_t)Long_val(mega) * 1000000u;
    do {
        uint32_t v = LINK_DATA;
        if (v & 0x100) return Val_long(v & 0xFF);
    } while (mcycle() - t < limit);
    return Val_long(-1);
}

value ae350_link_ctl(value v) { LINK_CTL = (uint32_t)Long_val(v); return Val_unit; }

value ae350_uart_put(value c)
{
    while (!(UREG(0x34) & 0x20)) ;
    UREG(0x20) = (uint32_t)Long_val(c);
    return Val_unit;
}

value ae350_mcycle(value unit) { (void)unit; return Val_long(mcycle() >> 1); }

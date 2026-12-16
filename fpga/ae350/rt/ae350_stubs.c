/* ae350_stubs.c -- OCaml primitives for the AE350's fabric window: the byte link to
 * the ZINC machine (ae350_link.v) and the console UART. Linked into a program's
 * image by build-image.sh when it uses them (gen_prims.py adds them to the
 * runtime's primitive table). */
#include <stdint.h>
#include <string.h>
#include <caml/mlvalues.h>
#include <caml/alloc.h>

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

/* Send [n] bytes of [buf] (an OCaml bytes) in one go. */
value ae350_link_send_buf(value buf, value n)
{
    const uint8_t *p = (const uint8_t *)Bytes_val(buf);
    for (long k = 0, len = Long_val(n); k < len; k++) {
        while (LINK_CTL & 1) ;
        LINK_DATA = p[k];
    }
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

/* Read [n] bytes into [buf] (an OCaml bytes) in one tight loop, so that the link's small
 * FIFO cannot overrun while bytecode runs; each byte may take [mega] million cycles to come.
 * The number of bytes received. */
value ae350_link_recv_into(value buf, value n, value mega)
{
    uint8_t *p = (uint8_t *)Bytes_val(buf);
    long want = Long_val(n), got = 0;
    uint32_t limit = (uint32_t)Long_val(mega) * 1000000u;
    while (got < want) {
        uint32_t t = mcycle(), v;
        while (!((v = LINK_DATA) & 0x100)) if (mcycle() - t >= limit) return Val_long(got);
        p[got++] = (uint8_t)v;
    }
    return Val_long(got);
}

/* The blob: data linked into the program (build-toplevel.sh): the machine's load packets
 * and the files, read in place. */
/* Weak: programs built without a blob link too. */
const uint8_t blob_data[1] __attribute__((weak)) = { 0 };

value ae350_blob_send(value off, value n)
{
    const uint8_t *p = blob_data + Long_val(off);
    for (long k = 0, len = Long_val(n); k < len; k++) {
        while (LINK_CTL & 1) ;
        LINK_DATA = p[k];
    }
    return Val_unit;
}

value ae350_blob_string(value off, value n)
{
    long len = Long_val(n);
    value s = caml_alloc_string(len);
    memcpy(Bytes_val(s), blob_data + Long_val(off), len);
    return s;
}

value ae350_link_ctl(value v) { LINK_CTL = (uint32_t)Long_val(v); return Val_unit; }

value ae350_uart_put(value c)
{
    while (!(UREG(0x34) & 0x20)) ;
    UREG(0x20) = (uint32_t)Long_val(c);
    return Val_unit;
}

/* The console's next received byte, waiting for it. */
value ae350_uart_get(value unit)
{
    (void)unit;
    while (!(UREG(0x34) & 0x01)) ;
    return Val_long(UREG(0x20) & 0xFF);
}

value ae350_mcycle(value unit) { (void)unit; return Val_long(mcycle() >> 1); }

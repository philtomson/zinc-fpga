/* sdboot.h -- load a program from the SD card (make_sd_image.py's layout) into
 * the DDR3 at address 0 and run it. The card is on the AE350's SPI2; only read
 * commands are sent. Used by the boot ROM (alive.c) and by rt/sdboot.c, the same
 * code sent over serial. Needs alive.c's UART functions, CSR and LINK_CTL.
 */
static void __attribute__((noreturn)) back_to_rom(void)
{
    while (!(UREG(LSR) & 0x40)) ;
    __asm__ volatile("csrw 0x7cc, 6");          /* leave the caches empty, then off */
    __asm__ volatile(".word 0x0000100f");
    __asm__ volatile("csrci 0x7ca, 3");
    ((void (*)(void))0x80000000u)();
    __builtin_unreachable();
}

#define SPI(o)    (*(volatile uint32_t *)(0xF0F00000u + (o)))
#define TRANSFMT  0x10
#define TRANSCTRL 0x20
#define CMD       0x24
#define DATA      0x2C
#define CTRL      0x30
#define STATUS    0x34
#define TIMING    0x40
#define SD_CS     (*(volatile uint32_t *)0xE8003000u)
#define TICKS_MS  800000u                       /* mcycle runs at 800 MHz */
#define MAX_BYTES (64u << 20)                   /* well below this program */

/* SCLK = 25 MHz / (2 * (div + 1)); 25 MHz itself does not work on this board */
#define DIV_INIT  62u                           /* 198 kHz */
#define DIV_FAST  0u                            /* 12.5 MHz */

static void die(const char *s, uint32_t v)
{
    SD_CS = 1;
    puts_("sdboot: "); puts_(s); puts_(" "); puthex(v); puts_("\n");
    back_to_rom();
}

static void wait_idle(void)
{
    uint32_t t0 = CSR(0xb00);
    while (SPI(STATUS) & 1)
        if (CSR(0xb00) - t0 > 500 * TICKS_MS)
            die("SPI stuck, status", SPI(STATUS));
}

/* one byte out, one in (TRANSFMT without data merge) */
static uint8_t xfer(uint8_t b)
{
    SPI(TRANSCTRL) = 0;
    SPI(DATA) = b;
    SPI(CMD) = 0;
    wait_idle();
    return (uint8_t)SPI(DATA);
}

static void cs(int level) { SD_CS = (uint32_t)level; (void)LINK_CTL; }

static uint8_t send_command(uint8_t c, uint32_t arg, uint8_t crc)
{
    xfer(0x40 | c);
    xfer(arg >> 24); xfer(arg >> 16); xfer(arg >> 8); xfer(arg);
    xfer(crc);
    if (c == 12) xfer(0xFF);                    /* a stuff byte follows CMD12 */
    uint8_t r = 0xFF;
    for (int i = 0; i < 16 && (r & 0x80); i++) r = xfer(0xFF);
    return r;
}

static uint8_t command(uint8_t c, uint32_t arg, uint8_t crc)
{
    cs(1); xfer(0xFF); cs(0); xfer(0xFF);
    return send_command(c, arg, crc);
}

static void stop(void)                          /* end a multiple-block read */
{
    send_command(12, 0, 0x61);
    for (int i = 0; i < 100000 && xfer(0xFF) != 0xFF; i++) ;
    cs(1); xfer(0xFF);
}

static int sdhc;

static void card_init(void)
{
    cs(1);
    SPI(CTRL) = 7;
    for (int i = 0; i < 1000 && (SPI(CTRL) & 7); i++) ;
    SPI(TRANSFMT) = 7u << 8;
    SPI(TIMING) = (SPI(TIMING) & ~0xFFu) | DIV_INIT;
    for (int i = 0; i < 10; i++) xfer(0xFF);
    /* The card may still be in a read that a reset cut off: stop it and drain it. */
    cs(0); send_command(12, 0, 0x61);
    for (int i = 0; i < 640; i++) xfer(0xFF);
    cs(1); for (int i = 0; i < 10; i++) xfer(0xFF);

    uint8_t r = 0xFF;
    for (int i = 0; i < 10 && r != 1; i++) r = command(0, 0, 0x95);
    if (r != 1) die("no card (CMD0), r1", r);
    r = command(8, 0x1AA, 0x87);
    uint32_t echo = 0;
    for (int i = 0; i < 4; i++) echo = echo << 8 | xfer(0xFF);
    if (r != 1 || (echo & 0xFFF) != 0x1AA) die("CMD8 echo", echo);
    uint32_t t0 = CSR(0xb00);
    do { command(55, 0, 0x01); r = command(41, 0x40000000u, 0x01); }
    while (r == 1 && CSR(0xb00) - t0 < 2000 * TICKS_MS);
    if (r != 0) die("ACMD41, r1", r);
    r = command(58, 0, 0x01);
    uint32_t ocr = 0;
    for (int i = 0; i < 4; i++) ocr = ocr << 8 | xfer(0xFF);
    if (r != 0) die("CMD58, r1", r);
    sdhc = (ocr >> 30) & 1;
    if (!sdhc) command(16, 512, 0x01);
    cs(1); xfer(0xFF);
    SPI(TIMING) = (SPI(TIMING) & ~0xFFu) | DIV_FAST;
}

/* The next 512-byte block of a CMD18 read, as 128 little-endian words. */
static void block(uint32_t *out)
{
    uint8_t t = 0xFF;
    uint32_t t0 = CSR(0xb00);
    while (t == 0xFF) {
        t = xfer(0xFF);
        if (CSR(0xb00) - t0 > 500 * TICKS_MS) die("no data token", t);
    }
    if (t != 0xFE) die("bad data token", t);
    SPI(TRANSFMT) = 7u << 8 | 1u << 7;          /* data merge: 4 bytes per DATA access */
    SPI(TRANSCTRL) = 511u << 12 | 511u;         /* write and read 512; MOSI must stay high */
    SPI(CMD) = 0;
    for (int i = 0; i < 128; i++) SPI(DATA) = 0xFFFFFFFFu;
    for (int i = 0; i < 128; i++) out[i] = SPI(DATA);
    wait_idle();
    SPI(TRANSFMT) = 7u << 8;
    xfer(0xFF); xfer(0xFF);                     /* CRC */
}

/* Returns only if it cannot: it goes back to the ROM's start instead. */
static void sd_boot(void)
{
    static uint32_t head[128];
    uint32_t t0 = CSR(0xb00);
    puts_("sdboot\n");
    __asm__ volatile("csrsi 0x7ca, 3");          /* caches on, as crt0_ddr.S does */
    __asm__ volatile(".word 0x0000100f");
    card_init();
    uint8_t r = command(18, 0, 0x01);
    if (r != 0) die("CMD18, r1", r);
    block(head);
    if (head[0] != 0x434E495Au || head[1] != 0x31304453u) {     /* "ZINCSD01" */
        stop();
        die("no ZINCSD01 header on this card; first word", head[0]);
    }
    uint32_t n = head[2], want_a = head[3], want_b = head[4];
    if (n == 0 || n > MAX_BYTES) { stop(); die("bad length", n); }
    uint32_t a = 0, b = 0;
    uint32_t *dst = (uint32_t *)0;
    for (uint32_t s = 0; s < (n + 511) / 512; s++, dst += 128) {
        block(dst);
        for (int i = 0; i < 128; i++) { a += dst[i]; b += a; }
    }
    stop();
    if (a != want_a || b != want_b) die("checksum mismatch, got", a);
    puts_("sdboot: "); puthex(n); puts_(" bytes, checksum ok, ms ");
    puthex((CSR(0xb00) - t0) / TICKS_MS); puts_("\n");
    while (!(UREG(LSR) & 0x40)) ;
    __asm__ volatile("csrw 0x7cc, 6");          /* what was loaded must be in the DDR3 */
    __asm__ volatile(".word 0x0000100f");
    __asm__ volatile("csrci 0x7ca, 3");
    ((void (*)(void))0)();
}

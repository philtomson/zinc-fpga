/* platform.c -- what newlib and OCaml's runtime want of an operating system,
 * for the AE350 with nothing under it:
 *
 *   console   UART1 (16550, 115200 8N1 at the 50 MHz bus clock): fd 0, 1, 2
 *   files     one read-only file in memory, [prog_start, prog_end), which any
 *             path opens: the bytecode executable that "ocamlrun" is given
 *   memory    the DDR3 window (128 MiB at address 0): the program and its stack
 *             and heap; mmap is calloc
 *   time      the cycle counter, 800 MHz
 *   exit      back to the boot ROM, which waits for the next program
 */
#include <errno.h>
#include <locale.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <dirent.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/times.h>
#include <sys/mman.h>
#include <unistd.h>

#define UART1    0xF0200000u
#define UREG(o)  (*(volatile uint32_t *)(UART1 + (o)))
#define THR      0x20
#define DLM      0x24
#define FCR      0x28
#define LCR      0x2C
#define LSR      0x34
#define LSR_DR   0x01
#define LSR_THRE 0x20
#define BUS_HZ   50000000u
#define BAUD     115200u
#define CPU_HZ   800000000u
#define ROM      0x80000000u

extern char _end[];                 /* the linker's: end of .bss */
extern char _heap_limit[];          /* the stack's end: the heap stops here */
extern const char prog_start[], prog_end[];

void platform_init(void)
{
    uint32_t div = (BUS_HZ + 8u * BAUD) / (16u * BAUD);
    UREG(LCR) = 0x80; UREG(THR) = div & 0xFF; UREG(DLM) = div >> 8;
    UREG(LCR) = 0x03; UREG(FCR) = 0x07;
}

static void putch(char c) { while (!(UREG(LSR) & LSR_THRE)) ; UREG(THR) = (uint8_t)c; }

#ifdef TRACE
static void thex(uint32_t v) { for (int i = 28; i >= 0; i -= 4) putch("0123456789abcdef"[(v >> i) & 15]); }
static void tr(const char *tag, uint32_t a, uint32_t b)
{ putch('<'); while (*tag) putch(*tag++); putch(' '); thex(a); putch(' '); thex(b); putch('>'); putch('\n'); }
#define TRACE_(tag, a, b) tr(tag, (uint32_t)(a), (uint32_t)(b))
#else
#define TRACE_(tag, a, b) ((void)0)
#endif

/* ---- file descriptors: 0-2 the console, 3 the program ---- */
static uint32_t prog_pos;

int _write(int fd, const char *buf, int n)
{
    if (fd != 1 && fd != 2) { errno = EBADF; return -1; }
    for (int i = 0; i < n; i++) putch(buf[i]);
    return n;
}

int _read(int fd, char *buf, int n)
{
    if (fd == 0) {
        while (!(UREG(LSR) & LSR_DR)) ;
        buf[0] = (char)UREG(0x20);
        return 1;
    }
    if (fd == 3) {
        uint32_t size = (uint32_t)(prog_end - prog_start);
        uint32_t left = size - prog_pos;
        if ((uint32_t)n > left) n = (int)left;
        memcpy(buf, prog_start + prog_pos, n);
        prog_pos += n;
        return n;
    }
    errno = EBADF; return -1;
}

int _open(const char *path, int flags, int mode)
{
    (void)mode; TRACE_("open", flags, path[0]);
    if ((flags & 3) != 0) { errno = EACCES; return -1; }     /* read-only */
    prog_pos = 0;
    return 3;
}

int _close(int fd) { return fd >= 0 && fd <= 3 ? 0 : (errno = EBADF, -1); }

int _lseek(int fd, int off, int whence)
{
    if (fd != 3) { errno = ESPIPE; return -1; }
    int32_t size = (int32_t)(prog_end - prog_start), pos = (int32_t)prog_pos;
    int32_t p = whence == 0 ? off : whence == 1 ? pos + off : size + off;
    if (p < 0 || p > size) { errno = EINVAL; return -1; }
    prog_pos = (uint32_t)p;
    return p;
}

int _fstat(int fd, struct stat *st)
{
    memset(st, 0, sizeof *st);
    if (fd == 3) { st->st_mode = S_IFREG | 0444; st->st_size = prog_end - prog_start; }
    else st->st_mode = S_IFCHR | 0600;
    return 0;
}

int _stat(const char *path, struct stat *st) { (void)path; return _fstat(3, st); }
int _isatty(int fd) { return fd >= 0 && fd <= 2; }
int _link(const char *a, const char *b) { (void)a; (void)b; errno = EPERM; return -1; }
int _unlink(const char *p) { (void)p; errno = EPERM; return -1; }
int _kill(int pid, int sig) { (void)pid; (void)sig; errno = EINVAL; return -1; }
int _getpid(void) { return 1; }
int mkdir(const char *p, mode_t m) { (void)p; (void)m; errno = EPERM; return -1; }
int rmdir(const char *p) { (void)p; errno = EPERM; return -1; }
int chdir(const char *p) { (void)p; errno = ENOENT; return -1; }
int ftruncate(int fd, off_t n) { (void)fd; (void)n; errno = EINVAL; return -1; }
char *dirname(char *p) { (void)p; return (char *)"."; }
uid_t getuid(void) { return 0; }
uid_t geteuid(void) { return 0; }
gid_t getgid(void) { return 0; }
gid_t getegid(void) { return 0; }
pid_t getppid(void) { return 0; }
DIR *opendir(const char *p) { (void)p; errno = ENOENT; return 0; }
struct dirent *readdir(DIR *d) { (void)d; return 0; }
int closedir(DIR *d) { (void)d; return 0; }

/* ---- memory ---- */
void *_sbrk(int incr)
{
    static char *brk;
    if (!brk) brk = (char *)(((uintptr_t)_end + 15u) & ~15u);
    TRACE_("sbrk", incr, brk);
    if (brk + incr > _heap_limit) { errno = ENOMEM; return (void *)-1; }
    char *old = brk;
    brk += incr;
    return old;
}

/* A mapping is a zeroed allocation; unmapping frees it, and protection is
 * ignored. OCaml 5 reserves address space with PROT_NONE and commits it with
 * mprotect, which here costs real memory, so the runtime is run with one domain
 * and small areas (see getenv below). */
void *mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off)
{
    (void)prot; (void)fd; (void)off; TRACE_("mmap", len, __builtin_return_address(0));
    if (flags & MAP_FIXED) { memset(addr, 0, len); return addr; }   /* re-map inside a reservation */
    if (addr) { errno = EINVAL; return MAP_FAILED; }
    void *p = aligned_alloc(4096, (len + 4095) & ~(size_t)4095);
    if (!p) { errno = ENOMEM; return MAP_FAILED; }
    memset(p, 0, len);
    return p;
}
int munmap(void *a, size_t n) { (void)n; free(a); return 0; }
int mprotect(void *a, size_t n, int p) { (void)a; (void)n; (void)p; return 0; }
int madvise(void *a, size_t n, int v) { (void)a; (void)n; (void)v; return 0; }
long sysconf(int name)
{
    switch (name) {
    case _SC_PAGESIZE: return 4096;
    case _SC_NPROCESSORS_CONF: case _SC_NPROCESSORS_ONLN: return 1;
    default: errno = EINVAL; return -1;
    }
}

/* OCaml's runtime reads these. RUNPARAM: one domain and a 2k-word (16 KB) minor heap, which stays in the data cache
 * (a 1 MB one costs a DDR3 line fill, ~1100 cycles, per 32 bytes allocated); and -DRUNPARAM=... to tune. */
#ifndef RUNPARAM
#define RUNPARAM "d=1,s=2k"
#endif
char *getenv(const char *name)
{
    TRACE_("getenv", name[0], name[1]);
    if (!strcmp(name, "OCAMLRUNPARAM") || !strcmp(name, "CAMLRUNPARAM"))
        return (char *)RUNPARAM;
    return 0;
}
int getentropy(void *buf, size_t n)
{
    uint8_t *p = buf;
    for (size_t i = 0; i < n; i++) p[i] = (uint8_t)(0x5A + i * 31);   /* no entropy source yet */
    return 0;
}

/* ---- time ---- */
static uint64_t cycles(void)
{
    uint32_t hi, lo, hi2;
    do {
        __asm__ volatile ("csrr %0, mcycleh" : "=r"(hi));
        __asm__ volatile ("csrr %0, mcycle" : "=r"(lo));
        __asm__ volatile ("csrr %0, mcycleh" : "=r"(hi2));
    } while (hi != hi2);
    return ((uint64_t)hi << 32) | lo;
}
int _gettimeofday(struct timeval *tv, void *tz)
{
    (void)tz;
    uint64_t us = cycles() / (CPU_HZ / 1000000u);
    tv->tv_sec = (time_t)(us / 1000000u);
    tv->tv_usec = (suseconds_t)(us % 1000000u);
    return 0;
}
clock_t _times(struct tms *t)
{
    clock_t c = (clock_t)(cycles() / (CPU_HZ / 100u));
    if (t) { t->tms_utime = c; t->tms_stime = t->tms_cutime = t->tms_cstime = 0; }
    return c;
}
int usleep(useconds_t us)
{
    uint64_t end = cycles() + (uint64_t)us * (CPU_HZ / 1000000u);
    while (cycles() < end) ;
    return 0;
}

/* ---- the rest ---- */
void _exit(int status)
{
    TRACE_("exit", status, 0);
    static const char msg[] = "\r\n[exit ";
    for (const char *p = msg; *p; p++) putch(*p);
    putch('0' + (status / 10) % 10); putch('0' + status % 10);
    putch(']'); putch('\r'); putch('\n');
    while (!(UREG(LSR) & 0x40)) ;                 /* transmitter empty */
    /* Leave the caches empty, then off, as the ROM expects: dirty D-cache lines must not
       outlive the program and land on the next one's image, and stale I-cache lines must not
       run when the next program turns the I-cache on (fence.i only invalidates it while it is
       on, so it comes before the caches go off). */
    __asm__ volatile ("csrw 0x7cc, 6");
    __asm__ volatile (".word 0x0000100f");   /* fence.i */
    __asm__ volatile ("csrci 0x7ca, 3");
    ((void (*)(void))ROM)();
    for (;;) ;
}

/* Single-thread emulated TLS: the object itself holds its pointer. */
struct emutls_object { unsigned size, align; void *ptr; const void *templ; };
void *__emutls_get_address(void *oo)
{
    struct emutls_object *o = oo;
    if (!o->ptr) {
        o->ptr = aligned_alloc(o->align > 8 ? o->align : 8, (o->size + 7u) & ~7u);
        if (o->templ) memcpy(o->ptr, o->templ, o->size); else memset(o->ptr, 0, o->size);
    }
    return o->ptr;
}

locale_t newlocale(int m, const char *l, locale_t b) { (void)m; (void)l; (void)b; return (locale_t)1; }
locale_t uselocale(locale_t l) { (void)l; return (locale_t)1; }
void freelocale(locale_t l) { (void)l; }

#ifdef TRACE
void __real_exit(int);
void __wrap_exit(int status) { TRACE_("exit()", status, __builtin_return_address(0)); __real_exit(status); }
void __real_abort(void);
void __wrap_abort(void) { TRACE_("abort", 0, __builtin_return_address(0)); __real_abort(); }
#endif

/* A pthread library for one thread, for OCaml 5's runtime on the AE350.
 *
 * The runtime is written for threads, but one domain on one core with no
 * threads of its own never waits for another: mutexes are always free,
 * condition variables are never waited on for real, and nothing is created.
 * Anything that would need a second thread fails, as it would on a machine
 * with no room for one. */
#include <pthread.h>
#include <errno.h>
#include <signal.h>
#include <stdlib.h>
#include <stdint.h>

int pthread_mutexattr_init(pthread_mutexattr_t *a) { (void)a; return 0; }
int pthread_mutexattr_destroy(pthread_mutexattr_t *a) { (void)a; return 0; }
int pthread_mutexattr_settype(pthread_mutexattr_t *a, int t) { (void)a; (void)t; return 0; }

/* A mutex is one word, LOCKED while held: locking it twice would deadlock a
 * real one, and here it is a bug worth stopping on. Anything else is free,
 * including newlib's PTHREAD_MUTEX_INITIALIZER, which is not zero. */
#define LOCKED 0x4C4F434Bu
int pthread_mutex_init(pthread_mutex_t *m, const pthread_mutexattr_t *a)
{ (void)a; *(volatile int *)m = 0; return 0; }
int pthread_mutex_destroy(pthread_mutex_t *m) { (void)m; return 0; }
int pthread_mutex_lock(pthread_mutex_t *m)
{ volatile uint32_t *l = (volatile uint32_t *)m; if (*l == LOCKED) abort(); *l = LOCKED; return 0; }
int pthread_mutex_trylock(pthread_mutex_t *m)
{ volatile uint32_t *l = (volatile uint32_t *)m; if (*l == LOCKED) return EBUSY; *l = LOCKED; return 0; }
int pthread_mutex_unlock(pthread_mutex_t *m) { *(volatile int *)m = 0; return 0; }

int pthread_condattr_init(pthread_condattr_t *a) { (void)a; return 0; }
int pthread_condattr_destroy(pthread_condattr_t *a) { (void)a; return 0; }
int pthread_condattr_setclock(pthread_condattr_t *a, clockid_t c) { (void)a; (void)c; return 0; }
int pthread_cond_init(pthread_cond_t *c, const pthread_condattr_t *a) { (void)c; (void)a; return 0; }
int pthread_cond_destroy(pthread_cond_t *c) { (void)c; return 0; }
int pthread_cond_signal(pthread_cond_t *c) { (void)c; return 0; }
int pthread_cond_broadcast(pthread_cond_t *c) { (void)c; return 0; }
/* Waiting would be forever: no other thread exists to signal. */
int pthread_cond_wait(pthread_cond_t *c, pthread_mutex_t *m) { (void)c; (void)m; abort(); }

int pthread_create(pthread_t *t, const pthread_attr_t *a, void *(*f)(void *), void *x)
{ (void)t; (void)a; (void)f; (void)x; return EAGAIN; }
int pthread_join(pthread_t t, void **r) { (void)t; (void)r; return ESRCH; }
int pthread_detach(pthread_t t) { (void)t; return ESRCH; }
int pthread_cancel(pthread_t t) { (void)t; return ESRCH; }
void pthread_exit(void *r) { (void)r; abort(); }
pthread_t pthread_self(void) { return (pthread_t)1; }
int pthread_equal(pthread_t a, pthread_t b) { return a == b; }
int pthread_getconcurrency(void) { return 1; }
int pthread_sigmask(int how, const sigset_t *s, sigset_t *o) { (void)how; (void)s; if (o) *o = 0; return 0; }

/* Attributes are accepted and ignored; cleanup handlers run only if the
 * thread is cancelled or exits, which cannot happen here. */
int pthread_attr_init(pthread_attr_t *a) { (void)a; return 0; }
int pthread_attr_destroy(pthread_attr_t *a) { (void)a; return 0; }
int pthread_attr_setstacksize(pthread_attr_t *a, size_t s) { (void)a; (void)s; return 0; }
int pthread_attr_setdetachstate(pthread_attr_t *a, int s) { (void)a; (void)s; return 0; }
void _pthread_cleanup_push(struct _pthread_cleanup_context *c, void (*f)(void *), void *a)
{ c->_routine = f; c->_arg = a; }
void _pthread_cleanup_pop(struct _pthread_cleanup_context *c, int execute)
{ if (execute) c->_routine(c->_arg); }

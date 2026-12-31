// Platform layer: the host services whose system interface is Linux / Bionic's (Android arm64).
// Everything else in engine/host is plain POSIX and C. plat_android.c is the Bionic side (peanuts-docs/development/android/PORTING.md lists each call and its replacement). A service Android does not have yet
// logs a [RED] line once and fails the way the failing call would, so the caller's existing fallback runs.
#pragma once
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>
#include <time.h>
#if defined(__APPLE__) && defined(__aarch64__)
#include <TargetConditionals.h>
#include <ucontext.h>
#define PLAT_APPLE 1
#define PLAT_ANDROID 0
#define PLAT_MAC (!TARGET_OS_IPHONE)
#define PLAT_IOS (TARGET_OS_IPHONE)
#elif defined(__ANDROID__) && defined(__aarch64__)
#include <ucontext.h>
#define PLAT_APPLE 0
#define PLAT_ANDROID 1
#define PLAT_MAC 0
#define PLAT_IOS 0
#else
#error "the host runs on Android arm64 or Apple arm64"
#endif
// Apple: every function is a static inline wrapper in plat_apple.h; Android: plat_android.c
#define PLAT_FN

// ---- Compatibilidad Linux/Bionic -> Apple (tanda 11) ----
// El núcleo de Peanuts usa llamadas Linux sin guarda en unos pocos sitios
// (gettid, MAP_NORESERVE, pipe2, accept4): en iOS no existen y la
// compilación caía. Equivalentes Apple con la misma semántica usada.
#if PLAT_APPLE
#include <fcntl.h>
#include <netinet/tcp.h>
#include <sched.h>
#include <strings.h>
#include <sys/mman.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <unistd.h>
// getpagesize: con _XOPEN_SOURCE=700, unistd.h de Darwin lo esconde
// (bloque «Removed in Issue 6», _POSIX_C_SOURCE < 200112) y
// _DARWIN_C_SOURCE no lo reexpone. El símbolo sí está en libSystem;
// se declara aquí, que es por donde pasan todos sus usos (CI #31).
int getpagesize(void);
#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0   // Darwin no lo tiene: es la opción SO_NOSIGPIPE por socket
#endif
#ifndef TCP_KEEPIDLE
#define TCP_KEEPIDLE TCP_KEEPALIVE   // mismo ajuste, nombre Darwin
#endif
#ifndef ENOKEY
#define ENOKEY 126   // errno Linux, solo como centinela
#endif
// clock_nanosleep no existe en Darwin: abstime se convierte a relativo
// contra el mismo reloj; el resto es nanosleep tal cual.
#ifndef TIMER_ABSTIME
#define TIMER_ABSTIME 1
#endif
static inline int plat_clock_nanosleep(clockid_t c, int flags, const struct timespec *req, struct timespec *rem) {
    if (!req) return EFAULT;
    if (req->tv_nsec < 0 || req->tv_nsec >= 1000000000L) return EINVAL;
    if (!(flags & TIMER_ABSTIME)) return nanosleep(req, rem) ? errno : 0;
    struct timespec now, rel;
    if (clock_gettime(c, &now)) return errno;
    /* Capar antes de restar: req->tv_sec extremo desbordaba con signo. */
    if (req->tv_sec < now.tv_sec - 1) return 0;   /* extremo negativo: restar desbordaba con signo */
    rel.tv_sec = (req->tv_sec - now.tv_sec > 31536000) ? 31536000 : req->tv_sec - now.tv_sec;
    rel.tv_nsec = req->tv_nsec - now.tv_nsec;
    if (rel.tv_nsec < 0) { rel.tv_nsec += 1000000000L; rel.tv_sec--; }
    if (rel.tv_sec < 0) return 0;
    return nanosleep(&rel, rem) ? errno : 0;
}
#define clock_nanosleep(c, flags, req, rem) plat_clock_nanosleep((c), (flags), (req), (rem))
#ifndef MAP_NORESERVE
#define MAP_NORESERVE 0   // Darwin no reserva swap: PROT_NONE ya es solo espacio de direcciones
#endif
#ifndef MAP_ANONYMOUS
#define MAP_ANONYMOUS MAP_ANON
#endif
static inline int plat_gettid(void) {
    uint64_t tid = 0;
    pthread_threadid_np(NULL, &tid);
    return (int)tid;
}
#define gettid() plat_gettid()
static inline int plat_pipe2(int fds[2], int flags) {
    if (!fds || (flags & ~(O_CLOEXEC | O_NONBLOCK))) { errno = EINVAL; return -1; }   /* como Linux */
    if (pipe(fds) != 0) return -1;
    /* fcntl sin comprobar (como plat_accept4 en la ronda 1): un
     * O_NONBLOCK no aplicado dejaba el pipe bloqueante contra lo
     * que el llamante espera de pipe2. */
    for (int i = 0; i < 2; i++) {
        if ((flags & O_CLOEXEC) && fcntl(fds[i], F_SETFD, FD_CLOEXEC) != 0) goto fail;
        if (flags & O_NONBLOCK) {
            int fl = fcntl(fds[i], F_GETFL, 0);
            if (fl < 0 || fcntl(fds[i], F_SETFL, fl | O_NONBLOCK) != 0) goto fail;
        }
    }
    return 0;
fail: { int e = errno; close(fds[0]); close(fds[1]); errno = e; return -1; }
}
#define pipe2(fds, flags) plat_pipe2((fds), (flags))
#ifndef SOCK_CLOEXEC
#define SOCK_CLOEXEC 0x80000   // valor Linux; lo leen plat_socket/plat_accept4, nunca el kernel Darwin
#endif
#ifndef SOCK_NONBLOCK
#define SOCK_NONBLOCK 0x800    // valor Linux; lo leen plat_socket/plat_accept4, nunca el kernel Darwin
#endif
/* SO_NOSIGPIPE comprobado: MSG_NOSIGNAL es 0 en Darwin (arriba), así
 * que sin esta opción un send a un peer cerrado mata el proceso con
 * SIGPIPE en vez de devolver EPIPE al guest. Si no se puede poner, el
 * socket no se entrega: fallar al crear es veraz, morir al enviar no. */
static inline int plat_sock_nosigpipe(int s) {
    int one = 1;
    return setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
}
/* socket() con los bits Linux en el tipo (pn_net: SOCK_CLOEXEC|
 * SOCK_NONBLOCK): Darwin no los conoce como flags de tipo, así que
 * pasarlos tal cual o rechaza la creación o los ignora y el socket
 * queda bloqueante contra lo que pn_net espera (connect sin
 * EINPROGRESS, esperas por pn_wait_fd que nunca llegan a correr).
 * Se quitan del tipo y se aplican con fcntl, comprobado, como
 * plat_accept4; y todo socket creado por aquí lleva SO_NOSIGPIPE,
 * que cubre también los send de pn_ssl sobre el mismo descriptor. */
static inline int plat_socket(int domain, int type, int protocol) {
    if (type & ~(0xff | SOCK_CLOEXEC | SOCK_NONBLOCK)) { errno = EINVAL; return -1; }
    int s = socket(domain, type & 0xff, protocol);
    if (s < 0) return -1;
    if (plat_sock_nosigpipe(s) != 0) goto fail;
    if ((type & SOCK_CLOEXEC) && fcntl(s, F_SETFD, FD_CLOEXEC) != 0) goto fail;
    if (type & SOCK_NONBLOCK) {
        int fl = fcntl(s, F_GETFL, 0);
        if (fl < 0 || fcntl(s, F_SETFL, fl | O_NONBLOCK) != 0) goto fail;
    }
    return s;
fail: { int e = errno; close(s); errno = e; return -1; }
}
#define socket(domain, type, protocol) plat_socket((domain), (type), (protocol))
static inline int plat_accept4(int s, struct sockaddr *addr, socklen_t *len, int flags) {
    int c = accept(s, addr, len);
    if (c < 0) return -1;
    /* El aceptado no hereda de forma garantizada el SO_NOSIGPIPE del
     * que escucha: se pone aquí, comprobado, como en plat_socket. */
    if (plat_sock_nosigpipe(c) != 0) {
        int e = errno; close(c); errno = e; return -1;
    }
    /* fcntl sin comprobar: si O_NONBLOCK no se aplicaba, el socket
     * aceptado quedaba bloqueante contra lo que pn_net espera de
     * él (EAGAIN + pn_wait_fd con su SO_RCVTIMEO) y el hilo guest
     * se colgaba en el primer recv sin datos. */
    if ((flags & SOCK_CLOEXEC) && fcntl(c, F_SETFD, FD_CLOEXEC) != 0) {
        int e = errno; close(c); errno = e; return -1;
    }
    if (flags & SOCK_NONBLOCK) {
        int fl = fcntl(c, F_GETFL, 0);
        if (fl < 0 || fcntl(c, F_SETFL, fl | O_NONBLOCK) != 0) {
            int e = errno; close(c); errno = e; return -1;
        }
    }
    return c;
}
#define accept4(s, addr, len, flags) plat_accept4((s), (addr), (len), (flags))
// MAP_FIXED_NOREPLACE (Linux) no existe en Darwin: vm_allocate con
// VM_FLAGS_FIXED y sin OVERWRITE falla si el rango está ocupado, que es
// la misma semántica que usa el buscador de hueco de peanuts.c.
// Ojo: mach_vm_* no sirve en iOS — el SDK de iPhone no trae
// <mach/mach_vm.h> (upstream lo guarda con !TARGET_OS_IPHONE); las
// clásicas vm_* sí están declaradas vía <mach/mach.h> (mach/vm_map.h)
// y son las que usa el código iOS de nxnative. CI #25.
#include <mach/mach.h>
static inline void *plat_mmap_fixed_noreplace(void *at, size_t size) {
    if (!size) return MAP_FAILED;
    vm_address_t a = (vm_address_t)at;
    if (vm_allocate(mach_task_self(), &a, (vm_size_t)size, VM_FLAGS_FIXED) != KERN_SUCCESS)
        return MAP_FAILED;
    if (vm_protect(mach_task_self(), a, (vm_size_t)size, FALSE,
                        VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS) {
        vm_deallocate(mach_task_self(), a, (vm_size_t)size);
        return MAP_FAILED;
    }
    return (void *)a;
}
#endif

// ---- Object file conventions (Mach-O vs ELF) ----
// A table the host collects at load time (hle.h HLE_FORCE, the swhle and swnvn tables): a Mach-O section in __DATA, an ELF section bounded by __start_ / __stop_
#if PLAT_APPLE
#define PLAT_TABLE(name) __attribute__((used, section("__DATA," #name)))
#else
#define PLAT_TABLE(name) __attribute__((used, retain, section(#name)))
#endif
// The table's bytes and size; NULL when the image has none
PLAT_FN const void *plat_table(const char *name, unsigned long *size);
// A C symbol in inline assembly text (Mach-O prefixes an underscore), and its page / page offset relocations
#if PLAT_APPLE
#define PLAT_ASM_SYM(s) "_" #s
#define PLAT_ASM_PAGE(s) "_" #s "@PAGE"
#define PLAT_ASM_PAGEOFF(s) "_" #s "@PAGEOFF"
#define PLAT_ASM_HIDDEN ".private_extern"
#else
#define PLAT_ASM_SYM(s) #s
#define PLAT_ASM_PAGE(s) #s
#define PLAT_ASM_PAGEOFF(s) ":lo12:" #s
#define PLAT_ASM_HIDDEN ".hidden"
#endif

// ---- Time ----
// The monotonic clock in its native unit (Apple: mach_absolute_time ticks; Android: CLOCK_MONOTONIC ns) and the ratio to nanoseconds
typedef struct { uint32_t numer, denom; } plat_timebase_t;
PLAT_FN uint64_t plat_abs_time(void);
PLAT_FN void plat_timebase(plat_timebase_t *tb);
PLAT_FN void plat_wait_until(uint64_t abs);   // sleep until plat_abs_time() reaches abs
PLAT_FN uint64_t plat_clock_ns(clockid_t c);   // clock_gettime in nanoseconds (CLOCK_MONOTONIC, CLOCK_THREAD_CPUTIME_ID, ...)
PLAT_FN int64_t plat_process_age_ns(void);    // how long ago the process was created (wall clock); -1 unknown
// Condition variables whose deadlines are CLOCK_MONOTONIC absolute times
// (hle_thread.c's guest waits, hle_fontll.c, peanuts_amiibo.c): Android
// picks the clock with pthread_condattr_setclock, which Darwin does not
// have — its pthread_cond_timedwait always takes the wall clock, so a
// monotonic deadline handed to it is already past and every wait times
// out at once. On Apple the wait converts the deadline to the time left
// on the same monotonic clock and waits relatively
// (pthread_cond_timedwait_relative_np, as nxnative's Apple half does);
// the wall clock being set mid-wait cannot move it, which is the whole
// point of the monotonic clock here. Same returns as
// pthread_cond_timedwait (0, ETIMEDOUT, ...); a deadline already past
// is ETIMEDOUT without waiting, as there.
static inline int plat_cond_init_mono(pthread_cond_t *cv) {
    if (!cv) return EINVAL;
#if PLAT_APPLE
    return pthread_cond_init(cv, NULL);
#else
    pthread_condattr_t a; pthread_condattr_init(&a);
    pthread_condattr_setclock(&a, CLOCK_MONOTONIC);
    int r = pthread_cond_init(cv, &a); pthread_condattr_destroy(&a);
    return r;
#endif
}
static inline int plat_cond_timedwait_mono(pthread_cond_t *cv, pthread_mutex_t *mu, const struct timespec *abstime) {
    if (!cv || !mu) return EINVAL;
#if PLAT_APPLE
    if (!abstime || abstime->tv_nsec < 0 || abstime->tv_nsec >= 1000000000L)
        return EINVAL;   /* abstime inválido: rel salía con tv_nsec fuera de rango */
    struct timespec now, rel;
    clock_gettime(CLOCK_MONOTONIC, &now);
    if (abstime->tv_sec < now.tv_sec - 1) return ETIMEDOUT;   /* idem, extremo negativo */
    rel.tv_sec = (abstime->tv_sec - now.tv_sec > 31536000) ? 31536000 : abstime->tv_sec - now.tv_sec;
    rel.tv_nsec = abstime->tv_nsec - now.tv_nsec;
    if (rel.tv_nsec < 0) { rel.tv_nsec += 1000000000L; rel.tv_sec--; }
    if (rel.tv_sec < 0) return ETIMEDOUT;
    return pthread_cond_timedwait_relative_np(cv, mu, &rel);
#else
    return pthread_cond_timedwait(cv, mu, abstime);
#endif
}

// ---- Memory ----
// Copies through the kernel: a page unmapped or protected fails instead of faulting (vm_read_overwrite / vm_write; process_vm_readv / writev). 0 = every byte copied
PLAT_FN int plat_mem_read(uint64_t addr, void *out, size_t len);
PLAT_FN int plat_mem_write(uint64_t addr, const void *src, size_t len);
// The mapping that holds addr: its start, size and PROT_* bits; -1 when addr is not mapped
PLAT_FN int plat_mem_region(uint64_t addr, uint64_t *start, uint64_t *size, int *prot);
// A second mapping of [addr, addr + len) sharing its pages, read-write (cheat writes to code, the probe write watch); NULL when not possible
PLAT_FN void *plat_mem_alias(void *addr, size_t len);
// the same at a fixed address: [at, at + len) becomes a read-write view of [addr, addr + len), replacing what was mapped there (svcMapProcessMemory); 0 = mapped
PLAT_FN int plat_mem_alias_at(void *at, void *addr, size_t len);
// size bytes of inaccessible memory a second view can later be made of (Android: a memfd mapped PROT_NONE, the module arena of a run with a hook module,
// peanuts-docs/development/android/PORTING.md step 8; Apple: anonymous memory, which vm_remap aliases as it is); mprotect opens its pages. NULL when it cannot be had
PLAT_FN void *plat_mem_reserve_shared(size_t size);
PLAT_FN void plat_icache_invalidate(void *p, size_t len);
PLAT_FN size_t plat_page_size(void);
// The guest address block: size bytes of inaccessible address space, no memory (Apple: anywhere; Android: at 0x4000000000 when free, always below 1 << 39); NULL when it cannot be had
PLAT_FN void *plat_mem_reserve(size_t size);
PLAT_FN int64_t plat_footprint_bytes(void);   // the memory this process is charged with (Apple phys_footprint, Android resident set); -1 unknown
// The guest block's name in /proc/self/maps for [p, p + n) after a fixed map replaced part of it (Android: anonymous mappings merge again only with neighbours of the same name;
// Apple: nothing to do)
PLAT_FN void plat_mem_name_guest(void *p, size_t n);
// The process's memory maps (Android: lines of /proc/self/maps) and the most it may have (*max: vm.max_map_count); -1 unknown (Apple). Reads into a stack buffer, no
// allocation: it also answers when the process is at the limit
PLAT_FN int plat_maps_count(int *max);
// A private allocation zone (Unreal's heap): its own accounting on Apple, the process heap elsewhere
typedef struct plat_zone plat_zone_t;
PLAT_FN plat_zone_t *plat_zone_create(const char *name);
PLAT_FN void *plat_zone_malloc(plat_zone_t *z, size_t n);
PLAT_FN void *plat_zone_memalign(plat_zone_t *z, size_t align, size_t n);
PLAT_FN void *plat_zone_realloc(plat_zone_t *z, void *p, size_t n);
PLAT_FN void plat_zone_free(plat_zone_t *z, void *p);
PLAT_FN void plat_zone_pressure_relief(plat_zone_t *z);   /* r260 (04-1): alivio de una zona, no de la por defecto */
PLAT_FN size_t plat_malloc_size(const void *p);
PLAT_FN size_t plat_malloc_good_size(size_t n);   // the size an allocation of n bytes really gets
// A pointer-keyed table (CFDictionary on Apple)
typedef struct plat_ptrmap plat_ptrmap_t;
PLAT_FN plat_ptrmap_t *plat_ptrmap_create(void);
PLAT_FN void *plat_ptrmap_get(plat_ptrmap_t *m, const void *k);
PLAT_FN void plat_ptrmap_set(plat_ptrmap_t *m, const void *k, void *v);
PLAT_FN void plat_ptrmap_remove(plat_ptrmap_t *m, const void *k);

// ---- Guest thread slots ----
// The rewriter (patch_nso.py) turns the guest's x18, tpidr_el0 and tpidrro_el0 into four per-thread slots, which its code reaches as <thread base> + <key page entry>.
// Apple: the base is tpidrro_el0 (the pthread TSD array) and each slot a pthread key, the entry key × 8. Android (--target android): the base is the block Bionic's
// TLS_SLOT_APP holds (tpidr_el0 + 0x10), the entry the slot's offset in it (peanuts-docs/development/android/PORTING.md "Thread slots")
enum { PLAT_SLOT_K18, PLAT_SLOT_KTLS, PLAT_SLOT_KTLR, PLAT_SLOT_KGATE, PLAT_SLOT_N };
PLAT_FN void plat_slots_init(void);                          // once, before the first module is mapped
PLAT_FN uint64_t plat_slot_key_entry(unsigned slot);         // what the loader writes into a module's key page for this slot
PLAT_FN void plat_slot_check(uint64_t k18_entry);            // the main thread reaches the K18 slot through that entry, as the rewritten code will (dies otherwise)
typedef struct { void *slot18, *slottls, *slottlr, *slotgate; } plat_slots_t;   // Android only: = PLAT_SLOT_* order (the key page entries are offsets into it)
#if PLAT_APPLE
// Apple has NO slot block: each slot IS a pthread key in the TSD array the
// rewritten code indexes directly (tpidrro_el0 + key*8, patch_nso --target
// apple; nxnative loader.c create_keys/tsd_check). A heap block behind one
// key (the old plat_apple.c) made guest x18/TLS/TLR/gate read and write
// TSD[0..3] -- pthread's own slots -- while the host read the block: the
// two sides never saw each other. Reads go straight to the TSD array (no
// allocation, no pthread_getspecific: signal handlers read the slots);
// writes use pthread_setspecific so the key's bookkeeping stays the
// library's. plat_slot_value/store take a PLAT_SLOT_* index.
#define PLAT_SLOT_Ktls PLAT_SLOT_KTLS   // dm_slot_get(tls) pastes K##tls
#define PLAT_SLOT_Ktlr PLAT_SLOT_KTLR
#define PLAT_SLOT_Kgate PLAT_SLOT_KGATE
PLAT_FN void *plat_slot_value(unsigned slot);
PLAT_FN int plat_slot_store(unsigned slot, void *v);
#define dm_slot_get(s) plat_slot_value(PLAT_SLOT_K##s)
#define dm_slot_set(s, v) plat_slot_store(PLAT_SLOT_K##s, (void *)(v))
#else
plat_slots_t *plat_slots_own(void);   // this thread's block, made on first use and freed when the thread exits
static inline plat_slots_t *plat_slots_peek(void) { void **tp; __asm__ volatile("mrs %0, tpidr_el0" : "=r"(tp)); return (plat_slots_t *)tp[2]; }
static inline plat_slots_t *plat_slots(void) { plat_slots_t *s = plat_slots_peek(); return s ? s : plat_slots_own(); }
// A read never allocates (signal handlers read the slots) and gives NULL on a thread that never set one
#define dm_slot_get(s) (plat_slots_peek() ? plat_slots_peek()->slot##s : NULL)
#define dm_slot_set(s, v) (plat_slots()->slot##s = (void *)(v), 0)
#endif

// ---- Threads ----
// Another thread of this process, by its kernel identity (Apple: mach port; Android: kernel thread ID)
typedef uintptr_t plat_thread_t;
PLAT_FN plat_thread_t plat_thread_of(pthread_t t);
PLAT_FN plat_thread_t plat_thread_self(void);   // a reference the caller may drop with plat_thread_self_release
PLAT_FN void plat_thread_self_release(plat_thread_t t);
PLAT_FN void plat_thread_set_name(const char *name);   // this thread's name (Linux keeps 15 bytes of it; Android: printable ASCII, plat_thread_name.h)
// Registers of a suspended thread (the subset the host reads)
typedef struct { uint64_t x[29], fp, lr, sp, pc, cpsr; } plat_regs_t;
// Stop a thread where it is and read its registers. Between suspend and resume only memory reads may run (the stopped thread may hold any lock): no malloc, no stdio
PLAT_FN int plat_thread_suspend(plat_thread_t t);   // 0 = stopped
PLAT_FN int plat_thread_get_regs(plat_thread_t t, plat_regs_t *r);   // 0 = read (the thread is suspended)
PLAT_FN void plat_thread_resume(plat_thread_t t);
// Scheduler state (TH_STATE_* numbering: 1 running, 3 waiting, …; -1 unknown) and CPU time in µs (user + system; -1 unknown)
PLAT_FN void plat_thread_stack(uint64_t *top, uint64_t *size);   // this thread's stack: its highest address and its size
PLAT_FN int plat_thread_run_state(plat_thread_t t);
PLAT_FN int64_t plat_thread_cpu_us(plat_thread_t t);
// Every thread of the process; the list is released with plat_threads_release (Apple's ports are counted references)
PLAT_FN int plat_threads(plat_thread_t **list, unsigned *n);
PLAT_FN void plat_threads_release(plat_thread_t *list, unsigned n);
// Quality of service classes, with Darwin's values (logs print them as before)
typedef enum { PLAT_QOS_UNSPECIFIED = 0x00, PLAT_QOS_UTILITY = 0x11, PLAT_QOS_USER_INITIATED = 0x19, PLAT_QOS_USER_INTERACTIVE = 0x21 } plat_qos_t;
PLAT_FN int plat_qos_set_self(plat_qos_t q);   // 0 = set
PLAT_FN plat_qos_t plat_qos_of(pthread_t t);
PLAT_FN void *plat_qos_override_start(pthread_t t, plat_qos_t q);   // lend a thread a class until _end (NULL when not possible)
PLAT_FN void plat_qos_override_end(void *ov);
// A counting semaphore with a timed wait (dispatch_semaphore on Apple)
typedef struct plat_sem plat_sem_t;
PLAT_FN plat_sem_t *plat_sem_create(long value);
PLAT_FN void plat_sem_signal(plat_sem_t *s);
PLAT_FN int plat_sem_wait_ns(plat_sem_t *s, int64_t ns);   // 0 = taken; ns < 0 waits for ever
PLAT_FN void plat_sem_destroy(plat_sem_t *s);
PLAT_FN int plat_cond_timedwait_rel(pthread_cond_t *cv, pthread_mutex_t *mu, const struct timespec *rel);   // pthread_cond_timedwait for a relative time
// A serial work queue: jobs run one after another on a host thread, in the order they were queued
typedef struct plat_queue plat_queue_t;
PLAT_FN plat_queue_t *plat_queue_create(const char *name);
PLAT_FN void plat_queue_async(plat_queue_t *q, void (*fn)(void *), void *ctx);
PLAT_FN void plat_queue_drain(plat_queue_t *q);   // returns once every job queued so far has run
PLAT_FN void plat_after_ns(uint64_t ns, void (*fn)(void *), void *ctx);   // fn(ctx) on a host thread after ns
PLAT_FN void plat_on_signal(int sig, void (*fn)(void *), void *ctx);       // fn(ctx) on a host thread when sig arrives (its default action is ignored)

// ---- Signal contexts ----
// Registers of a signal handler's ucontext_t (crash.c, probe.c, the pause signal of hle_thread.c)
#if !PLAT_APPLE
#include <asm/sigcontext.h>
#endif
struct fpsimd_context *plat_uc_fpsimd(ucontext_t *uc);
uint64_t plat_uc_esr(ucontext_t *uc);
#if PLAT_APPLE
#define PLAT_UC_X(uc, i) ((uc)->uc_mcontext->__ss.__x[i])
#define PLAT_UC_FP(uc) ((uc)->uc_mcontext->__ss.__fp)
#define PLAT_UC_LR(uc) ((uc)->uc_mcontext->__ss.__lr)
#define PLAT_UC_SP(uc) ((uc)->uc_mcontext->__ss.__sp)
#define PLAT_UC_PC(uc) ((uc)->uc_mcontext->__ss.__pc)
#define PLAT_UC_CPSR(uc) ((uc)->uc_mcontext->__ss.__cpsr)
#define PLAT_UC_V(uc) ((uc)->uc_mcontext->__ns.__v)
#define PLAT_UC_FPSR(uc) ((uc)->uc_mcontext->__ns.__fpsr)
#define PLAT_UC_FPCR(uc) ((uc)->uc_mcontext->__ns.__fpcr)
#else
#define PLAT_UC_X(uc, i) ((uc)->uc_mcontext.regs[i])
#define PLAT_UC_FP(uc) ((uc)->uc_mcontext.regs[29])
#define PLAT_UC_LR(uc) ((uc)->uc_mcontext.regs[30])
#define PLAT_UC_SP(uc) ((uc)->uc_mcontext.sp)
#define PLAT_UC_PC(uc) ((uc)->uc_mcontext.pc)
#define PLAT_UC_CPSR(uc) ((uc)->uc_mcontext.pstate)
#define PLAT_UC_V(uc) (plat_uc_fpsimd(uc)->vregs)
#define PLAT_UC_FPSR(uc) (plat_uc_fpsimd(uc)->fpsr)
#define PLAT_UC_FPCR(uc) (plat_uc_fpsimd(uc)->fpcr)
#endif
#define PLAT_UC_ESR(uc) plat_uc_esr(uc)

// ---- Files ----
PLAT_FN int plat_fd_path(int fd, char *out, size_t n);   // the path an open descriptor names; 0 = found
PLAT_FN int plat_clone_tree(const char *from, const char *to);   // copy-on-write copy of a tree (clonefile); -1 with errno
// Apple swaps a and b atomically (RENAME_SWAP; b's old content ends in a). Android brings b to a's content in place under a roll-forward journal and leaves a
// empty, not holding b's old content. -1 with errno: b unchanged. -2 (Android): failed after the journal marker; keep a, plat_swap_recover finishes it
PLAT_FN int plat_rename_swap(const char *a, const char *b);
PLAT_FN void plat_swap_recover(const char *b);                    // at mount or before a commit: finish a plat_rename_swap a crash or failure interrupted (Android); nothing elsewhere
PLAT_FN int plat_clone_changed(const char *from, const char *base, const char *to);
PLAT_FN int plat_update_tree(const char *from, const char *to);

// Extended attributes of the path itself (never followed); an absent one fails with errno PLAT_ENOATTR
PLAT_FN ssize_t plat_getxattr(const char *path, const char *name, void *buf, size_t n);
PLAT_FN int plat_setxattr(const char *path, const char *name, const void *buf, size_t n);
PLAT_FN int plat_removexattr(const char *path, const char *name);
#if PLAT_APPLE
#define PLAT_ENOATTR ENOATTR
#else
#define PLAT_ENOATTR ENODATA
#endif

// ---- Device ----
PLAT_FN void plat_device_model(char *out, size_t n);   // "Mac15,3", "iPhone16,1", the Android product model; "" unknown
PLAT_FN void plat_build_commit(char *out, size_t n);   // the commit the packer stamped into the app; unchanged when there is none

// ---- SHA-256 (CommonCrypto on Apple, a small implementation in plat_android.c) ----
typedef struct { uint64_t ctx[16]; } plat_sha256_t;   // room for CC_SHA256_CTX and for plat_android.c's state
PLAT_FN void plat_sha256_init(plat_sha256_t *c);
PLAT_FN void plat_sha256_update(plat_sha256_t *c, const void *p, size_t n);
PLAT_FN void plat_sha256_final(uint8_t out[32], plat_sha256_t *c);
PLAT_FN void plat_sha256(const void *p, size_t n, uint8_t out[32]);

// A stable sort (BSD mergesort)
PLAT_FN int plat_sort_stable(void *base, size_t n, size_t size, int (*cmp)(const void *, const void *));


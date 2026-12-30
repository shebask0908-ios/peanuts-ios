// The host side of local wireless over IP (hle_coop.h): the one co-op node of the process and the glue the nn::ldn / nn::socket hooks share.
#include "hle.h"
#include "dm.h"
#include "hle_coop.h"
#include "../peanuts/peanuts_local.h"   // pn_local_ipv4_at, the devices' own addresses out of the co-op log lines
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#if defined(__unix__) || defined(__APPLE__)
size_t strnlen(const char *, size_t);   /* r198 (04-7): -std=c11 estricto no la declara sin feature macros */
#endif
#if NX_COOP_VENDOR
void dm_guest_sleep_ns(int64_t ns);   // hle_thread.c

static _Atomic uint64_t g_ldn_binding;
static coop_node *g_node;
static pthread_once_t g_node_once = PTHREAD_ONCE_INIT;
static _Atomic(coop_node *) g_node_made;   // the node once node_make has run, for readers that must not make it (dm_coop_node_made)
void dm_coop_set_event(void *ev) { atomic_store(&g_ldn_binding, ev ? hle_system_event_binding(ev) : 0); }
// run logs are shared on issues, so the devices' own network addresses do not go into them (pn_local_ipv4_at); written in pieces as LOG
// writes a line (dm.h), with no buffer of its own: the module's line already takes 640 bytes of a guest thread's stack (coop_logf)
static void c_log(void *u, const char *line) {
    (void)u;
    if (!line) line = "(null)";   // r91: strncmp below dereferenced a null line
    flockfile(stderr);
    int red = !strncmp(line, "[RED] ", 6);   // a red line stays one: [RED] first, as every red line
    fputs(red ? "[dm] [RED] coop: " : "[dm] coop: ", stderr);
    if (red) line += 6;
    /* r126 (04-8): una linea enorme del modulo inundaba el log sin
     * cota; se corta a 4 KiB con marca. */
    /* r129 (04-5): la cota contaba iteraciones, pero cada IPv4
     * sustituida emite 5 bytes: el limite real pasaba de 4096.
     * Contar bytes emitidos. */
    size_t emitidos = 0;
    for (const char *p = line; *p && emitidos < 4096;) {
        size_t n = pn_local_ipv4_at(line, p);
        /* r120 (04-4): un salto/control dentro de la linea del modulo
         * forjaba lineas [dm] propias en el log compartido. */
        if (n) { if (emitidos + 5 > 4096) break; fputs("<lan>", stderr); p += n; emitidos += 5; }
        else { unsigned char ch = (unsigned char)*p++; fputc(ch < 0x20 || ch == 0x7f ? '?' : ch, stderr); emitidos++; }
    }
    if (*p) fputs("...[truncated]", stderr);   /* r129 (04-5): queda linea sin emitir */
    fputc('\n', stderr);
    funlockfile(stderr);
}

static void c_sleep(void *u, int64_t ns) { (void)u; dm_guest_sleep_ns(ns); }
static void c_state(void *u, int st) { (void)u; (void)st; uint64_t binding = atomic_load(&g_ldn_binding); if (binding) hle_signal_system_event_binding(binding); }   // no log line, the module logs its state changes (cldn_set_state)
static const char *c_build(void *u) { (void)u; return dm_main_build(); }
// the gameplay mods of this start as the launcher fingerprints them (DM_COOP_MODS=<16 hex digits>: its RomFS mods, code mods and cheats); 0, "none",
// when the line is missing or not 16 hex digits. Peers compare it at the join and refuse another value
static uint64_t c_mods(void *u, char *what, size_t n) {
    (void)u; const char *e = getenv("DM_COOP_MODS");
    if (e && strnlen(e, 257) > 256) e = "largo";   /* r198 (04-7): recorte/strlen escaneaban un env enorme entero en cada join por 16 hex; invalida en [RED] como la basura */
    /* r152 (04-4): sin recorte, el CRLF de env.txt invalidaba la huella. */
    if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; }
    size_t en = e ? strlen(e) : 0;
    while (en && (e[en - 1] == ' ' || e[en - 1] == '\t' || e[en - 1] == '\r' || e[en - 1] == '\n')) en--;
    int valido = en == 16 && strspn(e, "0123456789abcdefABCDEF") >= 16;
    /* r188 (04-1): una huella puesta pero invalida (no 16 hex) caia
     * a 0/"" como si no hubiera huella, en silencio: los peers
     * comparaban contra "sin huella" sin decir que la pedida no
     * valia. Acotado: c_mods puede llamarse por join. */
    if (en && !valido) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] coop: DM_COOP_MODS is not 16 hex digits: treated as no mods fingerprint"); }
    uint64_t v = valido ? strtoull(e, NULL, 16) : 0;
    /* r126 (04-8): un fingerprint valido de todo ceros daba v=0 y
     * what="" igual que no traer fingerprint: los peers no podian
     * distinguir "mods con huella cero" de "sin huella". */
    if (what && n) snprintf(what, n, "%s", valido ? "DM_COOP_MODS" : "");
    return v;
}

// DM_COOP unset, empty, "off" or "0": no node and no log line, so a run without it is the run it was before. The adapter does not echo the value; the dependency's diagnostics can contain addresses and room codes, so redact logs before sharing
static void node_make(void) {
    const char *e = getenv("DM_COOP");
    if (e && strnlen(e, 257) > 256) { LOG("[RED] coop: DM_COOP is set but not valid (auto[:port] | join:<IPv4>[:port] | host:<port>): no co-op node, local wireless stays off"); return; }   /* r198 (04-7): idem, y coop_env_node relee el env entero: no se le llama con un valor enorme */
    /* r120 (04-4): "false" caia en el intento de nodo y la linea
     * roja de DM_COOP invalido, como si se hubiera pedido coop. */
    /* r152 (04-4): "off\r\n"/"0\r\n" no se reconocia como apagado
     * e intentaba crear nodo. Solo-espacios = no puesto. */
    const char *ev = e;
    if (ev) { while (*ev == ' ' || *ev == '\t' || *ev == '\r' || *ev == '\n') ev++; }
    size_t en = ev ? strlen(ev) : 0;
    while (en && (ev[en - 1] == ' ' || ev[en - 1] == '\t' || ev[en - 1] == '\r' || ev[en - 1] == '\n')) en--;
    if (!en || (en == 3 && !strncmp(ev, "off", 3)) || (en == 1 && ev[0] == '0') || (en == 5 && !strncmp(ev, "false", 5))) return;
    coop_hooks h; memset(&h, 0, sizeof h);
    h.log = c_log; h.sleep_ns = c_sleep; h.on_state = c_state; h.build = c_build; h.mods = c_mods;
    g_node = coop_env_node(&h);
    atomic_store(&g_node_made, g_node);   // dm_coop_node_made
    if (g_node) LOG("coop: co-op node up (DM_COOP set), main build %.16s", dm_main_build());
    else LOG("[RED] coop: DM_COOP is set but not valid (auto[:port] | join:<IPv4>[:port] | host:<port>): no co-op node, local wireless stays off");
}
coop_node *dm_coop_node(void) { pthread_once(&g_node_once, node_make); return g_node; }
// the node if the host has made it, else NULL, and never makes it: a reader from the app's side (engine/peanuts/peanuts_local.c) may ask before the
// start's environment holds DM_COOP, and dm_coop_node's pthread_once would then settle on "no node" for the whole run
coop_node *dm_coop_node_made(void) { return atomic_load(&g_node_made); }
int dm_coop_vfd(int fd) { coop_node *n = dm_coop_node(); return n && fd >= COOP_FD_BASE && coop_vnet_is(n, fd); }
// the module numbers socket errors as FreeBSD does (coop.h), the game reads them as Horizon numbers them, as Linux does (hle_net.c SK_ENETDOWN).
// 1..34 are the same in both; FreeBSD's socket range 35..65 (EAGAIN .. EHOSTUNREACH) becomes Linux's, so an empty nonblocking receive is 11, not 35 (Linux's EDEADLK)
static int bsd_to_linux(int e) {
    static const unsigned char lx[31] = {11, 115, 114, 88, 89, 90, 91, 92, 93, 94, 95, 96, 97, 98, 99, 100, 101, 102, 103, 104, 105, 106, 107, 108, 109, 110, 111, 40, 36, 112, 113};
    return e >= 35 && e <= 65 ? lx[e - 35] : e >= 1 && e <= 34 ? e : 5;   /* r134 (04-2): un errno fuera de 1..65 pasaba tal cual al guest (100000 no es ningun errno) */
}
/* r91: -r overflowed at INT64_MIN (UB) and a byte count past INT_MAX
 * truncated to a negative int, so a huge successful transfer read as
 * an error. The int answer clamps; an errno past the table is EIO. */
int dm_coop_ret(int64_t r) {
    if (r < 0) { dm_sk_seterr(r < -100000 ? 5 : bsd_to_linux((int)-r)); return -1; }
    return r > INT32_MAX ? INT32_MAX : (int)r;
}


// a call is logged when its answer differs from that call's last one, at most 16 times; a game asks GetState every frame, and while it
// looks for rooms (Mario Kart 8 Deluxe) the answer changes several times a second: one call must not use up the lines of the calls that matter
void dm_coop_trace(const char *fn, int64_t r) {
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    static char seen_fn[64][128]; static int64_t seen_r[64]; static int lines[64];   /* r110: copia, no el puntero del llamante */
    if (!fn || !*fn || strlen(fn) >= 128 || !dm_coop_node()) return;   /* r158 (04-9): un nombre vacio ocupaba un slot y logueaba "coop:  -> ..." */   /* r106; r114: un nombre >=128 se truncaba en seen_fn y dos llamadas distintas compartian slot/lineas */
    /* r176 (04-8): la misma llamada con la misma respuesta (el
     * GetState de cada frame) escaneaba los 64 slots con strcmp
     * bajo el mutex en cada frame. El ultimo (fn, r) de este hilo:
     * si repite, ya se conto/logueo en su primera vez. */
    /* r180 (04-5): la identidad era el puntero: un buffer del
     * llamante reutilizado para otra llamada con la misma
     * respuesta se suprimia como si repitiera. Comparar el texto
     * (copia por hilo, fn ya acotado a <128 arriba). */
    static __thread char last_fn[128]; static __thread int64_t last_r; static __thread int last_ok;
    if (last_ok && r == last_r && !strcmp(last_fn, fn)) return;
    snprintf(last_fn, sizeof last_fn, "%s", fn); last_r = r; last_ok = 1;
    pthread_mutex_lock(&mu);
    /* r106: la identidad era el puntero del literal; el mismo nombre
     * desde otra TU ocupaba otro slot y gastaba sus 16 lineas aparte. */
    int i = 0;
    while (i < 64 && seen_fn[i][0] && strcmp(seen_fn[i], fn)) i++;
    int log = i < 64 && !(seen_fn[i][0] && seen_r[i] == r) && lines[i] < 16;
    /* r110: guardar el puntero fn dejaba strcmp sobre memoria del
     * llamante ya liberada/reutilizada si no era un literal. */
    if (i < 64) { snprintf(seen_fn[i], sizeof seen_fn[i], "%s", fn); seen_r[i] = r; lines[i] += log; }
    pthread_mutex_unlock(&mu);
    /* r169 (04-9): con los 64 slots llenos, un nombre nuevo no
     * se logueaba nunca y nada lo decia. Una linea roja. */
    if (i >= 64) { static _Atomic int said; if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed)) LOG("[RED] coop: trace table full (64 calls): later calls are not traced"); }
    if (log) LOG("coop: %s -> %#llx", fn, (unsigned long long)r);
}

#endif

// Import resolution (implemented ones go to the host, the rest go to named stubs) and host gate dispatch.
#include "hle.h"
#include <dlfcn.h>
#include <stdatomic.h>   /* r119 (04-5) */
#include <time.h>
#include "../gfx/vk_android/vk_android.h"   // direct guest Vulkan imports

// ---------- Unimplemented imports: named stubs (the statically assembled stub table in entry.S, the k-th = movz x9,#k; b unimpl_entry) ----------
#define MAX_STUB 4096                 // Matches the .rept count in entry.S
static unsigned g_nstub;
static const char *g_stub_name[MAX_STUB];
static uint8_t g_stub_seen[MAX_STUB];
extern uint64_t unimpl_stubs[MAX_STUB];   // 8 bytes per stub

static uint8_t g_stub_eos[MAX_STUB];       // an EOS_* stub, which the offline EOS stand-in answers when it is on (hle_eos.c: for a game whose modules include the EOS SDK)
// The stand-in is hle_eos.c's; units linked without it (host unit tests) take these, with the stand-in off
__attribute__((weak)) int eos_standin_on(void) { return 0; }
__attribute__((weak)) uint64_t eos_standin_call(const char *name, const uint64_t *regs, int first) { (void)name; (void)regs; (void)first; return 0; }

uint64_t unimpl_c(unsigned idx, uint64_t *regs) {
    /* r119 (04-5): idx/regs/nombre sin validar tumbaban el host. */
    if (idx >= MAX_STUB || !regs) { static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] unimpl stub %u with %s: refused", idx, regs ? "an index past the table" : "no register frame"); return 0; }
    const char *nm = g_stub_name[idx] ? g_stub_name[idx] : "?";
    if (g_stub_eos[idx] && eos_standin_on()) { int first = !g_stub_seen[idx]; g_stub_seen[idx] = 1; return eos_standin_call(nm, regs, first); }
    if (!g_stub_seen[idx]) {
        g_stub_seen[idx] = 1;
        LOG("UNIMPL %s (x0=%#llx x1=%#llx x2=%#llx)", nm, regs[0], regs[1], regs[2]);
    }
    return 0;
}

// Name hash over the swhle section, built at the first lookup. Startup resolution is single-threaded;
// runtime NRO relocation holds the loader's module write lock, so later lookups and stub insertions are serialized too.
// resolve_import used to strcmp its way through the whole section for every import no module defines, and
// hle_implements for every weak one: 270 entries (the HLE hooks and the libc / Vulkan / GL passthrough tables of
// hle_table.c / hle_vk.m / hle_gl.m) per lookup. These were the last by-name linear scans of the loading phase
// whose module symbol tables module_sym's hash already fixed (loader.c build_symhash, whose comment measured
// that phase at 77-86 ms of the ① load before it)
static uint32_t name_h(const char *s) { uint32_t h = 2166136261u; while (*s) h = (h ^ (uint8_t)*s++) * 16777619u; return h; }
static unsigned *g_hle_idx, g_hle_mask, g_hle_n; static const hle_ent *g_hle_sec; static int g_hle_tried;
static const hle_ent *hle_find(const char *name) {
    if (!name || !*name) return NULL;   /* r119 (04-5) */
    if (!g_hle_tried) {
        g_hle_tried = 1;
        unsigned long secsz;
        g_hle_sec = (const hle_ent *)plat_table("swhle", &secsz);
        unsigned n = g_hle_sec ? (unsigned)(secsz / sizeof *g_hle_sec) : 0;
        g_hle_n = n;
        uint64_t cap64 = 16; while (cap64 < (uint64_t)n * 2) cap64 <<= 1;
        /* r149 (04-4): sin memoria para el hash (o una seccion host
         * imposible) era die() en el primer lookup guest; se busca
         * linealmente en la seccion, como antes del hash. */
        if (cap64 > 0xffffffffULL) { LOG("[RED] HLE table: too many entries to hash; linear lookup"); return hle_find(name); }
        unsigned cap = (unsigned)cap64;
        g_hle_idx = calloc(cap, sizeof *g_hle_idx);
        if (!g_hle_idx) { LOG("[RED] HLE table: no host memory for the name hash; linear lookup"); return hle_find(name); }
        g_hle_mask = cap - 1;
        for (unsigned i = 0; i < n; i++) {   // the first entry of a duplicated name wins, as the linear scan did
            if (!g_hle_sec[i].name || !*g_hle_sec[i].name || !g_hle_sec[i].fn) { LOG("[RED] HLE table entry %u has no name or function: skipped", i); continue; }   /* r119 (04-5) */
            for (unsigned j = name_h(g_hle_sec[i].name) & g_hle_mask;; j = (j + 1) & g_hle_mask) {
                if (!g_hle_idx[j]) { g_hle_idx[j] = i + 1; break; }
                if (!strcmp(g_hle_sec[g_hle_idx[j] - 1].name, g_hle_sec[i].name)) { LOG("[RED] HLE table entry %u duplicates %s: the first entry wins, this one is dead", i, g_hle_sec[i].name); break; }   /* r205 (04-4): duplicado mudo, el orden del enlazador decidia (NVN/force mueren ante duplicado) */
            }
        }
    }
    if (!g_hle_sec) return NULL;
    if (!g_hle_idx) {   /* r149 (04-4): camino lineal sin hash */
        for (unsigned i = 0; i < g_hle_n; i++)
            if (g_hle_sec[i].name && *g_hle_sec[i].name && g_hle_sec[i].fn && !strcmp(g_hle_sec[i].name, name)) return &g_hle_sec[i];
        return NULL;
    }
    for (unsigned j = name_h(name) & g_hle_mask; g_hle_idx[j]; j = (j + 1) & g_hle_mask)
        if (!strcmp(g_hle_sec[g_hle_idx[j] - 1].name, name)) return &g_hle_sec[g_hle_idx[j] - 1];
    return NULL;
}

uint64_t resolve_import(module_t *m, const char *name) {
    if (!name || !*name) { LOG("[RED] import with no name: refused"); return 0; }   /* r119 (04-5) */
    void *vk = vka_guest_import(name);   // the verified profile selects a separate guest Vulkan dispatch table
    if (vk) return (uint64_t)vk;
    const hle_ent *e = hle_find(name);
    if (e) {
        if (g_flag.imports) { Dl_info di = {0}; int ok = dladdr(e->fn, &di); LOG("import %s -> %s", name, ok && di.dli_sname ? di.dli_sname : "?"); }
        void *hlecount_wrap(const char *, const char *, void *); return (uint64_t)hlecount_wrap("HLE", name, e->fn);   // With DM_HLECOUNT it is a counting stub (including the libc passthrough table)
    }
    // Reuse the stub if one was already allocated for the same name (its own hash: the reuse scan over every stub was quadratic in the stub count)
    void *hlecount_wrap(const char *, const char *, void *);
    static unsigned *stub_idx, stub_mask;
    if (stub_idx)
        for (unsigned j = name_h(name) & stub_mask; stub_idx[j]; j = (j + 1) & stub_mask)
            if (!strcmp(g_stub_name[stub_idx[j] - 1], name)) return (uint64_t)hlecount_wrap("STUB", name, (void *)&unimpl_stubs[stub_idx[j] - 1]);
    else   /* r149 (04-4): sin indice (OOM al crearlo) la reutilizacion escanea */
        for (unsigned i = 0; i < g_nstub; i++)
            if (!strcmp(g_stub_name[i], name)) return (uint64_t)hlecount_wrap("STUB", name, (void *)&unimpl_stubs[i]);
    /* r149 (04-4): lookups guest de nombres distintos sin fin (nn::ro/
     * EOS) agotaban los 4096 stubs y die() tumbaba el host. Sin stub
     * se devuelve 0 (no resuelto), como un import sin nombre. */
    if (g_nstub >= MAX_STUB) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said,1,memory_order_relaxed)<8 /* r164 (04-1): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] stub table full (%u); import %s unresolved", MAX_STUB, name); return 0; }
    // An import's name is in its module's string table, mapped for the whole run. An nn::ro lookup's (nro_import_stub, no module) is the game's own buffer, which it may reuse for the
    // next name: the stub keeps a copy, so its hash and the EOS stand-in never read another name through it
    const char *keep = m ? name : strdup(name);
    if (!keep) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said,1,memory_order_relaxed)<8 /* r164 (04-1): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] stub name: out of memory; import %s unresolved", name); return 0; }   /* r149 (04-4) */
    unsigned k = g_nstub++;
    g_stub_name[k] = keep;
    g_stub_eos[k] = !strncmp(name, "EOS_", 4);   // whether the stand-in answers is asked at the call: the modules that decide it are mapped after main's imports bind
    if (!stub_idx || (unsigned)g_nstub * 2 > stub_mask + 1) {   // the first stub, or past half full: (re)build at twice the size
        unsigned cap = stub_idx ? (stub_mask + 1) * 2 : 512;
        unsigned *grown = calloc(cap, sizeof *grown);
        if (!grown) {   /* r149 (04-4): se conserva el indice viejo si lo hay (aun tiene huecos: se reconstruye a mitad) y si no, la reutilizacion escanea */
            static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said,1,memory_order_relaxed)<8 /* r164 (04-1): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] stub name hash: out of memory; reuse %s", stub_idx ? "keeps the old index" : "scans");
            if (stub_idx) for (unsigned j = name_h(name) & stub_mask;; j = (j + 1) & stub_mask)
                if (!stub_idx[j]) { stub_idx[j] = k + 1; break; }
            return (uint64_t)hlecount_wrap("STUB", name, (void *)&unimpl_stubs[k]);
        }
        free(stub_idx); stub_idx = grown; stub_mask = cap - 1;
        for (unsigned i = 0; i < (unsigned)g_nstub; i++)
            for (unsigned j = name_h(g_stub_name[i]) & stub_mask;; j = (j + 1) & stub_mask) {
                if (!stub_idx[j]) { stub_idx[j] = i + 1; break; }
                if (!strcmp(g_stub_name[stub_idx[j] - 1], g_stub_name[i])) break;   // a duplicated name: keep the lower index
            }
    } else
        for (unsigned j = name_h(name) & stub_mask;; j = (j + 1) & stub_mask)
            if (!stub_idx[j]) { stub_idx[j] = k + 1; break; }
    (void)m;
    return (uint64_t)hlecount_wrap("STUB", name, (void *)&unimpl_stubs[k]);
}

// The host implements this import (the swhle table), without allocating a stub for it
int hle_implements(const char *name) {
    if (!name || !*name) return 0;
    if (vka_guest_import(name)) return 1;   // weak imports use the same dispatch as strong ones
    return hle_find(name) != NULL;
}

void stubs_report(void) { LOG("stubs=%u", g_nstub); }

// ---------- Host gate dispatch ----------
// The rewriter replaces every svc #n / mrs cntpct with a call to dm_gate; here we remember, by gate block return point (absolute address), what it originally was.
// Lookup: open-addressing hash, one hit (it used to do module_of + a linear compare over 110 entries on every gate call, keyed by in-module offset, which would collide across modules).
enum { G_SVC, G_CNTPCT, G_CNTVCT, G_OBS, G_SPIN };
// Observation gates (inserted offline from the rewriter's OBS table): number → read-only callback; with no callback attached the gate returns after one pass in and out
static void (*g_obs_fn[OBS_MAX])(uint64_t *regs, int param); static int g_obs_have[OBS_MAX];
void gate_obs_set(int id, void (*fn)(uint64_t *regs, int param)) { if (id <= 0 || id >= OBS_MAX) die("observation gate number out of range %d", id); g_obs_fn[id] = fn; }
int gate_obs_present(int id) { return id > 0 && id < OBS_MAX && g_obs_have[id]; }
int gate_obs_attached(int id) { return id > 0 && id < OBS_MAX && g_obs_fn[id]; }   // a callback serves it (hle_mod.c opens a mod library for a gate none serves)
uint64_t dm_guest_x18(void) { return (uint64_t)(uintptr_t)dm_slot_get(18); }   // the guest's x18 at a gate, for a mod library (dm_mod.h)
int gate_obs_max(void) { return OBS_MAX; }   // for hle_mod.c, which has no dm.h
const char *dm_main_build_id(void) { return dm_main_build(); }   // dm.h's inline, for a mod library (dm_mod.h main_build)
uint8_t *dm_module_base(const char *name, uint64_t *size) {
    if (name) for (int i = 0; i < g_nmod; i++) if (g_mod[i].name && !strcmp(g_mod[i].name, name)) { if (size) *size = g_mod[i].size; return g_mod[i].base; }   /* r119 (04-5) */
    if (size) *size = 0;
    return NULL;
}
typedef struct { uint64_t ret; int kind, arg; uint64_t orig; } gate_t;
#define GATE_BITS 15                     // 32768 slots, gate count ≤ 8192, load factor ≤ 1/4 (spin wait gates: Tears of the Kingdom's main has 843)
static gate_t g_gate[1u << GATE_BITS];
static int g_ngate;
static inline unsigned gate_h(uint64_t a) { return (unsigned)(((a >> 2) * 0x9E3779B97F4A7C15ull) >> (64 - GATE_BITS)); }

void gate_register(uint64_t ret_abs, const char *kind, int arg, uint64_t orig) {
    /* r95: ret 0 es el centinela de hueco vacío: la gate quedaba invisible
     * y un dispatch a 0 caía en el hueco como svc 0. */
    if (!ret_abs || !kind) die("gate with no return address or kind");
    int k = !strcmp(kind, "svc") ? G_SVC : !strcmp(kind, "cntpct") ? G_CNTPCT : !strcmp(kind, "cntvct") ? G_CNTVCT : !strcmp(kind, "obs") ? G_OBS : !strcmp(kind, "spin") ? G_SPIN : -1;
    if (k < 0) die("unknown gate kind %s", kind);
    /* r26: a negative obs arg passed the & 0xff test and its param
     * (arg >> 8, negative) reached the callbacks: guest_lock indexed
     * g_guest_lock[-1], obj_made wrote through regs[param]. The
     * number and its parameter bits are unsigned by construction. */
    if (k == G_OBS) { if (arg < 0 || (arg & 0xff) <= 0 || (arg & 0xff) >= OBS_MAX) die("observation gate number out of range %d", arg); g_obs_have[arg & 0xff] = 1; }
    // r25: the gate arg comes from <module>.gates.tsv and gate_dispatch
    // writes regs[arg] for the counter gates: an arg past x30 was a
    // host write past the register frame, and a negative/huge svc
    // number reached svc_dispatch unchecked. Stop at registration.
    if ((k == G_CNTPCT || k == G_CNTVCT) && (arg < 0 || arg > 30)) die("counter gate register out of range %d", arg);
    if (k == G_SVC && (arg < 0 || arg > 0xff)) die("svc gate number out of range %d", arg);
    if (++g_ngate > (1 << GATE_BITS) / 4) die("gate overflow");
    unsigned i = gate_h(ret_abs);
    while (g_gate[i].ret) { if (g_gate[i].ret == ret_abs) die("gate registered twice %#llx", ret_abs); i = (i + 1) & ((1u << GATE_BITS) - 1); }
    g_gate[i] = (gate_t){ret_abs, k, arg, orig};
}

uint64_t svc_dispatch(int num, uint64_t *regs, uint64_t orig_addr);   // hle_svc.c

// The suspend gate is hle_os.c's (dm_guest_suspend); units linked without it (host unit tests) take this one, which never suspends
__attribute__((weak)) void dm_guest_suspend_wait(void) {}

uint64_t gate_dispatch(uint64_t ret_addr, uint64_t *regs) {
    /* r155 (04-8): era die() alcanzable por el guest: dm_gate es una
     * direccion que el codigo reescrito conoce, y saltar a ella con un
     * LR forjado (ret sin registrar, o 0) tumbaba el host. Se degrada
     * a no hacer nada, con linea roja acotada; el registro de gates
     * (tablas del host al arrancar) sigue siendo die(). */
    if (!regs || !ret_addr) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (04-1): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] gate dispatch with %s: ignored", regs ? "return address 0" : "no register frame"); return 0; }   /* r119 (04-5); r95: el hueco vacio casaba */
    for (unsigned i = gate_h(ret_addr);; i = (i + 1) & ((1u << GATE_BITS) - 1)) {
        const gate_t *g = &g_gate[i];
        if (g->ret == ret_addr) switch (g->kind) {
            case G_CNTPCT: case G_CNTVCT: {
                guest_clock_read_wait();
                uint64_t t = guest_ticks();    // the system counter (19.2 / 31.25 MHz); original instruction mrs xN, cntpct_el0, arg = N
                regs[g->arg] = t;
                return t;
            }
            case G_OBS: if (g_obs_fn[g->arg & 0xff]) g_obs_fn[g->arg & 0xff](regs, g->arg >> 8); return 0;   // dm_gate writes x0–x29 back: the original values, unless the callback changed one (OBS_STDALLOC_INIT)
            case G_SPIN: {   // a pass of a spin wait loop (patch_nso.py "Spin waits"), where the thread may sleep (hle_thread.c dm_spin_wait): inside an SVC frame, so that a thread paused there has its context
                void thr_svc_enter(uint64_t *, uint64_t), thr_svc_leave(void), dm_spin_wait(uint64_t, uint64_t);
                thr_svc_enter(regs, g->orig); dm_guest_suspend_wait(); dm_spin_wait(ret_addr, g->orig); thr_svc_leave(); return 0; }
            default: {   // register the gate frame on SVC entry / exit: it is the context of a paused thread (hle_thread.c)
                void thr_svc_enter(uint64_t *, uint64_t), thr_svc_leave(void);
                thr_svc_enter(regs, g->orig); dm_guest_suspend_wait(); uint64_t r = svc_dispatch(g->arg, regs, g->orig); thr_svc_leave(); return r; }   // a suspended app stops here (hle_os.c dm_guest_suspend)
        }
        if (!g->ret) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (04-1): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] unknown gate at %#llx: ignored", (unsigned long long)ret_addr); return 0; }   /* r155 (04-8) */
    }
}

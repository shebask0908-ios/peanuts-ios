// nn::ro (loading NRO modules at run time): on the real device it connects to the ldr:ro service. The host has no such service; running the SDK's Initialize as is reads a null session in InitializeWithPortName and crashes (Engage).
// Engage (Unity) imports 8 ro interfaces but its RomFS has no .nro / .nrr: at startup it only calls Initialize, and symbol lookups go through LookupSymbol.
// Super Smash Bros. Ultimate loads its fighters' code as NROs (98 in data.arc, registered by .nrr/cross2_*.nrr). The service's only part in the SDK's LoadModule is mapping the image
// (SDK 8.2.1 LoadModuleInternal, sdk+0x347460: ldr:ro LoadNro; then the SDK zeroes bss, relocates through rtld's module lists, calls the module's init and binds the earlier modules'
// variables). The host replaces rtld, so it takes over the whole call: the NROs were rewritten offline and mapped at start (loader.c "NRO modules"); LoadModule finds the one whose
// SHA-256 is the image's (what the NRR registers), relocates it against the modules loaded now and calls its DT_INIT, as the SDK does. The image and buffer the game passes stay unused
// (on Horizon they become the module's memory; the game keeps them until UnloadModule).
// Only success matters for the failures: the game checks IsSuccess only, so a failure code is a non-zero value under the ro module number 22.
#include "hle.h"
#include "eos_standin.h"
#include <stdatomic.h>

#define RO_LOG(...) do { static _Atomic int said_; if (atomic_load_explicit(&said_, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_, 1, memory_order_relaxed) < 8 /* r164 (04-9): contador de log sin carga previa, envolvia y reabría el log */) LOG(__VA_ARGS__); } while (0)   /* r156 (04-5): logs por llamada guest */
#define RO_FAIL ((Result)(22 | (1 << 9)))   // a failure under ro module 22
#define RO_NOT_NRO ((Result)0x816)           // the SDK's result for an image without NRO0 (sdk+0x3471e8)
static pthread_mutex_t g_ro_mu = PTHREAD_MUTEX_INITIALIZER;   // the SDK holds g_RoLock over a load as well
// r104: the NRR registrations ldr:ro keeps: per RegistrationInfo, the hashes it
// registered. LoadModule refuses an image whose hash no live registration holds
// (the EOS stand-in path excepted, as before), and UnregisterModuleInfo really
// unregisters. Its own mutex: a module init under g_ro_mu may register, and the
// load check nests g_ro_mu -> g_reg_mu, never the reverse
typedef struct ro_reg { void *info; uint8_t (*hashes)[32]; uint32_t cnt; struct ro_reg *next; } ro_reg_t;
static ro_reg_t *g_ro_regs; static size_t g_ro_nregs;
static pthread_mutex_t g_reg_mu = PTHREAD_MUTEX_INITIALIZER;
/* r147 (04-5): ro_registered escaneaba todos los registros y todos
 * sus hashes en cada LoadModule (hasta 4096 registros x 65536
 * hashes guest), y contar registros era otro escaneo por registro:
 * O(k^2) con k de llamadas guest. Indice global hash->conteo de
 * registros vivos que lo contienen (duplicados entre registros
 * cuentan varias veces; Unregister decrementa). */
typedef struct { uint8_t sha[32]; uint32_t count; uint8_t used; } ro_hash_ent;
static ro_hash_ent *g_ro_hash; static size_t g_ro_hash_cap, g_ro_hash_used, g_ro_hash_entries; static uint64_t g_ro_hash_seed;   // g_reg_mu; used incluye tumbas (count 0); entries suma los hashes de registros vivos
static size_t ro_hash_slot(const uint8_t sha[32]) {   // g_reg_mu held, cap > 0
    /* r149 (04-6): solo se mezclaban los primeros 8 bytes del hash
     * de registro, que son bytes guest de un NRR artesanal: muchos
     * con el mismo prefijo formaban un cluster bajo g_reg_mu. Se
     * mezclan los 32 bytes con semilla por proceso. */
    if (!g_ro_hash_seed) arc4random_buf(&g_ro_hash_seed, sizeof g_ro_hash_seed);
    uint64_t h = g_ro_hash_seed;
    for (int k = 0; k < 32; k += 8) { uint64_t w; memcpy(&w, sha + k, 8); h ^= w; h *= 0xff51afd7ed558ccdull; h ^= h >> 33; }
    size_t mask = g_ro_hash_cap - 1, i = (size_t)h & mask, tomb = (size_t)-1;
    for (;; i = (i + 1) & mask) {
        if (!g_ro_hash[i].used) return tomb != (size_t)-1 ? tomb : i;
        if (!memcmp(g_ro_hash[i].sha, sha, 32)) return i;
        if (!g_ro_hash[i].count && tomb == (size_t)-1) tomb = i;
    }
}
static int ro_hash_reserve(size_t extra) {   // g_reg_mu held: sitio para extra hashes nuevos sin rehashear a medias
    if (g_ro_hash_cap && (g_ro_hash_used + extra) * 10 < g_ro_hash_cap * 7) return 1;
    /* r266 (04-2): la capacidad salia de ocupados con tumbas y
     * duplicaba en ciclos de registro y baja con pocos vivos.
     * Sale de los vivos mas el alta, y puede encoger. */
    size_t vivos = 0;
    for (size_t i = 0; i < g_ro_hash_cap; i++) vivos += g_ro_hash[i].used && g_ro_hash[i].count;
    size_t cap = 1024;
    while ((vivos + extra) * 10 >= cap * 7) cap *= 2;
    ro_hash_ent *nt = calloc(cap, sizeof *nt);
    if (!nt) return 0;
    ro_hash_ent *old = g_ro_hash; size_t ocap = g_ro_hash_cap;
    g_ro_hash = nt; g_ro_hash_cap = cap; g_ro_hash_used = 0;
    for (size_t i = 0; i < ocap; i++) if (old[i].used && old[i].count) {
        size_t j = ro_hash_slot(old[i].sha);
        g_ro_hash[j] = old[i]; g_ro_hash_used++;
    }
    free(old);
    return 1;
}
static int ro_registered(const uint8_t sha[32]) {
    pthread_mutex_lock(&g_reg_mu);
    int found = 0;
    if (g_ro_hash_cap) { size_t i = ro_hash_slot(sha); found = g_ro_hash[i].used && g_ro_hash[i].count && !memcmp(g_ro_hash[i].sha, sha, 32); }
    pthread_mutex_unlock(&g_reg_mu);
    return found;
}
// Add info's registration; hashes is adopted. Registrations accumulate as in
// ldr:ro (reusing a RegistrationInfo without unregistering leaks the earlier
// registration there, its hashes stay loadable); UnregisterModuleInfo below
// removes the newest one for that info, the handle the SDK kept last
/* r143 (04-5): registros/tokens sin cota: un guest que repite
 * Register/Load sin unregister/unload hacia crecer la memoria host
 * (y el escaneo de tokens) sin limite. Tope holgado; al llegar, la
 * llamada falla como sin memoria, sin tocar lo ya registrado. */
static int ro_reg_store(void *info, uint8_t (*hashes)[32], uint32_t cnt) {   // 0: tope, hashes sigue del llamante
    ro_reg_t *r = malloc(sizeof *r);
    if (!r) return 0;   /* r146 (04-4): sin memoria era die() en RegisterModuleInfo guest; 0 ya es "rechazado" */
    pthread_mutex_lock(&g_reg_mu);
    /* r266 (04-2): cuota agregada de hashes vivos entre registros */
    if (g_ro_nregs >= 4096 || cnt > (1u << 20) || g_ro_hash_entries > (1u << 20) - cnt || !ro_hash_reserve(cnt)) { pthread_mutex_unlock(&g_reg_mu); free(r); return 0; }
    for (uint32_t i = 0; i < cnt; i++) {
        size_t j = ro_hash_slot(hashes[i]);
        if (!g_ro_hash[j].used || memcmp(g_ro_hash[j].sha, hashes[i], 32)) {
            memcpy(g_ro_hash[j].sha, hashes[i], 32); g_ro_hash[j].count = 0;
            if (!g_ro_hash[j].used) { g_ro_hash[j].used = 1; g_ro_hash_used++; }
        }
        g_ro_hash[j].count++;
    }
    *r = (ro_reg_t){info, hashes, cnt, g_ro_regs}; g_ro_regs = r; g_ro_nregs++; g_ro_hash_entries += cnt;   /* r266 (04-2) */
    pthread_mutex_unlock(&g_reg_mu);
    return 1;
}
// The offline Epic Online Services stand-in (hle_eos.c: on for a game whose modules include the SDK, unless DM_EOS_STANDIN=0): a LoadModule of the SDK succeeds without loading it,
// and the game's handle points here
static char g_eos_module;
static _Atomic int g_eos_loads;   // handles of the stand-in the game holds (LoadModule minus UnloadModule); atomic since r94: LookupSymbol reads it while a load's init runs under g_ro_mu
/* r115 (04-9): el stand-in se identificaba solo por module/state en
 * la copia guest del handle: una copia descargada ademas del original
 * (o dos veces) decrementaba g_eos_loads por cargas aun vivas y
 * LookupSymbol dejaba de servir los EOS_* con un handle real abierto.
 * Cada carga lleva un token unico en el campo pad del handle y solo
 * se decrementa al descargar ese token una vez. */
static pthread_mutex_t g_eos_mu = PTHREAD_MUTEX_INITIALIZER;
static uint32_t *g_eos_tokens; static size_t g_eos_ntok, g_eos_ctok;
static uint32_t eos_token_new(void) {   // 0: sin memoria o tope r143 (04-5), la carga falla
    pthread_mutex_lock(&g_eos_mu);
    if (g_eos_ntok >= 4096) { pthread_mutex_unlock(&g_eos_mu); return 0; }
    if (g_eos_ntok == g_eos_ctok) {
        size_t nc = g_eos_ctok ? g_eos_ctok * 2 : 16;
        uint32_t *nt = realloc(g_eos_tokens, nc * sizeof *nt);
        if (!nt) { pthread_mutex_unlock(&g_eos_mu); return 0; }
        g_eos_tokens = nt; g_eos_ctok = nc;
    }
    uint32_t tok;
    for (;;) {
        tok = arc4random();   /* r224 (04-1): secuencial era adivinable desde el propio token */
        if (!tok) continue;
        size_t i = 0; while (i < g_eos_ntok && g_eos_tokens[i] != tok) i++;
        if (i == g_eos_ntok) break;   // no reutilizar un token vivo
    }
    g_eos_tokens[g_eos_ntok++] = tok;
    pthread_mutex_unlock(&g_eos_mu);
    return tok;
}
static int eos_token_alive(uint32_t tok) {   /* r221 (04-3): sin consumirlo */
    if (!tok) return 0;
    pthread_mutex_lock(&g_eos_mu);
    int found = 0;
    for (size_t i = 0; i < g_eos_ntok; i++) if (g_eos_tokens[i] == tok) { found = 1; break; }
    pthread_mutex_unlock(&g_eos_mu);
    return found;
}
static int eos_token_take(uint32_t tok) {   // 1 si el token estaba vivo (y ya no)
    if (!tok) return 0;
    pthread_mutex_lock(&g_eos_mu);
    int found = 0;
    for (size_t i = 0; i < g_eos_ntok; i++)
        if (g_eos_tokens[i] == tok) { g_eos_tokens[i] = g_eos_tokens[--g_eos_ntok]; found = 1; break; }
    pthread_mutex_unlock(&g_eos_mu);
    return found;
}
/* r224 (04-1): un modulo real se identificaba solo por module/state
 * en la copia guest (pad=0): una copia descargaba el modulo que el
 * original aun sostenia (fini + desvincular con el juego llamandolo)
 * y, tras descargar y recargar el mismo modulo, el handle caducado
 * volvia a casar (ABA sin encarnacion). Cada carga real lleva un
 * token aleatorio en pad, como el stand-in EOS, registrado contra
 * su modulo; descargar lo consume una vez. Sin memoria/tope la
 * carga falla sin cargar, como EOS. */
typedef struct { uint32_t tok; void *m; } ro_tok_t;
static ro_tok_t *g_ro_toks; static size_t g_ro_ntok, g_ro_ctok;
static pthread_mutex_t g_ro_tok_mu = PTHREAD_MUTEX_INITIALIZER;
static uint32_t ro_token_new(void *m) {   // 0: sin memoria o tope, la carga falla
    pthread_mutex_lock(&g_ro_tok_mu);
    if (g_ro_ntok >= 4096) { pthread_mutex_unlock(&g_ro_tok_mu); return 0; }
    if (g_ro_ntok == g_ro_ctok) {
        size_t nc = g_ro_ctok ? g_ro_ctok * 2 : 16;
        ro_tok_t *nt = realloc(g_ro_toks, nc * sizeof *nt);
        if (!nt) { pthread_mutex_unlock(&g_ro_tok_mu); return 0; }
        g_ro_toks = nt; g_ro_ctok = nc;
    }
    uint32_t tok;
    for (;;) {
        tok = arc4random();
        if (!tok) continue;
        size_t i = 0; while (i < g_ro_ntok && g_ro_toks[i].tok != tok) i++;
        if (i == g_ro_ntok) break;
    }
    g_ro_toks[g_ro_ntok++] = (ro_tok_t){tok, m};
    pthread_mutex_unlock(&g_ro_tok_mu);
    return tok;
}
static int ro_token_alive(uint32_t tok, const void *m) {
    if (!tok) return 0;
    pthread_mutex_lock(&g_ro_tok_mu);
    int found = 0;
    for (size_t i = 0; i < g_ro_ntok; i++) if (g_ro_toks[i].tok == tok && g_ro_toks[i].m == m) { found = 1; break; }
    pthread_mutex_unlock(&g_ro_tok_mu);
    return found;
}
static int ro_token_take(uint32_t tok, const void *m) {   // 1 si el token estaba vivo para ese modulo (y ya no)
    if (!tok) return 0;
    pthread_mutex_lock(&g_ro_tok_mu);
    int found = 0;
    for (size_t i = 0; i < g_ro_ntok; i++)
        if (g_ro_toks[i].tok == tok && g_ro_toks[i].m == m) { g_ro_toks[i] = g_ro_toks[--g_ro_ntok]; found = 1; break; }
    pthread_mutex_unlock(&g_ro_tok_mu);
    return found;
}
// A function the stand-in's SDK defines: an export of the SDK NRO (eos_exports.h). Any other EOS_* name is not defined, and a lookup of it fails as on Horizon; an import of one still
// binds to a stub the stand-in answers by its name's pattern (eos_guess)
static int eos_defined(const char *name) { return name && eos_is_name(name) && eos_export_find(name); }
static int ro_read_name(const char *name, char *out, size_t cap);   // r28, below
static int ro_write_out(uintptr_t *out, uintptr_t v);
/* r125 (04-10): el nombre guest se leia acotado pero se logueaba
 * entero (4 KiB con saltos/controles forjaban lineas). Solo el log
 * se sanea y trunca; la busqueda usa el nombre completo. */
static const char *ro_log_name(const char *nm, char *buf, size_t cap) {
    size_t i = 0;
    for (; nm[i] && i + 1 < cap; i++) buf[i] = nm[i] >= 0x21 && nm[i] <= 0x7e ? nm[i] : '?';
    buf[i] = 0;
    return buf;
}

HLE_FORCE("_ZN2nn2ro10InitializeEv", "connect to the ldr:ro service; the host has none, symbol lookups search the loaded modules directly", Result, h_ro_Initialize, void) { RO_LOG("init takeover: ro::Initialize (no-op)"); dm_thread_service_connect(); return 0; }

// SDK 19 runtime symbol lookup (e.g. NBA 2K26's interceptor init): InitializeForRuntime installs rtld's lookup pointer (host replaces rtld); LookupNextSymbol resolves the next module's definition after the caller's module
HLE_FORCE("_ZN2nn2ro20InitializeForRuntimeEv", "register lookup helper with rtld; the host replaces rtld and serves symbol lookups directly", void, h_ro_InitializeForRuntime, void) {
    static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("init takeover: ro::InitializeForRuntime (no-op)");
}

HLE_FORCE("_ZN2nn2ro16LookupNextSymbolEPmPKc", "look up the next definition of a symbol after the caller's module (RTLD_NEXT)", Result, h_ro_LookupNextSymbol, uintptr_t *out, const char *name) {
    char nm[4096];
    int have = ro_read_name(name, nm, sizeof nm);
    void *p = have ? guest_sym_next(__builtin_return_address(0), nm) : NULL;
    /* r29: a readable name that was not found logged as unreadable. */
    static _Atomic unsigned n; if (atomic_load_explicit(&n, memory_order_relaxed) < 40 && atomic_fetch_add_explicit(&n, 1, memory_order_relaxed) < 40)   /* r170 (04-1): sin carga previa el int envolvia (UB) y reabria el log */ { char lb[129]; LOG("ro::LookupNextSymbol %s → %p", have ? ro_log_name(nm, lb, sizeof lb) : "(unreadable)", p); }   /* r125 (04-10) */
    if (!p) { static _Atomic int red; if (!atomic_exchange(&red, 1)) { char lb[129]; LOG("[RED] ro::LookupNextSymbol cannot find %s (first case)", have ? ro_log_name(nm, lb, sizeof lb) : "(unreadable)"); } return (Result)0xa16; }
    return ro_write_out(out, (uintptr_t)p) ? 0 : RO_FAIL;
}

HLE_FORCE("_ZN2nn2ro12LookupSymbolEPmPKc", "look up a definition by name in the loaded modules", Result, h_ro_LookupSymbol, uintptr_t *out, const char *name) {
    char nm[4096];
    int have = ro_read_name(name, nm, sizeof nm);
    void *p = have ? guest_sym(nm) : NULL;
    int eos_loads = atomic_load_explicit(&g_eos_loads, memory_order_relaxed);   // r94: no g_ro_mu (a load's init may look symbols up)
    if (!p && have && eos_loads > 0 && eos_defined(nm)) p = nro_import_stub(nm);   // the stand-in "defines" the SDK's EOS_* functions: its stubs (hle_eos.c)
    static _Atomic unsigned n; if (atomic_load_explicit(&n, memory_order_relaxed) < 40 && atomic_fetch_add_explicit(&n, 1, memory_order_relaxed) < 40)   /* r170 (04-1): sin carga previa el int envolvia (UB) y reabria el log */ { char lb[129]; LOG("ro::LookupSymbol %s → %p", have ? ro_log_name(nm, lb, sizeof lb) : "(unreadable)", p); }   /* r125 (04-10) */
    if (!p) { static _Atomic int red; if (!atomic_exchange(&red, 1)) { char lb[129]; LOG("[RED] ro::LookupSymbol cannot find %s (first case)", have ? ro_log_name(nm, lb, sizeof lb) : "(unreadable)"); } return RO_FAIL; }
    return ro_write_out(out, (uintptr_t)p) ? 0 : RO_FAIL;
}

// nn::ro::Module as the SDK fills it (LoadModuleInternal): +0 the module object (RoModule, inside the NRO on Horizon; the host's module_t here), +8 state (1 = loaded), +0x10 image, +0x18 buffer
typedef struct { void *module; uint32_t state, pad; const void *image; void *buffer; } ro_module;
/* r28: the Module handle, the symbol name and the out pointer are
 * guest pointers and were dereferenced in place (r27 fixed the
 * image, not these): one at a page end crashed the host instead of
 * failing the lookup. Copy in/out through plat_mem_read/write; a
 * name is bounded (a mangled name past the bound is not defined). */
static int ro_read_module(const void *mod, ro_module *out) {
    return mod && !plat_mem_read((uint64_t)(uintptr_t)mod, out, sizeof *out);
}
static int ro_write_module(void *mod, const ro_module *in) {
    return mod && !plat_mem_write((uint64_t)(uintptr_t)mod, in, sizeof *in);
}
static int ro_read_name(const char *name, char *out, size_t cap) {
    if (!name || cap < 2) return 0;
    /* r182 (04-6): name + done envolvia cerca de UINT64_MAX a
     * direcciones bajas y plat_mem_read podia leer esa pagina como
     * el nombre. Si el rango acotado envuelve, ilegible sin leer. */
    if ((uint64_t)(uintptr_t)name > UINT64_MAX - (uint64_t)(cap - 1)) return 0;
    size_t done = 0;
    while (done + 1 < cap) {
        size_t want = cap - 1 - done < 256 ? cap - 1 - done : 256;
        if (plat_mem_read((uint64_t)(uintptr_t)name + done, out + done, want)) {
            /* The chunk crossed into an unmapped page: the name may
             * still end before it. Finish byte by byte. */
            while (done + 1 < cap) {
                if (plat_mem_read((uint64_t)(uintptr_t)name + done, out + done, 1)) return 0;
                if (!out[done]) return 1;
                done++;
            }
            return 0;
        }
        char *z = memchr(out + done, 0, want);
        if (z) return 1;
        done += want;
    }
    return 0;
}
static int ro_write_out(uintptr_t *out, uintptr_t v) {
    /* r29: a null out counted as written: the lookup reported
     * success and the game read its uninitialised result. */
    return out && !plat_mem_write((uint64_t)(uintptr_t)out, &v, sizeof v);
}
static module_t *module_from_rm(const void *mod, ro_module *out) {
    ro_module rm;
    if (!ro_read_module(mod, &rm) || rm.state != 1) return NULL;
    if (!ro_token_alive(rm.pad, rm.module)) return NULL;   /* r224 (04-1): copia caducada/forjada sin token vivo de esta carga */
    for (int i = 0; i < g_nmod; i++) if (rm.module == (void *)&g_mod[i] && g_mod[i].nro && g_mod[i].loaded) { if (out) *out = rm; return &g_mod[i]; }
    return NULL;
}
static module_t *module_from(const void *mod) { return module_from_rm(mod, NULL); }

HLE_FORCE("_ZN2nn2ro18LookupModuleSymbolEPmPKNS0_6ModuleEPKc", "look up a definition by name in one loaded NRO", Result, h_ro_LookupModuleSymbol, uintptr_t *out, const void *mod, const char *name) {
    ro_module em;
    char nm[4096];
    int have = ro_read_name(name, nm, sizeof nm);
    /* r221 (04-3): bastaba module==stand-in y state==1 en la copia
     * guest: un handle forjado (pad=0 o de una carga ya descargada)
     * servia los EOS_* sin carga viva. El token de r115 tambien
     * aqui, sin consumirlo. */
    if (ro_read_module(mod, &em) && em.module == &g_eos_module && em.state == 1 && eos_token_alive(em.pad)) {   // the EOS stand-in: its EOS_* functions are the stubs the stand-in answers; any other name is not defined
        void *e = have && eos_defined(nm) ? nro_import_stub(nm) : NULL;
        if (!e) return RO_FAIL;
        return ro_write_out(out, (uintptr_t)e) ? 0 : RO_FAIL;
    }
    module_t *m = module_from(mod); void *p = m && have ? module_sym(m, nm) : NULL;
    // A name the loaded module does not define fails on Horizon too (ldr:ro's not-found result), and games probe for one: Portal's Source engine asks each module for BuiltDebug, which
    // only its debug builds define. Only a module the host does not know is wrong
    if (!p && m) { static _Atomic int n; if (atomic_load_explicit(&n, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&n, 1, memory_order_relaxed) < 8 /* r164 (04-9): contador de log sin carga previa, envolvia y reabría el log */) { char lb[129]; LOG("ro::LookupModuleSymbol %s: not defined in that module (failure, as on Horizon)", have ? ro_log_name(nm, lb, sizeof lb) : "(unreadable)"); } return RO_FAIL; }   /* r125 (04-10) */
    if (!p) { static _Atomic int red; if (!atomic_exchange(&red, 1)) { char lb[129]; LOG("[RED] ro::LookupModuleSymbol %s: not a loaded module", have ? ro_log_name(nm, lb, sizeof lb) : "(unreadable)"); } return RO_FAIL; }   /* r125 (04-10) */
    return ro_write_out(out, (uintptr_t)p) ? 0 : RO_FAIL;
}

// As the SDK computes it (sdk+0x3471c0, no service): the bss size from the NRO header
HLE_FORCE("_ZN2nn2ro13GetBufferSizeEPmPKv", "the bss size from the NRO header, as the SDK computes it", Result, h_ro_GetBufferSize, size_t *out, const void *image) {
    /* r26: the header was read in place with no size to check
     * against: an image pointer at a page end crashed the host in
     * memcmp instead of failing as not-an-NRO. */
    uint8_t h[0x3c];
    if (!image || plat_mem_read((uint64_t)(uintptr_t)image, h, sizeof h) ||
        memcmp(h + 0x10, "NRO0", 4)) return RO_NOT_NRO;
    uint32_t bss;
    memcpy(&bss, h + 0x38, sizeof bss);
    return ro_write_out((uintptr_t *)out, bss) ? 0 : RO_FAIL;
}

// With the stand-in on, a LoadModule of the online SDK succeeds without loading anything: the handle names the stand-in, and the game's EOS_* imports (stubs since load time)
// answer as the SDK would offline (hle_eos.c). The game takes the path of an SDK that loaded but has no network, not of one that failed to load
static Result eos_standin_load(void *mod, const void *image, void *buf, const char *hx, uint32_t n) {
    uint32_t tok = eos_token_new();   /* r115 (04-9) */
    if (!tok) { RO_LOG("[RED] ro::LoadModule: no memory for the EOS stand-in token: not loaded"); return RO_FAIL; }
    ro_module rm = {&g_eos_module, 1, tok, image, buf};
    /* r29: a null handle counted as loaded (and, below, a real
     * module loaded with nowhere to record it could never unload). */
    atomic_fetch_add_explicit(&g_eos_loads, 1, memory_order_relaxed);   // r94: counted before the handle is published, so a concurrent LookupSymbol sees it
    if (!mod || !ro_write_module(mod, &rm)) { eos_token_take(tok); atomic_fetch_sub_explicit(&g_eos_loads, 1, memory_order_relaxed); LOG("[RED] ro::LoadModule: the Module handle %p is not writable: not loaded", mod); return RO_FAIL; }
    RO_LOG("ro::LoadModule: %s… (%u bytes) is an online SDK (Epic Online Services): not loaded, the offline EOS stand-in answers its calls (DM_EOS_STANDIN=0 refuses it)", hx, n);
    return 0;
}

HLE_FORCE("_ZN2nn2ro10LoadModuleEPNS0_6ModuleEPKvPvmi", "load an NRO rewritten offline (loader.c): found by the image's SHA-256, relocated against the loaded modules, its init called",
          Result, h_ro_LoadModule, void *mod, const void *image, void *buf, size_t size, int flag) {
    /* r27: the header was still read in place and the whole image
     * hashed in place (r26 fixed GetBufferSize/RegisterModuleInfo,
     * not this): size is the guest's claim, so an image at a page
     * end, or one whose body crosses into an unmapped page, crashed
     * the host in memcmp/plat_sha256 instead of failing the load.
     * Header and hash go through plat_mem_read, in chunks. */
    uint8_t h[0x1c];
    if (!image || size < 0x1c ||
        plat_mem_read((uint64_t)(uintptr_t)image, h, sizeof h) ||
        memcmp(h + 0x10, "NRO0", 4)) return RO_NOT_NRO;
    uint32_t n;
    memcpy(&n, h + 0x18, sizeof n);
    // r25: the header's image size was hashed unchecked: a torn or
    // truncated NRO naming more bytes than the buffer the game handed
    // over made plat_sha256 read past it (host crash) instead of the
    // load failing as it does for an unknown hash.
    if (n < 0x1c || n > size) { RO_LOG("[RED] ro::LoadModule: image header names %u bytes, the buffer is %#zx: not loaded", n, size); return RO_FAIL; }
    uint8_t sha[32];
    {
        plat_sha256_t ctx;
        plat_sha256_init(&ctx);
        uint8_t chunk[65536];
        for (uint32_t off = 0; off < n;) {
            size_t want = n - off < sizeof chunk ? n - off : sizeof chunk;
            if (plat_mem_read((uint64_t)(uintptr_t)image + off, chunk, want)) {
                RO_LOG("[RED] ro::LoadModule: image bytes %#x+%#zx are not readable: not loaded", off, want);
                return RO_FAIL;
            }
            plat_sha256_update(&ctx, chunk, want);
            off += (uint32_t)want;
        }
        plat_sha256_final(sha, &ctx);
    }
    char hx[17]; for (int k = 0; k < 8; k++) snprintf(hx + 2 * k, 3, "%02x", sha[k]);
    // Online SDKs are never loaded, whatever the game (packer/nro_collect.py ONLINE_SDKS: Epic Online Services, known by its export EOS_Platform_Create). Hades and Hades II load
    // rom:/nro/EOSSDK-Switch-Shipping.nro for Epic-account cross-save (Auth, Connect, PlayerDataStorage), which the host cannot serve; the real SDK would at best fail its login and at
    // worst wait on time-outs or contact Epic's servers. Refused (DM_EOS_STANDIN=0), the game's EOS_Platform_Create stays a stub, it logs "[EOS] Failed to create platform" and plays offline with local
    // saves, as before the host loaded NROs. The pack leaves such an NRO out (a "refused" row in nro.tsv); an older nro.tsv that has it is caught by the export below.
    // With the stand-in on (the default for such a game) the SDK is still not loaded, but the load succeeds and the offline EOS stand-in answers (eos_standin_load above)
    if (eos_standin_on() && nro_refused(sha)) return eos_standin_load(mod, image, buf, hx, n);
    if (nro_refused(sha)) { RO_LOG("ro::LoadModule: refused %s… (%u bytes): an online SDK (Epic Online Services), not loaded; the game plays offline", hx, n); return RO_FAIL; }
    pthread_mutex_lock(&g_ro_mu);
    module_t *m = nro_find(sha);
    if (!m) { pthread_mutex_unlock(&g_ro_mu); RO_LOG("[RED] ro::LoadModule: no rewritten NRO with SHA-256 %s… (%u bytes): it is not in the patched modules' nro.tsv", hx, n); return RO_FAIL; }
    if (module_sym(m, "EOS_Platform_Create") && eos_standin_on()) { pthread_mutex_unlock(&g_ro_mu); return eos_standin_load(mod, image, buf, hx, n); }
    if (module_sym(m, "EOS_Platform_Create")) { pthread_mutex_unlock(&g_ro_mu); RO_LOG("ro::LoadModule: refused %s (%s…): an online SDK (Epic Online Services), not loaded; the game plays offline", m->name, hx); return RO_FAIL; }
    // r104: ldr:ro loads only a hash a live NRR registered (the EOS stand-in
    // paths above are the existing exception); unregistered, or after
    // UnregisterModuleInfo, the load fails as on a console
    if (!ro_registered(sha)) { pthread_mutex_unlock(&g_ro_mu); RO_LOG("[RED] ro::LoadModule: %s (%s…) is not registered by any live NRR: not loaded", m->name, hx); return RO_FAIL; }
    if (m->loaded) { pthread_mutex_unlock(&g_ro_mu); RO_LOG("[RED] ro::LoadModule: %s (%s…) is loaded already", m->name, hx); return RO_FAIL; }
    if (m->nro_size != n) RO_LOG("[RED] ro::LoadModule: %s is %u bytes, nro.tsv says %u", m->name, n, m->nro_size);
    uint32_t tok = ro_token_new(m);   /* r224 (04-1) */
    if (!tok) { pthread_mutex_unlock(&g_ro_mu); RO_LOG("[RED] ro::LoadModule: no memory for the module token: %s not loaded", m->name); return RO_FAIL; }
    ro_module rm = {m, 1, tok, image, buf};
    if (!mod || !ro_write_module(mod, &rm)) {
        ro_token_take(tok, m);
        pthread_mutex_unlock(&g_ro_mu);
        RO_LOG("[RED] ro::LoadModule: the Module handle %p is not writable: %s not loaded", mod, m->name);
        return RO_FAIL;
    }
    nro_load(m);
    RO_LOG("ro::LoadModule %s (SHA-256 %s…, %u bytes, buffer %#zx, bind %s): init %s", m->name, hx, n, size, flag & 1 ? "now" : "lazy", m->init ? "called" : "none");
    /* r94: g_ro_mu is held through the init, as the SDK holds g_RoLock
     * over a load. Released before it, a second thread could UnloadModule
     * the module first: fini ran before init, nro_unload rebound its
     * imports away, and then init registered an unloaded module. */
    if (m->init) ((void (*)(void))(m->base + m->init))();   // as RoModule::CallInit: the module's _init (registers it and runs its init_array)
    pthread_mutex_unlock(&g_ro_mu);
    return 0;
}

// SDK 19 adds a bool after the bind flag (Hades II imports only this form, for its Epic Online Services NRO)
HLE_FORCE("_ZN2nn2ro10LoadModuleEPNS0_6ModuleEPKvPvmib", "load an NRO rewritten offline (as the form without the bool)", Result, h_ro_LoadModule2, void *m, const void *image, void *buf, size_t size, int flag, int b) {
    (void)b; return h_ro_LoadModule(m, image, buf, size, flag);
}

HLE_FORCE("_ZN2nn2ro8FinalizeEv", "Initialize opened no ldr:ro session", void, h_ro_Finalize, void) { RO_LOG("[RED] ro::Finalize: Initialize opened no ldr:ro session on the host"); } /* r187 (04-10) */

HLE_FORCE("_ZN2nn2ro12UnloadModuleEPNS0_6ModuleE", "unload an NRO: its fini, then out of the symbol lookups", void, h_ro_UnloadModule, void *mod) {
    ro_module em;
    if (ro_read_module(mod, &em) && em.module == &g_eos_module && em.state == 1) {
        /* r29: a copied handle unloaded twice drove the count
         * negative, and LookupSymbol then refused the stand-in's
         * names while a real handle still held it.
         * r115 (04-9): solo decrementar si el token de esta carga
         * sigue vivo; la copia y el original comparten token, asi que
         * descargar ambos cuenta una sola vez. */
        if (eos_token_take(em.pad)) {
            int left = atomic_load_explicit(&g_eos_loads, memory_order_relaxed);
            while (left > 0 && !atomic_compare_exchange_weak_explicit(&g_eos_loads, &left, left - 1, memory_order_relaxed, memory_order_relaxed)) { }
        } else RO_LOG("[RED] ro::UnloadModule: an EOS stand-in handle copy whose load was already unloaded: not counted again");
        em.state = 0; em.module = NULL; em.pad = 0; ro_write_module(mod, &em);
        RO_LOG("ro::UnloadModule: the offline EOS stand-in"); return;
    }
    /* r94: the claim, the fini and the unload are one transition under
     * g_ro_mu. Outside it, two threads unloading the same handle both
     * passed module_from and ran fini and nro_unload twice. */
    pthread_mutex_lock(&g_ro_mu);
    ro_module hm; module_t *m = module_from_rm(mod, &hm);
    if (!m || !m->loaded || !ro_token_take(hm.pad, m)) { pthread_mutex_unlock(&g_ro_mu); RO_LOG("[RED] ro::UnloadModule: not a loaded module (%p)", mod); return; }   /* r224 (04-1): el token se consume una vez */
    if (m->fini) ((void (*)(void))(m->base + m->fini))();   // as RoModule::CallFini
    nro_unload(m);
    ro_module rm;
    if (ro_read_module(mod, &rm)) { rm.state = 0; rm.module = NULL; rm.pad = 0; ro_write_module(mod, &rm); }
    pthread_mutex_unlock(&g_ro_mu);
}

// The NRR registers its hashes with the service, which checks a module's hash against them at load: r104 keeps that registry (above) instead of
// validating the NRR's shape and forgetting it, so LoadModule can refuse an unregistered hash and UnregisterModuleInfo means something
HLE_FORCE("_ZN2nn2ro18RegisterModuleInfoEPNS0_16RegistrationInfoEPKv", "register an NRR: its hashes are kept and checked at LoadModule (r104)", Result, h_ro_RegisterModuleInfo, void *info, const void *nrr) {
    const uint8_t *r = nrr;
    /* r26: r[5] and the fields at +0x340/+0x4c0 were read in place
     * before the plausibility check below could run: a truncated
     * NRR at a page end crashed the host instead of being refused.
     * Copy the header fields out through plat_mem_read first. */
    uint8_t head[8];
    if (!info || !r || plat_mem_read((uint64_t)(uintptr_t)r, head, sizeof head) ||
        memcmp(head, "NRR0", 4)) return RO_FAIL;
    // r104: an unknown NRR version is not v0, and an NRR registering no hash
    // registers nothing: both refused, as the service refuses them
    if (head[5] > 1) { RO_LOG("[RED] ro::RegisterModuleInfo: unknown NRR version %u: refused", head[5]); return RO_FAIL; }
    // Version 1 (the byte at +5; the Switch 2's: Mario Tennis Fever) has a header 0x180 bytes longer, the same fields after it: program ID +0x4b0, size +0x4b8, hash table +0x4c0, count +0x4c4
    size_t hdr = head[5] == 1 ? 0x4c0 : 0x340;
    uint32_t fields[2];
    if (plat_mem_read((uint64_t)(uintptr_t)(r + hdr), fields, sizeof fields)) {
        RO_LOG("[RED] ro::RegisterModuleInfo: the NRR header at %#zx is not readable: refused", hdr);
        return RO_FAIL;
    }
    uint32_t off = fields[0], cnt = fields[1], refused = 0;
    // r25: off/cnt come from the guest's NRR header and were walked
    // unchecked (r + off + 32*i): a torn registration read host memory
    // far past the NRR. The table must lie after the header fields and
    // hold a plausible number of hashes (FFX registers 1,432 NROs).
    if (!cnt || off < hdr + 8 || cnt > 65536 || (uint64_t)off + 32ull * cnt > 64ull << 20) {
        RO_LOG("[RED] ro::RegisterModuleInfo: hash table at %#x with %u hashes is not plausible: refused", off, cnt);
        return RO_FAIL;
    }
    uint8_t (*hashes)[32] = malloc((size_t)cnt * sizeof *hashes);
    if (!hashes) return RO_FAIL;   /* r146 (04-4): cnt guest hasta 65536 sin memoria era die() */
    for (uint32_t i = 0; i < cnt; i++) {
        if (plat_mem_read((uint64_t)(uintptr_t)(r + off + 32ull * i), hashes[i], sizeof hashes[i])) {
            RO_LOG("[RED] ro::RegisterModuleInfo: hash %u of %u is not readable: refused", i, cnt);
            free(hashes);
            return RO_FAIL;
        }
        refused += nro_refused(hashes[i]);
    }
    // An NRR that registers only online SDKs the host refuses (Hades and Hades II: game.nrr with the one EOS SDK hash) registers for the stand-in; with DM_EOS_STANDIN=0 it fails as
    // every registration did before the host loaded NROs, so such a game takes the path it took then (it never asked for the module)
    if (refused == cnt && eos_standin_on()) { RO_LOG("ro::RegisterModuleInfo: an NRR that registers only online SDKs (%u hashes), registered for the offline EOS stand-in", cnt); if (!ro_reg_store(info, hashes, cnt)) { free(hashes); RO_LOG("[RED] ro::RegisterModuleInfo: too many live registrations: refused"); return RO_FAIL; } return 0; }
    if (refused == cnt) { RO_LOG("ro::RegisterModuleInfo: refused an NRR that registers only online SDKs (%u hashes), as before NROs were loaded; the game plays offline", cnt); free(hashes); return RO_FAIL; }
    static _Atomic unsigned n; if (atomic_load_explicit(&n, memory_order_relaxed) < 20 && atomic_fetch_add_explicit(&n, 1, memory_order_relaxed) < 20)   /* r170 (04-1): sin carga previa el int envolvia (UB) y reabria el log */ LOG("ro::RegisterModuleInfo: NRR with %u hashes", cnt);
    if (!ro_reg_store(info, hashes, cnt)) { free(hashes); RO_LOG("[RED] ro::RegisterModuleInfo: too many live registrations: refused"); return RO_FAIL; }   // r104, r143 (04-5)
    return 0;
}

HLE_FORCE("_ZN2nn2ro20UnregisterModuleInfoEPNS0_16RegistrationInfoE", "unregister an NRR: its hashes no longer load (r104)", void, h_ro_UnregisterModuleInfo, void *info) {
    pthread_mutex_lock(&g_reg_mu);
    ro_reg_t **p = &g_ro_regs;
    while (*p && (*p)->info != info) p = &(*p)->next;
    ro_reg_t *dead = *p;
    if (dead) {
        *p = dead->next; g_ro_nregs--; g_ro_hash_entries -= dead->cnt;   /* r266 (04-2) */
        if (g_ro_hash_cap) for (uint32_t i = 0; i < dead->cnt; i++) {
            size_t j = ro_hash_slot(dead->hashes[i]);
            if (g_ro_hash[j].used && g_ro_hash[j].count && !memcmp(g_ro_hash[j].sha, dead->hashes[i], 32)) g_ro_hash[j].count--;
        }
    }
    pthread_mutex_unlock(&g_reg_mu);
    if (!dead) { static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] ro::UnregisterModuleInfo: %p was not registered", info); return; }
    RO_LOG("ro::UnregisterModuleInfo: %u hashes unregistered", dead->cnt);
    free(dead->hashes); free(dead);
}

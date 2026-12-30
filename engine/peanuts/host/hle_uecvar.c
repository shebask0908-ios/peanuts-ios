// Unreal console variables found by their registered names, and the texture streaming pool the profile's ue_texture_pool raises.
// The rewriter finds each TAutoConsoleVariable the host may write in main (packer/ue_cvar.py: its static constructor's registration, in any Unreal 4 / 5 build) and names it in main's
// fixups (UE_CVAR:<name>); the object holds at +0x10 the pointer to the variable's value, the game thread's copy, then the render thread's. Called on every present (nvn_present.c)
#include "hle.h"
#include <stdatomic.h>   /* r106: estado del tick */
#if defined(__unix__) || defined(__APPLE__)
size_t strnlen(const char *, size_t);   /* r227 (04-1): -std=c11 estricto no la declara sin feature macros, como hle_codec r198 */
#endif

static int rd(uint64_t a, void *out, size_t n) { return a >= 0x1000 && !plat_mem_read(a, out, n); }
/* r127 (04-1): el puntero al valor sale de memoria guest y el CAS lo
 * desreferenciaba en sitio: un val corrupto a memoria de solo lectura,
 * desmapeada tras la lectura, o del host, tumbaba el proceso o escribia
 * el target en memoria ajena en cada present. Solo se escribe si las dos
 * copias caen en rango guest conocido (modulo, heap abierto o alias
 * mapeado), y con escritura acotada a prueba de fallo, nunca
 * desreferencia directa. Sin CAS seguro queda la carrera relectura ->
 * escritura: el juego puede poner -1 o un valor mayor entre ambas y la
 * escritura lo pisa una vez; el siguiente present ya lo respeta. */
static int cvar_addr_ok(uint64_t a) {   // las dos copias int32 en [a, a+8)
    if (a < 0x1000 || (a & 3) || a > UINT64_MAX - 8) return 0;
    for (int i = 0; i < g_nmod; i++) {
        uint64_t b = (uint64_t)(uintptr_t)g_mod[i].base;
        if (b && a >= b && a - b <= g_mod[i].size && g_mod[i].size - (a - b) >= 8) return 1;
    }
    uint64_t hb; size_t hl; dm_guest_heap_range(&hb, &hl);
    if (hb && a >= hb && a - hb <= hl && hl - (a - hb) >= 8) return 1;
    uint64_t ab; size_t ac; dm_guest_alias_range(&ab, &ac);
    if (ab && a >= ab && a - ab <= ac && ac - (a - ab) >= 8 && !dm_guest_unmapped((uintptr_t)a, 8)) return 1;
    return 0;
}


// main's offset of the TAutoConsoleVariable registered under `name`, 0 if the rewriter found none (not an Unreal main, not one of ue_cvar.py's NAMES, or registered at two objects)
uint64_t dm_ue_cvar(const char *name) {
    if (!name) return 0;
    for (int i = 0; i < g_nmod; i++) if (g_mod[i].name && !strcmp(g_mod[i].name, "main"))   /* r157 (04-6): strcmp sobre name nulo */
        for (int k = 0; k < g_mod[i].n_ue_cvar && k < 8; k++) if (g_mod[i].ue_cvar[k].name && !strcmp(g_mod[i].ue_cvar[k].name, name)) return g_mod[i].ue_cvar[k].off;
    return 0;
}

// ue_texture_pool: r.Streaming.PoolSize, the megabytes Unreal's texture streamer keeps resident; past it the streamer drops the top mips of the textures in view. The game's
// device profile sets it (DRAGON QUEST VII Reimagined: 200 on the Switch, 1000 on Windows) and the streaming manager reads it again whenever it changes. The host raises a smaller
// value the game sets to the target, whenever the game sets it back; a larger one, or -1 (no pool size: the engine sizes its pool otherwise), stays. The profile key sets the
// target; DM_UE_TEXTURE_POOL overrides it, and DM_UE_TEXTURE_POOL=0 leaves the game's value
void dm_ue_cvar_tick(void) {
    /* r106: state/target/obj_off pelados: dos presents a la vez en el
     * primer tick corrian la inicializacion dos veces y uno podia leer
     * target/obj_off a medio escribir. Un solo hilo inicializa
     * (CAS -1 -> 2); los demas esperan a que asiente en 0 o 1. */
    static _Atomic int state = -1; static int target; static _Atomic int nlog; static uint64_t obj_off; static const char *src; static uint8_t *main_base;   /* r176 (04-6) */
    int st = atomic_load_explicit(&state, memory_order_acquire);
    if (!st || st == 2) return;   /* r106: 2 = otro hilo inicializando */
    if (st < 0) {
        int expect = -1;
        if (!atomic_compare_exchange_strong_explicit(&state, &expect, 2, memory_order_acq_rel, memory_order_acquire)) return;
        st = 0;
        const char *e = getenv("DM_UE_TEXTURE_POOL");
        /* r110: strtol sin endptr aceptaba "100junk" y un negativo
         * enorme truncaba en el cast a int. Digitos exactos con
         * signo opcional; basura = 0 (dejar el valor del juego). */
        long tv = DM_GAME_UE_TEXTURE_POOL;
        /* r137 (04-5): vacio explicito apagaba el target del perfil
         * (como un 0 puesto a mano) y la basura caia a 0 en silencio.
         * Vacio = sin poner, como el resto del arbol; basura en rojo. */
        if (e && strnlen(e, 257) > 256) e = "largo";   /* r227 (04-1): recorte/strlen escaneaban un env enorme entero por un conteo corto; cae al [RED] como la basura */
        if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; }   /* r151 (04-3): recorte env.txt */
        size_t en = e ? strlen(e) : 0;
        while (en && (e[en - 1] == ' ' || e[en - 1] == '\t' || e[en - 1] == '\r' || e[en - 1] == '\n')) en--;
        if (en) { const char *q = e, *qe = e + en; int neg = *q == '-'; if (neg || *q == '+') q++; long v = 0; int dig = 0, ok = 1;   /* r227 (04-1): "+100" caia al [RED] y apagaba el target; los demas lectores numericos aceptan el signo */
            for (; q < qe; q++) { if (*q < '0' || *q > '9') { ok = 0; break; } dig++; if (v <= 65536) v = v * 10 + (*q - '0'); }
            if (ok && dig) tv = neg ? -v : v;
            else { LOG("[RED] DM_UE_TEXTURE_POOL: want megabytes (0 leaves the game's value); leaving it"); tv = 0; } }
        /* r169 (04-8): un target pasado de 65536 MB se recortaba
         * en silencio y el log anunciaba 65536 como lo pedido. */
        if (tv > 65536) LOG("[RED] Unreal r.Streaming.PoolSize target is past the host cap: clamped to 65536 MB");
        target = tv > 65536 ? 65536 : (int)tv; src = en ? "DM_UE_TEXTURE_POOL" : "game profile ue_texture_pool";   /* r151 (04-3) */
        if (target <= 0) { if (DM_GAME_UE_TEXTURE_POOL) LOG("main: Unreal r.Streaming.PoolSize left as the game sets it (%s)", src); atomic_store_explicit(&state, 0, memory_order_release); return; }
        obj_off = dm_ue_cvar("r.Streaming.PoolSize");
        if (!obj_off) { LOG("[RED] main: Unreal r.Streaming.PoolSize not found in main by the rewriter (ue_cvar.py; %s %d MB not applied)", src, target); atomic_store_explicit(&state, 0, memory_order_release); return; }
        /* r176 (04-6): la base de main se buscaba escaneando los
         * modulos en cada present; se guarda al inicializar (main
         * no se mueve) y el tick la usa directa. */
        for (int i = 0; i < g_nmod; i++) if (g_mod[i].name && !strcmp(g_mod[i].name, "main")) { main_base = g_mod[i].base; break; }
        LOG("main: Unreal r.Streaming.PoolSize at main+%#llx, raised to %d MB (%s)", (unsigned long long)obj_off, target, src);
        atomic_store_explicit(&state, 1, memory_order_release);   /* r106: publica target/obj_off/src */
    }
    uint8_t *base = main_base;   /* r176 (04-6): guardada al inicializar; r157 (04-6) el nombre podia ser nulo en el escaneo */
    uint64_t val;
    if (!base || obj_off > UINT64_MAX - (uint64_t)(uintptr_t)base - 0x18 || !rd((uint64_t)(uintptr_t)base + obj_off + 0x10, &val, sizeof val) || !val) return;   /* r180 (04-7): la guarda miraba obj_off solo y base+obj_off envolvia a memoria baja */   // not created yet
    if (!cvar_addr_ok(val)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] main: Unreal r.Streaming.PoolSize value pointer %#llx is not in a known guest range: %d MB not applied", (unsigned long long)val, target); return; }   /* r188 (04-9): el init anunciaba el target y el tick lo descartaba en silencio */   /* r127 (04-1): rango guest validado; r91: desalineado fuera */
    for (int c = 0; c < 2; c++) {
        uint64_t a = val + 4 * (uint64_t)c;
        int32_t cur;
        if (!rd(a, &cur, sizeof cur) || cur <= 0 || cur >= target) continue;
        /* r91: a plain store overwrote whatever the game set between the
         * read and here -- including -1 (no pool) or a larger pool, both
         * of which must stay. r127 (04-1): sin CAS en sitio, relectura
         * inmediata y escritura acotada; la ventana restante es la de
         * arriba. */
        int32_t again;
        if (!rd(a, &again, sizeof again) || again != cur) continue;
        if (plat_mem_write(a, &target, sizeof target)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] main: Unreal r.Streaming.PoolSize (%s thread) is not writable: %d MB not applied", c ? "render" : "game", target); continue; }   /* r188 (04-9) */
        { int nl = atomic_load_explicit(&nlog, memory_order_relaxed); if (nl < 8 && atomic_compare_exchange_strong_explicit(&nlog, &nl, nl + 1, memory_order_relaxed, memory_order_relaxed)) LOG("main: Unreal r.Streaming.PoolSize (%s thread) %d → %d MB (%s)", c ? "render" : "game", cur, target, src); }   /* r157 (04-6): fetch_add por present envolvia int */
    }
}

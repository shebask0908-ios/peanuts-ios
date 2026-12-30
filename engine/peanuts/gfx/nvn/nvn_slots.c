// NVN takeover: the name table and its slots, the bootstrap loader, the unimplemented stub, the empty implementations, the big host stack and DM_NVN_PROF
#include "nvn_internal.h"
#include <pthread.h>   /* r106: pthread_once de nvn_counting */

// ---------- Slot table, thunks, unimplemented stubs ----------
nvn_slot_t nvn_slot[NVN_NFUNC];                 // The thunk accesses it by i*16; the layout must not change
_Static_assert(sizeof(nvn_slot_t) == 16, "the trampolines are addressed in 16-byte steps");
extern void *nvn_thunk[NVN_NFUNC], *nvn_thunk_fast[NVN_NFUNC];
// Call counts (the counting trampolines, nvn_thunks.S): only when asked for (DM_NVN_TSV_CALLS=1, or a per-frame table DM_NVN_TSV with its call rows; DM_NVN_TSV_CALLS=0
// writes only the timing rows): each count is an atomic add on a cache line every recording thread shares. Otherwise the game gets the uncounted trampolines and the
// per-frame call lines are not written (nxnative e250bb8b)
static int g_counting;
static void counting_init(void) {
    /* r106: atoi de un valor enorme es UB y "0junk" contaba como
     * apagado sin decirlo; solo "0" exacto apaga, como DM_NVN_LOG. */
    const char *c = getenv("DM_NVN_TSV_CALLS");
    /* r114: DM_NVN_TSV_CALLS="" encendia el conteo ("" != "0") mientras
     * nvn_present leia calls=atoi("")=0, y DM_NVN_TSV="" lo encendia sin
     * archivo que abrir. Vacio explicito = apagado; TSV vacio = ausente. */
    const char *t = getenv("DM_NVN_TSV");
    /* r126 (03-8): "false"/"off"/basura encendian el conteo (solo "0"
     * exacto apagaba), contra el bool exacto del resto de env. */
    int c_on = nvn_env_es(c, "1") || nvn_env_es(c, "true") || nvn_env_es(c, "on");   /* r142 (03-10) */
    if (!nvn_env_vacio(c) && !c_on && !nvn_env_es(c, "0") && !nvn_env_es(c, "false") && !nvn_env_es(c, "off"))
        LOG("[RED] DM_NVN_TSV_CALLS: not a boolean (want 1/true/on or 0/false/off); off");
    /* r144 (03-6): TSV_CALLS solo-espacios/CRLF es ausente (nvn_env_vacio),
     * no un apagado explicito: con DM_NVN_TSV puesto no contaba. El ""
     * exacto sigue apagando (r114). */
    g_counting = c && *c && !nvn_env_vacio(c) ? c_on : c && !*c ? 0 : !nvn_env_vacio(t);
}
int nvn_counting(void) {
    /* r106: dos hilos en el primer lookup corrian la lectura del env a
     * la vez sobre el static pelado. */
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, counting_init);
    return g_counting;
}
extern void nvn_unimpl_entry(void);
extern void nvn_prof_entry(void);
extern void nvn_big_entry(void);
void *nvn_big_real[NVN_NFUNC];            // the real implementation of functions that run on the big host stack (nvn_entry.S nvn_big_entry)
void *nvn_real[NVN_NFUNC];               // DM_NVN_PROF: the real implementation called by the timing wrapper
_Atomic uint64_t nvn_prof_ticks[NVN_NFUNC]; // DM_NVN_PROF: cumulative time of each function (cntvct counts)
static _Atomic uint8_t g_unimpl_seen[NVN_NFUNC];

uint64_t nvn_unimpl_c(nvn_slot_t *slot, uint64_t x0, uint64_t x1, uint64_t x2) {
    /* r91: a slot outside the table (NULL, a stale thunk) made the index
     * huge and the seen-byte and the name read/written out of bounds;
     * the plain ++ also raced and wrapped back to "first call". */
    /* r129 (03-10): comparar punteros ajenos con < es UB en C; por
     * enteros, y el indice sale de la diferencia de direcciones. */
    uintptr_t slot_at = (uintptr_t)slot, table_at = (uintptr_t)nvn_slot;
    if (!slot || slot_at < table_at || slot_at >= table_at + NVN_NFUNC * sizeof *nvn_slot ||
        (slot_at - table_at) % sizeof *nvn_slot) {
        static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-7): contador de log sin carga previa, envolvia y reabría el log */)   /* r154 (03-7): log por llamada sin acotar (el slot valido ya era una vez) */
            LOG("[RED] NVN unimplemented function called through a slot outside the table (%p, x0=%#llx x1=%#llx x2=%#llx)", (void *)slot, (unsigned long long)x0, (unsigned long long)x1, (unsigned long long)x2);
        return 0;
    }
    unsigned i = (unsigned)((slot_at - table_at) / sizeof *nvn_slot);   /* r129 (03-10) */
    if (!atomic_exchange_explicit(&g_unimpl_seen[i], 1, memory_order_relaxed))
        LOG("[RED] NVN unimplemented function called: %s (x0=%#llx x1=%#llx x2=%#llx)", nvn_names[i] ? nvn_names[i] : "(unnamed)", x0, x1, x2);   /* r157 (03-5) */
    return 0;
}

int g_log;
static unsigned g_nsem;                          // Number of semantic implementations (filled by nvn_init_slots)

/* r155 (03-7): registrar nim implementaciones escaneaba nvn_names
 * entero por cada una (nim x NVN_NFUNC strcmp en el constructor) y
 * nvn_lookup repetia el escaneo lineal por llamada guest (el parcial
 * de r154 (03-7)): un BootstrapLoader en bucle con nombres validos
 * pagaba NVN_NFUNC strcmp por llamada. Hash abierto nombre->indice,
 * construido una vez en nvn_init_slots_once; sin memoria para el
 * indice se escanea como antes. */
static unsigned *g_name_idx, g_name_mask;
static unsigned name_h(const char *s_) { uint32_t h = 2166136261u; while (*s_) h = (h ^ (uint8_t)*s_++) * 16777619u; return h; }
static unsigned name_find(const char *name) {   // NVN_NFUNC = no esta
    if (g_name_idx) {
        for (unsigned j = name_h(name) & g_name_mask; g_name_idx[j]; j = (j + 1) & g_name_mask)
            if (!strcmp(nvn_names[g_name_idx[j] - 1], name)) return g_name_idx[j] - 1;
        return NVN_NFUNC;
    }
    unsigned i = 0; while (i < NVN_NFUNC && (!nvn_names[i] || strcmp(nvn_names[i], name))) i++;   /* r157 (03-5): el hash salta nulos (r155); el escaneo de reserva y big/prof los desreferenciaban */
    return i;
}
static void nvn_init_slots_once(void) {   /* r129 (03-10): el static pelado dejaba a un segundo hilo leer la tabla a medio llenar (done=1 antes de llenarla) */
    static int done; if (done) return; done = 1;
    { unsigned cap = 16; while (cap < (unsigned)NVN_NFUNC * 2) cap <<= 1;
      g_name_idx = calloc(cap, sizeof *g_name_idx);
      /* r188 (03-5): sin memoria para el indice se caia al escaneo
       * lineal en silencio (correcto, pero cada lookup pagaba
       * NVN_NFUNC strcmp sin decir por que). */
      if (!g_name_idx) LOG("[RED] NVN name index: no memory; name lookups scan the table");
      if (g_name_idx) { g_name_mask = cap - 1;
          for (unsigned i = 0; i < NVN_NFUNC; i++) {
              if (!nvn_names[i]) continue;
              for (unsigned j = name_h(nvn_names[i]) & g_name_mask;; j = (j + 1) & g_name_mask) {
                  if (!g_name_idx[j]) { g_name_idx[j] = i + 1; break; }
                  if (!strcmp(nvn_names[g_name_idx[j] - 1], nvn_names[i])) break;   // duplicado: el primero, como el escaneo
              }
          }
      } }
    { const char *e = getenv("DM_NVN_LOG");   /* r126 (03-8): "false"/basura encendian el log; bool exacto */
      g_log = nvn_env_es(e, "1") || nvn_env_es(e, "true") || nvn_env_es(e, "on");   /* r142 (03-10) */
      if (!nvn_env_vacio(e) && !g_log && !nvn_env_es(e, "0") && !nvn_env_es(e, "false") && !nvn_env_es(e, "off")) LOG("[RED] DM_NVN_LOG: not a boolean (want 1/true/on or 0/false/off); off"); }
    unsigned long sz;
    const nvn_impl *im = (const nvn_impl *)plat_table("swnvn", &sz);
    unsigned nim = im ? (unsigned)(sz / sizeof *im) : 0, hit = 0;
    for (unsigned i = 0; i < NVN_NFUNC; i++) nvn_slot[i].fn = (void *)nvn_unimpl_entry;
    for (unsigned k = 0; k < nim; k++) {
        /* r114: una entrada con name/fn nulos tumbaba el strcmp o dejaba
         * el slot con fn nulo (el thunk saltaba a 0) en vez de decirlo. */
        if (!im[k].name || !im[k].fn) die("NVN implementation table entry %u has no %s", k, im[k].name ? "function" : "name");
        unsigned i = name_find(im[k].name);   /* r155 (03-7) */
        if (i == NVN_NFUNC) die("NVN implementation %s is not in main's name table", im[k].name);
        // two files defining one name both link (each entry is static): the one the linker placed later would win
        if (nvn_slot[i].fn != (void *)nvn_unimpl_entry) die("NVN implementation %s is defined twice", im[k].name);
        nvn_slot[i].fn = im[k].fn; hit++;
    }
    g_nsem = hit;
}
static void nvn_init_slots(void) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, nvn_init_slots_once);
}

void *nvn_lookup(const char *name) {
    if (!name) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-7): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] NVN address lookup of a null name"); return NULL; }   /* r154 (03-7) */   // r91: strcmp below dereferenced it before the log's own null check
    /* r118 (03-1): name es guest (BootstrapLoader/GetProcAddress) y el
     * strcmp y el %s lo recorrian en sitio: un nombre sin NUL al final
     * de una pagina tumbaba el host en vez de devolver NULL. Copia
     * acotada por trozos; sin NUL en 255 bytes no es un nombre NVN. */
    /* r178 (03-8): name+done envolvia cerca del fin del espacio
     * guest y la copia acotada leia memoria baja ajena como si
     * fuera la continuacion del nombre. */
    if ((uint64_t)(uintptr_t)name > UINT64_MAX - 255) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] NVN address lookup of a name wrapping the guest address space"); return NULL; }
    char shown[256]; size_t done = 0; int have = 0;
    while (done + 1 < sizeof shown) {
        size_t want = sizeof shown - 1 - done < 32 ? sizeof shown - 1 - done : 32;
        if (plat_mem_read((uint64_t)(uintptr_t)name + done, shown + done, want)) {
            while (done + 1 < sizeof shown && !plat_mem_read((uint64_t)(uintptr_t)name + done, shown + done, 1)) {
                if (!shown[done]) { have = 1; break; }
                done++;
            }
            break;
        }
        char *z = memchr(shown + done, 0, want);
        if (z) { done = (size_t)(z - shown); have = 1; break; }
        done += want;
    }
    /* r191 (03-10): un nombre de exactamente 255 bytes + NUL cabe
     * en shown[256] pero el bucle paraba en done=255 sin mirar el
     * byte 255, como el de 63 de vi antes de r176. */
    if (!have && done == sizeof shown - 1 && !plat_mem_read((uint64_t)(uintptr_t)name + done, shown + done, 1) && !shown[done]) have = 1;
    if (!have) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-7): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] NVN address lookup of an unreadable or overlong name at %p", (const void *)name); return NULL; }   /* r154 (03-7) */
    shown[done] = 0;
    nvn_init_slots();
    { unsigned i = name_find(shown); if (i < NVN_NFUNC) return nvn_counting() ? nvn_thunk[i] : nvn_thunk_fast[i]; }   /* r155 (03-7) */
    for (size_t i = 0; i < done; i++) if ((unsigned char)shown[i] < 0x20 || (unsigned char)shown[i] >= 0x7f) shown[i] = '?';   /* r134 (03-5): nombre guest con controles forjaba lineas del log; r192 (03-9): >=0x80 viajaba crudo y el log quedaba no UTF-8 */
    { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-7): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] NVN address lookup of an unknown name: %s", shown); }   /* r154 (03-7); r155 (03-7): hash, ya no escaneo */
    return NULL;
}

// nvnBootstrapLoader is imported by main (defined in sdk); after it is forcibly taken over, the NVN driver in sdk is no longer referenced
HLE_FORCE("nvnBootstrapLoader", "the NVN graphics API is replaced wholesale with a host null device (Metal behind it); the SDK's NVN driver does not run",
          void *, h_nvnBootstrapLoader, const char *name) { return nvn_lookup(name); }

// Commands that only affect GPU state / only execute on the GPU: the null device only counts them (the thunk has already counted)
/* r184 (03-1): las 15 implementaciones vacias compartian un unico
 * nvn_nop mudo: depth bounds, scratch memory, prioridades y shading
 * rate se descartaban sin una linea (el comentario de nvn_cmdmem.c
 * decia que depth bounds se anuncia una vez, y no era asi), y ni
 * siquiera se podia saber cual se habia llamado. Una funcion por
 * nombre, cada una anunciada una vez; el comportamiento no cambia. */
#define NVN_NOP_FN(id, name) static void nop_##id(void) { ONCE_LOG("[RED] %s: not supported on the host, ignored; later calls not logged", name); }
NVN_NOP_FN(depth_bounds, "nvnCommandBufferSetDepthBounds")   // SetPatchSize is recorded (OP_PATCH_SIZE, beside SetPrimitiveRestart)
NVN_NOP_FN(shader_scratch, "nvnCommandBufferSetShaderScratchMemory")
NVN_NOP_FN(push_group_dyn, "nvnCommandBufferPushDebugGroupDynamic")
NVN_NOP_FN(pop_group, "nvnCommandBufferPopDebugGroup")
NVN_NOP_FN(marker_dyn, "nvnCommandBufferInsertDebugMarkerDynamic")
NVN_NOP_FN(marker, "nvnCommandBufferInsertDebugMarker")   // 13 Sentinels
NVN_NOP_FN(push_group, "nvnCommandBufferPushDebugGroup")      // Super Mario 3D World + Bowser's Fury (NVN 53)
NVN_NOP_FN(push_group_static, "nvnCommandBufferPushDebugGroupStatic")
NVN_NOP_FN(pop_group_id, "nvnCommandBufferPopDebugGroupId")
NVN_NOP_FN(marker_static, "nvnCommandBufferInsertDebugMarkerStatic")
NVN_NOP_FN(compute_prio, "nvnCommandBufferSetComputeWorkloadPriority")
NVN_NOP_FN(graphics_prio, "nvnCommandBufferSetGraphicsWorkloadPriority")
NVN_NOP_FN(shading_image, "nvnCommandBufferBindShadingRateImage")
NVN_NOP_FN(shading_palette_mode, "nvnCommandBufferSetShadingRatePaletteMode")
NVN_NOP_FN(shading_palette, "nvnCommandBufferShadingRateImagePalette")
static const struct { const char *name; void *fn; } g_nops[] = {
    {"nvnCommandBufferSetDepthBounds", (void *)nop_depth_bounds},
    {"nvnCommandBufferSetShaderScratchMemory", (void *)nop_shader_scratch},
    {"nvnCommandBufferPushDebugGroupDynamic", (void *)nop_push_group_dyn},
    {"nvnCommandBufferPopDebugGroup", (void *)nop_pop_group},
    {"nvnCommandBufferInsertDebugMarkerDynamic", (void *)nop_marker_dyn},
    {"nvnCommandBufferInsertDebugMarker", (void *)nop_marker},
    {"nvnCommandBufferPushDebugGroup", (void *)nop_push_group},
    {"nvnCommandBufferPushDebugGroupStatic", (void *)nop_push_group_static},
    {"nvnCommandBufferPopDebugGroupId", (void *)nop_pop_group_id},
    {"nvnCommandBufferInsertDebugMarkerStatic", (void *)nop_marker_static},
    {"nvnCommandBufferSetComputeWorkloadPriority", (void *)nop_compute_prio},
    {"nvnCommandBufferSetGraphicsWorkloadPriority", (void *)nop_graphics_prio},
    {"nvnCommandBufferBindShadingRateImage", (void *)nop_shading_image},
    {"nvnCommandBufferSetShadingRatePaletteMode", (void *)nop_shading_palette_mode},
    {"nvnCommandBufferShadingRateImagePalette", (void *)nop_shading_palette},
};
static int is_nop_fn(void *fn) { for (unsigned k = 0; k < sizeof g_nops / sizeof *g_nops; k++) if (g_nops[k].fn == fn) return 1; return 0; }   /* r184 (03-1) */
__attribute__((constructor)) static void nvn_nops_register(void) {
    // Empty implementations overwrite the unimplemented stubs after the slot table is initialized; a misspelled name (not in main's name table) reports a failure and aborts at startup
    nvn_init_slots();
    for (unsigned k = 0; k < sizeof g_nops / sizeof *g_nops; k++) {
        unsigned i = name_find(g_nops[k].name);   /* r155 (03-7); r184 (03-1) */
        if (i == NVN_NFUNC) die("NVN empty implementation %s is not in main's name table", g_nops[k].name);
        if (nvn_slot[i].fn != (void *)nvn_unimpl_entry) die("NVN %s has an implementation and is also listed as an empty implementation", g_nops[k].name);
        nvn_slot[i].fn = g_nops[k].fn;
    }
    unsigned nnop = sizeof g_nops / sizeof *g_nops;
    // Implemented functions other than command recording (nvnCommandBuffer*, tens of thousands per frame, where the host only appends records) run on the big host stack: submit / present / object creation do Vulkan work, and a game thread's stack may be too small (see nvn_entry.S nvn_big_entry)
    unsigned nbig = 0;
    for (unsigned i = 0; i < NVN_NFUNC; i++)
        if (nvn_slot[i].fn != (void *)nvn_unimpl_entry && !is_nop_fn(nvn_slot[i].fn) &&   /* r184 (03-1) */ nvn_names[i] && strncmp(nvn_names[i], "nvnCommandBuffer", 16)   /* r157 (03-5) */) {
            nvn_big_real[i] = nvn_slot[i].fn; nvn_slot[i].fn = (void *)nvn_big_entry; nbig++;
        }
    // DM_NVN_PROF=1: implemented functions (except unimplemented stubs and present: present includes the display-link wait and is counted separately) get a timing wrapper, used to break down the time spent in the "translation layer recording phase"
    { const char *e = getenv("DM_NVN_PROF"); int prof = nvn_env_es(e, "1") || nvn_env_es(e, "true") || nvn_env_es(e, "on");   /* r124 (03-1); r142 (03-10) recorte */
        if (!nvn_env_vacio(e) && !prof && !nvn_env_es(e, "0") && !nvn_env_es(e, "false") && !nvn_env_es(e, "off")) LOG("[RED] DM_NVN_PROF: not a boolean (want 1/true/on or 0/false/off); off");
        if (prof)
        for (unsigned i = 0; i < NVN_NFUNC; i++)
            if (nvn_slot[i].fn != (void *)nvn_unimpl_entry && nvn_names[i] && strcmp(nvn_names[i], "nvnQueuePresentTexture")   /* r157 (03-5) */) { nvn_real[i] = nvn_slot[i].fn; nvn_slot[i].fn = (void *)nvn_prof_entry; } }
    LOG("[nvn] null device: %u names, %u implemented (%u semantic + %u empty, %u of them on the large host stack), the other %u go to the red-reporting stub",
        NVN_NFUNC, g_nsem + nnop, g_nsem, nnop, nbig, NVN_NFUNC - g_nsem - nnop);
}
// Debug labels: only for NVN debugging tools, unused by the host
NVN(nvnWindowSetDebugLabel, void, NVNwindow *w, const char *s) { (void)w; (void)s; ONCE_LOG("[RED] WindowSetDebugLabel: labels are not kept on the host; later calls not logged"); }   /* r183 (03-1): no-op mudo total */
NVN(nvnTexturePoolSetDebugLabel, void, NVNtexturePool *p, const char *s) { (void)p; (void)s; ONCE_LOG("[RED] TexturePoolSetDebugLabel: labels are not kept on the host; later calls not logged"); }   /* r183 (03-1): no-op mudo total */
NVN(nvnSamplerPoolSetDebugLabel, void, NVNsamplerPool *p, const char *s) { (void)p; (void)s; ONCE_LOG("[RED] SamplerPoolSetDebugLabel: labels are not kept on the host; later calls not logged"); }   /* r183 (03-1): no-op mudo total */
NVN(nvnQueueSetDebugLabel, void, NVNqueue *q, const char *s) { (void)q; (void)s; ONCE_LOG("[RED] QueueSetDebugLabel: labels are not kept on the host; later calls not logged"); }   /* r183 (03-1): no-op mudo total */
NVN(nvnProgramSetDebugLabel, void, NVNprogram *p, const char *s) { (void)p; (void)s; ONCE_LOG("[RED] ProgramSetDebugLabel: labels are not kept on the host; later calls not logged"); }   /* r183 (03-1): no-op mudo total */
NVN(nvnCommandBufferSetDebugLabel, void, NVNcommandBuffer *c, const char *s) { (void)c; (void)s; ONCE_LOG("[RED] CommandBufferSetDebugLabel: labels are not kept on the host; later calls not logged"); }   /* r183 (03-1): no-op mudo total */

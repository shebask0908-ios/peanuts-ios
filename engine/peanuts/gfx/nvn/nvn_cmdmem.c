// NVN command buffers: command memory, host-lent segments, command arena rooms, the memory callback, copied and called command lists
#include "nvn_internal.h"
__attribute__((weak)) int dm_ue_malloc_ue4_20(void) { return 0; }   // hle_uemalloc.c; graphics unit tests have no host allocator
/* r124 (03-1): bool de env exacto. Antes todo lo que no era "0" o
 * vacio encendia, incluido "false" y la basura, y la cache era un
 * static pelado leido/escrito por varios hilos a la vez. */
static int cmd_env_bool(const char *name, _Atomic int *slot) {
    int v = atomic_load_explicit(slot, memory_order_acquire);
    if (v < 0) {
        const char *e = getenv(name);
        int nv = nvn_env_es(e, "1") || nvn_env_es(e, "true") || nvn_env_es(e, "on");   /* r142 (03-10) */
        if (!nvn_env_vacio(e) && !nv && !nvn_env_es(e, "0") && !nvn_env_es(e, "false") && !nvn_env_es(e, "off"))
            LOG("[RED] %s: not a boolean (want 1/true/on or 0/false/off); off", name);
        int expect = -1;
        if (atomic_compare_exchange_strong_explicit(slot, &expect, nv, memory_order_acq_rel, memory_order_acquire)) v = nv;
        else v = expect;
    }
    return v;
}
static _Atomic int g_cblog = -1;
static _Atomic uint64_t g_cblog_ng, g_cblog_ncb;

// ---------- Command buffer: record into the game's command memory, perform CPU-visible side effects at submit ----------
// Room kept at the segment end after every record but the END: one JUMP. The END needs none (nothing follows it), and every other record is at least 16 bytes, so a JUMP
// only ever stands where a record was to go: linking never writes past the bytes the recording takes in one piece, which is what GetCommandMemoryUsed reports and games size
// command memory by. Tears of the Kingdom (GitHub issue #61) gives each model's prerecorded lists fixed slots of the size a recording of that list measured, slot k at
// base + size × k, and passes AddCommandMemory max(size, 512) (main+0xbb120). With 24 bytes kept for "a JUMP or an END", a 496-byte list's END did not fit in 512,
// went to a host segment, and the 16-byte JUMP at 488 reached 8 bytes into the next slot; recording that slot wrote its first record over the JUMP's target, and the
// replay jumped to 0x1000000003 (that CALL record's header) after 8 to 30 minutes of play

static void h_nvnCommandBufferFinalize(NVNcommandBuffer *c);   /* r127 (03-4) */
NVN(nvnCommandBufferInitialize, NVNboolean, NVNcommandBuffer *c, NVNdevice *d) {
    if (!c) return 0;   /* r92: objetos nulos */
    /* r127 (03-4): el device se guardaba tal cual (finalizado/ajeno, contra
     * el magic DEV de programa/sync; nulo sigue legitimo como en sync) y un
     * re-Initialize sobre un buffer grabando hacia memset sin cerrar la
     * grabacion: el segmento host prestado quedaba ocupado sin origen.
     * Finalizar antes el vivo, como QueueInitialize en r118. */
    if (d && !nvn_magic_ok(d, MAGIC('D', 'E', 'V', 0))) return 0;   /* r131 (03-1): magic del device guest en sitio */
    if (cmd_ok(c)) h_nvnCommandBufferFinalize(c);
    /* r131 (03-1): el objeto command buffer se memseteaba en sitio sin
     * probar que cabia entero (pool/window/queue ya se prueban en
     * Initialize): uno corto/solo-lectura/al borde de pagina tumbaba
     * el host. Compuesto en host y entregado entero; si no aterriza,
     * no queda inicializado. Las mutaciones internas siguen por
     * identidad, como el residual declarado de pool/window/queue. */
    cmd_t h = {0}; h.magic = MAGIC('C', 'M', 'D', 'B'); h.dev = d;
    return !plat_mem_write((uint64_t)(uintptr_t)c, &h, sizeof h);
}
/* r122 (03-1): Finalize escribia magic=0 sobre memoria ajena sin
 * comprobar CMDB y dejaba recording/cur/end/callback vivos: seguir
 * grabando tras Finalize escribia en el segmento anterior. Solo un
 * command buffer vivo se finaliza, y queda sin estado utilizable. */
/* r132 (03-8): entradas no calientes mutaban/leian el objeto guest
 * en sitio tras cmd_ok (Finalize entero, setters, Begin/End,
 * getters, AddControlMemory): desmapeado entre magic y acceso
 * tumbaba el host. Foto host y writeback acotado por campos, sin
 * pisar el flag guest en +0x10. La grabacion por record
 * (cmd_alloc_keep y helpers de segmento) queda residual (03-9). */
static int cmd_snap(const NVNcommandBuffer *c, cmd_t *h) { return c && !plat_mem_read((uint64_t)(uintptr_t)c, h, sizeof *h) && h->magic == MAGIC('C', 'M', 'D', 'B'); }
static void cmd_put(const NVNcommandBuffer *c, size_t off, const void *v, size_t n) { if (plat_mem_write((uint64_t)(uintptr_t)c + off, v, n)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] nvn command buffer is not writable: the change is not set"); } }   /* r160 (03-2): Finalize/setters mudos, el objeto conservaba estado vivo/anterior */
NVN(nvnCommandBufferFinalize, void, NVNcommandBuffer *c) {
    cmd_t h; if (!cmd_snap(c, &h)) { LOG8("[RED] CommandBufferFinalize on a command buffer that is not live: nothing finalized"); return; } /* r187 (03-1): rechazo/respuesta muda, ver ronda-187 */
    h.magic = 0; h.recording = 0; h.cb = NULL; h.cb_data = NULL;
    h.cur = h.end = h.begin = NULL; h.used = 0; h.ctl_size = 0;
    h.tex_base = h.samp_base = -1; h.copy_row = h.copy_img = 0; h.mem_size = 0;
    cmd_put(c, 0, &h, offsetof(cmd_t, nvn_flag10));
    cmd_put(c, offsetof(cmd_t, end), (const uint8_t *)&h + offsetof(cmd_t, end), sizeof h - offsetof(cmd_t, end));
}
NVN(nvnCommandBufferSetMemoryCallback, void, NVNcommandBuffer *c, PFNNVNCOMMANDBUFFERMEMORYCALLBACKPROC cb) { cmd_t h; if (cmd_snap(c, &h)) cmd_put(c, offsetof(cmd_t, cb), &cb, sizeof cb); else LOG8("[RED] CommandBufferSetMemoryCallback on a command buffer that is not live: callback not set"); } /* r187 (03-1): rechazo/respuesta muda, ver ronda-187 */
NVN(nvnCommandBufferSetMemoryCallbackData, void, NVNcommandBuffer *c, void *d) { cmd_t h; if (cmd_snap(c, &h)) cmd_put(c, offsetof(cmd_t, cb_data), &d, sizeof d); else LOG8("[RED] CommandBufferSetMemoryCallbackData on a command buffer that is not live: data not set"); } /* r187 (03-1): rechazo/respuesta muda, ver ronda-187 */
static uint8_t *align8(uint8_t *p) { return (uint8_t *)(((uintptr_t)p + 7) & ~(uintptr_t)7); }
// Diagnostic DM_NVN_CMDSTAT=1: every 300 frames log one line of command recording usage -- how many bytes / records were recorded per frame, how large a command memory segment the game gives each time, how many out-of-memory callbacks per frame, how many host-supplied segments,
// and the count and bytes of each command type (to find "how much larger our records are than real-device commands"). Counts only; does not change recording / replay
static struct { uint64_t bytes, recs, grants, grant_bytes, grant_min, grant_max, cbs, hostseg, op_n[64], op_b[64], frame0, waste; } g_cs;
_Atomic int g_cs_on = -1;   // DM_NVN_CMDSTAT, -1 until read (put_hdr in nvn_internal.h reads it) /* r122 (03-10) */
static pthread_mutex_t g_cs_mu = PTHREAD_MUTEX_INITIALIZER;
uint64_t dm_nvn_frame_count(void);
/* r122 (03-10): g_cs_on plano se leia/escribia desde cualquier hilo
 * que grabara (put_hdr) y "false"/basura encendian el diagnostico.
 * Bool exacto publicado una vez por CAS; basura = apagado, dicho. */
static int cs_on(void) {
    int v = atomic_load_explicit(&g_cs_on, memory_order_acquire);
    if (v >= 0) return v;
    const char *e = getenv("DM_NVN_CMDSTAT");
    int on = nvn_env_es(e, "1") || nvn_env_es(e, "true") || nvn_env_es(e, "on");   /* r142 (03-10) */
    if (!nvn_env_vacio(e) && !on && !nvn_env_es(e, "0") && !nvn_env_es(e, "false") && !nvn_env_es(e, "off"))
        LOG("[RED] DM_NVN_CMDSTAT: not a boolean; command statistics stay off");   /* r137 (03-6): sin ecoar el valor */
    int exp = -1;
    if (atomic_compare_exchange_strong_explicit(&g_cs_on, &exp, on, memory_order_acq_rel, memory_order_acquire)) return on;
    return exp > 0;
}
void cs_op(uint32_t op, uint32_t size) { if (!cs_on() || op >= 64) return; pthread_mutex_lock(&g_cs_mu); g_cs.op_n[op]++; g_cs.op_b[op] += size; pthread_mutex_unlock(&g_cs_mu); }
void cs_dump(void) {   // Called once per frame (at present)
    if (!cs_on()) return; uint64_t f = dm_nvn_frame_count(); if (f - g_cs.frame0 < 300) return;
    pthread_mutex_lock(&g_cs_mu); double n = (double)(f - g_cs.frame0); char top[700] = ""; int k = 0;   /* r165 (03-4): sin ops, top sin inicializar iba al %s del LOG */ uint8_t used[64] = {0};
    for (int r = 0; r < 8; r++) { int bi = -1; for (int i = 0; i < 64; i++) if (!used[i] && g_cs.op_b[i] && (bi < 0 || g_cs.op_b[i] > g_cs.op_b[bi])) bi = i; if (bi < 0) break; used[bi] = 1;
        int w = snprintf(top + k, sizeof top - k, " op %d: %.0f × %.0f bytes = %.1f KB;", bi, g_cs.op_n[bi] / n, (double)g_cs.op_b[bi] / (double)g_cs.op_n[bi], g_cs.op_b[bi] / n / 1024.0); if (w > 0) k += w < (int)sizeof top - k ? w : (int)sizeof top - k - 1; }   /* r92: snprintf cuenta lo que habría escrito, k salía de top */
    LOG("[nvn] command memory up to frame %llu: recorded per frame %.1f KB / %.0f records; segments from the game per frame %.2f, mean %.1f KB each (min %.1f / max %.1f); out-of-memory callbacks per frame %.2f; host-lent segments per frame %.3f; segment tails dropped on a switch per frame %.1f KB | per frame%s",
        (unsigned long long)f, g_cs.bytes / n / 1024.0, g_cs.recs / n, g_cs.grants / n, g_cs.grants ? g_cs.grant_bytes / (double)g_cs.grants / 1024.0 : 0, g_cs.grant_min / 1024.0, g_cs.grant_max / 1024.0, g_cs.cbs / n, g_cs.hostseg / n, g_cs.waste / n / 1024.0, top);
    memset(&g_cs, 0, sizeof g_cs); g_cs.frame0 = f; pthread_mutex_unlock(&g_cs_mu);
}
// New segment: if the recording in progress has records, write a JUMP at the end of the old segment to link it. A recording with none yet starts in the new segment
// (its first record is its handle), and the bytes at the old write position are not its own: after an END that took the last bytes there is no room there at all
static void cmd_new_segment(cmd_t *o, uint8_t *mem, size_t n) {
    if (!o || !mem || n > SIZE_MAX - (uintptr_t)mem) die("NVN command memory: a segment with no memory");   /* r92: mem nulo, cur/end en direcciones bajas */
    uint8_t *end = mem + n;
    uint8_t *start = (uintptr_t)mem > UINTPTR_MAX - 7 ? end : align8(mem);   /* r167 (03-10): mem cerca de UINTPTR_MAX envolvia align8 a una direccion baja y el segmento nacia ahi (cur bajo, end alto); segmento vacio, como el diminuto de r92 */
    if (start > end) start = end;   /* r92: align8 pasaba el fin de un segmento diminuto desalineado */
    if (o->recording == 1 && o->cur) { if (cs_on() && o->end > o->cur) { pthread_mutex_lock(&g_cs_mu); g_cs.waste += (uint64_t)(o->end - o->cur); pthread_mutex_unlock(&g_cs_mu); } put_hdr(o->cur, OP_JUMP, 16); memcpy(o->cur + 8, &start, 8);
        o->used += 16; }   // the JUMP also occupies guest memory of this recording: count it in used, so the game packing the next recording right behind by used does not overwrite it
    o->cur = start; o->end = end;
    __atomic_store_n(&o->mem_size, (uint64_t)((o->begin ? o->used : 0) + (size_t)(end - start)), __ATOMIC_RELAXED);   // GetCommandMemorySize until the next switch (AddCommandMemory sets it again after clearing used)
}
/* r127 (03-5): cierre comun de todo grant de AddCommandMemory. Solo la via
 * guest reiniciaba used/mem_size; las de segmento host/room arrastraban la
 * grabacion anterior en GetCommandMemoryUsed, contra su semantica (el
 * conteo corre desde la ultima memoria anadida). El desborde a mitad de
 * grabacion (cmd_alloc_keep/cmdarena_reopen) no pasa por aqui: no es un
 * grant del juego y su used sigue contando. */
static void cmd_grant_done(cmd_t *o) {
    o->used = 0;
    __atomic_store_n(&o->mem_size, (uint64_t)(o->end - o->cur), __ATOMIC_RELAXED);
}
// Host-supplied segment when the game's own command memory runs out: when the game's out-of-memory callback cannot allocate from its command memory pool, it calls AddCommandMemory with an empty pool (p = NULL, n = 0)
// (opening the advanced stats page on the level 88 sorceress save: many list items in one frame, and the original implementation segfaulted here reading NULL+8). Our records are larger than real-device NVN commands, so the budget the game reserved for real-device usage is not necessarily enough,
// so this is not an error state of the game but something we must catch: provide a segment of host memory to keep recording. The segment is replayed in place at submit and reclaimed after being kept for 8 frames (submit is in the same frame as recording or the next one).
// (Do not use the whole game chunk as the range: SMBW sub-allocates many recordings out of one big chunk, and a later grant inside that chunk freed segments still in use.)
// Reclaim follows the game's command memory chunks, not a frame count: the game caches recorded command handles and CALLs them every frame until it re-records them itself (SMBW's object setup handles);
// once a handle was recorded into a host segment, the old "reclaim 8 frames after lending" rewrote the segment while the game still CALLed it (with overflow forced on the Mac, the replay read garbage commands: RGBA16F used as a depth format for a pipeline).
// A segment hangs off one recording through the JUMP at the end of its guest part: that recording occupies [BEGIN, end of JUMP) in guest memory, and the game only gives those bytes out again once they are dead
// (when it re-records that material in place; packing the next recording right behind by used never touches them, since used includes the JUMP). So a segment remembers that guest range and is reclaimed when the game gives out memory
// overlapping it; segments overflowing from a host segment keep the same range.
// The segment pool grows on demand (SMBW opening course: many small command buffers each overflow once per frame, and the old fixed 64 segments × 1 MB ran out within 8 frames); abort only beyond HOSTSEG_CAP in total.
// #807. A segment is HOSTSEG_SZ, except that a record larger than HOSTSEG_SZ gets a segment that holds it (hostseg_size). An empty pool with a length of at most
// HOSTSEG_SMALL outside a recording takes no segment: it gets a room of HOSTSEG_SMALL in a shared chunk (cmdarena_grant, nvn_cmdarena.h), and the room's unused tail goes back
// when the recording ends in it (Super Mario Odyssey hands out such a 512-byte grant before each display list once its heap is full; a 256 KB segment each reached the cap
// entering the Wooded Kingdom, and a 4 KB segment each, all kept in g_hostseg, cost 504 MB in six minutes and a scan of 130,000 entries at every lend and every AddCommandMemory:
// 60 fps down to 20 on the AYN Thor, GitHub issue #807). A free segment is taken again only for a request of its own size; the cap counts every segment's and chunk's bytes.
// An empty-pool grant outside a recording means the game's own allocator for command memory came back empty. On hardware a null pool cannot be written to, so a game only gets here
// when the host's records outgrew what it measured for them (Odyssey's "DisplayList" heap: peanuts-docs/reference/memory.md, "Model heaps sized by the host's command record sizes").
// Those rooms have no guest range to be reclaimed by, so they are not reclaimed; the cap's abort names the state, and the fix belongs in the record sizes

#define HOSTSEG_SZ (256u << 10)
#define HOSTSEG_SMALL (4u << 10)
#define HOSTSEG_CAP (1u << 30)
uint64_t dm_nvn_frame_count(void);
typedef struct { uint8_t *mem; size_t n; uint64_t frame, seq; int busy; uintptr_t org_lo, org_hi; } hostseg_t;   // org: the guest range of the recording it hangs off (0 = unknown, never reclaimed; except UE 4.20's age reuse in hostseg_take)
static hostseg_t *g_hostseg; static int g_nhostseg, g_caphostseg; static uint64_t g_hostseg_bytes;
static pthread_mutex_t g_hostseg_mu = PTHREAD_MUTEX_INITIALIZER;
/* r148 (03-3): cada lend escaneaba la tabla entera (segmento actual,
 * libre exacto, reuso UE) y cada AddCommandMemory guest la escaneaba
 * en hostseg_release, con hasta ~4096 segmentos de 256 KiB bajo el
 * cap: grants frecuentes x 4096 bajo g_hostseg_mu. Pila de libres
 * del tamano estandar, contador de ocupados con origen (release sin
 * ninguno sale sin escanear) y cache por hilo del segmento actual
 * validada contra la entrada. El escaneo de release con origen y el
 * de tamanos no estandar quedan (acotados por el cap). */
static int *g_hostseg_free; static int g_nhostseg_free, g_caphostseg_free;   // indices libres de HOSTSEG_SZ, g_hostseg_mu
static int g_hostseg_busy_org;   // ocupados con org_hi != 0, g_hostseg_mu
static uint64_t g_hostseg_seq;   // orden de prestamo, g_hostseg_mu
static void hostseg_free_push(int i) {   // g_hostseg_mu held; sin memoria el segmento queda libre pero fuera de la pila (lo encuentra el escaneo de reserva)
    if (g_nhostseg_free == g_caphostseg_free) {
        int cap = g_caphostseg_free ? g_caphostseg_free * 2 : 64;
        int *grown = realloc(g_hostseg_free, sizeof *grown * (size_t)cap);
        if (!grown) return;
        g_hostseg_free = grown; g_caphostseg_free = cap;
    }
    g_hostseg_free[g_nhostseg_free++] = i;
}
static void hostseg_mark(int i, uint64_t f, uintptr_t lo, uintptr_t hi) {   // g_hostseg_mu held: la entrada i pasa a ocupada con este origen
    if (g_hostseg[i].busy && g_hostseg[i].org_hi) g_hostseg_busy_org--;
    g_hostseg[i].frame = f; g_hostseg[i].seq = ++g_hostseg_seq; g_hostseg[i].busy = 1;
    g_hostseg[i].org_lo = lo; g_hostseg[i].org_hi = hi;
    if (hi) g_hostseg_busy_org++;
}
static size_t hostseg_size(const cmd_t *o, int empty_pool, size_t want) {
    (void)o; if (empty_pool) return HOSTSEG_SZ;   // #807, the small grants outside a recording take a room (cmdarena_grant)
    /* r20: want+16 envolvía con want cerca de SIZE_MAX y pedía un
     * segmento diminuto para un record enorme (escritura fuera). */
    if (want > SIZE_MAX - 0x100f) return HOSTSEG_CAP + 1;   /* hostseg_take lo rechaza por el cap */
    return want + 16 > HOSTSEG_SZ ? (want + 16 + 0xfff) & ~(size_t)0xfff : HOSTSEG_SZ;   // 16: room for the next JUMP (want holds OP_RESERVE already, this is slack for the alignment)
}
/* r148 (03-2): al llegar al cap era die() alcanzable por el guest
 * (grants de pool vacio / overflows sin reutilizar rangos, el caso
 * Borderlands 3 que el reuso UE 4.20 ya documenta para un juego).
 * Degradacion declarada en vez de abort: se roba el segmento ocupado
 * mas antiguo que quepa (primero los de origen 0, luego cualquiera;
 * nunca el que contiene cur/begin de esta grabacion), y si no hay
 * ninguno (el cap lo consumen las rooms de cmdarena) se graba en un
 * sink por hilo reutilizable. La grabacion robada/sink se corrompe
 * si aun se reproduce: es el precio de no tumbar el proceso, y
 * queda dicho en rojo acotado. Solo un malloc del sink fallido
 * (OOM genuino) o un n sobre el cap siguen siendo die(). */
static uint8_t *hostseg_sink(size_t n) {
    static __thread uint8_t *buf; static __thread size_t cap;
    if (n > cap) {
        size_t ncap = cap ? cap : HOSTSEG_SZ;
        while (ncap < n) ncap *= 2;
        uint8_t *grown = realloc(buf, ncap);
        if (!grown) return NULL;
        buf = grown; cap = ncap;
    }
    return buf;
}
// Take a segment of n bytes: origin = the current recording's guest bytes in the last grant through the JUMP; if the write pointer is already in a host segment (overflowing again), keep that segment's origin
static uint8_t *hostseg_take(const cmd_t *o, size_t n) {
    static _Atomic unsigned total; uint64_t f = dm_nvn_frame_count(); uint8_t *m = NULL;   /* r190 (03-6): contador plano entre hilos que graban */
    uintptr_t lo = 0, hi = 0, cur = o ? (uintptr_t)o->cur : 0;
    pthread_mutex_lock(&g_hostseg_mu);
    int in_seg = 0;   // by the segment's end too: a small segment can end where another one starts
    /* r148 (03-3): cache del segmento actual de este hilo, validada
     * contra la entrada (mem/n/origen): si fue robado o reusado con
     * otro origen no casa y se escanea como antes. */
    static __thread int t_seg_i; static __thread uintptr_t t_seg_cur, t_seg_end, t_seg_lo, t_seg_hi; static __thread uint8_t *t_seg_mem;
    if (cur && t_seg_i < g_nhostseg && t_seg_cur == cur && t_seg_end == (uintptr_t)o->end &&
        g_hostseg[t_seg_i].mem == t_seg_mem && o->end == g_hostseg[t_seg_i].mem + g_hostseg[t_seg_i].n &&
        g_hostseg[t_seg_i].org_lo == t_seg_lo && g_hostseg[t_seg_i].org_hi == t_seg_hi) {
        lo = t_seg_lo; hi = t_seg_hi; in_seg = 1;
    }
    for (int i = 0; i < g_nhostseg && cur && !in_seg; i++) if (cur >= (uintptr_t)g_hostseg[i].mem && o->end == g_hostseg[i].mem + g_hostseg[i].n) {
        lo = g_hostseg[i].org_lo; hi = g_hostseg[i].org_hi; in_seg = 1;
        t_seg_i = i; t_seg_cur = cur; t_seg_end = (uintptr_t)o->end; t_seg_lo = lo; t_seg_hi = hi; t_seg_mem = g_hostseg[i].mem;
        break;
    }
    if (!in_seg && o && o->recording && o->cur) {
        lo = o->recording == 1 && o->begin && (uintptr_t)o->begin <= cur ? (uintptr_t)o->begin : cur;
        // AddCommandMemory can switch to a disjoint guest block mid-list. begin still names the first block, but used
        // was reset at the last guest grant. A grant in the gap must not release the segment holding this list's tail.
        if (cur - lo > o->used) lo = cur - o->used;
        hi = cur + 16;
    }
    if (n == HOSTSEG_SZ) while (g_nhostseg_free > 0 && !m) {   /* r148 (03-3): pila de libres estandar */
        int i = g_hostseg_free[--g_nhostseg_free];
        if (i < g_nhostseg && !g_hostseg[i].busy && g_hostseg[i].n == n) { hostseg_mark(i, f, lo, hi); m = g_hostseg[i].mem; }
    }
    for (int i = 0; i < g_nhostseg && !m; i++)
        if (!g_hostseg[i].busy && g_hostseg[i].n == n) { hostseg_mark(i, f, lo, hi); m = g_hostseg[i].mem; }
    // a segment lent to an empty-pool grant (origin 0, no guest range) whose command buffer the game finalized long ago is reusable. BORDERLANDS 3 creates one
    // command buffer a frame and each starts with no command memory: one 256 KB segment each, never handed back by a guest range, reaching the 1 GB cap at ~4,000 frames.
    // Reusing the oldest such segment once it is 8 frames old is safe: the replay runs at most 1 frame behind (the segment's commands are consumed). A segment with a guest
    // origin stays governed by hostseg_release (SMBW's CALLed handles keep their range alive).
    if (!m && dm_ue_malloc_ue4_20()) for (int i = 0; i < g_nhostseg && !m; i++)   // UE 4.20 only; other games keep the rule above (origin 0 is never reclaimed)
        if (g_hostseg[i].busy && g_hostseg[i].n == n && !g_hostseg[i].org_lo && !g_hostseg[i].org_hi && g_hostseg[i].frame + 8 < f) {
            hostseg_mark(i, f, lo, hi); m = g_hostseg[i].mem;
        }
    /* r20: n sobre el cap no se intenta (g_hostseg_bytes + n envolvía
     * con n enorme y malloc pedía cualquier cosa); realloc sin comprobar
     * perdía la tabla entera y escribía en NULL. */
    if (!m && n <= HOSTSEG_CAP && g_hostseg_bytes + n <= HOSTSEG_CAP && (m = malloc(n))) {
        if (g_nhostseg == g_caphostseg) {
            int cap = g_caphostseg ? g_caphostseg * 2 : 64;
            hostseg_t *grown = realloc(g_hostseg, sizeof *grown * (size_t)cap);
            if (!grown) { free(m); m = NULL; }
            else { g_hostseg = grown; g_caphostseg = cap; }
        }
        if (m) { int i = g_nhostseg++; g_hostseg[i] = (hostseg_t){ m, n, 0, 0, 0, 0, 0 }; g_hostseg_bytes += n; hostseg_mark(i, f, lo, hi); }
    }
    int stole = 0;
    if (!m && n <= HOSTSEG_CAP) {   /* r148 (03-2): robo del mas antiguo en vez de die() al cap */
        uintptr_t begin = o && o->begin ? (uintptr_t)o->begin : 0;
        for (int pass = 0; pass < 2 && !m; pass++) {
            int best = -1;
            for (int i = 0; i < g_nhostseg; i++) {
                hostseg_t *s = &g_hostseg[i];
                if (!s->busy || s->n < n) continue;
                if (!pass && s->org_hi) continue;   // primero origen 0: ninguna grabacion guest lo reclama
                uintptr_t slo = (uintptr_t)s->mem, shi = slo + s->n;
                if ((cur >= slo && cur < shi) || (begin >= slo && begin < shi)) continue;   // nunca el de esta grabacion
                if (best < 0 || s->seq < g_hostseg[best].seq) best = i;
            }
            if (best >= 0) { hostseg_mark(best, f, lo, hi); m = g_hostseg[best].mem; stole = 1; }
        }
    }
    unsigned t = atomic_fetch_add_explicit(&total, 1, memory_order_relaxed) + 1; int ns = g_nhostseg; uint64_t bytes = g_hostseg_bytes;   /* r190 (03-6) */
    pthread_mutex_unlock(&g_hostseg_mu);
    if (!m && n <= HOSTSEG_CAP) { m = hostseg_sink(n); stole = m != NULL; }   /* r148 (03-2): el cap lo consumen las rooms */
    if (!m) die("NVN command memory: the game's pool is empty and host-lent segments reached %u MB without being reclaimed by the game's blocks", HOSTSEG_CAP >> 20);
    if (stole) {
        static _Atomic unsigned nsteal; unsigned k = atomic_fetch_add_explicit(&nsteal, 1, memory_order_relaxed) + 1;
        if (k == 1 || k % 1024 == 0) LOG("[RED] NVN command memory: host-lent segments reached %u MB without being reclaimed; the oldest lent segment is reused for this recording (%u times): an older recording in it is lost", HOSTSEG_CAP >> 20, k);
    }
    if (t == 1 || t % 1024 == 0) LOG("[nvn] the game's command memory ran short, the host lends a segment of %zu KB (%u times so far, frame %llu, segment pool %d segments, %llu KB)", n >> 10, t, (unsigned long long)f, ns, (unsigned long long)(bytes >> 10));
    return m;
}
// #807, rooms for empty-pool grants (see above HOSTSEG_SZ; nvn_cmdarena.h). The chunks are not in g_hostseg and count toward HOSTSEG_CAP.
// One arena per thread, of NVN_CMDARENA_LANES lanes: a room goes back only while it is the last one handed out in its lane. With one arena for all and no lanes, a third of
// Odyssey's rooms in the Wooded Kingdom were kept whole (240 MB in six minutes): its thread grants for a second display list before the first one ends. A room is
// reserved whole at its grant, so a recording ended on another thread than its grant's only keeps its whole room. The counts in the log line: grants whose command buffer was initialized again since its last recording (no write
// pointer: Odyssey's case, every grant), and rooms whose tail went back
static __thread nvn_cmdarena t_cmdarena; static atomic_int g_cmdarena_on; static unsigned g_cmdarena_chunks, g_cmdarena_grants, g_cmdarena_fresh; static atomic_uint g_cmdarena_back;
/* r107 (03-9): con los 4 lanes abiertos, lane_pick devolvia el mas
 * antiguo pero take se negaba (room abierto) y cada grant asignaba un
 * chunk nuevo de 256 KiB abandonando el anterior entero: un chunk por
 * grant de 4 KiB hasta el cap. Lane extra de desbordamiento sin
 * devolucion de cola: las rooms se tallan de un chunk compartido y
 * solo se pide otro cuando se agota (64 grants por chunk). */
static __thread uint8_t *t_cmdarena_over_cur, *t_cmdarena_over_end;
static uint8_t *cmdarena_room(void) {   // NULL at the cap
    int lane = nvn_cmdarena_lane_pick(&t_cmdarena);
    if (lane >= 0 && t_cmdarena.l[lane].room) {   // todos los lanes abiertos
        if (!t_cmdarena_over_cur || (size_t)(t_cmdarena_over_end - t_cmdarena_over_cur) < HOSTSEG_SMALL) {
            uint8_t *m = NULL;
            pthread_mutex_lock(&g_hostseg_mu);
            if (g_hostseg_bytes + HOSTSEG_SZ <= HOSTSEG_CAP && (m = malloc(HOSTSEG_SZ))) { g_hostseg_bytes += HOSTSEG_SZ; g_cmdarena_chunks++; }
            pthread_mutex_unlock(&g_hostseg_mu);
            if (!m) return NULL;
            t_cmdarena_over_cur = m; t_cmdarena_over_end = m + HOSTSEG_SZ;
            atomic_store_explicit(&g_cmdarena_on, 1, memory_order_relaxed);
        }
        uint8_t *p = t_cmdarena_over_cur; t_cmdarena_over_cur += HOSTSEG_SMALL; return p;
    }
    uint8_t *p = nvn_cmdarena_take(&t_cmdarena, lane, HOSTSEG_SMALL), *m = NULL;
    if (p) return p;
    pthread_mutex_lock(&g_hostseg_mu);
    if (g_hostseg_bytes + HOSTSEG_SZ <= HOSTSEG_CAP && (m = malloc(HOSTSEG_SZ))) { g_hostseg_bytes += HOSTSEG_SZ; g_cmdarena_chunks++; }
    unsigned k = g_cmdarena_chunks, grants = g_cmdarena_grants, fresh = g_cmdarena_fresh; uint64_t bytes = g_hostseg_bytes;   /* r173 (03-9): grants/fresh se leian en el log sin el mutex que los incrementa */
    pthread_mutex_unlock(&g_hostseg_mu);
    if (!m) return NULL;
    nvn_cmdarena_add(&t_cmdarena, lane, m, HOSTSEG_SZ); atomic_store_explicit(&g_cmdarena_on, 1, memory_order_relaxed);
    if (k == 1 || k % 64 == 0) LOG("[nvn] the game's command memory ran short, the host lends rooms of %u KB from chunks of %u KB (%u grants so far, %u from a command buffer initialized again, %u rooms' tails given back; frame %llu, %u chunks, %llu KB lent in all)",
        HOSTSEG_SMALL >> 10, HOSTSEG_SZ >> 10, grants, fresh, atomic_load(&g_cmdarena_back), (unsigned long long)dm_nvn_frame_count(), k, (unsigned long long)(bytes >> 10));
    return nvn_cmdarena_take(&t_cmdarena, lane, HOSTSEG_SMALL);
}
static void cmdarena_grant(cmd_t *o) {
    pthread_mutex_lock(&g_hostseg_mu); g_cmdarena_grants++; if (!o->cur) g_cmdarena_fresh++; pthread_mutex_unlock(&g_hostseg_mu);   // counts for the log line
    uint8_t *p = cmdarena_room();
    /* r148 (03-2): sin room al cap era el mismo die(); un segmento
     * prestado (robo/sink de hostseg_take) de HOSTSEG_SMALL basta
     * para esta grabacion. */
    if (!p) p = hostseg_take(o, HOSTSEG_SMALL);
    cmd_new_segment(o, p, HOSTSEG_SMALL);
}
// EndRecording: a recording that ended in the room handed out last gives the room's tail back, and its command buffer's segment ends at the END
static void cmdarena_end(cmd_t *o) {
    if (!atomic_load_explicit(&g_cmdarena_on, memory_order_relaxed)) return;
    if (nvn_cmdarena_end(&t_cmdarena, o->cur, o->end)) { o->end = o->cur; atomic_fetch_add_explicit(&g_cmdarena_back, 1, memory_order_relaxed);
        __atomic_store_n(&o->mem_size, (uint64_t)(o->begin ? o->used : 0), __ATOMIC_RELAXED); }   // the segment now ends here: GetCommandMemorySize stays used + free (free is 0)
}
// A recording's first record on a command buffer whose room was given back, with no grant since (the game recording another list without granting again, as the 4 KB
// segment allowed): a new room right where the tail went back, if nothing took it meanwhile. 1: done
static int cmdarena_reopen(cmd_t *o) {
    if (!atomic_load_explicit(&g_cmdarena_on, memory_order_relaxed) || o->recording != 2 || !o->cur || o->cur != o->end) return 0;
    int lane = nvn_cmdarena_lane_at(&t_cmdarena, o->end);
    uint8_t *p = lane >= 0 ? nvn_cmdarena_take(&t_cmdarena, lane, HOSTSEG_SMALL) : NULL;
    if (p) cmd_new_segment(o, p, HOSTSEG_SMALL);
    return p != NULL;
}

// The game gives out [lo, hi): segments whose recording's guest bytes overlap it are dead, reclaim them
static void hostseg_release(uintptr_t lo, uintptr_t hi) {
    pthread_mutex_lock(&g_hostseg_mu);
    if (g_hostseg_busy_org)   /* r148 (03-3): sin ocupados con origen no hay nada que reclamar */
        for (int i = 0; i < g_nhostseg; i++) if (g_hostseg[i].busy && g_hostseg[i].org_hi > lo && g_hostseg[i].org_lo < hi) {
            g_hostseg[i].busy = 0; g_hostseg_busy_org--;
            if (g_hostseg[i].n == HOSTSEG_SZ) hostseg_free_push(i);
        }
    pthread_mutex_unlock(&g_hostseg_mu);
}
/* r128 (03-8): AddCommandMemory leia pl->magic/mem/size sin el read
 * lock de pools y fijaba el segmento en pl->mem+off: un
 * MemoryPoolFinalize concurrente desmapeaba el reback/vpool bajo el
 * write lock que esta via no respetaba, o el guest reutilizaba el
 * rango, y la grabacion seguia escribiendo registros en memoria
 * desmapeada o ajena durante todo el recording. Ahora el pool se
 * valida y se fotografía bajo nvn_pool_use (magic + tabla de vivos
 * + mem/size coherentes, publicacion de r128 03-6 bajo el write
 * lock) y el segmento queda atado a (pool, generacion, rango) en
 * una tabla host por command buffer: cmd_alloc_keep revalida la
 * generacion en cada record (atajo: nvn_pool_fin sin cambios = ningun
 * pool finalizado/reinicializado desde el grant) y si el pool murio
 * desvia la grabacion a un segmento host sin escribir el JUMP en el
 * segmento muerto. Residual: el payload que el llamante escribe tras
 * cmd_alloc si el pool se finaliza justo en esa ventana (finalizar el
 * pool de comando a mitad de grabacion es uso guest invalido; lo que
 * ya no pasa es grabar records enteros sobre el rango muerto). */
void nvn_pool_use(int on);   // nvn_pool.c
uint64_t nvn_pool_live(const void *pool, unsigned *flags, int *sparse);
uint64_t nvn_pool_fin(void);
typedef struct cmdseg { const cmd_t *o; const pool_t *pool; uint64_t gen, fin; uint8_t *lo, *hi; } cmdseg;
/* r148 (03-1): la tabla era una lista enlazada que nunca se acortaba
 * (ni en Finalize) y se escaneaba entera en cada AddCommandMemory y
 * en cada cache-miss de cmd_alloc_keep: k command buffers distintos
 * era O(k^2) bajo g_cmdseg_mu, y sin memoria para la entrada era
 * die() en un grant guest. Hash abierto por identidad (sin borrado,
 * como antes: la semantica no cambia), crecimiento geometrico; sin
 * memoria para crecer, este buffer queda sin seguimiento (como un
 * segmento host: cmdseg_pool_dead responde 0) con linea roja. */
static cmdseg *g_cmdsegs; static size_t g_cmdseg_cap, g_cmdseg_n;
static pthread_mutex_t g_cmdseg_mu = PTHREAD_MUTEX_INITIALIZER;
static size_t cmdseg_slot(const cmd_t *o) {   // g_cmdseg_mu held, g_cmdseg_cap > 0: la entrada de o o el hueco donde iria
    uint64_t x = (uint64_t)(uintptr_t)o;
    x ^= x >> 30; x *= 0xbf58476d1ce4e5b9ull; x ^= x >> 27; x *= 0x94d049bb133111ebull; x ^= x >> 31;
    size_t i = (size_t)x & (g_cmdseg_cap - 1);
    /* r203 (03-1): con la tabla llena (el grow fallo por OOM y n
     * llego a cap) y o ausente, el sondeo giraba para siempre bajo
     * g_cmdseg_mu: cmd_alloc_keep colgaba en vez de degradar a
     * segmento sin seguimiento. Sondeo acotado; SIZE_MAX = llena. */
    for (size_t sondas = 0; sondas < g_cmdseg_cap; sondas++, i = (i + 1) & (g_cmdseg_cap - 1))
        if (!g_cmdsegs[i].o || g_cmdsegs[i].o == o) return i;
    return (size_t)-1;
}
static void cmdseg_set(const cmd_t *o, const pool_t *pool, uint64_t gen, uint8_t *lo, uint8_t *hi) {
    if (!o) return;
    pthread_mutex_lock(&g_cmdseg_mu);
    cmdseg *e = NULL;
    if (g_cmdseg_cap) { size_t i = cmdseg_slot(o); if (i != (size_t)-1 && g_cmdsegs[i].o == o) e = &g_cmdsegs[i]; }   /* r203 (03-1) */
    if (!e && (g_cmdseg_n + 1) * 10 >= g_cmdseg_cap * 7) {   // crecer antes de insertar (cap 0 incluido)
        size_t cap = g_cmdseg_cap ? g_cmdseg_cap * 2 : 256;
        cmdseg *grown = calloc(cap, sizeof *grown);
        if (grown) {
            cmdseg *old = g_cmdsegs; size_t ocap = g_cmdseg_cap;
            g_cmdsegs = grown; g_cmdseg_cap = cap;
            for (size_t j = 0; j < ocap; j++) if (old[j].o) g_cmdsegs[cmdseg_slot(old[j].o)] = old[j];
            free(old);
        }
    }
    if (!e && g_cmdseg_cap && g_cmdseg_n < g_cmdseg_cap) {
        size_t i = cmdseg_slot(o); if (i == (size_t)-1) { pthread_mutex_unlock(&g_cmdseg_mu); return; }   /* r203 (03-1): n desincronizado con la tabla llena */
        if (!g_cmdsegs[i].o) { g_cmdsegs[i].o = o; g_cmdseg_n++; }
        e = &g_cmdsegs[i];
    }
    if (!e) {
        static _Atomic int said;
        if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed))
            LOG("[RED] command segment table: no host memory to track more command buffers; this one's pool is not revalidated");
        pthread_mutex_unlock(&g_cmdseg_mu);
        return;
    }
    e->pool = pool; e->gen = gen; e->fin = nvn_pool_fin(); e->lo = lo; e->hi = hi;
    pthread_mutex_unlock(&g_cmdseg_mu);
}
static __thread cmdseg t_cmdseg_cache;   // ultimo segmento guest comprobado en este hilo
static int cmdseg_pool_dead(cmd_t *o) {   // 1: cur esta en un segmento guest cuyo pool ya no es esa encarnacion
    if (!o->cur) return 0;
    cmdseg *e = &t_cmdseg_cache;
    if (e->o != o || !e->pool || o->cur < e->lo || o->cur >= e->hi) {
        pthread_mutex_lock(&g_cmdseg_mu);
        cmdseg *f = NULL;
        if (g_cmdseg_cap) { size_t i = cmdseg_slot(o); if (i != (size_t)-1 && g_cmdsegs[i].o == o) f = &g_cmdsegs[i]; }   /* r203 (03-1) */
        if (f) t_cmdseg_cache = *f; else t_cmdseg_cache = (cmdseg){0};
        pthread_mutex_unlock(&g_cmdseg_mu);
        e = &t_cmdseg_cache;
        if (e->o != o || !e->pool || o->cur < e->lo || o->cur >= e->hi) return 0;   // segmento host o sin grant guest
    }
    if (nvn_pool_fin() == e->fin) return 0;   // ningun pool finalizado/reinicializado desde el grant
    if (nvn_pool_live(e->pool, NULL, NULL) == e->gen) { e->fin = nvn_pool_fin(); return 0; }
    return 1;
}
NVN(nvnCommandBufferAddCommandMemory, void, NVNcommandBuffer *c, const NVNmemoryPool *p, ptrdiff_t off, size_t n) {
    if (!cmd_ok(c)) return;   /* r92; r122 (03-1): finalizado/ajeno no recibe segmento */
    const pool_t *pl = (const pool_t *)p;
    { cmd_t ch; if (!pl && n && n <= HOSTSEG_SMALL && cmd_snap(c, &ch) && !ch.recording) { if (cs_on()) { pthread_mutex_lock(&g_cs_mu); g_cs.hostseg++; pthread_mutex_unlock(&g_cs_mu); } cmdarena_grant(CB(c)); cmd_grant_done(CB(c)); return; } }   // #807; r127 (03-5); r132 (03-8): recording de la foto
    if (!pl || n < 64) { if (cs_on()) { pthread_mutex_lock(&g_cs_mu); g_cs.hostseg++; pthread_mutex_unlock(&g_cs_mu); } size_t sz = hostseg_size(CB(c), !pl, n); cmd_new_segment(CB(c), hostseg_take(CB(c), sz), sz); cmd_grant_done(CB(c)); return; }   /* r127 (03-5) */
    /* r118 (03-3): un pool finalizado/ajeno daba su mem/size rancios
     * y la grabacion escribia registros en ese rango; como con el
     * pool vacio, se presta un segmento del host y se sigue.
     * r128 (03-8): magic/mem/size/generacion se fotografian bajo el
     * read lock de pools; fuera de el solo se usa la foto. */
    nvn_pool_use(1);
    /* r131 (03-6): magic/mem/size del pool guest se leian en sitio
     * (r128 los fotografio bajo el lock, pero la foto era la lectura
     * directa): un pool corto/ajeno tumbaba el host. Snapshot
     * acotado bajo el mismo lock; la identidad pl solo se compara. */
    pool_t ph; int pool_snap_ok = !plat_mem_read((uint64_t)(uintptr_t)pl, &ph, sizeof ph) && ph.magic == MAGIC('P', 'O', 'O', 'L');
    /* r151 (03-2): mem/size salian de la foto guest de un pool vivo:
     * mutarlos hacia grabar registros en un rango forjado. */
    uint64_t pool_gen = pool_snap_ok ? nvn_pool_registered(pl, &ph.mem, &ph.size, &ph.flags) : 0;
    uint8_t *pool_mem = pool_gen ? ph.mem : NULL;
    uint64_t pool_size = pool_gen ? ph.size : 0;
    if (pool_gen && pool_mem) vpool_taken(pl);
    nvn_pool_use(0);
    if (!pool_gen) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-1): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] AddCommandMemory: pool is not initialized: host segment");   /* r158 (03-10): log por llamada guest sin acotar */ size_t sz = hostseg_size(CB(c), 1, 0); cmd_new_segment(CB(c), hostseg_take(CB(c), sz), sz); cmd_grant_done(CB(c)); cmdseg_set(CB(c), NULL, 0, NULL, NULL); return; }   /* r127 (03-5) */
    /* r127 (03-5): un pool vivo sin storage devolvia sin segmento y la
     * grabacion seguia en el segmento anterior; segmento host como el
     * pool invalido. */
    if (!pool_mem) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-1): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] AddCommandMemory: pool has no CPU storage: host segment");   /* r158 (03-10) */ size_t sz = hostseg_size(CB(c), 1, 0); cmd_new_segment(CB(c), hostseg_take(CB(c), sz), sz); cmd_grant_done(CB(c)); cmdseg_set(CB(c), NULL, 0, NULL, NULL); return; }
    // Guest hostil (r19): off/n fuera del pool hacía grabar registros fuera de la reserva del pool
    // (memoria del host o de otro objeto). Se recorta al pool; si no queda un segmento útil, se presta
    // uno del host como con el pool vacío, para que la grabación siga sin escribir fuera.
    if (off < 0 || (uint64_t)off > pool_size || n > pool_size - (uint64_t)off) {
        static _Atomic unsigned red; if (atomic_load_explicit(&red, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&red, 1, memory_order_relaxed) < 8 /* r164 (03-1): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] AddCommandMemory off %td n %zu outside pool of %#llx: clamped / host segment", off, n, (unsigned long long)pool_size);   /* r158 (03-10): contador plano entre hilos, envolvia */
        /* r20: segmento estándar, no dimensionado por el n inválido del
         * guest: con n enorme hostseg_take moría por el cap en vez de
         * prestar los 256 KiB de siempre y seguir degradado. */
        if (off < 0 || (uint64_t)off >= pool_size) { size_t sz = hostseg_size(CB(c), 1, 0); cmd_new_segment(CB(c), hostseg_take(CB(c), sz), sz); cmd_grant_done(CB(c)); cmdseg_set(CB(c), NULL, 0, NULL, NULL); return; }   /* r127 (03-5) */
        n = (size_t)(pool_size - (uint64_t)off);
        if (n < 64) { size_t sz = hostseg_size(CB(c), 0, n); cmd_new_segment(CB(c), hostseg_take(CB(c), sz), sz); cmd_grant_done(CB(c)); cmdseg_set(CB(c), NULL, 0, NULL, NULL); return; }   /* r127 (03-5) */
    }
    hostseg_release((uintptr_t)(pool_mem + off), (uintptr_t)(pool_mem + off + n));
    dm_guest_write_prepare(pool_mem + off, n);
    if (cs_on()) { pthread_mutex_lock(&g_cs_mu); g_cs.grants++; g_cs.grant_bytes += n; if (!g_cs.grant_min || n < g_cs.grant_min) g_cs.grant_min = n; if (n > g_cs.grant_max) g_cs.grant_max = n; pthread_mutex_unlock(&g_cs_mu); }
    { uint64_t ng = atomic_fetch_add_explicit(&g_cblog_ng, 1, memory_order_relaxed) + 1; if (cmd_env_bool("DM_NVN_CBLOG", &g_cblog) && (ng <= 60 || ng % 500 == 0)) LOG("[nvn] AddCommandMemory #%llu cmd=%p pool %p +%#lx length %#zx (recording %d)", (unsigned long long)ng, (void *)c, (const void *)pl, (long)off, n, ({ cmd_t ch; cmd_snap(c, &ch) ? ch.recording : 0; })); }   /* r132 (03-8) */
    cmd_new_segment(CB(c), pool_mem + off, n);
    cmdseg_set(CB(c), pl, pool_gen, pool_mem + off, pool_mem + off + n);   /* r128 (03-8): segmento atado a esta encarnacion del pool */
    cmd_grant_done(CB(c));   // GetCommandMemoryUsed counts from the start of the memory the game last added, across recordings (see there); r127 (03-5): todas las vias
}
NVN(nvnCommandBufferAddControlMemory, void, NVNcommandBuffer *c, void *m, size_t n) {
    (void)m;
    cmd_t h; if (cmd_snap(c, &h)) cmd_put(c, offsetof(cmd_t, ctl_size), &n, sizeof n);   /* r132 (03-8) */   // The host's recordings contain no control-memory entries; the entire last block remains free.
}
// A null call made by the game's command memory callback itself is a callback that added nothing. nn::gfx gives NVN one dispatcher for every command buffer, and it calls
// the out-of-command-memory handler the game set on the nn::gfx command buffer without checking it; a buffer sized for hardware commands gets none. Our records are larger,
// so the host calls the dispatcher where the hardware never would: Super Smash Bros. Ultimate's texture uploads in Adventure (256 bytes, dispatcher main+0x31be0) and
// Mario Tennis Aces' first match frame jumped to 0. The fault hook returns a branch to 0 from a call within the first 0x100 bytes of the callback this thread is in to the
// instruction after that call, and cmd_alloc_keep lends a segment. A null call deeper down, or outside the callback, still crashes
static __thread uintptr_t t_cmd_cb;   // the game's command memory callback this thread is in, 0 outside it
static __thread int t_cmd_cb_null;    // the callback branched to 0 and cmd_cb_fault returned it
static int cmd_cb_fault(void *addr, int is_write, void *uc_) {   // signal handler context (crash.c)
    ucontext_t *uc = uc_;
    if (addr || is_write || PLAT_UC_PC(uc)) return 0;   // only a branch to 0, tested before the thread-locals
    uint64_t cb = t_cmd_cb, lr = PLAT_UC_LR(uc); uint32_t insn = 0;
    if (!cb || lr < cb + 4 || lr - cb > 0x100 || plat_mem_read(lr - 4, &insn, sizeof insn)) return 0;
    if ((insn & 0xFFFFFC1Fu) != 0xD63F0000u && (insn & 0xFC000000u) != 0x94000000u) return 0;   // the call before lr: BLR Xn, or BL to code that branched on to 0
    PLAT_UC_PC(uc) = lr; t_cmd_cb_null = 1; return 1;
}
static void cmd_cb_hook(void) { dm_fault_hook_register(cmd_cb_fault); }
static int cmd_cb_call(cmd_t *o, uint32_t need) {   // 1: the callback called a null function (cmd_cb_fault)
    static pthread_once_t once = PTHREAD_ONCE_INIT; pthread_once(&once, cmd_cb_hook);
    uintptr_t outer = t_cmd_cb; int outer_null = t_cmd_cb_null;   /* r248 (02-4): el flag del callback exterior se perdia si este reentraba tras su llamada nula y el exterior se re-llamaba hasta tries==2 */
    t_cmd_cb = (uintptr_t)o->cb; t_cmd_cb_null = 0;   // outer: a callback that records on another command buffer
    o->cb((NVNcommandBuffer *)o, NVN_COMMAND_BUFFER_MEMORY_EVENT_OUT_OF_COMMAND_MEMORY, need, o->cb_data);
    int null_call = t_cmd_cb_null; t_cmd_cb = outer; t_cmd_cb_null = outer_null;   /* r248 (02-4) */
    static atomic_int logged;
    if (null_call && !atomic_exchange(&logged, 1)) { module_t *m = module_of((void *)o->cb);
        LOG("[nvn] command memory: the game's memory callback %s+%#llx called a null function (no out-of-memory handler set) for %u bytes: taken as adding none, the host lends a segment (logged once)",
            m ? m->name : "?", m ? (unsigned long long)((uint8_t *)(uintptr_t)o->cb - m->base) : (unsigned long long)(uintptr_t)o->cb, need); }
    return null_call;
}
/* r125 (03-3): el sumidero de un record descartado, compartido por
 * el objeto no vivo y por el que muere dentro del callback. */
static uint8_t *cmd_sink(uint32_t size) {
    static __thread uint8_t *sink; static __thread size_t sink_cap;
    static _Atomic int said;
    if (!atomic_exchange(&said, 1)) LOG("[RED] [nvn] recording on a command buffer that is not live: the record is dropped");
    if (sink_cap < size) {
        uint8_t *grown = realloc(sink, size);
        if (!grown) die("NVN command memory: no host memory to drop a record of %u bytes", size);
        sink = grown; sink_cap = size;
    }
    put_hdr(sink, 0, size);
    return sink;
}
// Get space for one record and keep `keep` bytes after it (OP_RESERVE, 0 for the END); if not enough, call back into the game per the NVN convention to add command memory
uint8_t *cmd_alloc_keep(cmd_t *o, uint32_t size, uint32_t keep) {
    /* r92: size+7 / size+keep envolvían uint32 y se reservaba un
     * record diminuto para una escritura enorme */
    if (size > (64u << 20) || keep > (64u << 20)) die("NVN command memory: a record of %u+%u bytes", size, keep);
    size = (size + 7) & ~7u;
    /* r122 (03-1): grabar sobre un command buffer nulo/finalizado/
     * ajeno entraba aqui y moria (NULL) o escribia en el segmento
     * anterior. El record se descarta en un sumidero del hilo,
     * dimensionado al record: el llamante escribe su payload sin
     * tocar el objeto invalido ni tumbar el host. */
    /* r168 (03-1): el magic se leia en sitio antes del sumidero de
     * r125: un command buffer corto/al borde de pagina tumbaba el
     * host en vez de descartar el record. Lectura acotada, como
     * cmd_ok. Parcial: con magic valido forjado en un objeto corto
     * los demas campos siguen en sitio (identidad cmd_alloc_keep,
     * abierto). */
    if (!nvn_magic_ok(o, MAGIC('C', 'M', 'D', 'B'))) return cmd_sink(size);   /* r125 (03-3) */
    /* r128 (03-8): el pool del segmento guest murio (finalizado o
     * reinicializado) desde el grant: no seguir grabando en su rango.
     * Segmento host sin JUMP en el muerto; la grabacion sigue ahi
     * (su handle anterior apuntaba al rango muerto de todos modos). */
    if (cmdseg_pool_dead(o)) {
        static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] command memory: the pool of the recording segment was finalized or reinitialized mid-recording: host segment");
        cmdseg_set(o, NULL, 0, NULL, NULL);
        t_cmdseg_cache = (cmdseg){0};
        int rec = o->recording;
        o->recording = 2;   // cmd_new_segment no escribe JUMP en el segmento muerto; begin pasa al host
        size_t sz = hostseg_size(o, 0, size + keep);
        cmd_new_segment(o, hostseg_take(o, sz), sz);
        if (rec == 0) o->recording = 0;
    }
    for (int tries = 0, declined = 0; !o->cur || o->cur + size + keep > o->end; tries++) {
        // The game's callback cannot supply enough (newer-SDK games hand out small chunks sized for real-device commands, or disable the callback and manage memory themselves): continue recording in a host segment instead of aborting
        int lend = !o->cb || tries == 2 || declined;
        if (lend && size + keep <= HOSTSEG_SMALL && cmdarena_reopen(o)) break;   // #807
        if (lend) {
            static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[nvn] command memory: the game's callback did not add enough (cb=%p, need %u bytes), using a host-lent segment", (void *)o->cb, size + keep);
            size_t sz = hostseg_size(o, 0, size + keep); cmd_new_segment(o, hostseg_take(o, sz), sz); break;
        }
        if (cs_on()) { pthread_mutex_lock(&g_cs_mu); g_cs.cbs++; pthread_mutex_unlock(&g_cs_mu); }
        { uint64_t ncb = atomic_fetch_add_explicit(&g_cblog_ncb, 1, memory_order_relaxed) + 1;
          if (cmd_env_bool("DM_NVN_CBLOG", &g_cblog) && (ncb <= 40 || ncb % 1000 == 0)) LOG("[nvn] command memory callback #%llu cmd=%p need %u (used in this segment %ld)", (unsigned long long)ncb, (void *)o, size + keep, o->cur && o->end ? (long)(o->cur - (o->end - 1)) : -1L); }
        /* r125 (03-3): el callback es codigo guest y puede finalizar
         * (o reinicializar) este command buffer antes de devolver el
         * control: sin esta comprobacion el bucle le prestaba un
         * segmento host y escribia cur/end/used sobre el objeto
         * muerto, resucitandolo. AddCommandMemory legitimo no toca
         * magic/recording/begin. */
        int rec_before = o->recording; uint8_t *begin_before = o->begin;
        declined = cmd_cb_call(o, size + keep);
        if (!nvn_magic_ok(o, MAGIC('C', 'M', 'D', 'B')) || o->recording != rec_before || o->begin != begin_before)   /* r168 (03-1): idem tras el callback guest */
            return cmd_sink(size);
    }
    if (cs_on()) { pthread_mutex_lock(&g_cs_mu); g_cs.bytes += size; g_cs.recs++; pthread_mutex_unlock(&g_cs_mu); }
    uint8_t *p = o->cur; o->cur += size; o->used += size; put_hdr(p, 0, size);
    if (o->recording == 2) { o->begin = p; o->recording = 1; }   // The recording's first record is its handle
    return p;
}
// A recording starts with its first command, as in NVN: no BEGIN record, so an empty recording takes only its END. Games size command memory by GetCommandMemoryUsed
// (nvn_obj.h draw_rec): Breath of the Wild sums one scratch recording per mesh and per shape and render pass into each model's prerecorded commands, and with an
// 8-byte BEGIN on each of several hundred recordings a model came out a 4 KB page over its resource size table entry
NVN(nvnCommandBufferBeginRecording, void, NVNcommandBuffer *c) {
    cmd_t h; if (!cmd_snap(c, &h)) { LOG8("[RED] BeginRecording on a command buffer that is not live: not recording"); return; } /* r187 (03-1): rechazo/respuesta muda, ver ronda-187 */   /* r132 (03-8) */
    if (h.recording) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-1): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] BeginRecording re-entered"); return; }   /* r155 (03-9): log por llamada guest sin acotar */   /* r113: reentrar reseteaba a 2 y el siguiente record pisaba begin de la grabacion viva */
    uint32_t rec = 2; cmd_put(c, offsetof(cmd_t, recording), &rec, sizeof rec);   // 2: recording, no command yet (cmd_alloc sets begin)
}
NVN(nvnCommandBufferEndRecording, NVNcommandHandle, NVNcommandBuffer *c) {
    cmd_t hs; if (!cmd_snap(c, &hs)) { LOG8("[RED] EndRecording on a command buffer that is not live: no handle"); return 0; } /* r187 (03-1): rechazo/respuesta muda, ver ronda-187 */ cmd_t *o = CB(c);   /* r132 (03-8): estado de la foto; cmd_alloc_keep sigue por identidad (03-9) */
    if (!hs.recording) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-1): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] EndRecording without BeginRecording"); return 0; }   /* r155 (03-9) */   /* r113: escribia un END suelto y devolvia el handle anterior (o nulo) */
    /* r127 (03-3): cmd_alloc_keep devuelve el sumidero si el callback guest
     * finaliza/reinicializa el buffer, pero aqui no se revalidaba: se
     * escribia recording=0, cmdarena_end leia cur/end y se devolvia el
     * begin del objeto muerto o del recien reinicializado. Revalidar
     * magic/recording/begin/cur/dev/cb como en r125; si cambio, handle 0
     * sin tocar el objeto (el END va al sumidero, que es host). */
    int rec_before = hs.recording; uint8_t *begin_before = hs.begin;
    NVNdevice *dev_before = hs.dev; PFNNVNCOMMANDBUFFERMEMORYCALLBACKPROC cb_before = hs.cb;
    uint8_t *p = cmd_alloc_keep(o, 8, 0); put_hdr(p, OP_END, 8);   // nothing follows: the END may take the segment's last bytes
    cmd_t ha;
    if (!cmd_snap(c, &ha) || ha.recording != 1 || ha.dev != dev_before || ha.cb != cb_before ||
        ha.cur != p + 8 || !ha.begin || (rec_before == 1 && ha.begin != begin_before) || (rec_before == 2 && ha.begin != p)) {
        static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] EndRecording: the command buffer was finalized or reinitialized in its memory callback: no handle");
        return 0;
    }
    uint32_t rec0 = 0; cmd_put(c, offsetof(cmd_t, recording), &rec0, sizeof rec0);
    cmdarena_end(o);   // #807, a room's tail after the END goes back (identidad: residual 03-9)
    return (NVNcommandHandle)ha.begin;
}
NVN(nvnCommandBufferIsRecording, NVNboolean, const NVNcommandBuffer *c) { cmd_t h; if (!cmd_snap(c, &h)) { LOG8("[RED] CommandBufferIsRecording on a command buffer that is not live: answering false anyway"); return 0; } return h.recording != 0; } /* r187 (03-1): rechazo/respuesta muda, ver ronda-187 */   /* r132 (03-8) */
// CopyCommands copies, as in NVN. The game may record over the source's command memory as soon as the copy is made; a CALL into it, read a frame
// later by the Android replay worker, found other records there (Unicorn Overlord: a record size of pixel data, then a jump into unmapped memory). Inline replay
// read the CALL at submit time, before the game reused the memory. The source's records are copied into this buffer up to its END, across its JUMPs.
// The largest record the host records: an uniform update of the NVN limit (64 KiB) and its header. A larger size is stale memory, never a record
enum { CMD_COPY_REC_MAX = (64 << 10) + 64 };
/* r155 (03-8): el tope de records era por handle: n handles con la
 * misma lista ciclica de JUMP pagaban n x 4M lecturas acotadas en una
 * sola llamada guest (cuadratico en el trabajo que el guest pide sin
 * copiar nada). Presupuesto total de la llamada, el mismo 4M que una
 * lista sola tenia; agotado, la copia se detiene ahi. */
static void cmd_copy_list(cmd_t *o, const uint8_t *s, unsigned *budget) {
    /* r125 (03-2): la fuente es un handle guest y se leia en sitio;
     * dm_guest_unmapped solo cubre alias/heap (fuera devuelve 0), asi
     * que un handle arbitrario tumbaba el host o copiaba memoria del
     * host a la lista. Cabecera, destino de JUMP y record entero por
     * plat_mem_read; lo ilegible detiene la copia ahi. */
    for (unsigned n = 0; s && *budget; n++, (*budget)--) {   /* r155 (03-8) */
        op_hdr h;
        if (plat_mem_read((uint64_t)(uintptr_t)s, &h, sizeof h)) {
            static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] CopyCommands: record %u of the source list at %p is not readable: the copy stops there", n, (const void *)s);
            return;
        }
        if (h.op == OP_END) return;
        if (h.op == OP_JUMP && h.size >= 16) {
            uint64_t target;
            if (plat_mem_read((uint64_t)(uintptr_t)s + 8, &target, sizeof target)) {
                static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] CopyCommands: jump %u of the source list at %p is not readable: the copy stops there", n, (const void *)s);
                return;
            }
            s = (const uint8_t *)(uintptr_t)target;
            continue;
        }
        if (h.size < 8 || (h.size & 7) || h.op >= OP_COUNT_ || h.size > CMD_COPY_REC_MAX) {
            static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] CopyCommands: record %u of the source list at %p is not a record (op %u, size %u): the copy stops there", n, (const void *)s, h.op, h.size);
            return;
        }
        uint8_t *dst = cmd_alloc(o, h.size);
        for (uint32_t off = 0; off < h.size;) {
            uint32_t want = h.size - off < 4096 ? h.size - off : 4096;
            if (plat_mem_read((uint64_t)(uintptr_t)s + off, dst + off, want)) {
                put_hdr(dst, 0, h.size);   /* r125 (03-2): el record a medias queda como no-op de su tamano */
                static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] CopyCommands: record %u of the source list at %p is not readable whole: the copy stops there", n, (const void *)s);
                return;
            }
            off += want;
        }
        s += h.size;
    }
}
/* r118 (03-4): el array de handles guest se leia en sitio (h[i]):
 * un array corto respecto a n o al borde de pagina tumbaba el host
 * grabando. Cada handle se copia acotado; el que no se puede leer
 * entero detiene la copia/llamada ahi, con linea roja. */
static int cmd_handle_at(const NVNcommandHandle *h, int i, uint64_t *out) {
    /* r190 (03-6): h+i envolvia cerca del fin del espacio guest y el
     * handle salia de memoria baja ajena. */
    if ((uint64_t)(uintptr_t)h > UINT64_MAX - (uint64_t)i * sizeof *h) { static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] Copy/CallCommands: handle array wraps the guest address space: the rest are dropped"); return 0; }
    if (!plat_mem_read((uint64_t)(uintptr_t)h + (uint64_t)i * sizeof *h, out, sizeof *out)) return 1;
    static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] Copy/CallCommands: handle %d at %p is not readable: the rest are dropped", i, (const void *)(h + i));
    return 0;
}
NVN(nvnCommandBufferCopyCommands, void, NVNcommandBuffer *c, int n, const NVNcommandHandle *h) {
    if (!cmd_ok(c) || n <= 0 || !h) return;   // r19: handles nulos con n>0   /* r92; r122 (03-1) */
    unsigned budget = 1u << 22;   /* r155 (03-8) */
    /* r190 (03-6): una lista que empieza en END no gastaba presupuesto
     * (return sin decrementar) y n handles END eran trabajo sin cota
     * en una llamada. Cada handle gasta uno, como cada record. */
    for (int i = 0; i < n && budget; i++) { uint64_t v; if (!cmd_handle_at(h, i, &v)) return; budget--; cmd_copy_list(CB(c), (const uint8_t *)(uintptr_t)v, &budget); }
}
static void cmd_call_lists(NVNcommandBuffer *c, int n, const NVNcommandHandle *h) {   // CallCommands: the source stays the game's until the GPU is done with it
    if (!cmd_ok(c) || n <= 0 || !h) return;   // r19: handles nulos con n>0   /* r92; r122 (03-1) */
    /* r190 (03-6): n sin cota grababa records CALL sin fin (segmentos
     * host robados/sink) en una llamada; mismo presupuesto holgado
     * que CopyCommands, dicho en rojo al agotarlo. */
    if (n > (1 << 22)) { static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] CallCommands: %d handles, only the first %d are recorded", n, 1 << 22); n = 1 << 22; }
    for (int i = 0; i < n; i++) { uint64_t v; if (!cmd_handle_at(h, i, &v)) return; uint8_t *p = cmd_alloc(CB(c), 16); put_hdr(p, OP_CALL, 16); memcpy(p + 8, &v, 8); }
}

// Command buffer memory usage: record bytes written in this recording (accumulated across segments; the host does not use control memory, always 0); the memory callback switch is ignored.
// It used to be cur - begin: once a recording overflowed into a host segment, cur is in host memory (an address below the guest begin) and it returned 0. SMBW asks for this value after recording each material setup handle,
// and on 0 (with control memory also 0) treats the recording as empty and marks the handle invalid (from main+0x4bb6c it clears bit 0 of the material entry +0x50); later draws no longer CALL it and inherit the previous object's vertex buffers / textures:
// on the iPhone a batch of draws on odd frames of the opening course fetched vertices out of bounds, giving huge triangles and NaN (black band, black-edged glow, grey stripes). Without overflow the accumulated value equals cur - begin.
// As in NVN, the count runs from the start of the command memory the game last added (AddCommandMemory), not from BeginRecording: Fire Emblem: Three Houses adds one 16 MB chunk of a ring to its main
// command buffer and records every frame into it; its memory callback (main+0x9ca960) takes chunk start + used as the position the GPU has reached and frees the ring up to there when the frame's fence
// signals. Counted per recording, the position stayed at one frame's size (about 18 KB), the ring never freed past it, and after the first 16 MB (about 15 s) the callback waited for ring space forever
NVN(nvnCommandBufferGetCommandMemoryUsed, size_t, const NVNcommandBuffer *c) { cmd_t h;
    if (!cmd_snap(c, &h)) { LOG8("[RED] GetCommandMemoryUsed on a command buffer that is not live: answering 0 anyway"); return 0; } return h.begin ? (size_t)h.used : 0; } /* r187 (03-1): rechazo/respuesta muda, ver ronda-187 */   /* r132 (03-8) */
NVN(nvnCommandBufferGetControlMemoryUsed, size_t, const NVNcommandBuffer *c) { cmd_t h;
    /* r184 (03-6): ignoraba el command buffer: uno nulo/finalizado
     * recibia el mismo 0 plausible que uno vivo, a diferencia de
     * GetControlMemoryFree/Size vecinos que validan con cmd_snap. */
    if (!cmd_snap(c, &h)) LOG8("[RED] GetControlMemoryUsed on a command buffer that is not live: answering 0 anyway");
    return 0; }
NVN(nvnCommandBufferGetControlMemoryFree, size_t, const NVNcommandBuffer *c) { cmd_t h; if (!cmd_snap(c, &h)) { LOG8("[RED] GetControlMemoryFree on a command buffer that is not live: answering 0 anyway"); return 0; } return h.ctl_size; } /* r187 (03-1): rechazo/respuesta muda, ver ronda-187 */   /* r132 (03-8) */
NVN(nvnCommandBufferGetControlMemorySize, size_t, const NVNcommandBuffer *c) { cmd_t h; if (!cmd_snap(c, &h)) { LOG8("[RED] GetControlMemorySize on a command buffer that is not live: answering 0 anyway"); return 0; } return h.ctl_size; } /* r187 (03-1): rechazo/respuesta muda, ver ronda-187 */   /* r132 (03-8) */
// Size and free bytes of the command memory the game last added (DRAGON QUEST XI S, Unreal Engine 4.18): as in NVN, size = used + free; free is what is left in the current segment.
// The size is the value stored at the last segment switch (cmd_new_segment, AddCommandMemory; cmdarena_end when a lent room's tail goes back), not used + free computed at the call: recording a command moves cur and used in two
// stores, so a thread reading both while another thread records saw the size drop by that command's size and come back. Super Smash Bros. Ultimate sorts objects by their command
// buffer's size (main+0x3851e80, a std::sort whose comparator calls GetCommandMemorySize) while its worker threads record into those buffers; the unguarded partition walked off the
// array's front on a size that changed mid-sort and read 0x40 + 0x10 (SIGSEGV at main+0x385201c, 19 s in, at the menus). On NVN the size changes only when memory is added
NVN(nvnCommandBufferGetCommandMemoryFree, size_t, const NVNcommandBuffer *c) { cmd_t h; if (!cmd_snap(c, &h)) { LOG8("[RED] GetCommandMemoryFree on a command buffer that is not live: answering 0 anyway"); return 0; } return h.cur && h.end > h.cur ? (size_t)(h.end - h.cur) : 0; } /* r187 (03-1): rechazo/respuesta muda, ver ronda-187 */   /* r132 (03-8) */
NVN(nvnCommandBufferGetCommandMemorySize, size_t, const NVNcommandBuffer *c) { cmd_t h; if (!cmd_snap(c, &h)) { LOG8("[RED] GetCommandMemorySize on a command buffer that is not live: answering 0 anyway"); return 0; } return (size_t)h.mem_size; } /* r187 (03-1): rechazo/respuesta muda, ver ronda-187 */   /* r132 (03-8): foto acotada en vez de atomic directo */
NVN_NOPROTO(nvnCommandBufferSetCommandMemoryCallbackEnabled, void, NVNcommandBuffer *c, uint32_t on) { (void)c; if (!(on & 0xff)) ONCE_LOG("[RED] SetCommandMemoryCallbackEnabled off: not honoured on the host (the memory callback is still called when command memory runs out); later calls not logged"); }   /* r183 (03-7): apagar el callback se ignoraba en silencio y cmd_cb_call lo seguia llamando */

// ---------- Commands used by newer-SDK games (SMBW): most map onto existing record formats, the replay layer is unchanged ----------
// Singular / combined forms → plural / separate forms; state the replay layer does not have yet (conditional render, depth bounds, ...) is logged once and drawing continues (better to over-draw than to drop).

NVN(nvnCommandBufferCallCommands, void, NVNcommandBuffer *c, int n, const NVNcommandHandle *h) { cmd_call_lists(c, n, h); }   // a CALL; CopyCommands copies (cmd_copy_list)

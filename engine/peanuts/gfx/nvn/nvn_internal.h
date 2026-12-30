// The NVN interface layer's files (engine/gfx/nvn/nvn_*.c): what they share. Included by them only
// NVN interface layer: takes over the nvnBootstrapLoader imported by main; the NVN driver in sdk is not executed at all.
// All 523 NVN names return counting thunks (nvn_thunks.S), and the thunks forward to the implementations here:
//   - those with semantics (device / memory pools / textures and samplers / queue / window / sync / events / command buffer memory) are implemented per NVN semantics, and the objects are real;
//   - those that only change GPU state and have no CPU-visible result (state objects, bindings, draws, clears...) are recorded as commands and replayed at submit;
//   - the rest (the 307 that main only loads but never calls + those without a prototype in the header) go to nvn_unimpl_entry: reports a failure and prints the name when called.
// GPU address = CPU address (memory pools use the real memory given by the game, placed as Vulkan memory, vka_mem.c). Commands are recorded into the command memory given by the game and replayed at submit into a
// Vulkan command buffer (vka_exec.c): buffer copies / uniform updates go in GPU order, event value writes / counters are written after the GPU completes;
// sync object = submit fence value, and waits are released only after the GPU completes.
// Every implementation gets a compile-time signature check against the prototypes in nvn_protos.h (NVNboolean parameters are received as uint32_t, only the low 8 bits are looked at).
// Environment switches: DM_NVN_FRAMES=N prints the call table per frame for the first N frames (default 3); DM_NVN_TSV=path writes the per-frame call table and timing to a TSV (DM_NVN_TSV_CALLS=0 writes timing only); DM_SLOWFRAME=1 writes only the per-frame breakdown of dropped frames to the log; DM_NVN_LOG=1 logs object creation.
#ifndef NVN_INTERNAL_H
#define NVN_INTERNAL_H
#include "../../host/hle.h"
#include "nvn_protos.h"
#include "nvn_count.h"
#include "nvn_tex.h"
#include "nvn_dpool.h"
#include "nvn_shpcache.h"
#include "nvn_cmdarena.h"   // rooms for empty-pool command memory grants (#807)
#include "../tex/nvn_deswizzle.h"
#include "nvn_gpu.h"
#include "nvn_pace.h"
#include "nvn_fstep.h"
#include "nvn_timestamp.h"
#include "nvn_gpu_ts.h"   // nvn_report_value_ts (DM_NVN_REPORT_VALUE_TS)
#include "../../host/front.h"
#include "nvn_dirty.h"
#include "nvn_progkeys.h"   // program keys by serial
#include "../vk_android/vka_spanix.h"   // the registered textures by address (ft_flush; engine/host/tests/t_android_spanix.c)
#include <unistd.h>
#include <sys/mman.h>
#include <errno.h>
#define DM_MEM_CAP_DEFAULT_GB 0
#include <sys/resource.h>
#include <assert.h>
#include <stdatomic.h>
/* r142 (03-10): comparacion de env recortada (espacios/CRLF de
 * env.txt): los bool exactos de cmdmem/pool/slots/present/shpool/
 * texture/record rechazaban " 1" y "1\r\n" como basura. */
#if defined(__unix__) || defined(__APPLE__)
size_t strnlen(const char *, size_t);   /* r195 (03-1): -std=c11 estricto no la declara sin feature macros */
#endif
static inline int nvn_env_es(const char *e, const char *v) {
    if (!e || !v) return 0;
    if (strnlen(e, 257) > 256) return 0;   /* r195 (03-1): el recorte de cabeza y strlen escaneaban un env enorme entero por un bool corto (como aniso r145) */
    while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;   /* r144 (03-6): CRLF inicial de env.txt no casaba */
    size_t n = strlen(e);
    while (n && (e[n - 1] == ' ' || e[n - 1] == '\t' || e[n - 1] == '\r' || e[n - 1] == '\n')) n--;
    return n == strlen(v) && !strncmp(e, v, n);
}
static inline int nvn_env_vacio(const char *e) {
    if (!e) return 1;
    if (strnlen(e, 257) > 256) return 0;   /* r195 (03-1): idem, un env enorme de espacios no se escanea entero */
    while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;
    return !*e;
}
typedef struct { _Atomic uint64_t cnt; void *fn; } nvn_slot_t;
extern const char *nvn_names[NVN_NFUNC];

typedef struct { const char *name; void *fn; } nvn_impl;
#define NVN(name, ret, ...)                                                                       \
    static ret h_##name(__VA_ARGS__);                                                             \
    static const NVNT_##name chk_##name __attribute__((unused)) = h_##name;                       \
    PLAT_TABLE(swnvn) static const nvn_impl e_##name = {#name, (void *)h_##name}; \
    static ret h_##name(__VA_ARGS__)
// Newer interfaces without prototypes: no signature check
#define NVN_NOPROTO(name, ret, ...)                                                               \
    static ret h_##name(__VA_ARGS__);                                                             \
    PLAT_TABLE(swnvn) static const nvn_impl e_##name = {#name, (void *)h_##name}; \
    static ret h_##name(__VA_ARGS__)
#define OLOG(...) do { if (g_log) LOG("[nvn] " __VA_ARGS__); } while (0)

// ---------- Boolean parameters: Switch callers do not extend them, only look at the low 8 bits ----------
#define B(x) ((x) & 0xff)

#include "nvn_obj.h"
#include "nvn_progsnap.h"   // a BindProgram record's copy of the program
#include "nvn_capture.h"   // DM_NVN_CAPTURE hooks
// GL interop. An NVN game that draws part of its frame with OpenGL through EGL (NARUTO X BORUTO Ultimate Ninja STORM CONNECTIONS: Scaleform's UI) names a GL texture
// for an NVN texture (TextureBuilderSetGLTextureName) and passes fences between the two APIs (SyncInitializeFromFencedGLSync, SyncCreateGLSync). On the console both are one
// driver. Here the Vulkan replay's GL layer (vka_gl.c) answers through the functions below.
//   nvn_gl_tex_desc: the GL texture's size, levels and format as an NVN description (0: no such texture, or one the layer cannot share), with its context current on this thread
//   nvn_gl_tex_bind / nvn_gl_tex_release: the NVN texture of that serial shows the GL texture's image (the replay imports it) / no longer
//   nvn_gl_sync_from_gl: a handle for "the GL commands so far have completed", made at the point of the game's glFenceSync (0: none); nvn_gl_sync_wait / nvn_gl_sync_free
//   nvn_gl_sync_to_gl: a GLsync the game waits on with glWaitSync / glClientWaitSync, signalled when the NVN fence (fenced as in sync_t) has completed
int nvn_gl_tex_desc(uint32_t name, nvn_texdesc *d);
void nvn_gl_tex_bind(uint64_t serial, uint32_t name);
void nvn_gl_tex_release(uint64_t serial);
uint64_t nvn_gl_sync_from_gl(const void *glsync);
int nvn_queue_serial_ok(const void *q, uint64_t serial);   // nvn_sync.c r221 (03-3): el serial que Initialize dio a esa direccion de queue
int nvn_gl_sync_wait(uint64_t h, uint64_t timeout_ns);
void nvn_gl_sync_free(uint64_t h);
uint64_t nvn_gl_sync_to_gl(uint64_t fence, uint32_t fenced);
#define CTX(t) ((const tex_t *)(t))
#define CB(c) ((cmd_t *)(c))
/* r122 (03-1): el magic CMDB se ponia al inicializar y nunca se
 * comprobaba: un command buffer finalizado seguia grabando sobre su
 * segmento anterior y uno ajeno recibia escrituras del host. */
/* r131 (03-1/03-2): el magic de un objeto guest se leia en sitio en
 * cmd_ok y en entradas de present/record: un puntero corto, ajeno o
 * al borde de pagina tumbaba el host antes de validar. Lectura
 * acotada de los 4 bytes; ilegible = no vivo. */
static inline int nvn_magic_ok(const void *p, uint32_t magic) { uint32_t m; return p && !plat_mem_read((uint64_t)(uintptr_t)p, &m, sizeof m) && m == magic; }
static inline int cmd_ok(const NVNcommandBuffer *c) { return nvn_magic_ok(c, MAGIC('C', 'M', 'D', 'B')); }
void nvn_sync_publish_guest(const sync_t *o, uint32_t kind, uint64_t fence);   /* nvn_sync.c, r132 (03-1) */
int nvn_ev_live_guest(const ev_t *snap);   /* nvn_sync.c, r132 (03-10) */

// ---------- State-only interfaces used by newer-SDK games (SMBW): buffer objects, pool / sampler / texture queries, views, color state, device and window ----------
// They only read and write the object itself and record no commands. Where the host has no matching capability (texture channel swizzle, depth / stencil sampling mode, sampler reduction, virtual mapping) the first occurrence logs one line and the call returns normally.
/* r122 (03-10): once_ plano entre hilos que graban: dos podian loguear
 * y la escritura era una carrera. Intercambio atomico, una sola vez. */
#define ONCE_LOG(...) do { static _Atomic int once_; if (!atomic_exchange_explicit(&once_, 1, memory_order_relaxed)) LOG("[nvn] " __VA_ARGS__); } while (0)
/* r160 (03-6/03-7/03-9/03-10): log por llamada guest sin acotar en
 * texture/native-image/vpool; primeras 8 por sitio y el contador
 * deja de contar al llegar al tope (sin envoltura). */
#define LOG8(...) do { static _Atomic unsigned said_; if (atomic_load_explicit(&said_, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_, 1, memory_order_relaxed) < 8) LOG(__VA_ARGS__); } while (0)

// ---------- What the files of this layer share (each line names the file that defines it) ----------
// An implementation another file of the layer also calls directly: as NVN(), but not static. The native images (nvn_texture.c) build their pool with these (nvn_pool.c)
#define NVN_SHARED(name, ret, ...)                                                                \
    ret h_##name(__VA_ARGS__);                                                                    \
    static const NVNT_##name chk_##name __attribute__((unused)) = h_##name;                       \
    PLAT_TABLE(swnvn) static const nvn_impl e_##name = {#name, (void *)h_##name}; \
    ret h_##name(__VA_ARGS__)
void h_nvnMemoryPoolBuilderSetDefaults(NVNmemoryPoolBuilder *b);
void h_nvnMemoryPoolBuilderSetDevice(NVNmemoryPoolBuilder *b, NVNdevice *d);
void h_nvnMemoryPoolBuilderSetStorage(NVNmemoryPoolBuilder *b, void *m, size_t n);
void h_nvnMemoryPoolBuilderSetFlags(NVNmemoryPoolBuilder *b, int f);
NVNboolean h_nvnMemoryPoolInitialize(NVNmemoryPool *p, const NVNmemoryPoolBuilder *b);
void h_nvnMemoryPoolFinalize(NVNmemoryPool *p);
extern int g_log;                                        // nvn_slots.c: DM_NVN_LOG (OLOG)
extern nvn_slot_t nvn_slot[NVN_NFUNC];                   // nvn_slots.c: the slot table the thunks read
extern void *nvn_real[NVN_NFUNC];                        // nvn_slots.c: DM_NVN_PROF
extern _Atomic uint64_t nvn_prof_ticks[NVN_NFUNC];       // nvn_slots.c: DM_NVN_PROF
int nvn_counting(void);                                  // nvn_slots.c: whether the counting thunks are in use
void *nvn_lookup(const char *name);                      // nvn_slots.c: an NVN name's thunk
extern pthread_mutex_t g_sub_mu;                         // nvn_present.c: one submission at a time
extern _Atomic uint64_t g_sync_ns;                       // nvn_sync.c: time in SyncWait this frame
void pc_use(const pool_t *p, int kind, int64_t off, uint64_t n);   // nvn_pool.c: the pool census (DM_NVN_POOLS)
void pc_log(uint64_t present);                           // nvn_pool.c
uint8_t *vpool_reserve(pool_t *o, const pool_t *identity); void vpool_release(pool_t *o, const pool_t *identity);   /* r149 (03-4): valida vp contra el registro */   /* r132 (03-6): o es foto host, identity el objeto guest */   // nvn_vpool.c: sparse virtual pools, see MapVirtual
void vpool_taken(const pool_t *o);   // nvn_vpool.c: an address of the pool's reserved range left the host (texture/buffer/event/command memory/address asked): its first mapping stays sparse, never moves to an alias
void vshadow_drop_phys(const uint8_t *mem, uint64_t size);   // nvn_vpool.c: physical pool Finalize releases shadow copies pointing into it
void ft_flush(const uint8_t *a, uint64_t n);             // nvn_texture.c: flush-tracked textures, see nvn_flushed
uint64_t nvn_pool_registered(const void *pool, uint8_t **mem, uint64_t *size, uint32_t *flags);   // nvn_pool.c r150 (03-1): campos registrados al publicar, 0 = no vivo
int nvn_tex_storage_ok(const tex_t *t);   // nvn_texture.c r153 (03-1/03-2/03-3): storage exactamente el registrado del pool vivo (o GL sin pool); el llamante mantiene nvn_pool_use
void nvn_pool_use(int on);   // nvn_pool.c: read lock contra el desmontaje de Finalize
void nvn_pool_set_mem(const void *pool, uint8_t *mem);   // nvn_pool.c r150 (03-1): MapVirtual alias
extern nvn_dpool_tab g_tpt, g_spt;                       // nvn_dpool.c: the texture and sampler pool tables
int dpool_base(nvn_dpool_tab *t, const void *pool);      // nvn_dpool.c
uint8_t pk_copy(const prog_t *p, uint8_t key[6][8]);     // nvn_program.c: a program's keys for a BindProgram record
void cs_dump(void);                                      // nvn_cmdmem.c: DM_NVN_CMDSTAT, once a frame
#define OP_RESERVE 16
extern _Atomic int g_cs_on;                              // nvn_cmdmem.c: DM_NVN_CMDSTAT (-1 until read) /* r122 (03-10): atomico */
void cs_op(uint32_t op, uint32_t size);                  // nvn_cmdmem.c
uint8_t *cmd_alloc_keep(cmd_t *o, uint32_t size, uint32_t keep);   // nvn_cmdmem.c
// per recorded command: inline, as when the layer was one file
static inline void put_hdr(uint8_t *p, uint32_t op, uint32_t size) { op_hdr h = {op, size}; memcpy(p, &h, sizeof h); if (op && atomic_load_explicit(&g_cs_on, memory_order_relaxed) > 0) cs_op(op, size); } /* r122 (03-10) */
static inline uint8_t *cmd_alloc(cmd_t *o, uint32_t size) { return cmd_alloc_keep(o, size, OP_RESERVE); }
// nvn_shpool.c: shader-code pools (DM_VK_PLACE_SHADER_POOLS, DM_VK_SHPOOL_LOG)
extern _Atomic int g_shp_n;
extern _Atomic int g_shp_place;   /* r154 (03-9) */
int shp_on(void);
void shp_add(const pool_t *o, const pool_t *identity, uint64_t gen);   /* r132 (03-6) */
void shp_del(const pool_t *o);
int shp_use(int k, uint64_t a, uint64_t n, uint64_t *plo, uint64_t *pn);
int shp_skip(int k, uint64_t a, uint64_t n);
void shp_bind_slow(int k, uint64_t a, uint64_t n);
void shp_report(uint64_t presents);
enum { SHK_ADDR, SHK_BUFOBJ, SHK_TEX, SHK_MAP, SHK_VBUF, SHK_IBUF, SHK_UBO, SHK_SSBO, SHK_IND, SHK_COPY, SHK_UPDATE, SHK_CLEAR, SHK_REPORT, SHK_XFB, SHK_COND, SHK_N };
static inline void shp_bind(int k, uint64_t a, uint64_t n) { if (a && __builtin_expect(atomic_load_explicit(&g_shp_n, memory_order_relaxed) != 0, 0)) shp_bind_slow(k, a, n); }
#endif

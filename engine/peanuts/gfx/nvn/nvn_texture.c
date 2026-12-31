// NVN textures, views and samplers: the builder, the objects and their queries, flush-tracked textures, read / write texels, copy mirrors, native images
#include "nvn_internal.h"
uint64_t nvn_pool_live(const void *pool, unsigned *flags, int *sparse);   /* nvn_pool.c */
void nvn_pool_use(int on);   /* nvn_pool.c: r152 (03-7) */

// ---------- Textures ----------
#define TB(b) ((tex_builder_t *)(b))
/* r119 (03-1/03-2): builder/textura nulos o sin magic desreferenciaban
 * el host en setters/getters/Finalize; el objeto guest no es de fiar. */
/* r126 (03-4): guest_out era void e ignoraba el fallo: los getters
 * booleanos de view devolvian "puesto" aunque el out no aterrizara
 * y el guest leia basura creyendola el valor. Ahora devuelve si
 * aterrizo (out nulo = solo se pregunta si esta puesto, como NVN). */
static int guest_out(const void *dst, const void *src, size_t n) { return !dst || !plat_mem_write((uint64_t)(uintptr_t)dst, src, n); }
/* r129 (03-4): builder/view/textura/sampler guest se leian y
 * escribian en sitio en setters/getters/Initialize/Finalize: un
 * objeto corto, de solo lectura o al borde de pagina tumbaba el
 * host en vez de no hacer nada / devolver 0. Snapshot host acotado
 * y entrega acotada en todo el archivo; los llamantes internos con
 * objetos host en pila pasan por el mismo plat_mem_* (vm_read/write
 * sobre la propia tarea), a verificar en CI/iPhone. */
/* r166 (03-1..03-4): los setters de texture/sampler builder, view y
 * native-image builder leian la foto guest entera, cambiaban un campo
 * y la reescribian sin serializar (el parcial que r154/r155 dejaron):
 * dos setters concurrentes se pisaban campos (lost update) y un
 * getter/Initialize podia ver la foto a medio reescribir. Un mutex
 * por familia alrededor del RMW del host, como state/DLSS en
 * nvn_record.c: *_load lo toma y *_store lo suelta (el flag por hilo
 * marca el RMW en curso; un store sin load, defaults tras lectura
 * fallida, lo toma y suelta el mismo); getters/Initialize usan
 * *_load_ro, que toma y suelta. La mutacion directa guest sigue
 * siendo TOCTOU (parcial). */
static pthread_mutex_t g_tb_mu = PTHREAD_MUTEX_INITIALIZER, g_sb_mu = PTHREAD_MUTEX_INITIALIZER,
                       g_view_mu = PTHREAD_MUTEX_INITIALIZER, g_ni_mu = PTHREAD_MUTEX_INITIALIZER;
static __thread int t_tb_held, t_sb_held, t_view_held, t_ni_held;
static int bld_load(pthread_mutex_t *mu, int *held, const void *b, void *h, size_t n) { pthread_mutex_lock(mu); if (!b || plat_mem_read((uint64_t)(uintptr_t)b, h, n)) { pthread_mutex_unlock(mu); LOG8("[RED] nvn texture/sampler builder or view setter/defaults: the object is not readable: its previous contents are not kept"); return 0; } *held = 1; return 1; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */
static int bld_load_ro(pthread_mutex_t *mu, const void *b, void *h, size_t n) { pthread_mutex_lock(mu); int ok = b && !plat_mem_read((uint64_t)(uintptr_t)b, h, n); pthread_mutex_unlock(mu); if (!ok) LOG8("[RED] nvn texture/sampler builder or view getter/Initialize: the object is not readable: answering the empty value / not initialized"); return ok; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */
static void bld_store(pthread_mutex_t *mu, int *held, void *b, const void *h, size_t n, const char *what) {
    if (!*held) pthread_mutex_lock(mu);
    *held = 0;
    /* r159 (03-2): los stores de builder/view no aterrizaban y se
     * callaban (como device/program antes de r158): Initialize usaba el
     * builder anterior como nuevo. Linea roja acotada por helper. */
    if (!b) LOG8("[RED] nvn %s setter/defaults with no object: nothing set", what); else if (plat_mem_write((uint64_t)(uintptr_t)b, h, n)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8)   /* r163 (03-10): fetch_add sin tope envolvia y resucitaba el aviso */ LOG("[RED] nvn %s is not writable: the change is not set", what); }
    pthread_mutex_unlock(mu);
}
static int tb_load(const NVNtextureBuilder *b, tex_builder_t *h) { return bld_load(&g_tb_mu, &t_tb_held, b, h, sizeof *h); }
static int tb_load_ro(const NVNtextureBuilder *b, tex_builder_t *h) { return bld_load_ro(&g_tb_mu, b, h, sizeof *h); }
static void tb_store(NVNtextureBuilder *b, const tex_builder_t *h) { bld_store(&g_tb_mu, &t_tb_held, b, h, sizeof *h, "texture builder"); }
static int sb_load(const NVNsamplerBuilder *b, samp_builder_t *h) { return bld_load(&g_sb_mu, &t_sb_held, b, h, sizeof *h); }
static int sb_load_ro(const NVNsamplerBuilder *b, samp_builder_t *h) { return bld_load_ro(&g_sb_mu, b, h, sizeof *h); }
static void sb_store(NVNsamplerBuilder *b, const samp_builder_t *h) { bld_store(&g_sb_mu, &t_sb_held, b, h, sizeof *h, "sampler builder"); }
static int view_load(const NVNtextureView *v, view_t *h) { int ok = bld_load(&g_view_mu, &t_view_held, v, h, sizeof *h); if (ok) view_sanitize(h); return ok; }   /* r220 (03-4) */
static int view_load_ro(const NVNtextureView *v, view_t *h) { int ok = bld_load_ro(&g_view_mu, v, h, sizeof *h); if (ok) view_sanitize(h); return ok; }   /* r220 (03-4) */
static void view_store(NVNtextureView *v, const view_t *h) { bld_store(&g_view_mu, &t_view_held, v, h, sizeof *h, "texture view"); }
static int tex_load(const NVNtexture *t, tex_t *h) { return t && !plat_mem_read((uint64_t)(uintptr_t)t, h, sizeof *h) && h->magic == MAGIC('T','E','X',0); }
static int samp_load(const NVNsampler *sm, samp_t *h) { return sm && !plat_mem_read((uint64_t)(uintptr_t)sm, h, sizeof *h) && h->magic == MAGIC('S','M','P',0); }
NVN(nvnTextureBuilderSetDefaults, void, NVNtextureBuilder *b) {   /* r129 (03-3) */
    if (!b) { LOG8("[RED] TextureBuilderSetDefaults with no builder: defaults not set"); return; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */
    tex_builder_t h = {0}; (void)tb_load(b, &h); NVNdevice *dev = h.dev; memset(&h, 0, sizeof h); h.dev = dev;
    h.d.target = NVN_TEXTURE_TARGET_2D; h.d.width = h.d.height = h.d.depth = h.d.levels = 1;
    tb_store(b, &h);
}
NVN(nvnTextureBuilderSetDevice, void, NVNtextureBuilder *b, NVNdevice *d) { tex_builder_t h; if (tb_load(b, &h)) { h.dev = d; tb_store(b, &h); } }   /* r129 (03-4) */
NVN(nvnTextureBuilderSetFlags, void, NVNtextureBuilder *b, int f) { tex_builder_t h; if (tb_load(b, &h)) { h.d.flags = f; tb_store(b, &h); } }   /* r129 (03-4) */
NVN(nvnTextureBuilderSetTarget, void, NVNtextureBuilder *b, NVNtextureTarget t) {   /* r129 (03-4) */
    /* r176 (03-4): target crudo (como samples r172): el layout solo
     * conoce los seis targets nombrados y otro valor quedaba
     * guardado para GetTarget/backend. Descartado. */
    if (t != NVN_TEXTURE_TARGET_2D && t != NVN_TEXTURE_TARGET_2D_ARRAY && t != NVN_TEXTURE_TARGET_3D &&
        t != NVN_TEXTURE_TARGET_BUFFER && t != NVN_TEXTURE_TARGET_CUBEMAP && t != NVN_TEXTURE_TARGET_CUBEMAP_ARRAY) { LOG8("[RED] TextureBuilder target %d: dropped", (int)t); return; }
    tex_builder_t h; if (tb_load(b, &h)) { h.d.target = t; tb_store(b, &h); } }
/* r115 (03-3): un negativo guardado en el campo unsigned envolvia a
 * ~4 GiB (niveles -1: level_walk iteraba miles de millones de veces
 * en GetStorageSize/Initialize, cuelgue del host). Como SetStride
 * (r96): dimension negativa satura a imposible, niveles a 32. */
static uint32_t tex_dim(int v) { return v < 0 ? 0xffffffffu : (uint32_t)v; }
static int tex_dim_out(uint32_t v) { return v > 0x7fffffffu ? 0x7fffffff : (int)v; }   /* r179 (03-5): el cast a int de una dimension saturada (0xffffffff) devolvia -1; saturar como GetStorageSize */
NVN(nvnTextureBuilderSetWidth, void, NVNtextureBuilder *b, int v) { tex_builder_t h; if (tb_load(b, &h)) { h.d.width = tex_dim(v); tb_store(b, &h); } }   /* r129 (03-4) */
NVN(nvnTextureBuilderSetHeight, void, NVNtextureBuilder *b, int v) { tex_builder_t h; if (tb_load(b, &h)) { h.d.height = tex_dim(v); tb_store(b, &h); } }   /* r129 (03-4) */
NVN(nvnTextureBuilderSetDepth, void, NVNtextureBuilder *b, int v) { tex_builder_t h; if (tb_load(b, &h)) { h.d.depth = tex_dim(v); tb_store(b, &h); } }   /* r129 (03-4) */
NVN(nvnTextureBuilderSetSize1D, void, NVNtextureBuilder *b, int w) { tex_builder_t h; if (!tb_load(b, &h)) return; h.d.width = tex_dim(w); h.d.height = h.d.depth = 1; tb_store(b, &h); }   /* r129 (03-4) */
NVN(nvnTextureBuilderSetLevels, void, NVNtextureBuilder *b, int v) { tex_builder_t h; if (tb_load(b, &h)) { h.d.levels = v < 0 || v > 32 ? 32 : (uint32_t)v; tb_store(b, &h); } }   /* r129 (03-4) */
NVN(nvnTextureBuilderSetFormat, void, NVNtextureBuilder *b, NVNformat f) { if ((int)f && !nvn_fmt_bpb((int)f, NULL, NULL)) LOG8("[RED] TextureBuilder format %#x is not a known format: its storage size answers 0", (unsigned)f);   /* r188 (03-8): formato desconocido guardado en silencio */ tex_builder_t h; if (tb_load(b, &h)) { h.d.format = f; tb_store(b, &h); } }   /* r129 (03-4) */
/* r172 (03-9): samples crudo: el layout (samples_xy) solo conoce
 * 2/4/8 y todo lo demas caia a 1x, pero el campo quedaba guardado
 * (3, 16, -1) y GetSamples/backend lo leian como multisample: el
 * storage anunciado era el de 1 muestra para una textura que se
 * creaba con otra. Fuera de 0/1/2/4/8, descartado. */
NVN(nvnTextureBuilderSetSamples, void, NVNtextureBuilder *b, int s) { if (s != 0 && s != 1 && s != 2 && s != 4 && s != 8) { LOG8("[RED] TextureBuilder samples %d: dropped", s); return; } tex_builder_t h; if (tb_load(b, &h)) { h.d.samples = s; tb_store(b, &h); } }   /* r129 (03-4) */
/* r96: el cast truncaba: stride 2^32+128 quedaba en 128 y el layout
 * infracontaba la fila (pool corto, escrituras fuera); negativo
 * envolvía a casi 4 GiB. Saturar: tamaño imposible, no pequeño. */
NVN(nvnTextureBuilderSetStride, void, NVNtextureBuilder *b, ptrdiff_t s) { tex_builder_t h; if (tb_load(b, &h)) { h.d.stride = s < 0 || s > 0xffffffffLL ? 0xffffffffu : (uint32_t)s; tb_store(b, &h); } }   /* r129 (03-4) */
NVN(nvnTextureBuilderSetStorage, void, NVNtextureBuilder *b, NVNmemoryPool *p, ptrdiff_t off) { tex_builder_t h; if (!tb_load(b, &h)) return; h.pool = (pool_t *)p; h.off = off; tb_store(b, &h); }   /* r129 (03-4) */
// The texture's attributes are the GL texture's (the console's driver takes them from it, and the game sets none): kept in the builder, which TextureInitialize copies
NVN(nvnTextureBuilderSetGLTextureName, void, NVNtextureBuilder *b, uint32_t name) {
    tex_builder_t h; if (!tb_load(b, &h)) return;   /* r129 (03-4) */
    h.gl_name = name;   /* como nxnative: el nombre manda; la descripción solo rellena el builder */
    nvn_texdesc d = h.d;
    if (name && nvn_gl_tex_desc(name, &d)) h.d = d;
    tb_store(b, &h);
}
NVN(nvnTextureBuilderGetGLTextureName, uint32_t, const NVNtextureBuilder *b) { tex_builder_t h; return tb_load_ro(b, &h) ? h.gl_name : 0; }   /* r129 (03-4) */

NVN(nvnTextureBuilderSetPackagedTextureLayout, void, NVNtextureBuilder *b, const NVNpackagedTextureLayout *l) {
    /* r119 (03-1): l guest se leia en sitio; copia acotada o sin layout. */
    tex_builder_t h; if (!tb_load(b, &h)) return;   /* r129 (03-4) */
    uint8_t lay[8] = {0};
    uint64_t la = (uint64_t)(uintptr_t)l;   /* r179 (03-3): &l->layout envolvia con l cerca de UINT64_MAX y la lectura acotada caia en memoria baja ajena, como &b->p en r177 (03-9) */
    int ok = l && la <= UINT64_MAX - offsetof(NVNpackagedTextureLayout, layout) - sizeof lay && !plat_mem_read(la + offsetof(NVNpackagedTextureLayout, layout), lay, sizeof lay);
    h.has_layout = ok; if (ok) memcpy(h.layout, lay, 8);
    h.d.pkg_block_h = ok ? (lay[0] | (lay[1] & 0xf) << 8) + 1 : 0;   // apple/gfx/nvn/nvn_tex.c reads this field as pkg_layout (byte 0, byte 1's low nibble above it) with gob_order in the high half: its encoding, tanda 32
    tb_store(b, &h);
}
NVN(nvnTextureBuilderGetFlags, NVNtextureFlags, const NVNtextureBuilder *b) { tex_builder_t h; return tb_load_ro(b, &h) ? (NVNtextureFlags)h.d.flags : 0; }   /* r129 (03-4) */
static _Atomic uint64_t g_layout_logged;   /* r119 (03-1): contador con carrera entre Initialize/GetStorageSize */
static void log_layout(const tex_builder_t *b, const nvn_texlayout *L) {
    if (b->has_layout && atomic_fetch_add(&g_layout_logged, 1) < 16)
        LOG("[nvn] packaged texture %ux%ux%u levels %u format %#x target %d layout bytes %02x%02x%02x%02x%02x%02x%02x%02x → block height log2=%u (from layout byte 0) size %#llx",
            b->d.width, b->d.height, b->d.depth, b->d.levels, b->d.format, b->d.target, b->layout[0], b->layout[1], b->layout[2],
            b->layout[3], b->layout[4], b->layout[5], b->layout[6], b->layout[7], L->tileH, L->size);
}
NVN(nvnTextureBuilderGetStorageSize, size_t, const NVNtextureBuilder *b) {
    tex_builder_t h; if (!tb_load_ro(b, &h)) return 0;   /* r129 (03-4) */
    nvn_texlayout L; nvn_tex_layout(&h.d, &L);
    if (!L.bpb) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-10): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] TextureBuilderGetStorageSize unknown format %#x", h.d.format); }   /* r159 (03-3): log por llamada guest sin acotar */
    log_layout(&h, &L);
    return L.size;
}
NVN(nvnTextureBuilderGetStorageAlignment, size_t, const NVNtextureBuilder *b) {
    tex_builder_t h; if (!tb_load_ro(b, &h)) return 0;   /* r129 (03-4) */
    nvn_texlayout L; nvn_tex_layout(&h.d, &L); return L.align;
}
// The tiled levels of a sparse texture and its tile size (nvn_tex_sparse_tiles). OCTOPATH TRAVELER (Unreal Engine 4 on SDK 3.5.1) sizes a sparse texture's mip tail as storage(all
// levels) − storage(numTiledLevels levels) and allocates it from its heap at boot (main+0x1f1a688); unimplemented, the count was stack garbage and it asked for the whole 1.75 GB texture twice
static void sparse_layout(const nvn_texdesc *d, NVNtextureSparseTileLayout *o) {
    if (!d || !o) return;   /* r119 (03-1): o nulo/guest en sitio */
    uint32_t tw, th, td; NVNtextureSparseTileLayout h; memset(&h, 0, sizeof h);
    h.numTiledLevels = nvn_tex_sparse_tiles(d, &tw, &th, &td); h.tileWidth = (int)tw; h.tileHeight = (int)th; h.tileDepth = (int)td;
    /* r159 (03-4): el out no aterrizaba y se callaba: el guest leia
     * su layout rancio como el sparse real. */
    if (!guest_out(o, &h, sizeof h)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] nvn sparse tile layout out is not writable"); }   /* r163 (03-10) */
}
NVN(nvnTextureBuilderGetSparseTileLayout, void, const NVNtextureBuilder *b, NVNtextureSparseTileLayout *o) { tex_builder_t h; if (tb_load_ro(b, &h)) sparse_layout(&h.d, o); }   /* r129 (03-4) */
#define TX(t) ((tex_t *)(t))
// Textures the CPU fills in place (profile tex_flush_upload): Tears of the Kingdom streams its textures (TexToGo, already in the GPU's block-linear layout) straight into
// CPU-cached memory pools and publishes each with nvnMemoryPoolFlushMappedRange (9,436 calls at boot), without a packaged layout or WriteTexels. They stayed GPU-only
// textures with content 0, and the G-buffer's base colour came out black. Textures that can hold such data (not render targets, not linear, no packaged layout, in a pool
// the CPU can write) are registered by address range; a flush that covers part of one marks it CPU-written (gpb_tex_cpu_written: uploaded from guest memory, re-uploaded
// when its pages change). Off by default: in another game a flushed range could cover an image a shader writes, whose GPU content the upload would replace
// Texture follow (Android vka_texfollow.h, DM_VK_TEX_FOLLOW, on by default there): the registration below runs for every game while the rule is on, and a flush marks a texture
// through gpb_tex_flushed (the rule's checks against GPU-written storage) unless the profile's tex_flush_upload is in force (tfu_key: mode 2 ignores it)
static int tfu_key(void) { return DM_GAME_TEX_FLUSH_UPLOAD && nvn_tex_follow() < 2; }
static int ft_on(void) { return tfu_key() || nvn_tex_follow(); }
static _Atomic uint64_t g_ft_marks;   // flushes that marked a registered texture (either path): nvn_ft_stats
typedef struct { const uint8_t *mem; uint64_t size; tex_t t; uint64_t stamp; const void *span; } flush_tex;   // stamp/span: the dirty tracker's, for nvn_ft_written (tanda 32)
static flush_tex *g_ft; static size_t g_nft, g_cft; static pthread_mutex_t g_ft_mu = PTHREAD_MUTEX_INITIALIZER;
// g_ft's positions by address (vka_spanix.h: 64 KiB cells, textures over 16 MiB in the wide list), kept in step with it under g_ft_mu, so a flush tests the textures near
// it instead of every registered one: DOOM Eternal registers about 13,000 and flushes from its job threads, which spent most of their time in ft_flush, one at a time
static vksx g_ftix = {.shift = 16, .max_cells = 256};
static uint64_t *g_ftbits;   // a flush's candidates (sized with g_ft)
/* r148 (03-7): nvn_ft_tracked y nvn_ft_written (sin pista, el
 * primer uso de cada textura) escaneaban g_ft entero por serial:
 * registrar y resolver k texturas era O(k^2) bajo g_ft_mu (~13.000
 * en DOOM Eternal; el poll ya tenia pista desde r147). Indice hash
 * serial -> posicion, mantenido en ft_add/ft_remove (el swap de
 * ft_remove actualiza la entrada movida). Sin memoria para crecer,
 * o un serial duplicado registrado, el indice se invalida y se
 * vuelve al escaneo de siempre (degradacion declarada). */
static uint64_t *g_ftser_key; static uint32_t *g_ftser_pos;
static size_t g_ftser_cap, g_ftser_n, g_ftser_tomb; static int g_ftser_valid = 1;
static size_t ftser_slot(uint64_t serial) {   // g_ft_mu held, cap > 0
    uint64_t x = serial;
    x ^= x >> 30; x *= 0xbf58476d1ce4e5b9ull; x ^= x >> 27; x *= 0x94d049bb133111ebull; x ^= x >> 31;
    size_t i = (size_t)x & (g_ftser_cap - 1);
    while (g_ftser_key[i] && g_ftser_key[i] != serial) i = (i + 1) & (g_ftser_cap - 1);
    return i;
}
static void ftser_invalidate(void) {
    free(g_ftser_key); free(g_ftser_pos);
    g_ftser_key = NULL; g_ftser_pos = NULL; g_ftser_cap = g_ftser_n = g_ftser_tomb = 0; g_ftser_valid = 0;
}
static void ftser_put(uint64_t serial, size_t pos) {   // g_ft_mu held
    if (!g_ftser_valid || !serial) return;
    if ((g_ftser_n + g_ftser_tomb + 1) * 10 >= g_ftser_cap * 7) {
        size_t cap = !g_ftser_cap ? 1024 : (g_ftser_n + 1) * 20 < g_ftser_cap * 7 ? g_ftser_cap : g_ftser_cap * 2;   /* r266 (03-5): tumbas sin vivos no duplican la capacidad */
        uint64_t *key = calloc(cap, sizeof *key);
        uint32_t *pp = key ? malloc(cap * sizeof *pp) : NULL;
        if (!key || !pp) { free(key); free(pp); ftser_invalidate(); return; }
        uint64_t *old_key = g_ftser_key; uint32_t *old_pos = g_ftser_pos; size_t ocap = g_ftser_cap;
        g_ftser_key = key; g_ftser_pos = pp; g_ftser_cap = cap; g_ftser_tomb = 0;
        for (size_t j = 0; j < ocap; j++) if (old_key[j] && old_key[j] != UINT64_MAX) {
            size_t i = ftser_slot(old_key[j]); g_ftser_key[i] = old_key[j]; g_ftser_pos[i] = old_pos[j];
        }
        free(old_key); free(old_pos);
    }
    size_t i = ftser_slot(serial);
    if (g_ftser_key[i] == serial) {   // duplicado: el indice no puede nombrar las dos entradas
        if (g_ftser_pos[i] != pos) ftser_invalidate();
        return;
    }
    /* hueco o tumba en el camino: ftser_slot para en el primero libre
     * o en el serial; las tumbas se saltan, asi que puede quedar una
     * reutilizable antes: se busca la primera tumba del sondeo. */
    size_t first_tomb = (size_t)-1;
    { uint64_t x = serial;
      x ^= x >> 30; x *= 0xbf58476d1ce4e5b9ull; x ^= x >> 27; x *= 0x94d049bb133111ebull; x ^= x >> 31;
      for (size_t j = (size_t)x & (g_ftser_cap - 1); g_ftser_key[j]; j = (j + 1) & (g_ftser_cap - 1))
          if (g_ftser_key[j] == UINT64_MAX) { first_tomb = j; break; } }
    if (first_tomb != (size_t)-1) { i = first_tomb; g_ftser_tomb--; }
    g_ftser_key[i] = serial; g_ftser_pos[i] = (uint32_t)pos; g_ftser_n++;
}
static void ftser_del(uint64_t serial, size_t pos) {   // g_ft_mu held; solo si el indice nombra esta posicion
    if (!g_ftser_valid || !serial || !g_ftser_cap) return;
    size_t i = ftser_slot(serial);
    if (g_ftser_key[i] == serial && g_ftser_pos[i] == pos) { g_ftser_key[i] = UINT64_MAX; g_ftser_n--; g_ftser_tomb++; }
}
static size_t ft_find_serial(uint64_t serial, size_t hint) {   // g_ft_mu held; g_nft si no esta
    if (hint < g_nft && g_ft[hint].t.serial == serial) return hint;
    if (g_ftser_valid) {
        if (!g_ftser_cap) return g_nft;
        size_t i = ftser_slot(serial);
        if (g_ftser_key[i] != serial) return g_nft;
        size_t at = g_ftser_pos[i];
        return at < g_nft && g_ft[at].t.serial == serial ? at : g_nft;
    }
    for (size_t i = 0; i < g_nft; i++) if (g_ft[i].t.serial == serial) return i;
    return g_nft;
}
static uint64_t ft_lo(size_t i) { return (uint64_t)(uintptr_t)g_ft[i].mem; }
static void ft_remove(size_t i) {   // g_ft[i] leaves: the last entry takes its place
    size_t last = g_nft - 1;
    ftser_del(g_ft[i].t.serial, i);   /* r148 (03-7) */
    vksx_remove(&g_ftix, (uint32_t)i, ft_lo(i), ft_lo(i) + g_ft[i].size);
    if (i != last) { vksx_remove(&g_ftix, (uint32_t)last, ft_lo(last), ft_lo(last) + g_ft[last].size); vksx_insert(&g_ftix, (uint32_t)i, ft_lo(last), ft_lo(last) + g_ft[last].size); }
    g_ft[i] = g_ft[last]; g_nft = last;
    if (i != last && g_ftser_valid && g_ftser_cap) {   /* r148 (03-7): la movida cambia de posicion */
        size_t s = ftser_slot(g_ft[i].t.serial);
        if (g_ftser_key[s] == g_ft[i].t.serial) g_ftser_pos[s] = (uint32_t)i;
    }
}
static void ft_add(const tex_t *t) {
    // Buffer textures are views onto the pool buffer the GPU reads directly (vka_tex.c); an upload would push Age of Calamity's 1,048,576-texel R32F one through tex_desc, past the 2D size limit
    // A sparse pool's addresses are no memory the CPU writes or flushes, and no range nvn_dirty tracks, so they read as dirty at once: every texture in one, a render target too, came out CPU-written at its first
    // use in a profile with tex_dirty_upload. What the CPU wrote into the physical pages behind one is seen through the page table instead (tex_from_storage, sparse_look)
    /* r152 (03-6): vp/flags se leian del objeto pool guest en sitio:
     * otro hilo que lo finalizara y desmapeara entre TextureInitialize
     * y aqui tumbaba el host, y mutarlos decidia con datos forjados.
     * Flags registrados y sparse de la tabla de vivos. */
    unsigned pool_flags = 0; int pool_sparse = 0;
    /* r153 (03-4): ft_add comprobaba el pool vivo sin nvn_pool_use y
     * luego protegia/registraba t->mem: un Finalize concurrente
     * desmontaba (munmap del reback) entre la comprobacion y
     * nvn_dirty_protect, y el registro quedaba sobre un rango muerto.
     * El unico llamante (TextureInitialize) mantiene nvn_pool_use
     * durante toda la inicializacion; aqui se exige ademas que el
     * storage sea exactamente el registrado. */
    if (!ft_on() || !t->mem || !t->pool || !nvn_pool_live(t->pool, &pool_flags, &pool_sparse) || !nvn_tex_storage_ok(t) || pool_sparse || t->has_layout || t->d.target == NVN_TEXTURE_TARGET_BUFFER || (pool_flags & NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS) ||
        (t->d.flags & (NVN_TEXTURE_FLAGS_LINEAR | NVN_TEXTURE_FLAGS_LINEAR_RENDER_TARGET | NVN_TEXTURE_FLAGS_COMPRESSIBLE))) return;
    pthread_mutex_lock(&g_ft_mu);
    /* r145 (03-4): registrar texturas guest sin fin era die() al
     * crecer la tabla, y el realloc a medias dejaba g_cft doblado
     * con g_ftbits corto (o g_ft a NULL). Sin memoria no se registra
     * esta textura (sin seguimiento de flush) y la tabla queda sana. */
    if (g_nft == g_cft) {
        size_t cap = g_cft ? 2 * g_cft : 1024;
        flush_tex *grown = realloc(g_ft, cap * sizeof *g_ft);
        uint64_t *bits = grown ? realloc(g_ftbits, (cap + 63) / 64 * sizeof *g_ftbits) : NULL;
        if (!grown || !bits) {
            if (grown) g_ft = grown;   // capacidad real de g_ft; g_cft no crece hasta tener tambien los bits
            static _Atomic int said;
            if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed))
                LOG("[RED] flush_tex: no host memory to register more textures; this one is not tracked");
            pthread_mutex_unlock(&g_ft_mu);
            return;
        }
        g_ft = grown; g_ftbits = bits; g_cft = cap;
    }
    uint64_t stamp = nvn_dirty_now();
    nvn_dirty_protect(t->mem, t->L.size);   // CPU writes fault and stamp the pages, as nxnative's registry does (nvn_ft_written)
    g_ft[g_nft++] = (flush_tex){t->mem, t->L.size, *t, stamp, nvn_dirty_span(t->mem, t->L.size)};
    ftser_put(t->serial, g_nft - 1);   /* r148 (03-7) */
    vksx_insert(&g_ftix, (uint32_t)(g_nft - 1), ft_lo(g_nft - 1), ft_lo(g_nft - 1) + t->L.size);
    pthread_mutex_unlock(&g_ft_mu);
}
// t's entry leaves, once its serial has ended (gpb_tex_release: not when t is a copy of a texture object still in use). Found by its address: a game may give up many textures a frame
static void ft_del(const tex_t *t) {
    if (t->magic != MAGIC('T', 'E', 'X', 0) || !t->serial || !t->mem) return;   // (any mode: an entry registered before a live change of DM_VK_TEX_FOLLOW goes too)
    pthread_mutex_lock(&g_ft_mu);
    if (g_nft) {
        vksx_query(&g_ftix, (uint64_t)(uintptr_t)t->mem, (uint64_t)(uintptr_t)t->mem + t->L.size, (uint32_t)g_nft, g_ftbits);
        for (int i = vksx_prev(g_ftbits, (int)g_nft - 1); i >= 0; i = vksx_prev(g_ftbits, i - 1)) if (g_ft[i].t.serial == t->serial) { ft_remove((size_t)i); break; }
    }
    pthread_mutex_unlock(&g_ft_mu);
}
int nvn_ft_tracked(uint64_t serial) {   // registered and not resolved yet: its storage holds whatever the CPU has written (nvn_tex_mirror_b2t / nvn_tex_mirror_t2t)
    if (!ft_on() || !serial) return 0;
    pthread_mutex_lock(&g_ft_mu);
    int r = ft_find_serial(serial, (size_t)-1) < g_nft;   /* r148 (03-7) */
    pthread_mutex_unlock(&g_ft_mu);
    return r;
}
void ft_flush(const uint8_t *a, uint64_t n) {
    if (!a || !n || !ft_on()) return;
    int key = tfu_key();
    pthread_mutex_lock(&g_ft_mu);
    // the candidates from the highest position down, so the entry ft_remove moves into a position is one already looked at
    vksx_query(&g_ftix, (uint64_t)(uintptr_t)a, (uint64_t)(uintptr_t)a + n, (uint32_t)g_nft, g_ftbits);
    for (int i = vksx_prev(g_ftbits, (int)g_nft - 1); i >= 0; i = vksx_prev(g_ftbits, i - 1))
        if (g_ft[i].mem < a + n && a < g_ft[i].mem + g_ft[i].size) {
            if (key) gpb_tex_cpu_written(&g_ft[i].t); else gpb_tex_flushed(&g_ft[i].t);
            atomic_fetch_add_explicit(&g_ft_marks, 1, memory_order_relaxed);
            ft_remove((size_t)i);
        }
    pthread_mutex_unlock(&g_ft_mu);
}
void nvn_ft_stats(uint64_t *registered, uint64_t *marks) {   // textures registered now, and flushes that marked one so far
    /* r265 (02-5): gemelo de r264 (02-1): desreferenciaba sin
     * guarda, a diferencia de gpb_stats y vecinos. */
    if (registered) { pthread_mutex_lock(&g_ft_mu); *registered = g_nft; pthread_mutex_unlock(&g_ft_mu); }
    if (marks) *marks = atomic_load_explicit(&g_ft_marks, memory_order_relaxed);
}
// First-use dirty check (the Metal backend's tex_mtl_resolve / mtl_read_texels, tanda 32): a registered texture the CPU wrote since registration
// without a flush is classified through mtl_tex_cpu_rewritten, so GPU-owned storage and unresolved all-zero writes stay GPU textures while real CPU
// writes upload cleanly. The entry leaves the registry once classified, except GPU-now/zero/pending, whose stamp moves on for the next check.
enum { MTL_REWRITE_UPLOADED, MTL_REWRITE_GPU, MTL_REWRITE_GPU_NOW, MTL_REWRITE_ZERO, MTL_REWRITE_PENDING };
int mtl_tex_cpu_rewritten(const tex_t *t);
void mtl_gpu_write_wait_tex(const tex_t *t);
/* r147 (03-1): nucleo por serial con pista de indice. El poll
 * llamaba nvn_ft_written por cada registrada y cada llamada
 * escaneaba g_ft entero (dos veces si habia hit): O(n^2) por
 * submit, con ~13.000 registradas en DOOM Eternal. La pista se
 * valida por serial; si la entrada se movio (ft_remove trae la
 * ultima) se cae al escaneo de siempre. */
static int ft_written_at(uint64_t serial, size_t hint) {
    if (!serial) return 0;
    pthread_mutex_lock(&g_ft_mu);
    size_t at = ft_find_serial(serial, hint);   /* r148 (03-7) */
    int hit = at < g_nft && nvn_dirty_since_cached(&g_ft[at].span, g_ft[at].mem, g_ft[at].size, g_ft[at].stamp);
    tex_t snap = hit ? g_ft[at].t : (tex_t){0};
    pthread_mutex_unlock(&g_ft_mu);
    if (!hit) return 0;
    uint64_t st = nvn_dirty_now();
    nvn_dirty_protect(snap.mem, snap.L.size);
    int how = mtl_tex_cpu_rewritten(&snap);
    if (how == MTL_REWRITE_PENDING) {
        mtl_gpu_write_wait_tex(&snap);
        st = nvn_dirty_now();
        nvn_dirty_protect(snap.mem, snap.L.size);
        how = mtl_tex_cpu_rewritten(&snap);
    }
    pthread_mutex_lock(&g_ft_mu);
    size_t at2 = ft_find_serial(serial, hint);   /* r148 (03-7) */
    if (at2 < g_nft) {
        /* r237 (03-8): una escritura CPU durante la clasificacion
         * (tras leer los texels, antes de retirar) quedaba fuera de
         * la subida y sin registro que la viera despues. Si el rango
         * se ensucio desde st (tomado antes de proteger/clasificar),
         * la entrada se queda con stamp=st y la siguiente
         * comprobacion la reclasifica; sin escritura nueva se retira
         * como antes. Queda la ventana minima entre esta comprobacion
         * y ft_remove, que el fault no serializa con g_ft_mu. */
        if (how == MTL_REWRITE_GPU_NOW || how == MTL_REWRITE_ZERO || how == MTL_REWRITE_PENDING ||
            nvn_dirty_since_cached(&g_ft[at2].span, g_ft[at2].mem, g_ft[at2].size, st)) g_ft[at2].stamp = st;
        else ft_remove(at2);
    }
    pthread_mutex_unlock(&g_ft_mu);
    if (how == MTL_REWRITE_UPLOADED) atomic_fetch_add_explicit(&g_ft_marks, 1, memory_order_relaxed);
    return how == MTL_REWRITE_UPLOADED;
}
int nvn_ft_written(const tex_t *t) { return t ? ft_written_at(t->serial, (size_t)-1) : 0; }   /* r264 (02-1): t se desreferenciaba sin guarda, a diferencia de los vecinos */
__attribute__((weak)) int dm_codec_is_video_mem(const void *mem, uint64_t size, uint32_t *stride) { (void)mem; (void)size; (void)stride; return 0; }
static NVNboolean tex_init_inner(NVNtexture *t, const NVNtextureBuilder *b) {   /* r153 (03-10): ver wrapper */
    if (!t || !b) return 0;   /* r119 (03-2) */
    /* r129 (03-4): builder, pool, device y textura anterior por
     * snapshot host; la textura nueva se compone en host y se
     * entrega acotada al final (antes memset/campos guest en sitio). */
    tex_builder_t bh; if (!tb_load_ro(b, &bh)) return 0;
    const tex_builder_t *s = &bh; tex_t host_o = {0}; tex_t *o = &host_o;
    pool_t pool_h = {0}; int have_pool = s->pool && !plat_mem_read((uint64_t)(uintptr_t)s->pool, &pool_h, sizeof pool_h);
    if (s->pool && (!have_pool || pool_h.magic != MAGIC('P','O','O','L'))) { LOG8("[RED] TextureInitialize: storage pool without its magic (finalized or never initialized): not initialized"); return 0; }
    /* r151 (03-4): mem/size/flags de la foto guest y sin exigir pool
     * vivo: una textura nacia sobre un rango forjado/rancio y la
     * copia packaged escribia ahi. Campos registrados de pool vivo. */
    if (s->pool && !nvn_pool_registered(s->pool, &pool_h.mem, &pool_h.size, &pool_h.flags)) { LOG8("[RED] TextureInitialize: storage pool is not a live pool: not initialized"); return 0; }
    // Re-initializing a texture object that is still live (without a Finalize first): release the host texture of the old serial first. SMBW re-initializes its transient render targets on the same object every frame and never Finalizes them;
    //   previously every init created a new private MTLTexture and the old one stayed in the serial table forever, so GPU memory grew about 13 MB per frame (killed by the memory watchdog at 24 GB)
    // Its entry in the list of registered textures (ft_add) goes with it: DRAGON BALL: Sparking! ZERO's list grew from 2,900 to 81,500 dead entries in a session, and every flush
    //   walked the ones over its range (#2585)
    /* r152 (03-8): la textura vieja se liberaba aqui, antes de
     * validar ajuste al pool, relayout y packaged data: si algo
     * fallaba despues, Initialize devolvia 0 pero el objeto guest
     * seguia con la vieja (serial/magic) ya liberada en host, y un
     * Finalize posterior podia liberarla otra vez. Se captura y se
     * libera tras publicar la nueva. */
    tex_t old = {0}; int have_old = tex_load(t, &old) && old.serial;
    if (have_old) { static _Atomic uint64_t n; if (!atomic_fetch_add(&n, 1)) LOG("[nvn] TextureInitialize on a texture object that is still live (no Finalize): releasing the old host texture (first case ser=%llu)", (unsigned long long)old.serial); }
    o->magic = MAGIC('T', 'E', 'X', 0);
    if (s->gl_name) {
        /* La imagen es la textura GL, compartida sin copia (mtl_tex_init_gl
         * rellena o->d desde la MTLTexture y registra el serial). Sin
         * almacenamiento guest: mem/pool quedan a cero, como en nxnative. */
        o->serial = nvn_new_serial();
        if (!gpb_tex_init_gl(o, s->gl_name)) return 0;
        nvn_tex_layout(&o->d, &o->L);
        if (plat_mem_write((uint64_t)(uintptr_t)t, o, sizeof *o)) { gpb_tex_release(o); LOG8("[RED] TextureInitialize: the texture object is not writable: not initialized"); return 0; } /* r187 (03-8) */   /* r129 (03-4) */
        if (have_old && old.serial != o->serial) { if (gpb_tex_release(&old)) { nvn_gl_tex_release(old.serial); ft_del(&old); } }   /* r152 (03-8); r224 (03-3): el GL solo si era suya, una copia no suelta el binding del dueno */
        OLOG("Texture %p GL %u %ux%u lv%u fmt=%#x", (void *)t, s->gl_name, o->d.width, o->d.height, o->d.levels, o->d.format);
        return 1;
    }
    /* r220 (03-6): los setters acotan target a los seis nombrados,
     * samples a {0,1,2,4,8} y levels a 32, pero el builder mutado
     * a mano los saltaba y la textura nacia con ellos crudos para
     * el backend/getters (el layout si acota levels/samples al
     * calcular, el campo guardado no). Mismo dominio al consumir;
     * la via GL no pasa por aqui (su desc la rellena el backend). */
    if ((s->d.target != NVN_TEXTURE_TARGET_2D && s->d.target != NVN_TEXTURE_TARGET_2D_ARRAY && s->d.target != NVN_TEXTURE_TARGET_3D &&
         s->d.target != NVN_TEXTURE_TARGET_BUFFER && s->d.target != NVN_TEXTURE_TARGET_CUBEMAP && s->d.target != NVN_TEXTURE_TARGET_CUBEMAP_ARRAY) ||
        (s->d.samples != 0 && s->d.samples != 1 && s->d.samples != 2 && s->d.samples != 4 && s->d.samples != 8) ||
        s->d.levels > 32) { LOG8("[RED] TextureInitialize: builder target %d samples %d levels %u out of domain: not initialized", s->d.target, s->d.samples, s->d.levels); return 0; }
    o->d = s->d; o->pool = s->pool; o->off = s->off;
    /* r168 (03-3): vpool_taken aqui marcaba el pool aunque el
     * ajuste, el packaged data o la entrega fallaran despues y
     * Initialize devolviera 0. Se marca tras publicar la textura. */
    // NVN2 device flag bit 16 selects X1 GOB order; the Apple deswizzle reads it per texture from the high half of pkg_block_h (gob_order, tanda 32)
    /* r125 (03-5): un device finalizado/ajeno en el builder daba sus
     * flags rancios (o memoria ajena); sin magic DEV vale como sin
     * device, como ya hacia el NULL. */
    if (dm_sdk_ounce()) { dev_t_ dh; int have_dev = s->dev && !plat_mem_read((uint64_t)(uintptr_t)s->dev, &dh, sizeof dh) && dh.magic == MAGIC('D','E','V',0); o->d.pkg_block_h = (o->d.pkg_block_h & 0xffff) | ((!have_dev || !(dh.flags & 0x10000)) << 16); }   /* r129 (03-4): device guest en sitio */
    o->has_layout = s->has_layout; memcpy(o->layout, s->layout, 8); o->set_swz = s->set_swz; o->stencil = s->stencil; o->swz = s->swz;
    nvn_tex_layout(&o->d, &o->L);
    /* r115 (03-1): off y L.size no se comprobaban contra el pool y el
     * memcpy del packaged data (abajo) escribia fuera del pool con un
     * offset negativo o un pool mas corto que la textura. Si no cabe,
     * Initialize falla (el NVNboolean ya lo preve) sin publicar mem ni
     * copiar nada. */
    if (s->pool && pool_h.mem &&
        (s->off < 0 || (uint64_t)s->off > pool_h.size || o->L.size > pool_h.size - (uint64_t)s->off)) {
        LOG8("[RED] TextureInitialize: texture of %#llx bytes at pool offset %#llx does not fit its pool of %#llx bytes: not initialized",
            (unsigned long long)o->L.size, (unsigned long long)s->off, (unsigned long long)pool_h.size);
        return 0;
    }
    o->mem = s->pool && pool_h.mem ? pool_h.mem + s->off : NULL;
    uint32_t vstride = 0;
    if (o->mem && !(o->d.flags & (NVN_TEXTURE_FLAGS_LINEAR | NVN_TEXTURE_FLAGS_LINEAR_RENDER_TARGET)) &&
        dm_codec_is_video_mem(o->mem, o->L.size, &vstride)) {
        o->d.flags |= NVN_TEXTURE_FLAGS_LINEAR;
        if (!o->d.stride) o->d.stride = vstride ? vstride : 7680;
        nvn_tex_layout(&o->d, &o->L);
        /* r115 (03-1): el relayout lineal puede agrandar L.size */
        if (o->mem && o->L.size > pool_h.size - (uint64_t)s->off) {
            LOG8("[RED] TextureInitialize: linear texture of %#llx bytes at pool offset %#llx does not fit its pool of %#llx bytes: not initialized",
                (unsigned long long)o->L.size, (unsigned long long)s->off, (unsigned long long)pool_h.size);
            return 0;
        }
    }
    /* r125 (03-4): el packaged data es guest y se copiaba en sitio
     * entero: una fuente corta o al borde de pagina tumbaba el host.
     * Copia acotada por trozos antes de publicar serial/textura; si
     * no se puede leer entero, Initialize falla sin estado parcial. */
    if (s->pkg_data && o->mem) {
        /* r179 (03-6): pkg_data + off envolvia con pkg_data cerca de
         * UINT64_MAX y la copia leia memoria baja ajena dentro de la
         * textura. El rango entero tiene que caber sin envolver. */
        if ((uint64_t)(uintptr_t)s->pkg_data > UINT64_MAX - o->L.size) { LOG8("[RED] TextureInitialize: packaged texture data at %p wraps the address space: not initialized", s->pkg_data); return 0; }
        dm_guest_write_prepare(o->mem, (size_t)o->L.size);
        for (uint64_t off = 0; off < o->L.size;) {
            size_t want = o->L.size - off < 65536 ? (size_t)(o->L.size - off) : 65536;
            if (plat_mem_read((uint64_t)(uintptr_t)s->pkg_data + off, o->mem + off, want)) {
                LOG8("[RED] TextureInitialize: packaged texture data at %p is not readable whole (%#llx bytes): not initialized",
                    s->pkg_data, (unsigned long long)o->L.size);
                return 0;
            }
            off += want;
        }
    }
    o->serial = nvn_new_serial(); gpb_tex_init(o);
    if (o->mem) pc_use(o->pool, 't', o->off, o->L.size);
    if (o->mem && shp_use(SHK_TEX, (uint64_t)(uintptr_t)o->mem, o->L.size, NULL, NULL) == 2 && !atomic_load_explicit(&g_shp_place, memory_order_relaxed))   /* r154 (03-9) */ gpb_pool_place(o->mem, o->L.size, nvn_fmt_why(o->d.format, "a texture in a shader-code pool", "a texture in a shader-code pool, block-compressed"));   // (Shader-code pools: a texture is a data use) placed, never joined (vka_mem.c gpb_pool_place)
    if (o->mem && o->d.flags & (NVN_TEXTURE_FLAGS_LINEAR | NVN_TEXTURE_FLAGS_LINEAR_RENDER_TARGET)) gpb_pool_need(o->mem, o->L.size, "a linear texture");   // its GPU content is copied back into the storage (vka_tex_writeback)
    /* r136 (03-3): "0junk" apagaba (e[0]=='0') y "false"/basura
     * encendian en silencio. Bool exacto; basura = rojo y defecto. */
    static _Atomic int tbuf_place = -1; if (atomic_load(&tbuf_place) < 0) { const char *e = getenv("DM_VK_TBUF"); int v = nvn_env_vacio(e) || nvn_env_es(e, "1") ? 1 : nvn_env_es(e, "0") ? 0 : -1;   /* r142 (03-10) */ if (v < 0) { LOG("[RED] DM_VK_TBUF: want 0 or 1; keeping the default (on)"); v = 1; } atomic_store(&tbuf_place, v); }   /* r119 (03-2) */
    if (o->mem && o->d.target == NVN_TEXTURE_TARGET_BUFFER && atomic_load(&tbuf_place)) {   // the GPU reads and writes a buffer texture's storage itself (vka_tbuf.c: a texel buffer view over it, or rows copied from it)
        int bw, bh, bpb = nvn_fmt_bpb(o->d.format, &bw, &bh); uint64_t n = bpb > 0 ? (uint64_t)o->d.width * (uint64_t)bpb : 0;
        gpb_pool_need(o->mem, n > o->L.size ? n : o->L.size, "a buffer texture");
    }
    {   // DM_NVN_TEXINFO=WxH also logs every texture of that size as it is initialized (render targets included): which ones share storage, and how their descriptions differ
        static _Atomic int ti = -1; static _Atomic uint32_t tw, th;   /* r119 (03-2): idem */
        if (atomic_load(&ti) < 0) { const char *e = getenv("DM_NVN_TEXINFO"); uint32_t w = 0, h = 0;   /* r121 (03-9): %u enorme UB, -1 envolvia, basura tras H y 0x0 encendian */
            const char *p = e; int on = e && *e;
            /* r197 (03-9): sin recorte de env.txt (« 1920x1080\r\n» apagaba en silencio, como el resto de lectores) y una ristra enorme de ceros a la izquierda se escaneaba entera sin pasar la cota de 1e6 */
            if (on && strnlen(e, 65) > 64) on = 0;
            if (on) { while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++; if (*p < '0' || *p > '9') on = 0; while (on && *p >= '0' && *p <= '9') { w = w * 10 + (uint32_t)(*p++ - '0'); if (w > 1000000) on = 0; } }
            if (on && *p++ != 'x') on = 0;
            if (on) { if (*p < '0' || *p > '9') on = 0; while (on && *p >= '0' && *p <= '9') { h = h * 10 + (uint32_t)(*p++ - '0'); if (h > 1000000) on = 0; } }
            if (on) { while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++; if (*p || !w || !h) on = 0; }
            atomic_store(&tw, w); atomic_store(&th, h); atomic_store(&ti, on); }
        if (atomic_load(&ti) > 0 && o->d.width == atomic_load(&tw) && o->d.height == atomic_load(&th)) { static _Atomic uint64_t n; if (atomic_fetch_add(&n, 1) < 200) LOG("[nvn] TEXINFO init ser=%llu mem=%p pool=%p(mem %p size %#llx flags %#x) off=%#llx target=%d format=%#x flags=%#x samples=%d %ux%ux%u levels=%u stride=%u size=%#llx",
            (unsigned long long)o->serial, (void *)o->mem, (void *)o->pool, o->pool ? (void *)pool_h.mem : NULL, o->pool ? (unsigned long long)pool_h.size : 0ull, o->pool ? pool_h.flags : 0,   /* r129 (03-4) */
            (unsigned long long)o->off, o->d.target, o->d.format, o->d.flags, o->d.samples, o->d.width, o->d.height, o->d.depth, o->d.levels, o->d.stride, (unsigned long long)o->L.size); }
    }
    // See SetPackagedTextureData. Linear textures are not re-uploaded as packaged: they are created on the pool buffer (tex_linear), whatever the pool's CPU access, and read what was copied in
    if (s->pkg_data && o->mem && !(o->d.flags & (NVN_TEXTURE_FLAGS_LINEAR | NVN_TEXTURE_FLAGS_LINEAR_RENDER_TARGET)))
        gpb_tex_cpu_written(o);   /* r125 (03-4): la copia ya se hizo acotada, antes del serial */
    if (plat_mem_write((uint64_t)(uintptr_t)t, o, sizeof *o)) { gpb_tex_release(o); LOG8("[RED] TextureInitialize: the texture object is not writable: not initialized"); return 0; } /* r187 (03-8) */   /* r129 (03-4): entrega acotada; sin ella no hay textura viva */
    if (s->pool) vpool_taken(s->pool);   /* r168 (03-3): publicada; ver arriba */
    if (have_old && old.serial != o->serial) { if (gpb_tex_release(&old)) { nvn_gl_tex_release(old.serial); ft_del(&old); } }   /* r152 (03-8): publicada la nueva, la vieja sale; r224 (03-3): GL solo si era suya */
    OLOG("Texture %p %ux%ux%u lv%u fmt=%#x tgt=%d flags=%#x size=%#llx", (void *)t, o->d.width, o->d.height, o->d.depth,
         o->d.levels, o->d.format, o->d.target, o->d.flags, o->L.size);
    ft_add(o);
    return 1;
}
/* r153 (03-10): Initialize comprobaba el pool vivo y despues copiaba
 * packaged data, anunciaba y registraba ft sobre pool_h.mem sin
 * nvn_pool_use: un Finalize concurrente desmontaba el pool (munmap
 * del reback, dirty/gpb fuera) a mitad de la inicializacion y la
 * copia escribia en un rango muerto/ajeno. Todo bajo el read lock,
 * como Read/WriteTexels desde r152. Parcial: el backend
 * (gpb_tex_init/release) corre bajo ese lock; si llamara a
 * MemoryPoolFinalize en el mismo hilo habria deadlock (no
 * demostrado; backend Metal fuera de este arbol). Un guest que
 * desmapea sin Finalize sigue siendo TOCTOU. */
NVN(nvnTextureInitialize, NVNboolean, NVNtexture *t, const NVNtextureBuilder *b) {
    nvn_pool_use(1); NVNboolean r = tex_init_inner(t, b); nvn_pool_use(0); return r;
}
NVN(nvnTextureFinalize, void, NVNtexture *t) { tex_t o; if (!tex_load(t, &o)) { LOG8("[RED] TextureFinalize on a texture that is not live: nothing finalized"); return; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */
    /* r218 (03-3): como ProgramFinalize, el magic se limpiaba tras
     * soltar GL/gpb/ft: si la escritura fallaba la textura quedaba
     * viva en guest con su recurso host ya liberado y un segundo
     * Finalize repetia la liberacion. Reclamar primero. */
    uint32_t zero = 0; if (plat_mem_write((uint64_t)(uintptr_t)t, &zero, sizeof zero)) { LOG8("[RED] nvnTextureFinalize: the magic clear is not writable: the texture stays live"); return; }   /* r161 (03-7) */
    if (gpb_tex_release(&o)) { nvn_gl_tex_release(o.serial); ft_del(&o); } }   /* r224 (03-3): una copia finalizada no suelta el GL del dueno vivo */
NVN(nvnTextureGetFlags, NVNtextureFlags, const NVNtexture *t) { tex_t o; if (!tex_load(t, &o)) { LOG8("[RED] TextureGetFlags on a texture that is not live: answering the empty value anyway"); return 0; } return (NVNtextureFlags)o.d.flags; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */
NVN(nvnTextureGetWidth, int, const NVNtexture *t) { tex_t o; if (!tex_load(t, &o)) { LOG8("[RED] TextureGetWidth on a texture that is not live: answering the empty value anyway"); return 0; } return tex_dim_out(o.d.width); } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */
NVN(nvnTextureGetHeight, int, const NVNtexture *t) { tex_t o; if (!tex_load(t, &o)) { LOG8("[RED] TextureGetHeight on a texture that is not live: answering the empty value anyway"); return 0; } return tex_dim_out(o.d.height); } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */
NVN(nvnTextureGetDepth, int, const NVNtexture *t) { tex_t o; if (!tex_load(t, &o)) { LOG8("[RED] TextureGetDepth on a texture that is not live: answering the empty value anyway"); return 0; } return tex_dim_out(o.d.depth); } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */
NVN(nvnTextureGetStorageSize, int, const NVNtexture *t) { tex_t o; if (!tex_load(t, &o)) { LOG8("[RED] TextureGetStorageSize on a texture that is not live: answering 0 anyway"); return 0; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */ uint64_t n = o.L.size; return n > 0x7fffffffu ? 0x7fffffff : (int)n; }   /* r129 (03-4) */
NVN(nvnTextureGetStride, ptrdiff_t, const NVNtexture *t) { tex_t o; if (!tex_load(t, &o)) { LOG8("[RED] TextureGetStride on a texture that is not live: answering the empty value anyway"); return 0; } return (ptrdiff_t)o.d.stride; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */
// The queries below are used by Engage (Unity) at startup: it calls MemoryPoolMap on "the pool the texture / buffer lives in", and with a stub returning 0 it dereferenced a null pool and crashed
NVN(nvnTextureGetLevels, int, const NVNtexture *t) { tex_t o; if (!tex_load(t, &o)) { LOG8("[RED] TextureGetLevels on a texture that is not live: answering the empty value anyway"); return 0; } return tex_dim_out(o.d.levels); } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */
NVN(nvnTextureGetSparseTileLayout, void, const NVNtexture *t, NVNtextureSparseTileLayout *o) { tex_t h; if (tex_load(t, &h)) sparse_layout(&h.d, o); else LOG8("[RED] TextureGetSparseTileLayout on a texture that is not live: the out layout is left untouched"); } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */
NVN(nvnTextureGetSamples, int, const NVNtexture *t) { tex_t o; if (!tex_load(t, &o)) { LOG8("[RED] TextureGetSamples on a texture that is not live: answering the empty value anyway"); return 0; } return o.d.samples; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */
NVN(nvnTextureGetMemoryPool, NVNmemoryPool *, const NVNtexture *t) { tex_t o; if (!tex_load(t, &o)) { LOG8("[RED] TextureGetMemoryPool on a texture that is not live: answering the empty value anyway"); return NULL; } return (NVNmemoryPool *)o.pool; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */
NVN(nvnTextureGetMemoryOffset, ptrdiff_t, const NVNtexture *t) { tex_t o; if (!tex_load(t, &o)) { LOG8("[RED] TextureGetMemoryOffset on a texture that is not live: answering the empty value anyway"); return 0; } return (ptrdiff_t)o.off; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */
// The GPU address of the texture's storage (DRAGON QUEST XI S, Unreal Engine 4.18, asks for it at start): pool address + offset, the same address space as nvnMemoryPoolGetBufferAddress
NVN(nvnTextureGetTextureAddress, NVNtextureAddress, const NVNtexture *t) { tex_t o; if (!tex_load(t, &o)) { LOG8("[RED] TextureGetTextureAddress on a texture that is not live: answering 0 anyway"); return 0; } pool_t ph; if (!o.pool || plat_mem_read((uint64_t)(uintptr_t)o.pool, &ph, sizeof ph) || ph.magic != MAGIC('P','O','O','L') || !nvn_pool_registered(o.pool, &ph.mem, &ph.size, &ph.flags) || !ph.mem || o.off < 0 || (uint64_t)o.off > ph.size) { LOG8("[RED] TextureGetTextureAddress: the texture storage pool is not live: answering 0 anyway"); return 0; } /* r187 (03-8) */   /* r129 (03-4); r150 (03-2): pool vivo y campos registrados, anuncio acotado al pool */ vpool_taken(o.pool); { uint64_t need = o.L.size < ph.size - (uint64_t)o.off ? o.L.size : ph.size - (uint64_t)o.off; gpb_pool_need(ph.mem + o.off, need, nvn_fmt_why(o.d.format, "a texture's address", "a texture's address, block-compressed")); } return (NVNtextureAddress)(ph.mem + o.off); }
// The size of a texture's ZCull save area (SaveZCullData / RestoreZCullData). The host does no ZCull and never touches the area, but games allocate it from their own pools, and NVN
// does not report 0. Cuphead (Unity 2017.4) allocates one per depth target (main+0x1948060) from its pool allocator, which gives a zero-size request the offset of a live block; its
// map of allocations then loses that block (the zero-size one's size overwrites it, and freeing the zero-size one deletes it), and the block's own free later pushes a garbage-sized
// range onto the free list (main+0x1945b10). Buffers allocated after that overlap live ones: copies read staging bytes other copies had overwritten, and sprites broke into slivers,
// went missing, or flickered every fourth frame (the upload ring's period). The hardware's formula is not known; this one grows with the texture: 8 bytes per 32x32 tile and layer,
// at least 256
static size_t zcull_size(const nvn_texdesc *d) {
    /* r115 (03-4): width + 31 envolvia en 32 bits con anchos enormes, y
     * depth vale 1 en un cubemap mientras el layout usa 6 caras: el
     * area se anunciaba seis veces menor. 64 bits saturando y las
     * capas reales del target (las de shape en nvn_tex.c). */
    uint64_t layers;
    switch (d->target) {
        case 3: layers = d->height; break;              // 1D_ARRAY: las capas van en height
        case 2: case 4: case 6: case 9: layers = d->depth; break;   // 3D / 2D_ARRAY / MS_ARRAY / CUBEMAP_ARRAY
        case 8: layers = 6; break;                      // CUBEMAP
        default: layers = 1; break;
    }
    if (!layers) layers = 1;
    uint64_t tiles = ((uint64_t)d->width + 31) / 32;
    uint64_t ht = ((uint64_t)d->height + 31) / 32;
    if (tiles && ht > UINT64_MAX / tiles) tiles = UINT64_MAX; else tiles *= ht;
    if (tiles && layers > UINT64_MAX / tiles) tiles = UINT64_MAX; else tiles *= layers;
    if (!tiles) return 0x100;
    if (tiles > (UINT64_MAX - 0xff) / 8) return (size_t)UINT64_MAX & ~(size_t)0xff;
    return (size_t)((tiles * 8 + 0xff) & ~0xffull);
}
NVN(nvnTextureGetZCullStorageSize, size_t, const NVNtexture *t) { tex_t o; if (!tex_load(t, &o)) { LOG8("[RED] TextureGetZCullStorageSize on a texture that is not live: answering the empty value anyway"); return 0; } return zcull_size(&o.d); } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */
static unsigned tex_swz(const tex_t *t) { return t->set_swz ? t->swz : 2u | 3u << 3 | 4u << 6 | 5u << 9; }   // the channel mapping: identity R G B A when TextureBuilderSetSwizzle was not called
// The mapping counts: BotW and Odyssey rebuild layout captures on the same storage with a new mapping, and replace the registered descriptor only if the two compare different (BotW main+0xec33f0)
NVN(nvnTextureCompare, NVNboolean, const NVNtexture *a, const NVNtexture *b) {
    tex_t x, y; if (!tex_load(a, &x) || !tex_load(b, &y)) { LOG8("[RED] TextureCompare with a texture that is not live: answering not-equal anyway"); return 0; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */
    return !memcmp(&x.d, &y.d, sizeof x.d) && x.mem == y.mem && tex_swz(&x) == tex_swz(&y);
}
// No prototype in the header; call sites such as main 0x174899c compare the return value with 1 and set some status bit 0x100 if not equal. Meaning unverified; return 1 for now
NVN_NOPROTO(nvnTextureGetRawStorageClass, int, const NVNtexture *t) { tex_t o; if (!tex_load(t, &o)) LOG8("[RED] TextureGetRawStorageClass on a texture that is not live: answering 1 anyway"); return 1; }   /* r183 (03-8): clase plausible con objeto nulo/muerto, sin decirlo; vecinos validan con tex_load */
// The class a texture from this builder would report, so the two agree: EA SPORTS FC 27's Frostbite renderer asks the builder (the class names the page kind a virtual pool maps,
// NVNmappingRequest.storageClass, which the host's virtual pools do not distinguish)
NVN_NOPROTO(nvnTextureBuilderGetRawStorageClass, int, const NVNtextureBuilder *b) { tex_builder_t o; if (!tb_load_ro(b, &o)) LOG8("[RED] TextureBuilderGetRawStorageClass on a builder that is not readable: answering 1 anyway"); return 1; }   /* r183 (03-8) */
#define VW(v) ((view_t *)(v))
NVN(nvnTextureViewSetDefaults, void, NVNtextureView *v) { view_t h = {0}; view_store(v, &h); }   /* r129 (03-3) */
NVN(nvnTextureViewSetLevels, void, NVNtextureView *v, int base, int n) { view_t h; if (!view_load(v, &h)) return; h.set_levels = 1; h.base_level = base < 0 || base > 31 ? 255 : (uint8_t)base; h.nlevels = n < 0 || n > 32 ? 255 : (uint8_t)n; view_store(v, &h); }   /* r129 (03-4) */
NVN(nvnTextureViewSetLayers, void, NVNtextureView *v, int min, int n) { view_t h; if (!view_load(v, &h)) return; h.set_layers = 1; h.min_layer = min < 0 || min > 65535 ? 65535 : (uint16_t)min; h.nlayers = n < 0 || n > 65535 ? 65535 : (uint16_t)n; view_store(v, &h); }   /* r129 (03-4) */
NVN(nvnTextureViewSetFormat, void, NVNtextureView *v, NVNformat f) { view_t h; if ((int)f && !nvn_fmt_bpb((int)f, NULL, NULL)) LOG8("[RED] TextureView format %#x is not a known format: kept as given", (unsigned)f);   /* r206 (03-3): el builder (r188) y native image lo dicen, la view lo guardaba mudo */ if ((int)f < 0 || (int)f > 65535) { LOG8("[RED] TextureView format %d does not fit: dropped", (int)f); return; } if (!view_load(v, &h)) return; h.set_format = 1; h.format = (uint16_t)f; view_store(v, &h); }   /* r129 (03-4); r168 (03-5): el cast a uint16_t aliasaba otro formato, como los centinelas de levels/layers/target de al lado */
NVN(nvnTextureViewSetTarget, void, NVNtextureView *v, NVNtextureTarget t) { if ((int)t < 0 || (int)t > 10) { LOG8("[RED] TextureView target %d: dropped", (int)t); return; }   /* r179 (03-2): la gemela del builder (r176 03-4) descarta fuera de dominio; la view guardaba hasta 255 y el getter/backend lo leian como target real (los targets del layout son 0..10) */ view_t h; if (!view_load(v, &h)) return; h.set_target = 1; h.target = (uint8_t)t; view_store(v, &h); }   /* r129 (03-4) */
NVN(nvnTextureViewGetLayers, NVNboolean, const NVNtextureView *v, int *min, int *n) {
    view_t o; if (!view_load_ro(v, &o)) return 0; int a = o.min_layer, b2 = o.nlayers; int ok = guest_out(min, &a, sizeof a); ok = guest_out(n, &b2, sizeof b2) && ok; return ok && o.set_layers;   /* r129 (03-4) */
}
NVN(nvnTextureGetViewOffset, ptrdiff_t, const NVNtexture *t, const NVNtextureView *v) {
    tex_t oh; view_t wh; const tex_t *o = &oh; const view_t *w = &wh;   /* r129 (03-4) */
    /* r29: a null texture dereferenced, and a negative base level /
     * layer cast to a huge unsigned offset the guest then used as a
     * pool offset. */
    if (!tex_load(t, &oh) || !view_load_ro(v, &wh)) { LOG8("[RED] TextureGetViewOffset refused (texture/view not readable): answering 0 anyway"); return 0; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */
    if ((w->set_levels && w->base_level >= 32) || (w->set_layers && w->min_layer == 65535)) return 0;
    uint64_t off = w->set_levels ? nvn_tex_level_offset(&o->d, (unsigned)w->base_level) : 0;
    /* r179 (03-4): min_layer * layer_size envolvia uint64 (layer_size
     * saturado de una textura imposible) y el offset envuelto pasaba
     * la guarda de PTRDIFF_MAX como un offset pequeno valido. */
    if (off > (uint64_t)PTRDIFF_MAX) return 0;
    if (w->set_layers) { if (o->L.layer_size && (uint64_t)w->min_layer > ((uint64_t)PTRDIFF_MAX - off) / o->L.layer_size) return 0; off += (uint64_t)w->min_layer * o->L.layer_size; }
    return off > (uint64_t)PTRDIFF_MAX ? 0 : (ptrdiff_t)off;
}
/* r125 (03-6): region y view son guest y se desreferenciaban en
 * sitio, y la textura no se comprobaba (una finalizada seguia
 * leyendose/escribiendose con sus campos rancios). Snapshot acotado
 * en los wrappers guest; los llamantes internos host (movie) siguen
 * entrando por read_texels/write_texels con su region host. */
static int tex_snap(const NVNtexture *t, const NVNtextureView *v, const NVNcopyRegion *r,
                    tex_t *tout, view_t *vout, NVNcopyRegion *rout, const view_t **vp) {   /* r129 (03-4): la textura tambien por snapshot */
    if (!tex_load(t, tout) || !r || plat_mem_read((uint64_t)(uintptr_t)r, rout, sizeof *rout)) return 0;
    *vp = NULL;
    if (v) {
        if (!view_load_ro(v, vout)) return 0;   /* r166 (03-3): foto coherente frente a un setter */
        *vp = vout;
    }
    return 1;
}
/* r152 (03-7): Read/WriteTexels usaban t->mem/L.size de la foto
 * guest sin exigir pool vivo ni correspondencia con el registro:
 * una textura forjada/mutada (magic TEX) dirigia lecturas y
 * escrituras del host a un rango arbitrario acotado solo por campos
 * guest, y una finalizada seguia operando sobre storage rancio.
 * El storage tiene que ser exactamente el registrado del pool vivo
 * (mem+off, L.size dentro); sin pool solo vale la textura GL
 * (mem NULL, backend por serial). El llamante mantiene
 * nvn_pool_use durante la operacion. */
int nvn_tex_storage_ok(const tex_t *t) {   /* r153: compartido con dpool/present/ft/mirror */
    if (!t->pool) return !t->mem;
    uint8_t *mem = NULL; uint64_t size = 0;
    if (!nvn_pool_registered(t->pool, &mem, &size, NULL)) return 0;
    return mem && t->off >= 0 && (uint64_t)t->off <= size && t->L.size <= size - (uint64_t)t->off && t->mem == mem + t->off;
}
// CPU texture read (NVN ReadTexels): for packaged textures the pool memory is the ground truth (de-layout and read directly); GPU-written textures are read back from the Vulkan image (vka_tex_sync.c gpb_read_texels)
static void read_texels_inner(const tex_t *o, const view_t *v, const NVNcopyRegion *r, uint8_t *dst, ptrdiff_t row, ptrdiff_t img, int guest_dst) {   /* r131 (03-5) */
    if (!o || !r || !dst) { ONCE_LOG("[RED] ReadTexels: null texture, region or destination, not read"); return; }
    int bw, bh, bpb = nvn_fmt_bpb(o->d.format, &bw, &bh);
    /* r26: the mirror of r25's WriteTexelsStrided fix, missing here:
     * negative strides reached gpb_read_texels as huge size_t and the
     * readback wrote far past the guest destination; a row shorter
     * than the region row overwrote the next row's bytes, and a
     * negative region size became a huge wb/hb before any check in
     * the Metal readback. */
    if (!bpb || bw <= 0 || bh <= 0 || r->width < 0 || r->height < 0 || r->depth < 0 ||
        r->xoffset < 0 || r->yoffset < 0 || r->zoffset < 0 || row < 0 || img < 0) {
        ONCE_LOG("[RED] ReadTexels: invalid region %d,%d,%d %dx%dx%d or strides row %td img %td (format %#x), not read",
                 r->xoffset, r->yoffset, r->zoffset, r->width, r->height, r->depth, row, img, o->d.format);
        return;
    }
    if (!r->width || !r->height) return;
    unsigned level = v && v->set_levels ? (unsigned)v->base_level : 0, layer0 = v && v->set_layers ? (unsigned)v->min_layer : 0;
    unsigned levels = o->d.levels ? o->d.levels : 1;
    int is3d = o->d.target == NVN_TEXTURE_TARGET_3D;
    uint64_t nz = r->depth ? (uint64_t)r->depth : 1;
    /* r27: r26 validated signs and stride lengths, but not that the
     * region lies in the level/layers it names, and (width + bw - 1)
     * overflowed int before the cast. A region past the level reached
     * the Metal blit/deswizzle with an out-of-range origin/slice, and
     * huge guest strides wrapped the destination extent. Mirror
     * WriteTexels' level bounds, in 64 bits, and bound the whole
     * destination extent before delegating. */
    if (level >= levels || level >= 32) {
        ONCE_LOG("[RED] ReadTexels: level %u of %u, not read", level, levels);
        return;
    }
    uint32_t lw = o->d.width >> level ? o->d.width >> level : 1;
    uint32_t lh = o->d.height >> level ? o->d.height >> level : 1;
    uint32_t lz = is3d ? (o->d.depth >> level ? o->d.depth >> level : 1) : 1;
    uint64_t wb = ((uint64_t)r->width + (uint64_t)bw - 1) / (uint64_t)bw * (uint64_t)bpb;
    uint64_t hb = ((uint64_t)r->height + (uint64_t)bh - 1) / (uint64_t)bh;
    uint64_t layers = o->L.layers ? o->L.layers : 1;
    if ((uint64_t)r->xoffset / (uint64_t)bw + ((uint64_t)r->width + (uint64_t)bw - 1) / (uint64_t)bw >
            ((uint64_t)lw + (uint64_t)bw - 1) / (uint64_t)bw ||
        (uint64_t)r->yoffset / (uint64_t)bh + hb >
            ((uint64_t)lh + (uint64_t)bh - 1) / (uint64_t)bh ||
        (is3d && (uint64_t)r->zoffset + nz > lz) ||
        (!is3d && (uint64_t)layer0 + (uint64_t)r->zoffset + nz > layers)) {
        ONCE_LOG("[RED] ReadTexels: region %d,%d,%d %dx%dx%d is outside level %u (%ux%ux%u, %llu layers, format %#x), not read",
                 r->xoffset, r->yoffset, r->zoffset, r->width, r->height, r->depth,
                 level, lw, lh, lz, (unsigned long long)layers, o->d.format);
        return;
    }
    uint64_t row64 = row ? (uint64_t)row : wb;
    if (row64 < wb || row64 > (uint64_t)PTRDIFF_MAX ||
        (hb > 1 && row64 > (uint64_t)PTRDIFF_MAX / (hb - 1))) {
        ONCE_LOG("[RED] ReadTexels: destination row stride %td is shorter than the region (%llu bytes a row) or overflows, not read",
                 row, (unsigned long long)wb);
        return;
    }
    uint64_t img64 = img ? (uint64_t)img : row64 * hb;
    if (img64 > (uint64_t)PTRDIFF_MAX || (nz > 1 && img64 < row64 * hb) ||
        (nz > 1 && img64 > (uint64_t)PTRDIFF_MAX / (nz - 1))) {
        ONCE_LOG("[RED] ReadTexels: destination image stride %td is shorter than the region or overflows, not read", img);
        return;
    }
    /* r131 (03-5): dst guest se escribia en sitio por el backend: un
     * destino corto/solo-lectura/al borde de pagina tumbaba el host.
     * Se lee a buffer host con los mismos strides y se entregan solo
     * los wb bytes de cada fila acotados (el padding no se pisa). */
    if (!guest_dst) { gpb_read_texels(o, level, layer0, r, dst, (size_t)row64, (size_t)img64); return; }
    /* r189 (03-5): el staging incluia el padding de los strides
     * guest: una region pequena con row/img enormes reservaba y
     * tocaba hasta 2 GiB de host (jetsam) por unos pocos texels.
     * Staging compacto (wb por fila, sin padding) y reparto por
     * filas al destino con sus strides; los bytes entregados y el
     * padding guest intacto no cambian. */
    __uint128_t ext = (__uint128_t)wb * hb * nz;
    if (ext > ( (__uint128_t)1 << 31)) { ONCE_LOG("[RED] ReadTexels: destination extent too large to stage, not read"); return; }
    uint8_t *host = malloc(ext ? (size_t)ext : 1);
    if (!host) { ONCE_LOG("[RED] ReadTexels: no host memory to stage the destination, not read"); return; }
    gpb_read_texels(o, level, layer0, r, host, (size_t)wb, (size_t)(wb * hb));
    for (uint64_t z = 0; z < nz; z++) for (uint64_t y = 0; y < hb; y++) {
        uint64_t off = z * img64 + y * row64;
        if (plat_mem_write((uint64_t)(uintptr_t)dst + off, host + (z * hb + y) * wb, (size_t)wb)) {
            ONCE_LOG("[RED] ReadTexels: destination at %p+%#llx is not writable whole: the rest is not delivered", (void *)dst, (unsigned long long)off);
            free(host); return;
        }
    }
    free(host);
}
static void read_texels_guest(const tex_t *o, const view_t *v, const NVNcopyRegion *r, uint8_t *dst, ptrdiff_t row, ptrdiff_t img, int guest_dst) {   /* r152 (03-7) */
    if (!o || !r || !dst) { read_texels_inner(o, v, r, dst, row, img, guest_dst); return; }
    nvn_pool_use(1);
    if (nvn_tex_storage_ok(o)) read_texels_inner(o, v, r, dst, row, img, guest_dst);
    else ONCE_LOG("[RED] ReadTexels: texture storage is not its live pool's registered range, not read");
    nvn_pool_use(0);
}
NVN(nvnTextureReadTexels, void, const NVNtexture *t, const NVNtextureView *v, const NVNcopyRegion *r, void *dst) {
    tex_t ts; view_t vs; NVNcopyRegion rs; const view_t *vp;   /* r129 (03-4) */
    if (tex_snap(t, v, r, &ts, &vs, &rs, &vp)) read_texels_guest(&ts, vp, &rs, dst, 0, 0, 1);   /* r131 (03-5) */
}
NVN(nvnTextureReadTexelsStrided, void, const NVNtexture *t, const NVNtextureView *v, const NVNcopyRegion *r, void *dst, ptrdiff_t row, ptrdiff_t img) {
    tex_t ts; view_t vs; NVNcopyRegion rs; const view_t *vp;   /* r129 (03-4) */
    if (tex_snap(t, v, r, &ts, &vs, &rs, &vp)) read_texels_guest(&ts, vp, &rs, dst, row, img, 1);   /* r131 (03-5) */
}
NVN(nvnTextureInvalidateTexels, void, const NVNtexture *t, const NVNtextureView *v, const NVNcopyRegion *r) { (void)v; (void)r; tex_t o; if (!tex_load(t, &o)) LOG8("[RED] TextureInvalidateTexels on a texture that is not live: nothing invalidated"); else ONCE_LOG("TextureInvalidateTexels: unified memory, nothing to invalidate on the host; later calls not logged"); }   /* r183 (03-3): mudo total, tambien con textura muerta/nula */

/* r178 (03-5): los floats del sampler se guardaban crudos: un lod
 * clamp NaN/inf o lo>hi, un bias/border no finito o una
 * anisotropia negativa/no finita llegaban al backend y a
 * SamplerCompare (NaN != NaN: dos samplers iguales comparaban
 * distinto). Solo finitud y lo<=hi; sin rango exacto inventado
 * (aniso 0 y lod fuera de -1000..1000 pasan como antes). */
static int samp_finite(float x) { uint32_t b; memcpy(&b, &x, 4); return (b & 0x7f800000u) != 0x7f800000u; }
// ---------- Samplers ----------
#define SB(b) (&((samp_builder_t *)(b))->p)
NVN(nvnSamplerBuilderSetDefaults, void, NVNsamplerBuilder *b) {   /* r129 (03-3) */
    if (!b) { LOG8("[RED] SamplerBuilderSetDefaults with no builder: defaults not set"); return; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */
    samp_builder_t h = {0}; (void)sb_load(b, &h); NVNdevice *dev = h.dev; memset(&h, 0, sizeof h); h.dev = dev;
    samp_par *o = &h.p;
    o->minf = NVN_MIN_FILTER_NEAREST_MIPMAP_LINEAR; o->magf = NVN_MAG_FILTER_LINEAR;   // GL defaults
    o->ws = o->wt = o->wr = NVN_WRAP_MODE_REPEAT; o->cmp_func = NVN_COMPARE_FUNC_LESS;
    o->lod_min = -1000.f; o->lod_max = 1000.f; o->aniso = 1.f;
    sb_store(b, &h);
}
NVN(nvnSamplerBuilderSetDevice, void, NVNsamplerBuilder *b, NVNdevice *d) { samp_builder_t h; if (!sb_load(b, &h)) return; h.dev = d; sb_store(b, &h); }   /* r129 (03-4) */
/* r168 (03-4): los enums del sampler se guardaban con cast a
 * uint8_t: un valor negativo o >=256 aliasaba otro filtro/wrap/
 * compare/reduction en silencio. Setter entero descartado si
 * algun valor no cabe en el campo; todo valor representable
 * pasa como antes. */
NVN(nvnSamplerBuilderSetMinMagFilter, void, NVNsamplerBuilder *b, NVNminFilter mi, NVNmagFilter ma) { samp_builder_t h; if ((int)mi < 0 || (int)mi > 5 || (int)ma < 0 || (int)ma > 1) { LOG8("[RED] SamplerBuilder filter %d/%d: dropped", (int)mi, (int)ma); return; }   /* r206 (03-2): dominio min 0..5 / mag 0..1 (nvn_aniso.h); fuera se guardaba y el getter lo anunciaba, el backend caia a un defecto */ if (!sb_load(b, &h)) return; h.p.minf = (uint8_t)mi; h.p.magf = (uint8_t)ma; sb_store(b, &h); }   /* r129 (03-4) */
NVN(nvnSamplerBuilderSetWrapMode, void, NVNsamplerBuilder *b, NVNwrapMode s, NVNwrapMode t, NVNwrapMode r) { samp_builder_t h; if ((int)s < 0 || (int)s > 255 || (int)t < 0 || (int)t > 255 || (int)r < 0 || (int)r > 255) { LOG8("[RED] SamplerBuilder wrap %d/%d/%d does not fit: dropped", (int)s, (int)t, (int)r); return; } if (!sb_load(b, &h)) return; h.p.ws = (uint8_t)s; h.p.wt = (uint8_t)t; h.p.wr = (uint8_t)r; sb_store(b, &h); }   /* r129 (03-4); r168 (03-4) */
NVN(nvnSamplerBuilderSetLodClamp, void, NVNsamplerBuilder *b, float lo, float hi) { if (!samp_finite(lo) || !samp_finite(hi) || lo > hi) { LOG8("[RED] SamplerBuilder lod clamp is not a finite range: dropped"); return; } samp_builder_t h; if (!sb_load(b, &h)) return; h.p.lod_min = lo; h.p.lod_max = hi; sb_store(b, &h); }   /* r178 (03-5) */   /* r129 (03-4) */
NVN(nvnSamplerBuilderSetLodBias, void, NVNsamplerBuilder *b, float v) { if (!samp_finite(v)) { LOG8("[RED] SamplerBuilder lod bias is not finite: dropped"); return; } samp_builder_t h; if (!sb_load(b, &h)) return; h.p.lod_bias = v; sb_store(b, &h); }   /* r178 (03-5) */   /* r129 (03-4) */
NVN(nvnSamplerBuilderSetCompare, void, NVNsamplerBuilder *b, NVNcompareMode m, NVNcompareFunc f) { samp_builder_t h; if ((int)m < 0 || (int)m > 255 || (int)f < 0 || (int)f > 255) { LOG8("[RED] SamplerBuilder compare %d/%d does not fit: dropped", (int)m, (int)f); return; } if (!sb_load(b, &h)) return; h.p.cmp_mode = (uint8_t)m; h.p.cmp_func = (uint8_t)f; sb_store(b, &h); }   /* r129 (03-4); r168 (03-4) */
NVN(nvnSamplerBuilderSetBorderColor, void, NVNsamplerBuilder *b, const float *c) { float v[4]; samp_builder_t h; if (!c || plat_mem_read((uint64_t)(uintptr_t)c, v, sizeof v)) LOG8("[RED] SamplerBuilderSetBorderColor: the colour is not readable: dropped"); else { if (!samp_finite(v[0]) || !samp_finite(v[1]) || !samp_finite(v[2]) || !samp_finite(v[3])) { LOG8("[RED] SamplerBuilder border colour is not finite: dropped"); return; } if (sb_load(b, &h)) { memcpy(h.p.border, v, 16); sb_store(b, &h); } } }   /* r178 (03-5) */   /* r166 (03-2): color leido antes del lock */   /* r129 (03-4) */
// The fixed border colours are selected numerically, also for integer textures (vka_tex_desc.c). Bit-casting integer 1 to float would select transparent black instead of opaque black/white.
NVN(nvnSamplerBuilderSetBorderColori, void, NVNsamplerBuilder *b, const int *c) { int v[4]; samp_builder_t h; if (!c || plat_mem_read((uint64_t)(uintptr_t)c, v, sizeof v)) { LOG8("[RED] SamplerBuilderSetBorderColori: the colour is not readable: dropped"); return; } if (!sb_load(b, &h)) return; /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r166 (03-2) */ for (int i = 0; i < 4; i++) h.p.border[i] = (float)v[i]; sb_store(b, &h); }   /* r129 (03-4) */
NVN(nvnSamplerBuilderSetBorderColorui, void, NVNsamplerBuilder *b, const uint32_t *c) { uint32_t v[4]; samp_builder_t h; if (!c || plat_mem_read((uint64_t)(uintptr_t)c, v, sizeof v)) { LOG8("[RED] SamplerBuilderSetBorderColorui: the colour is not readable: dropped"); return; } if (!sb_load(b, &h)) return; /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r166 (03-2) */ for (int i = 0; i < 4; i++) h.p.border[i] = (float)v[i]; sb_store(b, &h); }   /* r129 (03-4) */
NVN(nvnSamplerBuilderSetMaxAnisotropy, void, NVNsamplerBuilder *b, float v) { if (!samp_finite(v) || v < 0) { LOG8("[RED] SamplerBuilder max anisotropy is not a finite ratio: dropped"); return; } samp_builder_t h; if (!sb_load(b, &h)) return; h.p.aniso = v; sb_store(b, &h); }   /* r178 (03-5) */   /* r129 (03-4) */
NVN(nvnSamplerBuilderSetLodSnap, void, NVNsamplerBuilder *b, float v) {   /* r185 (03-1): residual de r178 (03-5): mudo total y el getter siempre 0; sin equivalente en el backend, se dice una vez con valor no nulo */
    samp_builder_t h; if (!sb_load_ro(b, &h)) { LOG8("[RED] SamplerBuilderSetLodSnap on a builder that is not readable: dropped"); return; }
    if (v != 0.f) ONCE_LOG("[RED] SamplerBuilderSetLodSnap %g: not supported on the host, ignored (the getter keeps answering 0); later calls not logged", (double)v); }
NVN(nvnSamplerBuilderGetMinMagFilter, void, const NVNsamplerBuilder *b, NVNminFilter *mi, NVNmagFilter *ma) {
    samp_builder_t bh; if (!sb_load_ro(b, &bh)) return; const samp_par *o = &bh.p;   /* r129 (03-4) */ NVNminFilter a = (NVNminFilter)o->minf; NVNmagFilter c = (NVNmagFilter)o->magf; int ok = guest_out(mi, &a, sizeof a); ok = guest_out(ma, &c, sizeof c) & ok; if (!ok) LOG8("[RED] nvnSamplerBuilderGetMinMagFilter: an out is not writable: the guest keeps its previous filter");   /* r163 (03-1): outs mudos */
}
NVN(nvnSamplerBuilderGetWrapMode, void, const NVNsamplerBuilder *b, NVNwrapMode *s, NVNwrapMode *t, NVNwrapMode *r) {
    samp_builder_t bh; if (!sb_load_ro(b, &bh)) return; const samp_par *o = &bh.p;   /* r129 (03-4) */ NVNwrapMode a = (NVNwrapMode)o->ws, c = (NVNwrapMode)o->wt, d = (NVNwrapMode)o->wr; int ok = guest_out(s, &a, sizeof a); ok = guest_out(t, &c, sizeof c) & ok; ok = guest_out(r, &d, sizeof d) & ok; if (!ok) LOG8("[RED] nvnSamplerBuilderGetWrapMode: an out is not writable: the guest keeps its previous wrap mode");   /* r163 (03-1) */
}
NVN(nvnSamplerBuilderGetLodClamp, void, const NVNsamplerBuilder *b, float *lo, float *hi) {   // Bayonetta 3 reads it back while building its samplers
    samp_builder_t bh; if (!sb_load_ro(b, &bh)) return; const samp_par *o = &bh.p;   /* r129 (03-4) */ float a = o->lod_min, c = o->lod_max; int ok = guest_out(lo, &a, sizeof a); ok = guest_out(hi, &c, sizeof c) & ok; if (!ok) LOG8("[RED] nvnSamplerBuilderGetLodClamp: an out is not writable: the guest keeps its previous clamp");   /* r163 (03-1) */
}
NVN(nvnSamplerInitialize, NVNboolean, NVNsampler *s, const NVNsamplerBuilder *b) {
    if (!s || !b) { LOG8("[RED] SamplerInitialize refused (%s): not initialized", s ? "no builder" : "no sampler"); return 0; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r119 (03-4) */
    // Older NVN headers (SDK <= 10, NVN 53) declare NVNsampler as 0x60 bytes and agl hashes bytes 0x08..0x5f to deduplicate sampler pool entries;
    // newer SDKs (NVN 55+) shrank NVNsampler to 0x30 bytes. Zero the full object for this SDK so trailing bytes never hold stack garbage.
    samp_builder_t bh; if (!sb_load_ro(b, &bh)) return 0;   /* r129 (03-4) */
    if (!samp_par_ok(&bh.p)) { LOG8("[RED] SamplerInitialize: sampler parameters are not finite/ordered: not initialized"); return 0; }   /* r179 (03-9) */
    int m = dm_sdk_major();   // NVNsampler layout for agl, #521 (0.1.8)
    _Alignas(8) uint8_t buf[0x60] = {0}; samp_t *o = (samp_t *)buf;   /* r129 (03-4) */ o->magic = MAGIC('S', 'M', 'P', 0); o->p = bh.p;
    int landed = !plat_mem_write((uint64_t)(uintptr_t)s, buf, m > 0 && m <= 10 && !dm_sdk_ounce() ? 0x60 : sizeof(NVNsampler)); if (!landed) LOG8("[RED] SamplerInitialize: the sampler object is not writable: not initialized"); return landed; /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */
}
NVN(nvnSamplerFinalize, void, NVNsampler *s) { samp_t o; if (!samp_load(s, &o)) { LOG8("[RED] SamplerFinalize on a sampler that is not live: nothing finalized"); return; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */ uint32_t zero = 0; if (plat_mem_write((uint64_t)(uintptr_t)s, &zero, sizeof zero)) LOG8("[RED] nvnSamplerFinalize: the magic clear is not writable: the sampler stays live"); }   /* r161 (03-7) */   /* r129 (03-4) */

// Samplers: the getters read the parameters in the object. Reduction (min / max of the texels a filtered sample covers) maps to Vulkan's sampler reduction mode (vka_tex_desc.c)
NVN(nvnSamplerBuilderSetReductionFilter, void, NVNsamplerBuilder *b, NVNsamplerReduction r) { samp_builder_t h; if ((int)r < 0 || (int)r > 2) { LOG8("[RED] SamplerBuilder reduction %d: dropped", (int)r); return; }   /* r206 (03-2): dominio 0/1 min/2 max (nvn_border.h, r193); fuera se guardaba y aniso/border lo leian como sin reduccion */ if (!sb_load(b, &h)) return; h.p.reduction = (uint8_t)r; sb_store(b, &h); }   /* r129 (03-4); r168 (03-4) */
NVN(nvnSamplerSetDebugLabel, void, NVNsampler *s, const char *l) { (void)s; (void)l; ONCE_LOG("[RED] SamplerSetDebugLabel: labels are not kept on the host; later calls not logged"); }   /* r183 (03-1) */
#define SP(s) (&((const samp_t *)(s))->p)
NVN(nvnSamplerGetMinMagFilter, void, const NVNsampler *s, NVNminFilter *mi, NVNmagFilter *ma) { samp_t sh; if (!samp_load(s, &sh)) { LOG8("[RED] SamplerGetMinMagFilter on a sampler that is not live: the outs are left untouched"); return; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */ NVNminFilter a = (NVNminFilter)sh.p.minf; NVNmagFilter c = (NVNmagFilter)sh.p.magf; int ok = guest_out(mi, &a, sizeof a); ok = guest_out(ma, &c, sizeof c) & ok; if (!ok) LOG8("[RED] nvnSamplerGetMinMagFilter: an out is not writable: the guest keeps its previous filter"); }   /* r163 (03-2): outs mudos */
NVN(nvnSamplerGetWrapMode, void, const NVNsampler *s, NVNwrapMode *a, NVNwrapMode *b, NVNwrapMode *c) { samp_t sh; if (!samp_load(s, &sh)) { LOG8("[RED] SamplerGetWrapMode on a sampler that is not live: the outs are left untouched"); return; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */ NVNwrapMode x = (NVNwrapMode)sh.p.ws, y = (NVNwrapMode)sh.p.wt, z = (NVNwrapMode)sh.p.wr; int ok = guest_out(a, &x, sizeof x); ok = guest_out(b, &y, sizeof y) & ok; ok = guest_out(c, &z, sizeof z) & ok; if (!ok) LOG8("[RED] nvnSamplerGetWrapMode: an out is not writable: the guest keeps its previous wrap mode"); }   /* r163 (03-2) */
NVN(nvnSamplerGetLodClamp, void, const NVNsampler *s, float *lo, float *hi) { samp_t sh; if (!samp_load(s, &sh)) { LOG8("[RED] SamplerGetLodClamp on a sampler that is not live: the outs are left untouched"); return; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */ float a = sh.p.lod_min, c = sh.p.lod_max; int ok = guest_out(lo, &a, sizeof a); ok = guest_out(hi, &c, sizeof c) & ok; if (!ok) LOG8("[RED] nvnSamplerGetLodClamp: an out is not writable: the guest keeps its previous clamp"); }   /* r163 (03-2) */
NVN(nvnSamplerGetLodBias, float, const NVNsampler *s) { samp_t sh; if (!samp_load(s, &sh)) { LOG8("[RED] SamplerGetLodBias on a sampler that is not live: answering 0 anyway"); return 0; } return sh.p.lod_bias; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */
NVN(nvnSamplerGetCompare, void, const NVNsampler *s, NVNcompareMode *m, NVNcompareFunc *f) { samp_t sh; if (!samp_load(s, &sh)) { LOG8("[RED] SamplerGetCompare on a sampler that is not live: the outs are left untouched"); return; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */ NVNcompareMode a = (NVNcompareMode)sh.p.cmp_mode; NVNcompareFunc c = (NVNcompareFunc)sh.p.cmp_func; int ok = guest_out(m, &a, sizeof a); ok = guest_out(f, &c, sizeof c) & ok; if (!ok) LOG8("[RED] nvnSamplerGetCompare: an out is not writable: the guest keeps its previous compare"); }   /* r163 (03-3): outs mudos */
NVN(nvnSamplerGetBorderColor, void, const NVNsampler *s, float *c) { samp_t sh; if (!samp_load(s, &sh)) LOG8("[RED] SamplerGetBorderColor on a sampler that is not live: the out is left untouched"); else if (!guest_out(c, sh.p.border, 16)) LOG8("[RED] nvnSamplerGetBorderColor: the out is not writable: the guest keeps its previous border colour"); } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r163 (03-3) */   /* r129 (03-4) */
NVN(nvnSamplerGetMaxAnisotropy, float, const NVNsampler *s) { samp_t sh; if (!samp_load(s, &sh)) { LOG8("[RED] SamplerGetMaxAnisotropy on a sampler that is not live: answering 0 anyway"); return 0; } return sh.p.aniso; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */
NVN(nvnSamplerGetReductionFilter, NVNsamplerReduction, const NVNsampler *s) { samp_t sh; if (!samp_load(s, &sh)) { LOG8("[RED] SamplerGetReductionFilter on a sampler that is not live: answering 0 anyway"); return 0; } return (NVNsamplerReduction)sh.p.reduction; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */
// the builder's getters for the rest of its parameters. Digimon Story Time Stranger reads the whole builder back (about 6,100 calls before its
// first scene) and used the unset outputs: CRASH addr=0 at main+0xbc13f0. The integer border colours return what SetBorderColori / ui stored (as numbers, see there)
NVN(nvnSamplerBuilderGetLodBias, float, const NVNsamplerBuilder *b) { samp_builder_t h; return sb_load_ro(b, &h) ? h.p.lod_bias : 0; }   /* r129 (03-4) */
NVN(nvnSamplerBuilderGetCompare, void, const NVNsamplerBuilder *b, NVNcompareMode *m, NVNcompareFunc *f) {
    samp_builder_t bh; if (!sb_load_ro(b, &bh)) return; const samp_par *o = &bh.p;   /* r129 (03-4) */ NVNcompareMode a = (NVNcompareMode)o->cmp_mode; NVNcompareFunc c = (NVNcompareFunc)o->cmp_func; int ok = guest_out(m, &a, sizeof a); ok = guest_out(f, &c, sizeof c) & ok; if (!ok) LOG8("[RED] nvnSamplerBuilderGetCompare: an out is not writable: the guest keeps its previous compare");   /* r163 (03-3) */
}
NVN(nvnSamplerBuilderGetBorderColor, void, const NVNsamplerBuilder *b, float *c) { samp_builder_t h; if (sb_load_ro(b, &h) && !guest_out(c, h.p.border, 16)) LOG8("[RED] nvnSamplerBuilderGetBorderColor: the out is not writable: the guest keeps its previous border colour"); }   /* r163 (03-3) */   /* r129 (03-4) */
/* r168 (03-9): el border guardado como float (SetBorderColor)
 * se convertia a int/uint32_t sin cota: NaN, infinito o >2^31
 * es UB en la conversion. Saturar; NaN a 0. */
static int border_i(float x) { return !(x > -2147483648.f) ? (x < 0 ? INT32_MIN : 0) : x >= 2147483648.f ? INT32_MAX : (int)x; }
static uint32_t border_ui(float x) { return !(x > 0) ? 0 : x >= 4294967296.f ? UINT32_MAX : (uint32_t)x; }
NVN(nvnSamplerBuilderGetBorderColori, void, const NVNsamplerBuilder *b, int *c) { samp_builder_t h; if (!sb_load_ro(b, &h)) return; int v[4]; for (int i = 0; i < 4; i++) v[i] = border_i(h.p.border[i]); if (!guest_out(c, v, sizeof v)) LOG8("[RED] nvnSamplerBuilderGetBorderColori: the out is not writable: the guest keeps its previous border colour"); }   /* r163 (03-3) */   /* r129 (03-4) */
NVN(nvnSamplerBuilderGetBorderColorui, void, const NVNsamplerBuilder *b, uint32_t *c) { samp_builder_t h; if (!sb_load_ro(b, &h)) return; uint32_t v[4]; for (int i = 0; i < 4; i++) v[i] = border_ui(h.p.border[i]);   /* r168 (03-9) */ if (!guest_out(c, v, sizeof v)) LOG8("[RED] nvnSamplerBuilderGetBorderColorui: the out is not writable: the guest keeps its previous border colour"); }   /* r163 (03-3) */   /* r129 (03-4) */
NVN(nvnSamplerBuilderGetMaxAnisotropy, float, const NVNsamplerBuilder *b) { samp_builder_t h; return sb_load_ro(b, &h) ? h.p.aniso : 0; }   /* r129 (03-4) */
NVN(nvnSamplerBuilderGetReductionFilter, NVNsamplerReduction, const NVNsamplerBuilder *b) { samp_builder_t h; return sb_load_ro(b, &h) ? (NVNsamplerReduction)h.p.reduction : 0; }   /* r129 (03-4) */
NVN(nvnSamplerBuilderGetLodSnap, float, const NVNsamplerBuilder *b) { samp_builder_t h; if (!sb_load_ro(b, &h)) LOG8("[RED] SamplerBuilderGetLodSnap on a builder that is not readable: answering 0 anyway"); return 0.f; }   /* r185 (03-1): SetLodSnap is ignored (no Vulkan equivalent), so the default, 0 */

// whether two samplers have the same state (games use it to deduplicate sampler pool entries)
NVN(nvnSamplerCompare, NVNboolean, const NVNsampler *a, const NVNsampler *b) {
    samp_t sa, sb; if (!samp_load(a, &sa) || !samp_load(b, &sb)) { LOG8("[RED] SamplerCompare with a sampler that is not live: answering not-equal anyway"); return 0; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */
    const samp_par *x = &sa.p, *y = &sb.p;
    return x->minf == y->minf && x->magf == y->magf && x->ws == y->ws && x->wt == y->wt && x->wr == y->wr && x->cmp_mode == y->cmp_mode && x->cmp_func == y->cmp_func && x->reduction == y->reduction &&
           x->lod_min == y->lod_min && x->lod_max == y->lod_max && x->lod_bias == y->lod_bias && x->aniso == y->aniso && !memcmp(x->border, y->border, sizeof x->border);
}

// Texture builder / texture / view
NVN(nvnTextureBuilderSetSize2D, void, NVNtextureBuilder *b, int w, int h) { tex_builder_t o; if (!tb_load(b, &o)) return; o.d.width = tex_dim(w); o.d.height = tex_dim(h); o.d.depth = 1; tb_store(b, &o); }   /* r129 (03-4) */
NVN(nvnTextureBuilderSetSize3D, void, NVNtextureBuilder *b, int w, int h, int d) { tex_builder_t o; if (!tb_load(b, &o)) return; o.d.width = tex_dim(w); o.d.height = tex_dim(h); o.d.depth = tex_dim(d); tb_store(b, &o); }   /* r129 (03-4) */
NVN(nvnTextureBuilderSetSwizzle, void, NVNtextureBuilder *b, NVNtextureSwizzle r, NVNtextureSwizzle g, NVNtextureSwizzle bl, NVNtextureSwizzle a) {
    /* r168 (03-6): cada canal se enmascaraba con &7: 8 aliasaba
     * ZERO y -1 se guardaba como 7. Fuera de 0..7, setter
     * descartado entero (builder y view). */
    if ((int)r < 0 || (int)r > 7 || (int)g < 0 || (int)g > 7 || (int)bl < 0 || (int)bl > 7 || (int)a < 0 || (int)a > 7) { LOG8("[RED] TextureBuilder swizzle %d %d %d %d out of range: dropped", (int)r, (int)g, (int)bl, (int)a); return; }
    tex_builder_t oh; if (!tb_load(b, &oh)) return; tex_builder_t *o = &oh; o->set_swz = 1; o->swz = (uint16_t)((r & 7) | (g & 7) << 3 | (bl & 7) << 6 | (a & 7) << 9); tb_store(b, &oh);   /* r129 (03-4) */
    if (r != NVN_TEXTURE_SWIZZLE_R || g != NVN_TEXTURE_SWIZZLE_G || bl != NVN_TEXTURE_SWIZZLE_B || a != NVN_TEXTURE_SWIZZLE_A) ONCE_LOG("TextureBuilderSetSwizzle not identity (%d %d %d %d): remapped with a Metal view when sampling", (int)r, (int)g, (int)bl, (int)a);
}
// return the stored channels, or identity after SetDefaults; a void stub leaves the caller's outputs untouched.
NVN(nvnTextureBuilderGetSwizzle, void, const NVNtextureBuilder *b, NVNtextureSwizzle *r, NVNtextureSwizzle *g, NVNtextureSwizzle *bl, NVNtextureSwizzle *a) {
    tex_builder_t oh; if (!tb_load_ro(b, &oh)) return; const tex_builder_t *o = &oh; unsigned w = o->set_swz ? o->swz : 2u | 3u << 3 | 4u << 6 | 5u << 9;   /* r129 (03-4) */
    NVNtextureSwizzle v[4] = {(NVNtextureSwizzle)(w & 7), (NVNtextureSwizzle)(w >> 3 & 7), (NVNtextureSwizzle)(w >> 6 & 7), (NVNtextureSwizzle)(w >> 9 & 7)};
    if (!(guest_out(r, &v[0], sizeof v[0]) & guest_out(g, &v[1], sizeof v[1]) & guest_out(bl, &v[2], sizeof v[2]) & guest_out(a, &v[3], sizeof v[3])))   /* r165 (03-2): || cortocircuitaba los canales tras el primero que fallaba */ { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] nvnTextureBuilderGetSwizzle: an out channel is not writable"); }   /* r160 (03-1): outs mudos, el guest leia su swizzle rancio */
}
// STENCIL: the texture reads the stencil of its depth-stencil storage, as a stencil-mode view does (tex_by_id in nvn_mtl.m). Unreal Engine 4.27 makes its stencil shader resources this way: a second texture
// on the depth buffer's storage, built in stencil mode (DRAGON QUEST VII Reimagined's character occlusion mask, edbfc7a088be545e, tests stencil bits 0x1 and 0x84 of two of them; read as depth, the
// bits followed the depth values and the hero was drawn as a dithered silhouette inside a dithered square)
NVN(nvnTextureBuilderSetDepthStencilMode, void, NVNtextureBuilder *b, NVNtextureDepthStencilMode m) {   /* r129 (03-4) */
    /* r176 (03-5): un modo inventado caia a depth en silencio (el
     * ternario solo miraba STENCIL): la textura se creaba en el modo
     * contrario sin decirlo. Fuera de DEPTH/STENCIL, descartado. */
    if (m != NVN_TEXTURE_DEPTH_STENCIL_MODE_DEPTH && m != NVN_TEXTURE_DEPTH_STENCIL_MODE_STENCIL) { LOG8("[RED] TextureBuilder depth-stencil mode %d: dropped", (int)m); return; }
    tex_builder_t o; if (tb_load(b, &o)) { o.stencil = m == NVN_TEXTURE_DEPTH_STENCIL_MODE_STENCIL; tb_store(b, &o); } }
NVN(nvnTextureBuilderGetStorageClass, NVNstorageClass, const NVNtextureBuilder *b) { tex_builder_t o; if (!tb_load_ro(b, &o)) LOG8("[RED] TextureBuilderGetStorageClass on a builder that is not readable: answering 0 anyway"); return 0; }   /* r183 (03-8) */
// Used by Bowser's Fury: the texture's channel swizzle (set by TextureBuilderSetSwizzle at build time, identity R G B A when unset) and storage class (the host has none, 0 as for the builder)
NVN(nvnTextureGetSwizzle, void, const NVNtexture *t, NVNtextureSwizzle *r, NVNtextureSwizzle *g, NVNtextureSwizzle *b, NVNtextureSwizzle *a) {
    tex_t o; if (!tex_load(t, &o)) { LOG8("[RED] TextureGetSwizzle on a texture that is not live: the out channels are left untouched"); return; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */
    unsigned w = tex_swz(&o);
    NVNtextureSwizzle v[4] = {(NVNtextureSwizzle)(w & 7), (NVNtextureSwizzle)(w >> 3 & 7), (NVNtextureSwizzle)(w >> 6 & 7), (NVNtextureSwizzle)(w >> 9 & 7)};
    if (!(guest_out(r, &v[0], sizeof v[0]) & guest_out(g, &v[1], sizeof v[1]) & guest_out(b, &v[2], sizeof v[2]) & guest_out(a, &v[3], sizeof v[3])))   /* r165 (03-3): idem 03-2 */ { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] nvnTextureGetSwizzle: an out channel is not writable"); }   /* r160 (03-1) */
}
NVN(nvnTextureGetStorageClass, NVNstorageClass, const NVNtexture *t) { tex_t o; if (!tex_load(t, &o)) LOG8("[RED] TextureGetStorageClass on a texture that is not live: answering 0 anyway"); return 0; }   /* r183 (03-8) */
NVN(nvnTextureBuilderGetZCullStorageSize, size_t, const NVNtextureBuilder *b) { tex_builder_t o; return tb_load_ro(b, &o) ? zcull_size(&o.d) : 0; }   /* r129 (03-4) */
// Packaged texture data in CPU memory (not written into the pool by the game): NVN copies it into the texture storage at TextureInitialize (the CPU cannot write a compressible pool; the driver copies). 13 Sentinels creates all its textures this way
NVN(nvnTextureBuilderSetPackagedTextureData, void, NVNtextureBuilder *b, const void *data) { tex_builder_t o; if (tb_load(b, &o)) { o.pkg_data = data; tb_store(b, &o); } }   /* r129 (03-4) */
NVN(nvnTextureGetFormat, NVNformat, const NVNtexture *t) { tex_t o; if (!tex_load(t, &o)) { LOG8("[RED] TextureGetFormat on a texture that is not live: answering the empty value anyway"); return 0; } return (NVNformat)o.d.format; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */
NVN(nvnTextureGetTarget, NVNtextureTarget, const NVNtexture *t) { tex_t o; if (!tex_load(t, &o)) { LOG8("[RED] TextureGetTarget on a texture that is not live: answering the empty value anyway"); return 0; } return (NVNtextureTarget)o.d.target; } /* r187 (03-8): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-4) */
NVN(nvnTextureSetDebugLabel, void, NVNtexture *t, const char *s) { (void)t; (void)s; ONCE_LOG("[RED] TextureSetDebugLabel: labels are not kept on the host; later calls not logged"); }   /* r183 (03-1) */
NVN(nvnTextureViewGetLevels, NVNboolean, const NVNtextureView *v, int *base, int *n) { view_t wh; if (!view_load_ro(v, &wh)) return 0; const view_t *w = &wh;   /* r129 (03-4) */ int a = w->base_level, b2 = w->nlevels; int ok = guest_out(base, &a, sizeof a); ok = guest_out(n, &b2, sizeof b2) && ok; return ok && w->set_levels; }   /* r126 (03-4) */
NVN(nvnTextureViewGetTarget, NVNboolean, const NVNtextureView *v, NVNtextureTarget *t) { view_t wh; if (!view_load_ro(v, &wh)) return 0; const view_t *w = &wh;   /* r129 (03-4) */ NVNtextureTarget a = (NVNtextureTarget)w->target; return guest_out(t, &a, sizeof a) && w->set_target; }   /* r126 (03-4) */
NVN(nvnTextureViewSetDepthStencilMode, void, NVNtextureView *v, NVNtextureDepthStencilMode m) {
    /* r178 (03-6): la gemela del builder (r176 03-5) mapeaba un
     * modo inventado a 3 en silencio y el getter lo devolvia como
     * puesto. Fuera de DEPTH/STENCIL, descartado entero. */
    if (m != NVN_TEXTURE_DEPTH_STENCIL_MODE_DEPTH && m != NVN_TEXTURE_DEPTH_STENCIL_MODE_STENCIL) { LOG8("[RED] TextureView depth-stencil mode %d: dropped", (int)m); return; }
    view_t h; if (!view_load(v, &h)) return; h.set_dsmode = 1; h.dsmode = (uint8_t)m; view_store(v, &h); }   /* r129 (03-4) */
NVN(nvnTextureViewSetSwizzle, void, NVNtextureView *v, NVNtextureSwizzle r, NVNtextureSwizzle g, NVNtextureSwizzle bl, NVNtextureSwizzle a) {
    if ((int)r < 0 || (int)r > 7 || (int)g < 0 || (int)g > 7 || (int)bl < 0 || (int)bl > 7 || (int)a < 0 || (int)a > 7) { LOG8("[RED] TextureView swizzle %d %d %d %d out of range: dropped", (int)r, (int)g, (int)bl, (int)a); return; }   /* r168 (03-6) */
    view_t wh; if (!view_load(v, &wh)) return; view_t *w = &wh; w->set_swizzle = 1; w->swz[0] = (uint8_t)((int)r & 7); w->swz[1] = (uint8_t)((int)g & 7); w->swz[2] = (uint8_t)((int)bl & 7); w->swz[3] = (uint8_t)((int)a & 7); view_store(v, &wh);   /* r129 (03-4) */
    if (r != NVN_TEXTURE_SWIZZLE_R || g != NVN_TEXTURE_SWIZZLE_G || bl != NVN_TEXTURE_SWIZZLE_B || a != NVN_TEXTURE_SWIZZLE_A) ONCE_LOG("TextureViewSetSwizzle not identity (%d %d %d %d): remapped with a Metal view when sampling", (int)r, (int)g, (int)bl, (int)a);
}
NVN_NOPROTO(nvnTextureBuilderGetMemoryPool, NVNmemoryPool *, const NVNtextureBuilder *b) { tex_builder_t o; return tb_load_ro(b, &o) ? (NVNmemoryPool *)o.pool : NULL; }   /* r129 (03-4) */
NVN(nvnTextureBuilderGetMemoryOffset, ptrdiff_t, const NVNtextureBuilder *b) { tex_builder_t o; return tb_load_ro(b, &o) ? (ptrdiff_t)o.off : 0; }   /* r129 (03-4) */
NVN(nvnTextureBuilderGetTarget, NVNtextureTarget, const NVNtextureBuilder *b) { tex_builder_t o; return tb_load_ro(b, &o) ? (NVNtextureTarget)o.d.target : 0; }   /* r129 (03-4) */
NVN(nvnTextureBuilderGetWidth, int, const NVNtextureBuilder *b) { tex_builder_t o; return tb_load_ro(b, &o) ? tex_dim_out(o.d.width) : 0; }   /* r129 (03-4) */
NVN(nvnTextureBuilderGetHeight, int, const NVNtextureBuilder *b) { tex_builder_t o; return tb_load_ro(b, &o) ? tex_dim_out(o.d.height) : 0; }   /* r129 (03-4) */
NVN(nvnTextureBuilderGetDepth, int, const NVNtextureBuilder *b) { tex_builder_t o; return tb_load_ro(b, &o) ? tex_dim_out(o.d.depth) : 0; }   /* r129 (03-4) */
NVN(nvnTextureBuilderGetLevels, int, const NVNtextureBuilder *b) { tex_builder_t o; return tb_load_ro(b, &o) ? tex_dim_out(o.d.levels) : 0; }   /* r129 (03-4) */
NVN(nvnTextureBuilderGetFormat, NVNformat, const NVNtextureBuilder *b) { tex_builder_t o; return tb_load_ro(b, &o) ? (NVNformat)o.d.format : 0; }   /* r129 (03-4) */
NVN(nvnTextureBuilderGetDepthStencilMode, NVNtextureDepthStencilMode, const NVNtextureBuilder *b) { tex_builder_t o; return tb_load_ro(b, &o) && o.stencil ? NVN_TEXTURE_DEPTH_STENCIL_MODE_STENCIL : NVN_TEXTURE_DEPTH_STENCIL_MODE_DEPTH; }   /* r129 (03-4) */
NVN(nvnTextureBuilderGetSamples, int, const NVNtextureBuilder *b) { tex_builder_t o; return tb_load_ro(b, &o) ? o.d.samples : 0; }   /* r129 (03-4) */
NVN(nvnTextureBuilderGetStride, ptrdiff_t, const NVNtextureBuilder *b) { tex_builder_t o; return tb_load_ro(b, &o) ? (ptrdiff_t)o.d.stride : 0; }   /* r129 (03-4) */
NVN(nvnTextureViewGetFormat, NVNboolean, const NVNtextureView *v, NVNformat *f) { view_t wh; if (!view_load_ro(v, &wh)) return 0; const view_t *w = &wh;   /* r129 (03-4) */ NVNformat a = (NVNformat)w->format; return guest_out(f, &a, sizeof a) && w->set_format; }   /* r126 (03-4) */
NVN(nvnTextureViewGetDepthStencilMode, NVNboolean, const NVNtextureView *v, NVNtextureDepthStencilMode *m) { view_t wh; if (!view_load_ro(v, &wh)) return 0; const view_t *w = &wh;   /* r129 (03-4) */ NVNtextureDepthStencilMode a = (NVNtextureDepthStencilMode)w->dsmode; return guest_out(m, &a, sizeof a) && w->set_dsmode; }   /* r126 (03-4) */
NVN(nvnTextureViewGetSwizzle, NVNboolean, const NVNtextureView *v, NVNtextureSwizzle *r, NVNtextureSwizzle *g, NVNtextureSwizzle *b, NVNtextureSwizzle *a) {
    view_t wh; if (!view_load_ro(v, &wh)) return 0; const view_t *w = &wh;   /* r129 (03-4) */ NVNtextureSwizzle *o[4] = {r, g, b, a};
    int ok = 1;
    for (int c = 0; c < 4; c++) { NVNtextureSwizzle a2 = (NVNtextureSwizzle)(w->set_swizzle ? w->swz[c] : NVN_TEXTURE_SWIZZLE_R + c); ok = guest_out(o[c], &a2, sizeof a2) && ok; }
    return ok && w->set_swizzle;   /* r126 (03-4) */
}
NVN(nvnTextureGetDepthStencilMode, NVNtextureDepthStencilMode, const NVNtexture *t) { tex_t o; return tex_load(t, &o) && o.stencil ? NVN_TEXTURE_DEPTH_STENCIL_MODE_STENCIL : NVN_TEXTURE_DEPTH_STENCIL_MODE_DEPTH; }   /* r129 (03-4) */

// ---------- Native images ----------
// A decoded video picture as a texture (nn::gs::NativeImageHandle → nvnNativeImage → nvnTextureInitializeFromNativeImage; Fire Emblem Fortune's Weave's movies, main+0x1900da8, RGBA8). These are not in
// the proc table: the game imports them by name from the sdk. Upstream's handle comes from nn::codec's pool (hle_codec_video.c, not on this branch: dm_native_image is the weak stub below), which keeps the picture as RGBA in the game's pool memory: a linear texture
// over a memory pool of that memory then reads each new picture with no upload. GameChat's camera pictures come the same way (hle_misc.c dm_chat_camera_image: Mario Kart World 1.8.0 makes
// textures of its camera storage at boot and aborts if one fails; with no camera they stay black)
__attribute__((weak)) int dm_chat_camera_image(uint32_t handle, uint8_t **mem, uint64_t *size, uint32_t *w, uint32_t *h, uint32_t *stride) { (void)handle; (void)mem; (void)size; (void)w; (void)h; (void)stride; return 0; }   // hle_misc.c
__attribute__((weak)) int dm_native_image(uint32_t handle, uint8_t **mem, uint64_t *size, uint32_t *w, uint32_t *h, uint32_t *stride) { (void)handle; (void)mem; (void)size; (void)w; (void)h; (void)stride; return 0; }   // hle_codec_video.c; graphics unit tests have no decoder
typedef struct { NVNdevice *dev; uint32_t handle; NVNformat format; } native_builder_t;   // the game gives the builder 0x100 bytes
typedef struct { NVNdevice *dev; uint32_t handle; NVNformat format; uint32_t has_pool; NVNmemoryPool pool;
                 uint32_t magic, pool_handle; uint8_t *pool_mem; uint64_t pool_size; } native_image_t;   // and the image 0x200 (main+0x1900de0: its texture is 0x200 further on); magic/pool_*: r115 (03-2)
_Static_assert(sizeof(native_image_t) <= 0x200, "the game's NVNnativeImage");
/* r129 (03-4): builder/imagen nativos guest por snapshot, como el resto del archivo. El pool inline de la imagen se finaliza/crea en su direccion guest y sus campos se entregan por offset para no pisarlo. */
static int ni_bload(const native_builder_t *b, native_builder_t *h) { return bld_load(&g_ni_mu, &t_ni_held, b, h, sizeof *h); }   /* r166 (03-4) */
static int ni_bload_ro(const native_builder_t *b, native_builder_t *h) { return bld_load_ro(&g_ni_mu, b, h, sizeof *h); }
static void ni_bstore(native_builder_t *b, const native_builder_t *h) { bld_store(&g_ni_mu, &t_ni_held, b, h, sizeof *h, "native image builder"); }   /* r166 (03-4); r160 (03-4): store mudo */
static int ni_load(const native_image_t *i, native_image_t *h) { return i && !plat_mem_read((uint64_t)(uintptr_t)i, h, sizeof *h); }
static void ni_field(native_image_t *i, size_t off, const void *src, size_t n) { if (plat_mem_write((uint64_t)(uintptr_t)i + off, src, n)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] nvn native image field is not writable: pool state not updated"); } }   /* r160 (03-4) */
HLE_FORCE("_Z32nvnNativeImageBuilderSetDefaultsP21NVNnativeImageBuilder", "native images are the host's", void, h_ni_defaults, native_builder_t *b) { if (!b) return; native_builder_t h = {0}; (void)ni_bload(b, &h); NVNdevice *d = h.dev; memset(&h, 0, sizeof h); h.dev = d; ni_bstore(b, &h); }   /* r129 (03-3) */
HLE_FORCE("_Z30nvnNativeImageBuilderSetDeviceP21NVNnativeImageBuilderP9NVNdevice", "native images are the host's", void, h_ni_device, native_builder_t *b, NVNdevice *d) { native_builder_t h; if (ni_bload(b, &h)) { h.dev = d; ni_bstore(b, &h); } }   /* r129 (03-4) */
HLE_FORCE("_Z41nvnNativeImageBuilderSetNativeImageHandleP21NVNnativeImageBuilderN2nn2gs17NativeImageHandleE", "native images are the host's", void, h_ni_handle, native_builder_t *b, uint32_t handle) { native_builder_t h; if (ni_bload(b, &h)) { h.handle = handle; ni_bstore(b, &h); } }   /* r129 (03-4) */
HLE_FORCE("_Z40nvnNativeImageBuilderSetMemoryPermissionP21NVNnativeImageBuilder30NVNnativeImageMemoryPermission", "native images are the host's: the permission has no meaning there", void, h_ni_perm, native_builder_t *b, int p) {
    /* r184 (03-8): el permiso se descartaba mudo y el builder ni se
     * miraba, a diferencia de los setters nativos vecinos que cargan
     * el builder. Se valida legible y se anuncia una vez. */
    native_builder_t h; if (!ni_bload_ro(b, &h)) LOG8("[RED] nvnNativeImageBuilderSetMemoryPermission on a builder that is not readable: permission not set");
    else ONCE_LOG("[RED] nvnNativeImageBuilderSetMemoryPermission %d: not kept (native images are the host's); later calls not logged", p); }
HLE_FORCE("_Z30nvnNativeImageBuilderSetFormatP21NVNnativeImageBuilder9NVNformat", "native images are the host's", void, h_ni_format, native_builder_t *b, NVNformat f) { if ((int)f && !nvn_fmt_bpb((int)f, NULL, NULL)) LOG8("[RED] NativeImageBuilder format %#x is not a known format: kept as given", (unsigned)f);   /* r188 (03-8) */ native_builder_t h; if (ni_bload(b, &h)) { h.format = f; ni_bstore(b, &h); } }   /* r129 (03-4) */
HLE_FORCE("_Z24nvnNativeImageInitializeP14NVNnativeImagePK21NVNnativeImageBuilder", "native images are the host's", NVNboolean, h_ni_init, native_image_t *i, const native_builder_t *b) {
    native_builder_t bh; native_image_t ih = {0};
    if (!i || !ni_bload_ro(b, &bh)) return 0;   /* r166 (03-4) */   /* r129 (03-4) */
    int had = ni_load(i, &ih);
    /* r115 (03-2): re-inicializar pisaba handle/format y ponia
     * has_pool = 0 sin finalizar el pool anterior (huerfano), y la
     * siguiente textura se construia sobre el pool de la imagen
     * anterior. El magic distingue un objeto vivo de memoria guest
     * sin inicializar en el primer uso. */
    /* r218 (03-6): se finalizaba el pool anterior antes de publicar
     * la imagen nueva: si la escritura final fallaba se devolvia 0
     * pero el objeto guest seguia vivo con has_pool=1 sobre un pool
     * ya finalizado, y TextureInitializeFromNativeImage lo
     * reutilizaba. Reescribir la foto anterior como prueba de
     * escribible antes de desmontar nada (como QueueInitialize). */
    if (had && plat_mem_write((uint64_t)(uintptr_t)i, &ih, sizeof ih)) { LOG8("[RED] nvnNativeImageInitialize: the image object is not writable: the previous image stands"); return 0; }
    if (had && ih.magic == MAGIC('N', 'I', 'M', 'G') && ih.has_pool) h_nvnMemoryPoolFinalize(&i->pool);
    native_image_t o = {0}; o.dev = bh.dev; o.handle = bh.handle; o.format = bh.format; o.has_pool = 0;
    o.magic = MAGIC('N', 'I', 'M', 'G'); o.pool_handle = 0; o.pool_mem = NULL; o.pool_size = 0;
    return !plat_mem_write((uint64_t)(uintptr_t)i, &o, sizeof o);   /* r129 (03-4) */
}
HLE_FORCE("_Z22nvnNativeImageFinalizeP14NVNnativeImage", "native images are the host's", void, h_ni_fini, native_image_t *i) {
    /* r125 (03-7): sin magic NIMG se escribian has_pool/magic/pool_*
     * sobre memoria ajena; solo una imagen viva se finaliza. */
    native_image_t ih; if (!ni_load(i, &ih) || ih.magic != MAGIC('N', 'I', 'M', 'G')) return;   /* r129 (03-4) */
    /* r218 (03-7): el pool se finalizaba antes de limpiar los
     * campos y ni_field solo logueaba el fallo: con el objeto no
     * escribible la imagen seguia viva con has_pool=1 sobre un pool
     * muerto y un segundo Finalize repetia MemoryPoolFinalize.
     * Reclamar el objeto entero de una escritura (los bytes del
     * pool inline se conservan de la foto) y finalizar despues; si
     * no aterriza, nada se desmonta y puede reintentarse. */
    int had_pool = ih.has_pool;
    ih.has_pool = 0; ih.magic = 0; ih.pool_handle = 0; ih.pool_mem = NULL; ih.pool_size = 0;
    if (plat_mem_write((uint64_t)(uintptr_t)i, &ih, sizeof ih)) { LOG8("[RED] nvnNativeImageFinalize: the image object is not writable: the image and its pool stay live"); return; }
    if (had_pool) h_nvnMemoryPoolFinalize(&i->pool);   /* r115 (03-2) */
}
HLE_FORCE("_Z35nvnTextureInitializeFromNativeImageP10NVNtextureP14NVNnativeImage", "a linear texture over the picture's memory", NVNboolean, h_ni_texture, NVNtexture *t, native_image_t *i) {
    native_image_t ih; if (!t || !ni_load(i, &ih) || ih.magic != MAGIC('N','I','M','G')) return 0;   /* r129 (03-4) */
    uint8_t *mem; uint64_t size; uint32_t w, h, stride;
    if (!dm_native_image(ih.handle, &mem, &size, &w, &h, &stride) && !dm_chat_camera_image(ih.handle, &mem, &size, &w, &h, &stride)) { LOG8("[RED] nvnTextureInitializeFromNativeImage: handle %#x names no picture", ih.handle); return 0; }
    /* r125 (03-7): w/h uint32 se convertian a int sin cota (negativos
     * que tex_dim saturaba a ~4 GiB) y mem/size/stride no se miraban
     * antes de montar el pool y la textura lineal. */
    if (!mem || !size || !w || !h || w > 0x7fffffffu || h > 0x7fffffffu || !stride) {
        LOG8("[RED] nvnTextureInitializeFromNativeImage: handle %#x picture %p of %#llx bytes %ux%u stride %u is not usable", ih.handle, (void *)mem, (unsigned long long)size, w, h, stride);
        return 0;
    }
    /* r115 (03-2): el pool solo vale para la imagen que lo origino;
     * otro handle (o el mismo reciclado sobre otra memoria/tamano)
     * finaliza el anterior y crea uno sobre la imagen actual. */
    if (ih.has_pool && (ih.pool_handle != ih.handle || ih.pool_mem != mem || ih.pool_size != size)) {
        h_nvnMemoryPoolFinalize(&i->pool);
        ih.has_pool = 0; ih.pool_handle = 0; ih.pool_mem = NULL; ih.pool_size = 0;
        ni_field(i, offsetof(native_image_t, has_pool), &ih.has_pool, sizeof ih.has_pool);
        ni_field(i, offsetof(native_image_t, pool_handle), &ih.pool_handle, sizeof ih.pool_handle);
        ni_field(i, offsetof(native_image_t, pool_mem), &ih.pool_mem, sizeof ih.pool_mem);
        ni_field(i, offsetof(native_image_t, pool_size), &ih.pool_size, sizeof ih.pool_size);
    }
    if (!ih.has_pool) {
        // A pool over the game's buffer: placement needs whole pages (an overlap with one of the game's own pools is not checked)
        if (((uintptr_t)mem | size) & 0xFFF) LOG8("[RED] nvnTextureInitializeFromNativeImage: handle %#x: picture memory %p of %#llx bytes is not whole 4 KiB pages; its pool may not be placed", ih.handle, (void *)mem, (unsigned long long)size);
        NVNmemoryPoolBuilder pb; h_nvnMemoryPoolBuilderSetDefaults(&pb); h_nvnMemoryPoolBuilderSetDevice(&pb, ih.dev); h_nvnMemoryPoolBuilderSetStorage(&pb, mem, size);
        h_nvnMemoryPoolBuilderSetFlags(&pb, NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED);
        if (!h_nvnMemoryPoolInitialize(&i->pool, &pb)) return 0;
        ih.has_pool = 1; ih.pool_handle = ih.handle; ih.pool_mem = mem; ih.pool_size = size;   /* r115 (03-2) */
        ni_field(i, offsetof(native_image_t, has_pool), &ih.has_pool, sizeof ih.has_pool);   /* r129 (03-4): por offset, sin pisar el pool inline */
        ni_field(i, offsetof(native_image_t, pool_handle), &ih.pool_handle, sizeof ih.pool_handle);
        ni_field(i, offsetof(native_image_t, pool_mem), &ih.pool_mem, sizeof ih.pool_mem);
        ni_field(i, offsetof(native_image_t, pool_size), &ih.pool_size, sizeof ih.pool_size);
    }
    NVNtextureBuilder tb; h_nvnTextureBuilderSetDefaults(&tb); h_nvnTextureBuilderSetDevice(&tb, ih.dev);
    h_nvnTextureBuilderSetTarget(&tb, NVN_TEXTURE_TARGET_2D); h_nvnTextureBuilderSetFormat(&tb, ih.format); h_nvnTextureBuilderSetSize2D(&tb, (int)w, (int)h); h_nvnTextureBuilderSetLevels(&tb, 1);
    h_nvnTextureBuilderSetFlags(&tb, NVN_TEXTURE_FLAGS_LINEAR); h_nvnTextureBuilderSetStride(&tb, stride); h_nvnTextureBuilderSetStorage(&tb, &i->pool, 0);
    return h_nvnTextureInitialize(t, &tb);
}

// CPU texture write (NVN WriteTexels): texture storage lives in pool memory in Tegra block-linear layout; decode the whole level → patch the region → re-encode.
// Write protection is lifted and the range marked dirty first, so the replay layer re-uploads it the next time it is used
// Non-3D textures: only the bytes inside the region are written, by block-linear address, without decoding the whole level. Metroid Dread's minimap (main+0x160e80) calls WriteTexels once per texel (a 1×1 region);
// previously every call decoded, patched and re-encoded the whole level, and after a few minutes the main thread spent whole frames there (frames stopped from 175 s). Returns −1 when the region is out of range or the format unsupported, falling back to the whole-level path
static int write_region_bl(const tex_t *t, unsigned level, unsigned layer, const NVNcopyRegion *r, const uint8_t *src, size_t row, int bw, int bh, int bpb) {
    uint32_t row_bytes, rows, slices, gbpb; uint64_t base; unsigned th, td;
    if (nvn_deswizzle_geom(&t->d, level, layer, &row_bytes, &rows, &slices, &base, &th, &td, &gbpb) || (int)gbpb != bpb || r->xoffset < 0 || r->yoffset < 0 || r->width < 0 || r->height < 0) return -1;   // bounded WriteTexels dirty prep, #403 (0.1.8)
    /* r29: (width + bw - 1) overflowed int for a huge region the
     * mirror callers below had not bounded: wb wrapped small and
     * the row test passed. 64 bits, as Read/WriteTexels. */
    uint64_t x064 = (uint64_t)(r->xoffset / bw) * (uint64_t)bpb, y064 = (uint64_t)(r->yoffset / bh);
    uint64_t wb64 = ((uint64_t)r->width + (uint64_t)bw - 1) / (uint64_t)bw * (uint64_t)bpb;
    uint64_t hb64 = ((uint64_t)r->height + (uint64_t)bh - 1) / (uint64_t)bh;
    if (x064 > UINT32_MAX || y064 > UINT32_MAX || wb64 > UINT32_MAX || hb64 > UINT32_MAX) return -1;
    uint32_t x0 = (uint32_t)x064, y0 = (uint32_t)y064;
    size_t wb = (size_t)wb64, hb = (size_t)hb64;
    if ((uint64_t)x0 + wb > row_bytes || (uint64_t)y0 + hb > rows) return -1;
    if (!wb || !hb) return 0;
    if (row < wb) return -1;   // r29: the source row stride was trusted by the mirror callers
    uint32_t lb = nvn_tex_level_gobs(&t->d, level) * 64; if (lb < row_bytes) lb = row_bytes;   // the row as laid out (padded in a sparse texture's tiled levels)
    uint64_t off_lo = nvn_bl_offset(x0, y0, 0, lb, rows, th, td, nvn_gob_order(&t->d));   /* r105: faltaba switch2 (8.º argumento); sin el la llamada no compilaba y el orden GOB de Switch 2 se perdia */
    if (hb == 1 && (x0 >> 4) == ((x0 + (uint32_t)wb - 1) >> 4)) {
        // single 16-byte GOB segment (all 1x1 texel writes): prepare and copy just those bytes
        if (base + off_lo + wb > t->L.size) return -1;
        dm_guest_write_prepare(t->mem + base + off_lo, wb);
        memcpy(t->mem + base + off_lo, src, wb);
        return 0;
    }
    uint64_t off_hi = nvn_bl_offset(x0 + (uint32_t)wb - 1, y0 + (uint32_t)hb - 1, 0, lb, rows, th, td, nvn_gob_order(&t->d)) + 1;
    if (off_hi < off_lo || base + off_hi > t->L.size) return -1;
    dm_guest_write_prepare(t->mem + base + off_lo, (size_t)(off_hi - off_lo));
    for (size_t y = 0; y < hb; y++)
        for (size_t x = 0; x < wb;) {   // 16-byte runs are contiguous within a GOB
            uint32_t bx = x0 + (uint32_t)x; size_t n = 16 - bx % 16; if (n > wb - x) n = wb - x;
            memcpy(t->mem + base + nvn_bl_offset(bx, y0 + (uint32_t)y, 0, lb, rows, th, td, nvn_gob_order(&t->d)), src + y * row + x, n); x += n;
        }
    return 0;
}
static void write_texels_inner(const tex_t *t, const view_t *v, const NVNcopyRegion *r, const uint8_t *src, size_t row, size_t img) {
    if (!t || !r || !src) { ONCE_LOG("[RED] WriteTexels: null texture, region or source, not written"); return; }
    if (!t->mem) { LOG8("[RED] WriteTexels: texture has no storage"); return; }   /* r162 (03-7): log por llamada guest sin acotar (los vecinos ya eran ONCE_LOG) */
    int bw, bh, bpb = nvn_fmt_bpb(t->d.format, &bw, &bh);
    if (!bpb || bw <= 0 || bh <= 0) { ONCE_LOG("[RED] WriteTexels: unknown format %#x", t->d.format); return; }
    unsigned level = v && v->set_levels ? (unsigned)v->base_level : 0, layer0 = v && v->set_layers ? (unsigned)v->min_layer : 0;
    /* r27: level came from the view unchecked: width >> level with
     * level >= 32 is UB, and a level past the texture's own reached
     * the deswizzle/staging as if it existed. */
    if (level >= (t->d.levels ? t->d.levels : 1) || level >= 32) {
        ONCE_LOG("[RED] WriteTexels: level %u of %u, not written", level, t->d.levels ? t->d.levels : 1);
        return;
    }
    int is3d = t->d.target == NVN_TEXTURE_TARGET_3D, nz = r->depth ? r->depth : 1;
    if (t->d.flags & (NVN_TEXTURE_FLAGS_LINEAR | NVN_TEXTURE_FLAGS_LINEAR_RENDER_TARGET)) {
        size_t stride = 0, src_stride = 0;
        int rc = nvn_tex_write_linear(&t->d, &t->L, level, layer0, r->xoffset, r->yoffset, r->zoffset, r->width, r->height, nz,
                                      row, t->mem, src, &stride, &src_stride, dm_guest_write_prepare);
        if (rc == -1) {
            ONCE_LOG("[RED] WriteTexels: invalid region for linear texture format %#x target %d", t->d.format, t->d.target);
            return;
        }
        if (rc == -2) {
            ONCE_LOG("[RED] WriteTexels: invalid linear texture stride (source %zu, storage %zu, write %zu at %zu)",
                     src_stride, stride, (size_t)r->width * bpb, (size_t)r->xoffset * bpb);
            return;
        }
        if (rc > 0) {
            gpb_tex_cpu_written(t);
            if (t->d.flags & NVN_TEXTURE_FLAGS_VIDEO_DECODE)
                ONCE_LOG("WriteTexels: wrote a linear video texture (%ux%u, stride %zu)", t->d.width, t->d.height, stride);
        }
        return;
    }
    uint32_t lw = t->d.width >> level ? t->d.width >> level : 1, lh = t->d.height >> level ? t->d.height >> level : 1, lz = is3d ? (t->d.depth >> level ? t->d.depth >> level : 1) : 1;
    size_t lp = (size_t)(((uint64_t)lw + (uint64_t)bw - 1) / (uint64_t)bw * (uint64_t)bpb);   // r28: 32-bit wrap at huge declared widths
    size_t lr = (size_t)(((uint64_t)lh + (uint64_t)bh - 1) / (uint64_t)bh);
    // The region in whole blocks (write_region_bl's rounding) must lie inside the level, and a 3D one inside its depth; summed in 64 bits, so a huge size cannot wrap
    if (r->xoffset < 0 || r->yoffset < 0 || r->zoffset < 0 || r->width < 0 || r->height < 0 || r->depth < 0 ||
        (uint64_t)r->xoffset / bw + ((uint64_t)r->width + bw - 1) / bw > lp / bpb || (uint64_t)r->yoffset / bh + ((uint64_t)r->height + bh - 1) / bh > lr ||
        (is3d && (uint64_t)r->zoffset + nz > lz) ||
        (!is3d && (uint64_t)layer0 + (uint64_t)r->zoffset + (uint64_t)nz > (t->L.layers ? t->L.layers : 1))) {
        ONCE_LOG("[RED] WriteTexels: region %d,%d,%d %dx%dx%d is outside level %u (%ux%ux%u, format %#x), not written",
                 r->xoffset, r->yoffset, r->zoffset, r->width, r->height, r->depth, level, lw, lh, lz, t->d.format);
        return;
    }
    {
        /* r28: the mirror of ReadTexels' r27 extent bounds, missing
         * here: (width + bw - 1) overflowed int, and row0 * hb /
         * img0 * nz wrapped size_t, so a huge guest stride passed
         * the short-stride test and the staging/fallback memcpy read
         * far past the source. Bound the whole source extent. */
        uint64_t wb64 = ((uint64_t)r->width + (uint64_t)bw - 1) / (uint64_t)bw * (uint64_t)bpb;
        uint64_t hb64 = ((uint64_t)r->height + (uint64_t)bh - 1) / (uint64_t)bh;
        uint64_t row64 = row ? (uint64_t)row : wb64;
        uint64_t img64 = img ? (uint64_t)img : row64 * hb64;
        if (wb64 > (uint64_t)PTRDIFF_MAX || row64 < wb64 || row64 > (uint64_t)PTRDIFF_MAX ||
            (hb64 > 1 && row64 > (uint64_t)PTRDIFF_MAX / (hb64 - 1)) ||
            img64 > (uint64_t)PTRDIFF_MAX || (nz > 1 && img64 < row64 * hb64) ||
            (nz > 1 && img64 > (uint64_t)PTRDIFF_MAX / (uint64_t)(nz - 1))) {
            ONCE_LOG("[RED] WriteTexels: source strides row %zu img %zu are shorter than the region (%llu bytes a row) or overflow, not written",
                     row, img, (unsigned long long)wb64);
            return;
        }
        size_t wb0 = (size_t)wb64, row0 = (size_t)row64, img0 = (size_t)img64;
        // Direct staging first, as nxnative: a staged patch reaches the Metal texture by blit at the next submission and
        // the staging itself keeps guest storage byte-coherent, so writing guest storage first would only dirty the
        // pages the staging checks and force the whole-texture re-upload it exists to avoid.
        if (gpb_tex_write_region(t, level, layer0, r, src, row0, img0)) return;
        if (!is3d) {
            // write_region_bl prepares only the touched block-linear byte span per layer
            int ok = 1;
            for (int z = 0; z < nz && ok; z++) {
                if (r->zoffset + z < 0) { ok = 0; break; }
                ok = !write_region_bl(t, level, layer0 + (unsigned)(r->zoffset + z), r, src + (size_t)z * img0, row0, bw, bh, bpb);
            }
            if (ok) { gpb_tex_cpu_written(t); return; }
        }
    }
    size_t wb = (size_t)(((uint64_t)r->width + (uint64_t)bw - 1) / (uint64_t)bw * (uint64_t)bpb);
    size_t hb = (size_t)(((uint64_t)r->height + (uint64_t)bh - 1) / (uint64_t)bh);
    if (!row) row = wb;
    if (!img) img = row * hb;
    /* r28: lp * lr * lz wrapped for a texture with huge declared
     * dimensions: a small allocation the deswizzle/memcpy then
     * overran. */
    if ((lr && lp > SIZE_MAX / lr) || (lz && lp * lr > SIZE_MAX / lz)) {
        ONCE_LOG("[RED] WriteTexels: level %u of %ux%ux%u is too large to stage, not written", level, lw, lh, lz);
        return;
    }
    /* r145 (03-3): dimensiones declaradas enormes sin respaldo hacian
     * malloc imposible y die(); la envoltura guest ya descarta sin
     * escribir ante OOM de staging, y aqui igual. */
    uint8_t *lin = malloc(lp * lr * lz ? lp * lr * lz : 1);
    if (!lin) { ONCE_LOG("[RED] WriteTexels: no host memory to stage level %u of %ux%ux%u, not written", level, lw, lh, lz); return; }
    dm_guest_write_prepare(t->mem, t->L.size);
    // when the region is exactly the whole level (2D) every texel is overwritten, so the old content need not be decoded first (movies write whole frames; saves one deswizzle per 1080p frame)
    int whole = !is3d && !r->xoffset && !r->yoffset && (uint32_t)r->width == lw && (uint32_t)r->height == lh;
    for (int z = 0; z < nz; z++) {
        unsigned layer = is3d ? 0 : layer0 + (unsigned)(r->zoffset + z);
        if (((is3d && z == 0) || !is3d) && !whole) if (nvn_deswizzle(&t->d, level, layer, t->mem, lin, lp)) { ONCE_LOG("[RED] WriteTexels deswizzle failed (format %#x target %d)", t->d.format, t->d.target); free(lin); return; }
        uint8_t *dst = lin + (is3d ? (size_t)(r->zoffset + z) * lp * lr : 0) + (size_t)(r->yoffset / bh) * lp + (size_t)(r->xoffset / bw) * bpb;
        for (size_t y = 0; y < hb; y++) memcpy(dst + y * lp, src + (size_t)z * img + y * row, wb);
        if (!is3d || z == nz - 1) nvn_swizzle(&t->d, level, layer, lin, lp, t->mem);
    }
    free(lin);
    gpb_tex_cpu_written(t);
}
static void write_texels(const tex_t *t, const view_t *v, const NVNcopyRegion *r, const uint8_t *src, size_t row, size_t img) {   /* r152 (03-7) */
    if (!t || !r || !src || !t->mem) { write_texels_inner(t, v, r, src, row, img); return; }
    nvn_pool_use(1);
    if (nvn_tex_storage_ok(t)) write_texels_inner(t, v, r, src, row, img);
    else ONCE_LOG("[RED] WriteTexels: texture storage is not its live pool's registered range, not written");
    nvn_pool_use(0);
}
/* r131 (03-5): src guest se leia en sitio (backend, write_region_bl,
 * memcpy de staging): uno corto/al borde de pagina tumbaba el host.
 * Se copia acotado por filas (wb bytes, strides preservados) a
 * buffer host antes de escribir nada; si no se lee entero, no se
 * escribe. Una region/formato invalido pasa tal cual a write_texels,
 * que lo descarta con su log de siempre. */
static void write_texels_guest(const tex_t *ts, const view_t *vp, const NVNcopyRegion *rs, const void *src, ptrdiff_t row, ptrdiff_t img) {
    int bw, bh, bpb = nvn_fmt_bpb(ts->d.format, &bw, &bh);
    if (!src || !bpb || bw <= 0 || bh <= 0 || rs->width < 0 || rs->height < 0 || rs->depth < 0 || row < 0 || img < 0) { write_texels(ts, vp, rs, src, row > 0 ? (size_t)row : 0, img > 0 ? (size_t)img : 0); return; }
    if (!rs->width || !rs->height) return;
    uint64_t wb = ((uint64_t)rs->width + (uint64_t)bw - 1) / (uint64_t)bw * (uint64_t)bpb;
    uint64_t hb = ((uint64_t)rs->height + (uint64_t)bh - 1) / (uint64_t)bh;
    uint64_t nz = rs->depth ? (uint64_t)rs->depth : 1;
    uint64_t row64 = row ? (uint64_t)row : wb, img64 = img ? (uint64_t)img : row64 * hb;
    if (row64 < wb || (nz > 1 && img64 < row64 * hb)) { write_texels(ts, vp, rs, src, (size_t)row, (size_t)img); return; }   // stride corto: el log de write_texels
    /* r189 (03-6): idem ReadTexels (03-5): el staging incluia el
     * padding de los strides guest (hasta 2 GiB tocados por una
     * region pequena). Recogida compacta por filas y escritura con
     * strides compactos; solo se leian los wb bytes de cada fila. */
    __uint128_t ext = (__uint128_t)wb * hb * nz;
    if (ext > ((__uint128_t)1 << 31)) { ONCE_LOG("[RED] WriteTexels: source extent too large to stage, not written"); return; }
    uint8_t *host = malloc(ext ? (size_t)ext : 1);
    if (!host) { ONCE_LOG("[RED] WriteTexels: no host memory to stage the source, not written"); return; }
    for (uint64_t z = 0; z < nz; z++) for (uint64_t y = 0; y < hb; y++) {
        uint64_t off = z * img64 + y * row64;
        if (plat_mem_read((uint64_t)(uintptr_t)src + off, host + (z * hb + y) * wb, (size_t)wb)) {
            ONCE_LOG("[RED] WriteTexels: source at %p+%#llx is not readable whole, not written", src, (unsigned long long)off);
            free(host); return;
        }
    }
    write_texels(ts, vp, rs, host, (size_t)wb, (size_t)(wb * hb));
    free(host);
}
NVN(nvnTextureWriteTexels, void, const NVNtexture *t, const NVNtextureView *v, const NVNcopyRegion *r, const void *src) {
    tex_t ts; view_t vs; NVNcopyRegion rs; const view_t *vp;   /* r129 (03-4) */
    if (tex_snap(t, v, r, &ts, &vs, &rs, &vp)) write_texels_guest(&ts, vp, &rs, src, 0, 0);   /* r131 (03-5) */
}
// with the source's row and image strides in bytes (0 = tightly packed, as WriteTexels)
NVN(nvnTextureWriteTexelsStrided, void, const NVNtexture *t, const NVNtextureView *v, const NVNcopyRegion *r, const void *src, ptrdiff_t row, ptrdiff_t img) {
    if (row < 0 || img < 0) { ONCE_LOG("[RED] WriteTexelsStrided: negative strides row %td img %td, not written", row, img); return; }
    tex_t ts; view_t vs; NVNcopyRegion rs; const view_t *vp;   /* r129 (03-4) */
    if (tex_snap(t, v, r, &ts, &vs, &rs, &vp)) write_texels_guest(&ts, vp, &rs, src, row, img);   /* r131 (03-5) */
}
// GPU copies into a texture the host uploads from its storage (tex_mtl_'s packaged textures: a packaged layout, CPU-written, or registered by tex_flush_upload / tex_dirty_upload and not
// resolved yet): the hardware's copy writes the storage, so the host writes the copied bytes there as well (copy_b2t / copy_t2t in nvn_mtl.m), and an upload from the storage later
// carries them. Yoshi's Crafted World's texture streamer re-creates a texture with more levels, copies the resident levels from the old texture on the GPU (Unreal's
// RHIAsyncReallocateTexture2D: nvnCommandBufferCopyTextureToTexture, a level at a time) and writes the new, finer levels from the CPU; uploaded from the storage, the copied levels held
// what the pool had there before (another texture's data, zeros), and the Yoshis' felt sampled speckles from the moment a level streamed in. −1 when the copy cannot be mirrored (3D,
// a format mismatch, a region out of range): the GPU copy alone then stands until the next upload
// write_region_bl prepares the touched block-linear byte span directly, replacing mirror_prepare
static int tex_mirror_b2t_inner(const tex_t *t, unsigned level, unsigned layer0, const NVNcopyRegion *r, const uint8_t *src, size_t row, size_t img) {
    int bw, bh, bpb = nvn_fmt_bpb(t->d.format, &bw, &bh);
    /* r29: no region/layer/depth bounds at all here (WriteTexels
     * bounds its own): a negative depth mirrored nothing and
     * reported success, a layer past the texture reached the
     * deswizzle geometry, and img wrapped the source pointer. */
    if (!t || !r || !src || !t->mem || !bpb || bw <= 0 || bh <= 0 || t->d.target == NVN_TEXTURE_TARGET_3D ||
        level >= (t->d.levels ? t->d.levels : 1) || level >= 32 || r->zoffset < 0 || r->depth < 0 ||
        r->xoffset < 0 || r->yoffset < 0 || r->width < 0 || r->height < 0) return -1;
    int nz = r->depth ? r->depth : 1;
    if ((uint64_t)layer0 + (uint64_t)r->zoffset + (uint64_t)nz > (t->L.layers ? t->L.layers : 1) ||
        (nz > 1 && img > SIZE_MAX / (size_t)(nz - 1))) return -1;
    /* r252 (03-2): el buffer fuente puede vivir en el mismo pool y
     * solapar el storage de la textura: write_region_bl lee filas
     * mientras escribe el block-linear disperso y las filas aun sin
     * leer salian ya pisadas. Con solape, foto host del extent
     * fuente entero antes de escribir; sin memoria, -1 (la copia
     * GPU queda sola, el contrato del mirror). */
    uint64_t wb64 = ((uint64_t)r->width + (uint64_t)bw - 1) / (uint64_t)bw * (uint64_t)bpb;
    uint64_t hb64 = ((uint64_t)r->height + (uint64_t)bh - 1) / (uint64_t)bh;
    __uint128_t ext128 = wb64 && hb64 ? (__uint128_t)(nz - 1) * img + (__uint128_t)(hb64 - 1) * row + wb64 : 0;
    if (ext128 > SIZE_MAX) return -1;
    size_t ext = (size_t)ext128;
    const uint8_t *from = src; uint8_t *stage = NULL;
    if (ext && (uintptr_t)src < (uintptr_t)t->mem + t->L.size && (uintptr_t)t->mem < (uintptr_t)src + ext) {
        stage = malloc(ext); if (!stage) return -1;
        memcpy(stage, src, ext); from = stage;
    }
    int rc = 0;
    for (int z = 0; z < nz; z++) {
        unsigned layer = layer0 + (unsigned)(r->zoffset + z);
        if (write_region_bl(t, level, layer, r, from + (size_t)z * img, row, bw, bh, bpb)) { rc = -1; break; }   // bounded WriteTexels dirty prep, #403 (0.1.8)
    }
    free(stage);
    return rc;
}
/* r153 (03-1): los mirror escribian/leian s->mem/d->mem de la foto
 * guest sin exigir pool vivo ni correspondencia con el registro
 * (la clase de r152 03-7 en Read/WriteTexels, residual aqui): una
 * textura forjada/mutada dirigia la copia del host a un rango
 * arbitrario y una finalizada seguia operando sobre storage rancio.
 * Storage exactamente registrado bajo nvn_pool_use; sin el, -1 (el
 * contrato ya previsto: la copia GPU queda sola). Parcial: como
 * 03-10, el trabajo corre bajo el read lock. */
int nvn_tex_mirror_b2t(const tex_t *t, unsigned level, unsigned layer0, const NVNcopyRegion *r, const uint8_t *src, size_t row, size_t img) {
    if (!t || !t->mem) return -1;
    nvn_pool_use(1); int ok = nvn_tex_storage_ok(t); int v = ok ? tex_mirror_b2t_inner(t, level, layer0, r, src, row, img) : -1; nvn_pool_use(0); return v;
}
static int tex_mirror_t2t_inner(const tex_t *s, unsigned sl, unsigned ss, const NVNcopyRegion *sr, const tex_t *d, unsigned dl, unsigned ds, const NVNcopyRegion *dr) {
    if (!s || !d || !sr || !dr) return -1;
    int bw, bh, bpb = nvn_fmt_bpb(s->d.format, &bw, &bh), dbw, dbh, dbpb = nvn_fmt_bpb(d->d.format, &dbw, &dbh);
    if (!s->mem || !d->mem || !bpb || bw <= 0 || bh <= 0 || bpb != dbpb || bw != dbw || bh != dbh || s->d.target == NVN_TEXTURE_TARGET_3D || d->d.target == NVN_TEXTURE_TARGET_3D) return -1;
    /* r29: as mirror_b2t: depth/layers unbounded, (width + bw - 1)
     * and lp * lr wrapping, a negative depth reporting success. */
    if (sl >= (s->d.levels ? s->d.levels : 1) || dl >= (d->d.levels ? d->d.levels : 1) ||
        sl >= 32 || dl >= 32 || sr->width != dr->width || sr->height != dr->height || sr->depth != dr->depth ||
        sr->xoffset < 0 || sr->yoffset < 0 || sr->zoffset < 0 || dr->xoffset < 0 || dr->yoffset < 0 || dr->zoffset < 0 ||
        sr->width < 0 || sr->height < 0 || sr->depth < 0) return -1;
    int nz = sr->depth ? sr->depth : 1;
    if ((uint64_t)ss + (uint64_t)sr->zoffset + (uint64_t)nz > (s->L.layers ? s->L.layers : 1) ||
        (uint64_t)ds + (uint64_t)dr->zoffset + (uint64_t)nz > (d->L.layers ? d->L.layers : 1)) return -1;
    uint32_t lw = s->d.width >> sl ? s->d.width >> sl : 1, lh = s->d.height >> sl ? s->d.height >> sl : 1;
    uint64_t lp64 = ((uint64_t)lw + (uint64_t)bw - 1) / (uint64_t)bw * (uint64_t)bpb;
    uint64_t lr64 = ((uint64_t)lh + (uint64_t)bh - 1) / (uint64_t)bh;
    uint64_t x064 = (uint64_t)(sr->xoffset / bw) * (uint64_t)bpb, y064 = (uint64_t)(sr->yoffset / bh);
    uint64_t wb64 = ((uint64_t)sr->width + (uint64_t)bw - 1) / (uint64_t)bw * (uint64_t)bpb;
    uint64_t hb64 = ((uint64_t)sr->height + (uint64_t)bh - 1) / (uint64_t)bh;
    if (x064 + wb64 > lp64 || y064 + hb64 > lr64 || (lr64 && lp64 > SIZE_MAX / lr64)) return -1;
    size_t lp = (size_t)lp64, lr = (size_t)lr64, x0 = (size_t)x064, y0 = (size_t)y064;
    /* r252 (03-1): misma textura (o storages solapados) con varias
     * capas desplazadas: deswizzle+escritura capa a capa releia una
     * capa fuente ya pisada por la escritura anterior. Con solape
     * de storages se deswizzlean todas las capas a la foto antes de
     * escribir ninguna; sin memoria para la foto entera, -1. */
    int alias = (uintptr_t)s->mem < (uintptr_t)d->mem + d->L.size && (uintptr_t)d->mem < (uintptr_t)s->mem + s->L.size;
    size_t one = lp * lr, nlayers = alias ? (size_t)nz : 1;
    if (one && nlayers > SIZE_MAX / one) return -1;
    uint8_t *lin = malloc(one * nlayers ? one * nlayers : 1); if (!lin) return -1;   /* r145 (03-3): sin espejo, la copia GPU queda sola (el contrato de -1), no die() */
    int ok = 1;
    if (alias) {
        for (int z = 0; z < nz && ok; z++)
            ok = !nvn_deswizzle(&s->d, sl, ss + (unsigned)(sr->zoffset + z), s->mem, lin + (size_t)z * one, lp);
        for (int z = 0; z < nz && ok; z++) {
            unsigned layer = ds + (unsigned)(dr->zoffset + z);
            ok = !write_region_bl(d, dl, layer, dr, lin + (size_t)z * one + y0 * lp + x0, lp, bw, bh, bpb);
        }
    } else for (int z = 0; z < nz && ok; z++) {
        unsigned layer = ds + (unsigned)(dr->zoffset + z);
        ok = !nvn_deswizzle(&s->d, sl, ss + (unsigned)(sr->zoffset + z), s->mem, lin, lp) && !write_region_bl(d, dl, layer, dr, lin + y0 * lp + x0, lp, bw, bh, bpb);
    }
    free(lin);
    return ok ? 0 : -1;
}
int nvn_tex_mirror_t2t(const tex_t *s, unsigned sl, unsigned ss, const NVNcopyRegion *sr, const tex_t *d, unsigned dl, unsigned ds, const NVNcopyRegion *dr) {   /* r153 (03-1): idem b2t, ambas texturas */
    if (!s || !d || !s->mem || !d->mem) return -1;
    nvn_pool_use(1); int ok = nvn_tex_storage_ok(s) && nvn_tex_storage_ok(d); int v = ok ? tex_mirror_t2t_inner(s, sl, ss, sr, d, dl, ds, dr) : -1; nvn_pool_use(0); return v;
}
// The movie decoder's native-texture output (DecoderMode 2, hle_movie.c): a whole frame into level 0 of the client texture, as WriteTexels does; returns the texture format, or −1 when the object is not a texture
int nvn_host_write_texture(const void *nvntex, const void *src, int w, int h, size_t row, int *tw, int *th) {
    tex_t th; const tex_t *t = &th;   /* r129 (03-4): snapshot entero, no solo el magic */
    if (!nvntex || (uintptr_t)nvntex & 7 || !tex_load((const NVNtexture *)nvntex, &th)) return -1;
    if (tw) *tw = (int)t->d.width;
    if (th) *th = (int)t->d.height;
    int bw, bh, bpb = nvn_fmt_bpb(t->d.format, &bw, &bh);
    // src holds h rows of row bytes: a row of a format wider than the frame's 4 bytes a texel would read past its end
    if (src && w > 0 && bpb && bw > 0 && ((uint64_t)w + (uint64_t)bw - 1) / (uint64_t)bw * (uint64_t)bpb > row) {   // r29: (w + bw - 1) overflowed int
        ONCE_LOG("[RED] movie: client texture format %#x has %d bytes a block, the frame 4 a texel, not written", t->d.format, bpb);
        return (int)t->d.format;
    }
    if (src) { NVNcopyRegion r = {0, 0, 0, w, h, 1}; write_texels(t, NULL, &r, src, row, 0); }
    return (int)t->d.format;
}
NVN(nvnTextureFlushTexels, void, const NVNtexture *t, const NVNtextureView *v, const NVNcopyRegion *r) { (void)v; (void)r; tex_t o; if (!tex_load(t, &o)) LOG8("[RED] TextureFlushTexels on a texture that is not live: nothing flushed"); else ONCE_LOG("TextureFlushTexels: unified memory + dirty page tracking, nothing to flush on the host; later calls not logged"); }   /* r183 (03-3) */

// The poll form of nvn_ft_written (called at each submit, nvn_queue.inc): every registered
// texture the CPU wrote since registration is classified the same way.
// r147 (03-1): solo seriales (no tex_t enteros) y de la ultima a la
// primera con su indice como pista: ft_remove trae la ultima entrada
// al hueco, que en orden descendente ya se proceso, asi que la pista
// acierta y el poll es O(n), no O(n^2) por submit.
void nvn_ft_poll(void) {
    pthread_mutex_lock(&g_ft_mu);
    size_t n = g_nft;
    uint64_t *serials = n ? malloc(n * sizeof *serials) : NULL;
    if (serials) for (size_t i = 0; i < n; i++) serials[i] = g_ft[i].t.serial;
    pthread_mutex_unlock(&g_ft_mu);
    if (!serials) return;
    for (size_t i = n; i-- > 0;) ft_written_at(serials[i], i);
    free(serials);
}

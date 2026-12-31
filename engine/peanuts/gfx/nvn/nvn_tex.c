// Storage size / alignment / per-level offsets of NVN textures (Tegra X1 block-linear layout).
// The algorithm is ported from deko3d source/dk_image.cpp (zlib license, Copyright (C) 2018-2020 fincs):
//   one GOB = 64 bytes × 8 rows = 512 bytes; the block height (tileH, in GOBs) is picked by 'height×1.5'; levels are accumulated with block alignment.
// The game's packaged textures (SetPackagedTextureLayout) carry 8 bytes of layout parameters: byte 0's low nibble = log2 of the block height (derived by comparing 16 cases
// from the real game, 4 of which differ from the automatic algorithm), its high nibble = log2 of the block depth (3D); when present they take precedence.
// Linear storage counts pixel rows, also for block-compressed formats. The block depth nibble and the pixel rows were found by digitalhivehub against the original
// NVN driver (nxnative PR #11) and taken from MacNativeGames 3c482a7, with the shapes of t_tex_layout.
#include "nvn_tex.h"
#include <stdlib.h>   // getenv (sparse3d_std_on)
#include <string.h>
#if defined(__unix__) || defined(__APPLE__)
size_t strnlen(const char *, size_t);   /* r197 (03-8) */
#endif
#include <stdatomic.h>   /* r120 (03-6) */
#include <stdio.h>   /* r136 (03-4): el rojo de DM_SPARSE3D_STD; esta TU no trae LOG */

typedef struct { uint8_t bpb, bw, bh; } fmt_t;   // Bytes per block, block width, block height (for uncompressed formats block width and height = 1)

static fmt_t fmt_of(int f) {
    static const uint8_t astc[14][2] = {{4,4},{5,4},{5,5},{6,5},{6,6},{8,5},{8,6},{8,8},{10,5},{10,6},{10,8},{10,10},{12,10},{12,12}};
    if (f >= 0x79 && f <= 0x94) { int k = (f - 0x79) % 14; return (fmt_t){16, astc[k][0], astc[k][1]}; }
    if (f >= 0x41 && f <= 0x50) {                         // DXT / RGTC / BPTC: 4×4 blocks
        int b8 = (f <= 0x42) || (f == 0x45 || f == 0x46) || (f == 0x49 || f == 0x4A);
        return (fmt_t){b8 ? 8 : 16, 4, 4};
    }
    static const struct { uint8_t lo, hi, bpb; } r[] = {
        {0x01,0x04,1},{0x05,0x09,2},{0x0A,0x0C,4},{0x0D,0x10,2},{0x11,0x15,4},{0x16,0x18,8},
        {0x19,0x1C,3},{0x1D,0x21,6},{0x22,0x24,12},{0x25,0x28,4},{0x29,0x2D,8},{0x2E,0x30,16},
        {0x31,0x31,1},{0x32,0x32,2},{0x33,0x35,4},{0x36,0x36,8},{0x37,0x38,4},{0x39,0x3C,2},{0x3D,0x40,4},
        {0x51,0x52,1},{0x53,0x54,2},{0x55,0x56,4},{0x57,0x58,2},{0x59,0x5A,4},{0x5B,0x5C,8},
        {0x5D,0x5E,3},{0x5F,0x60,6},{0x61,0x62,12},{0x63,0x64,4},{0x65,0x66,8},{0x67,0x68,16},
        {0x69,0x6C,4},{0x6D,0x70,4},{0x71,0x75,8},{0x76,0x78,16},{0x95,0x98,2},{0x99,0x9C,4},
    };
    for (unsigned i = 0; i < sizeof r / sizeof *r; i++)
        if (f >= r[i].lo && f <= r[i].hi) return (fmt_t){r[i].bpb, 1, 1};
    if (f == 0xA2) return (fmt_t){8, 1, 1};   // r29: NVN_FORMAT_R64UI, as the Apple copy's table (this one called it unknown)
    return (fmt_t){0, 1, 1};
}

int nvn_fmt_bpb(int f, int *bw, int *bh) { fmt_t t = fmt_of(f); if (bw) *bw = t.bw; if (bh) *bh = t.bh; return t.bpb; }

static uint32_t mip(uint32_t s, unsigned l) { if (l >= 32) return 1; s >>= l; return s ? s : 1; }   // r29: shift UB, as the Apple copy
/* r115 (03-3): dimensiones saturadas a ~4 GiB (negativas en el setter)
 * envolvian en las multiplicaciones de 32 bits (w * sx, blk * bpb) y
 * el layout salia pequeno en vez de imposible. La aritmetica del
 * layout va en 64 bits saturando; los niveles efectivos se acotan a
 * 32 (level_walk ya no itera miles de millones de veces). */
static uint64_t mip64(uint64_t s, unsigned l) { if (l >= 64) return 1; s >>= l; return s ? s : 1; }
static uint64_t blk64(uint64_t s, uint64_t b) { return (s + b - 1) / b; }
static uint64_t sat_mul(uint64_t a, uint64_t b) { uint64_t r; return __builtin_mul_overflow(a, b, &r) ? UINT64_MAX : r; }
static unsigned levels_of(const nvn_texdesc *d) { unsigned n = d->levels ? d->levels : 1; return n > 32 ? 32 : n; }
static unsigned pick_tile(uint32_t gobs) { return gobs >= 16 ? 4 : gobs >= 8 ? 3 : gobs >= 4 ? 2 : gobs >= 2 ? 1 : 0; }
// The automatic block height (no packaged layout): NVN truncates height in blocks × 1.5 / 8 before picking the power of two (found by MacNativeGames; Touchable checked
//   16 such textures of Rhythm Heaven Groove). Rounding it up, as this file did until then, gave one step more at 6–10, 17–21, 38–42 and 81–85 block rows: Rhythm Heaven
//   Groove's 672×160 and 1232×160 BC7 textures (40 block rows) need 4 GOBs, not 8 (the calibration screen's beat numbers came out torn); its 112×112, 288×208 and 880×432 agree
static unsigned adj_tile(unsigned shift, uint32_t unit, uint32_t dim) {
    if (!shift) return 0;
    uint32_t x = unit << (shift - 1);
    if (x >= dim) while (--shift) { x >>= 1; if (x < dim) break; }
    return shift;
}

// target: NVNtextureTarget; the number of dims and whether it is layered are determined by target
static void shape(const nvn_texdesc *d, unsigned *dpl, int *layered, uint32_t *w, uint32_t *h, uint32_t *z) {
    *w = d->width; *h = d->height; *z = d->depth; *layered = 0;
    switch (d->target) {
        case 0: *dpl = 1; *h = 1; *z = 1; break;                       // 1D
        case 3: *dpl = 1; *z = d->height; *h = 1; *layered = 1; break; // 1D_ARRAY (layer count is in height)
        case 2: *dpl = 3; break;                                        // 3D
        case 4: case 6: *dpl = 2; *layered = 1; break;                  // 2D_ARRAY / MS_ARRAY
        case 8: *dpl = 2; *z = 6; *layered = 1; break;                  // CUBEMAP
        case 9: *dpl = 2; *layered = 1; break;                          // CUBEMAP_ARRAY: the depth counts layer-faces, as in OpenGL (DRAGON QUEST XI S: 510 for 85 cubes)
        default: *dpl = 2; *z = 1; break;                               // 2D / MS / RECTANGLE
    }
    if (*z == 0) *z = 1;
}

static void samples_xy(int s, uint32_t *sx, uint32_t *sy) {
    *sx = *sy = 1;
    if (s == 2) *sx = 2; else if (s == 4) *sx = *sy = 2; else if (s == 8) { *sx = 4; *sy = 2; }
}

// Sparse textures (flag SPARSE, block-linear) are mapped in 64 KB tiles: one row of blocks, 128 GOBs / (block height × block depth) wide. A level at least one tile wide, high and deep
// is laid out with its width padded to whole tiles, so it fills whole tiles; the levels from the first smaller one on form the mip tail, packed as usual from there, and the
// storage is whole tiles, 64 KB aligned. Monster Hunter Rise's streamed textures come pre-swizzled that way in its files and are placed at the level offsets the host reports: laid out unpadded,
// its 1024×1024 ASTC 6×6 textures (48 GOBs wide instead of 43, level 1 at 0x90000 instead of 0x81000) read 2,183 all-zero blocks in level 0 and 3,043 in level 1, which ASTC
// decodes as its error colour (magenta clothes)
// Yoshi's Crafted World ships its streamed textures pre-swizzled in the 64 KB tile shapes below (sparse_tile_h): a 384×384 DXT5 level is 32 GOBs × two 8-GOB block rows (0x40000 bytes, 16-GOB blocks
// gave 0x30000), a 1350×270 BGRA8 one 88 GOBs × three 16-GOB block rows. UE sizes its upload buffer from the host's layout, and the larger level data overran it into the heap
enum { SPARSE_TILE = 0x10000 };
static int sparse_of(const nvn_texdesc *d) { return (d->flags & 0x20) && !(d->flags & 0x50) && d->target != 10; }
// a texture packaged in 64 KB tiles without the SPARSE flag. Packaged byte 1 is log2 of the tile width in GOBs (128 >> block height and depth):
// 4 for Bayonetta 3's 1024x1024 ASTC 6x6 character textures (block height 8 GOBs), 0 for a texture packed as usual. The game's files hold them laid out as a sparse texture's
// tiled levels (level 0 48 GOBs wide instead of 43, level 1 at 0x90000 instead of 0x81000) and the game creates them with flags IMAGE only; read unpadded, every row of
// GOB blocks after the first was shifted by the padding and level 0 read 2,183 all-zero blocks (block columns 0-19 of rows 64-127, 19-39 of rows 128-170), which the
// Adreno 740 decodes as NaN (black faces and legs). Every XT1 header in five of its archives (8,123 2D textures) matches: byte 1 set = the tiled size, byte 1 0 = the packed
// one. Only the levels' layout follows it; the storage alignment and the sparse tile queries stay the SPARSE flag's. A SPARSE texture with a packaged layout follows byte 1 too:
// Village in the Shade flags all its packaged ASTC 6x5 textures SPARSE, and those with byte 1 = 0 are packed (a 256x1024 light shaft, 16-GOB blocks: read 16 GOBs wide instead
// of 11, its second row of GOB blocks came out shifted by 20 block columns, hard-edged boxes on screen); its byte 1 = 4 ones are tiled
/* r190 (03-1): el setter guarda byte0 | nibble(byte1)<<8, +1, en los
 * 16 bits bajos y gob_order en el bit 16 (nvn_texture.c); leer byte1
 * de >>16 lo confundia con gob_order y una textura Ounce sin layout
 * (pkg_block_h=0x10000) parecia empaquetada. Solo la mitad baja. */
static unsigned pkg_layout(const nvn_texdesc *d) { return (unsigned)d->pkg_block_h & 0xffffu; }
static unsigned pkg_tile_w(const nvn_texdesc *d) { unsigned pkg = pkg_layout(d), b = pkg ? ((pkg - 1) >> 8) & 0xf : 0; return pkg && b <= 7 && !(d->flags & 0x50) && d->target != 10 ? b : 0; }

// A sparse 2D texture without a packaged layout whose level 0 is at least one tile wide and high takes the block height of its 64 KB tile instead of the automatic one: the tile's shape in blocks is the standard one,
// 256×256 / 256×128 / 128×128 / 128×64 / 64×64 blocks for 1 / 2 / 4 / 8 / 16 bytes per block, so its rows make a block height of 32 / 16 / 16 / 8 / 8 GOBs
// (log2 5 / 4 / 4 / 3 / 3); -1 for other block sizes. OCTOPATH TRAVELER's world map (4096×2048 BC1, 512 block rows) is laid out in 8 GOBs where the automatic rule gives 16:
// read with 16, its 64 KB tiles came out shuffled into a patchwork; its 512×512 RGBA8 sprite sheets read right with 16, and Monster Hunter Rise's packaged ASTC 6×6 (16 bytes
// per block) carry 8. Checked for 4, 8 and 16 bytes per block; the 1- and 2-byte heights follow the same tile shapes. A texture smaller than one tile is all mip tail and keeps the automatic
// height: Yoshi's Crafted World's 192×160 DXT5 loading icon (12 × 5 GOBs) is laid out in 4 GOBs, its 384×384 DXT1 textures (12 GOBs wide, 96 block rows) in 16; read with 8, the icon lost
// its right half and bottom to the padding
static int sparse_tile_h(unsigned bpb) { return bpb == 1 ? 5 : bpb == 2 || bpb == 4 ? 4 : bpb == 8 || bpb == 16 ? 3 : -1; }
// a sparse 3D texture's 64 KB tile is the standard 3D block shape (Vulkan's residencyStandard3DBlockShape, which NVIDIA's GPUs take natively): 64x32x32 / 32x32x32 /
// 32x32x16 / 32x16x16 / 16x16x16 blocks for 1 / 2 / 4 / 8 / 16 bytes per block, i.e. GOB blocks 4 / 4 / 4 / 2 / 2 high (log2 2 / 2 / 2 / 1 / 1) and 32 / 32 / 16 / 16 / 16 deep
// (log2 5 / 5 / 4 / 4 / 4). Laid out with the automatic 1-GOB block height instead (128x32x16-texel tiles of BC6H), Metroid Prime Remastered's 512x256x368 BC6H / DXT1 light
// volumes, whose tiles the game maps from pages it filled in the standard shape, were deswizzled scattered over the volume: the volumetric fog and the arm came out unlit.
// Sizes are unchanged for whole tiles (t_tex S3). DM_SPARSE3D_STD=0 keeps the automatic layout (the comparison switch)
/* r120 (03-6): atoi enorme UB, "0junk"/"false" encendian el layout
 * nuevo y el static pelado tenia carrera entre hilos de textura.
 * Solo "0" exacto apaga, como DM_NVN_LOG. */
/* r136 (03-4): "false"/basura dejaban el layout nuevo en silencio
 * (solo "0" exacto apagaba, r120). Bool exacto con rojo; el defecto
 * sigue siendo encendido y "0" sigue apagando. */
static int sparse3d_std_on(void) {   // DM_SPARSE3D_STD=0: the old layout
    static _Atomic int on = -1; int v = atomic_load_explicit(&on, memory_order_acquire);
    if (v < 0) {
        const char *e = getenv("DM_SPARSE3D_STD");
        /* r146 (03-9): " 0\r\n" de env.txt no apagaba (strcmp crudo)
         * y solo-espacios salia [RED]; recorte como el resto. */
        if (e && strnlen(e, 257) > 256) e = "largo";   /* r197 (03-8): recorte/strlen escaneaban un env enorme entero por un 0/1; pasado eso, invalido en rojo como la basura */
        if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; }
        size_t n = e ? strlen(e) : 0;
        while (n && (e[n - 1] == ' ' || e[n - 1] == '\t' || e[n - 1] == '\r' || e[n - 1] == '\n')) n--;
        v = !n || (n == 1 && e[0] == '1') ? 1 : n == 1 && e[0] == '0' ? 0 : -1;
        if (v < 0) { fprintf(stderr, "[dm] [RED] DM_SPARSE3D_STD: want 0 or 1; keeping the default (on)\n"); v = 1; }
        atomic_store_explicit(&on, v, memory_order_release);
    }
    return v;
}
static int sparse3d_tile(unsigned bpb, unsigned *th, unsigned *td) {
    if (bpb == 1 || bpb == 2) { *th = 2; *td = 5; return 1; }
    if (bpb == 4) { *th = 2; *td = 4; return 1; }
    if (bpb == 8 || bpb == 16) { *th = 1; *td = 4; return 1; }
    return 0;
}

// The block height that shapes a sparse texture's 64 KB tiles: the standard one for its block size, or its own when it has a packaged layout or another block size
static unsigned tile_shape_h(const nvn_texdesc *d, unsigned dpl, fmt_t t, unsigned tileH) {
    return dpl == 2 && !pkg_layout(d) && sparse_tile_h(t.bpb) >= 0 ? (unsigned)sparse_tile_h(t.bpb) : tileH;
}
// Offset of level `level` from the start of its layer, and the GOB columns it is laid out with (*gobs, may be NULL)
static uint64_t level_walk(const nvn_texdesc *d, unsigned level, unsigned dpl, uint32_t w, uint32_t h, uint32_t z,
                           unsigned tileH, unsigned tileD, fmt_t t, uint32_t *gobs) {
    uint32_t sx, sy; samples_xy(d->samples, &sx, &sy);
    unsigned sh = tile_shape_h(d, dpl, t, tileH);
    uint32_t tw = 128u >> (sh + tileD); if (!tw) tw = 1;   // GOB columns of a 64 KB tile
    int tiled = sparse_of(d) && !pkg_layout(d);   // still in a sparse texture's tiled levels (a packaged one: byte 1, below)
    if (pkg_tile_w(d)) { tw = 1u << pkg_tile_w(d); tiled = 1; }   // packaged in tiles (pkg_tile_w)
    if (level > 32) level = 32;   /* r115 (03-3) */
    uint64_t off = 0;
    for (unsigned i = 0;; i++) {
        uint64_t lw = blk64(mip64((uint64_t)w * sx, i), t.bw);
        uint64_t lh = dpl >= 2 ? blk64(mip64((uint64_t)h * sy, i), t.bh) : 1;
        uint64_t ld = dpl >= 3 ? mip(z, i) : 1;
        uint64_t lwb = lw * t.bpb;
        unsigned th = adj_tile(tileH, 8, lh > 0xffffffffull ? 0xffffffffu : (uint32_t)lh);
        unsigned td = adj_tile(tileD, 1, (uint32_t)ld);
        uint64_t wg = (lwb + 63) / 64, hg = (lh + 7) / 8;
        tiled = tiled && lwb >= (uint64_t)tw * 64 && lh >= 8ull << sh && ld >= 1ull << tileD;
        if (tiled) wg = (wg + tw - 1) / tw * tw;
        if (i == level) { if (gobs) *gobs = wg > 0xffffffffull ? 0xffffffffu : (uint32_t)wg; return off; }
        uint64_t ht = (hg + (1ull << th) - 1) >> th, dt = (ld + (1ull << td) - 1) >> td;
        uint64_t term = sat_mul(sat_mul(wg, ht), dt);
        unsigned shift = 9 + th + td;
        if (term > UINT64_MAX >> shift || off > UINT64_MAX - (term << shift)) off = UINT64_MAX;
        else off += term << shift;
    }
}
static uint64_t level_offset(const nvn_texdesc *d, unsigned level, unsigned dpl, uint32_t w, uint32_t h, uint32_t z, unsigned tileH, unsigned tileD, fmt_t t) {
    return level_walk(d, level, dpl, w, h, z, tileH, tileD, t, 0);
}
// Bytes of one layer (all levels): a sparse texture's whole 64 KB tiles, a layered texture's layer aligned to its block
static uint64_t layer_bytes(const nvn_texdesc *d, unsigned dpl, int layered, uint32_t w, uint32_t h, uint32_t z, unsigned tileH, unsigned tileD, fmt_t t) {
    uint64_t ls = level_offset(d, levels_of(d), dpl, w, h, z, tileH, tileD, t);   /* r115 (03-3) */
    if (sparse_of(d)) ls = ls > UINT64_MAX - (SPARSE_TILE - 1) ? UINT64_MAX : (ls + SPARSE_TILE - 1) & ~(uint64_t)(SPARSE_TILE - 1);   /* r115 (03-3): saturar, no envolver */
    if (layered) {
        uint64_t hh = blk64(h, t.bh); unsigned th = tileH, td = tileD;
        while (th && hh <= (8ull << (th - 1))) th--;
        while (td && z <= (1u << (td - 1))) td--;
        unsigned sh = th + td + 9; uint64_t g = ls >> sh;
        if (ls != g << sh) ls = g >= UINT64_MAX >> sh ? UINT64_MAX : (g + 1) << sh;
    }
    return ls;
}

void nvn_tex_layout(const nvn_texdesc *d, nvn_texlayout *o) {
    /* r171 (03-4): layout/level_offset/level_gobs/parent_off
     * desreferenciaban d (parent_off via level_run) sin la guarda
     * que r156 puso en las demas entradas de este archivo. */
    if (!o) return;
    if (!d) { memset(o, 0, sizeof *o); o->align = 512; return; }
    fmt_t t = fmt_of(d->format);
    unsigned dpl; int layered; uint32_t w, h, z;
    shape(d, &dpl, &layered, &w, &h, &z);
    uint32_t sx, sy; samples_xy(d->samples, &sx, &sy);
    o->bpb = t.bpb; o->tileH = o->tileD = 0; o->layers = layered ? z : 1;
    if (!t.bpb) { o->size = 0; o->align = 512; o->layer_size = 0; return; }
    if (d->target == 10) {                                            // BUFFER
        o->layer_size = o->size = (uint64_t)t.bpb * d->width;
        o->align = t.bpb == 12 ? 4 : t.bpb; return;
    }
    // LINEAR_RENDER_TARGET (0x40) is linear by itself. Persona 5 Royal creates
    // a 16x16 RGBA8 target with flags 0x44 and stride 128; block-linear sizing
    // returned 1024 instead of 2048 bytes and tripped its surface-memory assertion.
    if (d->flags & 0x50) {                                            // LINEAR or LINEAR_RENDER_TARGET
        o->align = (d->flags & 0x40) ? 128 : 32;
        uint64_t raw = sat_mul(t.bpb, blk64(w, t.bw));   /* r167 (03-5): sat_mul saturado a UINT64_MAX + align-1 envolvia y el stride salia 0/pequeno (tamano imposible como si cupiera); alinear saturando, como layer_bytes r115 */
        uint64_t stride = d->stride ? d->stride : raw > UINT64_MAX - (o->align - 1) ? UINT64_MAX : (raw + o->align - 1) & ~(uint64_t)(o->align - 1);   /* r115 (03-3) */
        o->layer_size = sat_mul(stride, h);               // the driver counts pixel rows, also for block-compressed formats
        /* r190 (03-2): size era una sola capa/slice (array/cubo/3D
         * lineal): el guest reservaba eso y la capa 1+ escribia fuera
         * del pool, como la copia Apple desde r74. */
        o->size = sat_mul(o->layer_size, layered || dpl == 3 ? z : 1);
        if (dpl == 3) o->layer_size = o->size;
        return;
    }
    unsigned tileH = 0, tileD = 0;
    if (pkg_layout(d)) {                                             // packaged byte 0: low nibble block height, high nibble block depth
        unsigned pl = (pkg_layout(d) - 1) & 0xff;
        if (dpl >= 2) tileH = pl & 0xf;
        if (dpl == 3) tileD = pl >> 4;
    } else if (dpl == 2 && sparse_of(d) && sparse_tile_h(t.bpb) >= 0 && blk64((uint64_t)w * sx, t.bw) * t.bpb >= (uint64_t)(128u >> sparse_tile_h(t.bpb)) * 64
               && blk64((uint64_t)h * sy, t.bh) >= 8ull << sparse_tile_h(t.bpb)) tileH = (unsigned)sparse_tile_h(t.bpb);   /* r115 (03-3) */
    else if (dpl == 2) { uint64_t ah = blk64((uint64_t)h * sy, t.bh); tileH = pick_tile(ah > 0x55555555ull ? 0xffffffffu : (uint32_t)(ah * 3 / 16)); }
    else if (dpl == 3 && sparse_of(d) && sparse3d_std_on() && sparse3d_tile(t.bpb, &tileH, &tileD) && blk64(w, t.bw) * t.bpb >= (uint64_t)(128u >> (tileH + tileD)) * 64
             && blk64(h, t.bh) >= 8ull << tileH && z >= 1u << tileD) {}   // the standard 3D tile shape (sparse3d_tile)
    else if (dpl == 3) { tileH = 0; tileD = pick_tile(z > 0xaaaaaaaau ? 0xffffffffu : z + z / 2); }   /* r167 (03-6): z+z/2 envolvia uint32 con profundidad enorme y elegia tileD pequeno; pick_tile solo mira umbrales, saturar el argumento no cambia ningun resultado representable */   // tileH reset (sparse3d_tile may have set it)
    uint64_t ls = layer_bytes(d, dpl, layered, w, h, z, tileH, tileD, t);
    // MINIMAL_LAYOUT (0x200): the driver keeps the automatic block height and depth only when the whole layer (every level, the layer alignment) is no larger than with 1-GOB blocks,
    // else it takes 1-GOB blocks (digitalhivehub's driver sweep, nxnative PR #11: no difference left outside SPARSE). A packaged layout and a sparse texture's tiles keep their own.
    // Tears of the Kingdom's Depths: two 320×320 RGB5A1 / RGB565 textures sit right before mesh data in one resource and take 204,800 bytes each; laid out with the automatic 16 GOBs
    // (245,760 bytes), WriteTexels overwrote the mesh behind them and the terrain came out as huge stretched walls (GitHub issue #183)
    if ((d->flags & 0x200) && !pkg_layout(d) && !sparse_of(d) && (tileH || tileD)) {
        uint64_t one = layer_bytes(d, dpl, layered, w, h, z, 0, 0, t);
        if (one != ls) { tileH = tileD = 0; ls = one; }
    }
    o->tileH = tileH; o->tileD = tileD;
    o->layer_size = ls;
    o->size = layered ? sat_mul(ls, z) : ls;   /* r115 (03-3) */
    o->align = sparse_of(d) ? SPARSE_TILE : 512;
}

uint64_t nvn_tex_level_offset(const nvn_texdesc *d, unsigned level) {
    if (!d) return 0;   /* r171 (03-4) */
    fmt_t t = fmt_of(d->format);
    unsigned dpl; int layered; uint32_t w, h, z;
    shape(d, &dpl, &layered, &w, &h, &z);
    if (!t.bpb || (d->flags & 0x50) || d->target == 10) return 0;
    nvn_texlayout L; nvn_tex_layout(d, &L);
    return level_offset(d, level, dpl, w, h, z, L.tileH, L.tileD, t);
}

// A single-layer, single-sample, block-linear 2D texture (not sparse): its levels are one run of storage, level after level
static int level_run(const nvn_texdesc *d) { return d->target == 1 && !(d->flags & 0x70) && d->samples <= 1 && fmt_of(d->format).bpb; }
static uint32_t dim_at(uint32_t v, unsigned lv) { return v >> lv ? v >> lv : 1; }
static uint64_t level_end(const nvn_texdesc *d, unsigned lv) {   // where level lv's bytes end in a layer
    unsigned n = levels_of(d);   /* r115 (03-3) */
    if (lv + 1 < n) return nvn_tex_level_offset(d, lv + 1);
    nvn_texlayout L; nvn_tex_layout(d, &L); return L.layer_size;
}
int nvn_tex_level_of(const nvn_texdesc *p, const nvn_texdesc *c, uint64_t off, unsigned *k) {
    if (!off || !p || !c || !k || !level_run(p) || !level_run(c) || p->format != c->format) return 0;   /* r156 (03-4): outs/desc nulos desreferenciados */
    unsigned pn = levels_of(p), cn = levels_of(c), kk = 1;   /* r115 (03-3) */
    while (kk < pn && nvn_tex_level_offset(p, kk) < off) kk++;
    if (kk >= pn || nvn_tex_level_offset(p, kk) != off || kk + cn > pn) return 0;
    for (unsigned j = 0; j < cn; j++) {
        unsigned pl = kk + j, ph, pd, ch, cd;
        if (dim_at(p->width, pl) != dim_at(c->width, j) || dim_at(p->height, pl) != dim_at(c->height, j)) return 0;
        uint64_t po = nvn_tex_level_offset(p, pl) - off, co = nvn_tex_level_offset(c, j);
        if (po != co || level_end(c, j) - co > level_end(p, pl) - off - po) return 0;
        nvn_tex_level_tiles(p, pl, &ph, &pd); nvn_tex_level_tiles(c, j, &ch, &cd);
        if (ph != ch || pd != cd || nvn_tex_level_gobs(p, pl) != nvn_tex_level_gobs(c, j)) return 0;
    }
    *k = kk; return 1;
}
uint64_t nvn_tex_parent_off(const nvn_texdesc *c, unsigned k) {
    if (!k || k > 15 || !c || !level_run(c)   /* r171 (03-4) */ || (uint64_t)c->width << k > 65536 || (uint64_t)c->height << k > 65536) return 0;
    nvn_texdesc g = *c; g.width = c->width << k; g.height = c->height << k; g.levels = (c->levels ? c->levels : 1) + k;
    return nvn_tex_level_offset(&g, k);
}

uint32_t nvn_tex_level_gobs(const nvn_texdesc *d, unsigned level) {
    if (!d) return 0;   /* r171 (03-4) */
    fmt_t t = fmt_of(d->format);
    unsigned dpl; int layered; uint32_t w, h, z, g = 0;
    shape(d, &dpl, &layered, &w, &h, &z);
    if (!t.bpb || (d->flags & 0x50) || d->target == 10) return 0;
    nvn_texlayout L; nvn_tex_layout(d, &L);
    level_walk(d, level, dpl, w, h, z, L.tileH, L.tileD, t, &g);
    return g;
}

int nvn_tex_sparse_tiles(const nvn_texdesc *d, uint32_t *tw, uint32_t *th, uint32_t *td) {
    if (!d || !tw || !th || !td) return 0;   /* r156 (03-4) */
    fmt_t t = fmt_of(d->format);
    unsigned dpl; int layered; uint32_t w, h, z;
    shape(d, &dpl, &layered, &w, &h, &z);
    *tw = *th = *td = 0;
    if (!sparse_of(d) || !t.bpb) return 0;
    uint32_t sx, sy; samples_xy(d->samples, &sx, &sy);
    nvn_texlayout L; nvn_tex_layout(d, &L);
    unsigned sh = tile_shape_h(d, dpl, t, L.tileH);
    uint32_t gw = 128u >> (sh + L.tileD); if (!gw) gw = 1;   // GOB columns of a tile, as level_walk
    *tw = gw * 64 / t.bpb * t.bw / sx; *th = dpl >= 2 ? (8u << sh) * t.bh / sy : 1; *td = dpl >= 3 ? 1u << L.tileD : 1;
    unsigned levels = levels_of(d), n = 0;   /* r115 (03-3) */
    for (; n < levels; n++) {   // the same test as level_walk's: a level at least one tile wide, high and deep
        uint64_t lwb = blk64(mip64((uint64_t)w * sx, n), t.bw) * t.bpb, lh = dpl >= 2 ? blk64(mip64((uint64_t)h * sy, n), t.bh) : 1, ld = dpl >= 3 ? mip(z, n) : 1;
        if (lwb < (uint64_t)gw * 64 || lh < 8ull << sh || ld < 1ull << L.tileD) break;
    }
    return (int)n;
}

void nvn_tex_level_tiles(const nvn_texdesc *d, unsigned level, unsigned *tileH, unsigned *tileD) {
    if (!d || !tileH || !tileD) return;   /* r156 (03-4) */
    fmt_t t = fmt_of(d->format);
    unsigned dpl; int layered; uint32_t w, h, z;
    shape(d, &dpl, &layered, &w, &h, &z);
    uint32_t sx, sy; samples_xy(d->samples, &sx, &sy);
    nvn_texlayout L; nvn_tex_layout(d, &L);
    uint64_t lh64 = dpl >= 2 ? blk64(mip64((uint64_t)h * sy, level), t.bh) : 1;   /* r115 (03-3) */
    uint32_t lh = lh64 > 0xffffffffull ? 0xffffffffu : (uint32_t)lh64;
    uint32_t ld = dpl >= 3 ? mip(z, level) : 1;
    *tileH = adj_tile(L.tileH, 8, lh);
    *tileD = adj_tile(L.tileD, 1, ld);
}

int nvn_tbuf_rows(uint64_t n, uint32_t bpb, uint32_t align, uint32_t *w, uint32_t *h, uint32_t *row) {
    /* r156 (03-3): outs nulos, y *h/*row truncaban a uint32_t un n o
     * un align enormes: filas que no cubren n como si cupieran. */
    if (!n || !bpb || !w || !h || !row) return 0;
    if (!align) align = 1;
    uint64_t hh = n / NVN_TBUF_ROW + (n % NVN_TBUF_ROW != 0);   /* r167 (03-4): n cerca de UINT64_MAX envolvia la suma del redondeo y hh salia pequeno, pasando la guarda de truncamiento de r156 (la gemela Apple lo corrigio en r99) */
    if (hh > 0xffffffffull) return 0;
    /* r171 (03-5): *w/*h se escribian antes de validar la fila y el
     * retorno final: un 0 dejaba outs a medias que un llamante
     * podia usar como si cupieran (outs solo tras validar, r129). */
    uint32_t ww = n < NVN_TBUF_ROW ? (uint32_t)n : NVN_TBUF_ROW;
    uint64_t r = (uint64_t)ww * bpb; r = (r + align - 1) / align * align;
    if (r > 0xffffffffull) return 0;
    if (hh != 1 && r != (uint64_t)NVN_TBUF_ROW * bpb) return 0;   // several rows must lie back to back, as the wrapped address assumes
    *w = ww; *h = (uint32_t)hh; *row = (uint32_t)r;
    return 1;
}

size_t nvn_tex_linear_stride(const nvn_texdesc *d, const nvn_texlayout *l, size_t fallback) {
    if (!d || !l) return fallback;   // r29: the Apple copy's guard, missing here
    if (d->stride) return d->stride;
    if (d->height && (d->flags & 0x50)) return (size_t)(l->layer_size / d->height);
    return fallback;
}

int nvn_tex_write_linear(const nvn_texdesc *d, const nvn_texlayout *l, unsigned level, unsigned layer0,
                         int xoffset, int yoffset, int zoffset, int width, int height, int depth,
                         size_t row_stride, uint8_t *dst_base, const uint8_t *src,
                         size_t *out_stride, size_t *out_src_stride,
                         void (*prepare)(void *dst, size_t len)) {
    if (!d || !l || !dst_base || !src) return -1;   // r29: the Apple copy's guard, missing here
    int bw, bh, bpb = nvn_fmt_bpb(d->format, &bw, &bh);
    int nz = depth ? depth : 1;
    if (!bpb || !(d->flags & 0x50) || d->target != 1 || level || layer0 || zoffset || nz != 1 || bw != 1 || bh != 1 ||
        xoffset < 0 || yoffset < 0 || width < 0 || height < 0 ||
        (uint64_t)xoffset + (uint64_t)width > d->width || (uint64_t)yoffset + (uint64_t)height > d->height)
        return -1;
    if (!width || !height) return 0;
    size_t stride = nvn_tex_linear_stride(d, l, 0);
    size_t bytes = (size_t)width * (size_t)bpb, x = (size_t)xoffset * (size_t)bpb;
    size_t src_stride = row_stride ? row_stride : bytes;
    /* r129 (03-7): outs solo tras validar (ver copia Apple). */
    /* r28: mirror of the Apple copy's bounds, missing here: a huge
     * guest stride/offset wrapped dst_off, span and the source
     * extent to small values that passed the size test. */
    if (x + bytes > stride || src_stride < bytes || src_stride > (size_t)1 << 31 ||
        (height > 1 && src_stride > (size_t)PTRDIFF_MAX / (size_t)(height - 1))) return -2;
    size_t dst_off, span;
    if (__builtin_mul_overflow((size_t)yoffset, stride, &dst_off) || __builtin_add_overflow(dst_off, x, &dst_off) ||
        __builtin_mul_overflow((size_t)(height - 1), stride, &span) || __builtin_add_overflow(span, bytes, &span))
        return -2;
    if (span > l->size || dst_off > l->size - span) return -2;
    if (out_stride) *out_stride = stride;   /* r129 (03-7) */
    if (out_src_stride) *out_src_stride = src_stride;
    uint8_t *dst = dst_base + dst_off;
    if (prepare) prepare(dst, span);
    /* r252 (03-3): gemelo de la copia Apple (r149/r150), que esta
     * no tenia: WriteTexels desde la propia memoria de la textura
     * solapaba src/dst y el memcpy por filas embarraba las aun sin
     * leer. Identidad y filas contiguas sin foto; con solape, foto
     * temporal del extent fuente y, sin memoria para ella, memmove
     * por filas en el sentido seguro (parcial con strides
     * distintos, como la copia Apple). */
    if (src == dst && src_stride == stride) return 1;
    if (bytes == stride && bytes == src_stride) { memmove(dst, src, bytes * (size_t)height); return 1; }
    size_t src_span = (size_t)(height - 1) * src_stride + bytes;
    uintptr_t s0 = (uintptr_t)src, d0 = (uintptr_t)dst;
    if (s0 < d0 + span && d0 < s0 + src_span) {
        uint8_t *tmp = malloc(src_span);
        if (tmp) {
            memcpy(tmp, src, src_span);
            for (int y = 0; y < height; y++) memcpy(dst + (size_t)y * stride, tmp + (size_t)y * src_stride, bytes);
            free(tmp);
            return 1;
        }
        if (d0 <= s0) for (int y = 0; y < height; y++) memmove(dst + (size_t)y * stride, src + (size_t)y * src_stride, bytes);
        else for (int y = height - 1; y >= 0; y--) memmove(dst + (size_t)y * stride, src + (size_t)y * src_stride, bytes);
        return 1;
    }
    for (int y = 0; y < height; y++) memcpy(dst + (size_t)y * stride, src + (size_t)y * src_stride, bytes);
    return 1;
}

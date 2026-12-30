// Storage size / alignment / per-level offsets of NVN textures (Tegra X1 block-linear layout).
// The algorithm is ported from deko3d source/dk_image.cpp (zlib license, Copyright (C) 2018-2020 fincs):
//   one GOB = 64 bytes × 8 rows = 512 bytes; the block height (tileH, in GOBs) is picked by 'height×1.5'; levels are accumulated with block alignment.
// The game's packaged textures (SetPackagedTextureLayout) carry 8 bytes of layout parameters: byte 0's low nibble = log2 of the block height (derived by comparing 16 cases
// from the real game, 4 of which differ from the automatic algorithm), its high nibble = log2 of the block depth (3D); when present they take precedence.
// Byte 1's low nibble = log2 of the width alignment in GOBs: the width of a sparse texture's 64 KB tile made explicit, which pads the tiled levels and aligns array layers (packaged_width_log2).
// Linear storage counts pixel rows, also for block-compressed formats. The block depth nibble and the pixel rows were found by digitalhivehub against the original
// NVN driver (nxnative PR #11) and taken from MacNativeGames 3c482a7, with the shapes of t_tex_layout.
#define nvn_fmt_bpb nvn_fmt_bpb_inline   // the header's static inline; the external definition Peanuts' texture code links against is at the end of this file (tanda 32)
#include "nvn_tex.h"
#undef nvn_fmt_bpb
#include <string.h>
#include <stdlib.h>   /* r149 (02-5): malloc/free de la foto temporal, no de rebote */
#include <stdint.h>   /* r149 (02-5): uintptr_t */

typedef nvn_fmt_info fmt_t;   // Bytes per block, block width, block height (for uncompressed formats block width and height = 1)

#define F1(b) { (b), 1, 1 }
#define FB(b, w, h) { (b), (w), (h) }
const nvn_fmt_info g_nvn_fmt_lut[256] = {
    [0x00] = F1(0),
    [0x01 ... 0x04] = F1(1),  [0x05 ... 0x09] = F1(2),  [0x0A ... 0x0C] = F1(4),
    [0x0D ... 0x10] = F1(2),  [0x11 ... 0x15] = F1(4),  [0x16 ... 0x18] = F1(8),
    [0x19 ... 0x1C] = F1(3),  [0x1D ... 0x21] = F1(6),  [0x22 ... 0x24] = F1(12),
    [0x25 ... 0x28] = F1(4),  [0x29 ... 0x2D] = F1(8),  [0x2E ... 0x30] = F1(16),
    [0x31]          = F1(1),  [0x32]          = F1(2),  [0x33 ... 0x35] = F1(4),
    [0x36]          = F1(8),  [0x37 ... 0x38] = F1(4),  [0x39 ... 0x3C] = F1(2),
    [0x3D ... 0x40] = F1(4),
    // DXT / RGTC / BPTC: 4x4 blocks
    [0x41 ... 0x42] = FB(8, 4, 4),  [0x43 ... 0x44] = FB(16, 4, 4),
    [0x45 ... 0x46] = FB(8, 4, 4),  [0x47 ... 0x48] = FB(16, 4, 4),
    [0x49 ... 0x4A] = FB(8, 4, 4),  [0x4B ... 0x50] = FB(16, 4, 4),
    [0x51 ... 0x52] = F1(1),  [0x53 ... 0x54] = F1(2),  [0x55 ... 0x56] = F1(4),
    [0x57 ... 0x58] = F1(2),  [0x59 ... 0x5A] = F1(4),  [0x5B ... 0x5C] = F1(8),
    [0x5D ... 0x5E] = F1(3),  [0x5F ... 0x60] = F1(6),  [0x61 ... 0x62] = F1(12),
    [0x63 ... 0x64] = F1(4),  [0x65 ... 0x66] = F1(8),  [0x67 ... 0x68] = F1(16),
    [0x69 ... 0x6C] = F1(4),  [0x6D ... 0x70] = F1(4),  [0x71 ... 0x75] = F1(8),
    [0x76 ... 0x78] = F1(16),
    // ASTC linear (0x79..0x86) and sRGB (0x87..0x94)
    [0x79] = FB(16,4,4),  [0x7A] = FB(16,5,4),  [0x7B] = FB(16,5,5),  [0x7C] = FB(16,6,5),
    [0x7D] = FB(16,6,6),  [0x7E] = FB(16,8,5),  [0x7F] = FB(16,8,6),  [0x80] = FB(16,8,8),
    [0x81] = FB(16,10,5), [0x82] = FB(16,10,6), [0x83] = FB(16,10,8), [0x84] = FB(16,10,10),
    [0x85] = FB(16,12,10),[0x86] = FB(16,12,12),
    [0x87] = FB(16,4,4),  [0x88] = FB(16,5,4),  [0x89] = FB(16,5,5),  [0x8A] = FB(16,6,5),
    [0x8B] = FB(16,6,6),  [0x8C] = FB(16,8,5),  [0x8D] = FB(16,8,6),  [0x8E] = FB(16,8,8),
    [0x8F] = FB(16,10,5), [0x90] = FB(16,10,6), [0x91] = FB(16,10,8), [0x92] = FB(16,10,10),
    [0x93] = FB(16,12,10),[0x94] = FB(16,12,12),
    [0x95 ... 0x98] = F1(2),  [0x99 ... 0x9C] = F1(4),
    [0x9D ... 0xA1] = F1(0),  [0xA2]          = F1(8),
    [0xA3 ... 0xFF] = F1(0),
};
#undef F1
#undef FB

static inline fmt_t fmt_of(int f) {
    return (unsigned)f < 256u ? g_nvn_fmt_lut[(unsigned)f] : (fmt_t){0, 1, 1};
}

static uint32_t mip(uint32_t s, unsigned l) { if (l >= 32) return 1; s >>= l; return s ? s : 1; }   /* l>=32: shift UB con levels/level del guest sin validar */
static uint32_t blk(uint32_t s, uint32_t b) { return (s + b - 1) / b; }
static unsigned pick_tile(uint32_t gobs) { return gobs >= 16 ? 4 : gobs >= 8 ? 3 : gobs >= 4 ? 2 : gobs >= 2 ? 1 : 0; }
// A packaged layout's width alignment (byte 1's low nibble, log2 GOBs; 0 = none). It pads the tiled levels in level_walk whether or not the texture is SPARSE, and a layered texture's
//   layers align to the whole block times that width (layer_bytes). Bayonetta Origins' 2052x1026 ASTC 6x6 tutorial-card background (byte 0 3, width 4) is 96 GOBs wide, 0x120000 bytes;
//   unpadded (86 GOBs, 0x102000) its rows from the second block row on read the padding, all-zero blocks that ASTC decodes as magenta (a fixed magenta rectangle, PR #2268)
static unsigned packaged_width_log2(const nvn_texdesc *d) {
    return d->pkg_layout ? ((unsigned)(d->pkg_layout - 1) >> 8) & 0xf : 0;
}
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

static void samples_xy(int s, uint32_t *sx, uint32_t *sy) {   /* r74: redondear hacia arriba: 3/16/-1 caían a 1x y el tamaño quedaba corto */
    *sx = *sy = 1;
    if (s >= 8) { *sx = 4; *sy = 2; } else if (s >= 4) *sx = *sy = 2; else if (s >= 2) *sx = 2;
}

// Sparse textures (flag SPARSE, block-linear) are mapped in 64 KB tiles: one row of blocks, 128 GOBs / (block height × block depth) wide. A level at least one tile wide, high and deep
// is laid out with its width padded to whole tiles, so it fills whole tiles; the levels from the first smaller one on form the mip tail, packed as usual from there, and the
// storage is whole tiles, 64 KB aligned. Monster Hunter Rise's streamed textures come pre-swizzled that way in its files and are placed at the level offsets the host reports: laid out unpadded,
// its 1024×1024 ASTC 6×6 textures (48 GOBs wide instead of 43, level 1 at 0x90000 instead of 0x81000) read 2,183 all-zero blocks in level 0 and 3,043 in level 1, which ASTC
// decodes as its error colour (magenta clothes)
// Yoshi's Crafted World ships its streamed textures pre-swizzled in the 64 KB tile shapes below (sparse_tile_h): a 384×384 DXT5 level is 32 GOBs × two 8-GOB block rows (0x40000 bytes, 16-GOB blocks
// gave 0x30000), a 1350×270 BGRA8 one 88 GOBs × three 16-GOB block rows. UE sizes its upload buffer from the host's layout, and the larger level data overran it into the heap
enum { SPARSE_TILE = 0x10000, BIG_PAGE = 0x10000 };
static int sparse_of(const nvn_texdesc *d) { return (d->flags & 0x20) && !(d->flags & 0x50) && d->target != 10; }
static int is_depth_stencil_fmt(int f) { return f >= 0x31 && f <= 0x36; }   // STENCIL8 .. DEPTH32F_STENCIL8
// Block-linear textures with NVN_TEXTURE_FLAGS_COMPRESSIBLE (0x8) whose format takes a hardware compression kind
// (Tegra Maxwell NvKind: depth/stencil 0x31..0x36, or uncompressed 4/8/16-byte color C32/C64/C128; 1- and 2-byte
// color formats such as R8, R16, RG8, RGB565 and block-compressed formats BC/ASTC stay on Generic_16BX2).
static int compressible_of(const nvn_texdesc *d, fmt_t t) {
    if (!(d->flags & 0x8) || (d->flags & 0x50) || d->target == 10 || !t.bpb) return 0;
    if (is_depth_stencil_fmt(d->format)) return 1;
    return t.bw == 1 && t.bh == 1 && (t.bpb == 4 || t.bpb == 8 || t.bpb == 16);
}
// A sparse 2D texture without a packaged layout whose level 0 is at least one tile wide and high takes the block height of its 64 KB tile instead of the automatic one: the tile's shape in blocks is the standard one,
// 256×256 / 256×128 / 128×128 / 128×64 / 64×64 blocks for 1 / 2 / 4 / 8 / 16 bytes per block, so its rows make a block height of 32 / 16 / 16 / 8 / 8 GOBs
// (log2 5 / 4 / 4 / 3 / 3); -1 for other block sizes. OCTOPATH TRAVELER's world map (4096×2048 BC1, 512 block rows) is laid out in 8 GOBs where the automatic rule gives 16:
// read with 16, its 64 KB tiles came out shuffled into a patchwork; its 512×512 RGBA8 sprite sheets read right with 16, and Monster Hunter Rise's packaged ASTC 6×6 (16 bytes
// per block) carry 8. Checked for 4, 8 and 16 bytes per block; the 1- and 2-byte heights follow the same tile shapes. A texture smaller than one tile is all mip tail and keeps the automatic
// height: Yoshi's Crafted World's 192×160 DXT5 loading icon (12 × 5 GOBs) is laid out in 4 GOBs, its 384×384 DXT1 textures (12 GOBs wide, 96 block rows) in 16; read with 8, the icon lost
// its right half and bottom to the padding
static int sparse_tile_h(unsigned bpb) { return bpb == 1 ? 5 : bpb == 2 || bpb == 4 ? 4 : bpb == 8 || bpb == 16 ? 3 : -1; }
// A sparse 3D texture without a packaged layout whose level 0 is at least one tile wide, high and deep takes the standard 3D shape of its 64 KB tile: 64x32x32 / 32x32x32 / 32x32x16 / 32x16x16 / 16x16x16
// blocks for 1 / 2 / 4 / 8 / 16 bytes per block, so its blocks are 4 / 4 / 4 / 2 / 2 GOBs high and 32 / 32 / 16 / 16 / 16 GOBs deep (log2 below; -1 for other block sizes). Metroid Prime Remastered's lighting
// volumes (512x256x368 BC1 and BC6H, streamed around the player) map the same tile indices whatever the host's tile layout says, so its layout is fixed: with this shape BC1's tiles 5-7 and 9-11 of a 16-slice
// slab and BC6H's 10-15 and 18-23 are the same texels (128..512 x 64..192); laid out 1 GOB high they were two different patchworks (GitHub issue #783). Seen for 8 and 16 bytes per block; the others follow the same table
static int sparse_tile_h3(unsigned bpb) { return bpb == 1 || bpb == 2 || bpb == 4 ? 2 : bpb == 8 || bpb == 16 ? 1 : -1; }
static int sparse_tile_d3(unsigned bpb) { return bpb == 1 || bpb == 2 ? 5 : bpb == 4 || bpb == 8 || bpb == 16 ? 4 : -1; }
// The block height that shapes a sparse texture's 64 KB tiles: the standard one for its block size, or its own when it has a packaged layout or another block size
static unsigned tile_shape_h(const nvn_texdesc *d, unsigned dpl, fmt_t t, unsigned tileH) {
    int sh = sparse_tile_h(t.bpb);   /* r183 (02-8): sparse_tile_h pedido en la guarda y otra vez al devolver, por paseo de niveles */
    return dpl == 2 && !d->pkg_layout && sh >= 0 ? (unsigned)sh : tileH;
}
// Offset of level `level` from the start of its layer, and the GOB columns it is laid out with (*gobs, may be NULL)
static uint64_t level_walk(const nvn_texdesc *d, unsigned level, unsigned dpl, uint32_t w, uint32_t h, uint32_t z,
                           unsigned tileH, unsigned tileD, fmt_t t, uint32_t *gobs) {
    uint32_t sx, sy; samples_xy(d->samples, &sx, &sy);
    if (level > 32) level = 32;   /* level guest sin validar: el bucle iteraba level veces (cuelgue); pasado 32 todo es 1x1 */
    unsigned sh = tile_shape_h(d, dpl, t, tileH);
    unsigned pw = packaged_width_log2(d);
    uint32_t tw = pw ? 1u << pw : 128u >> (sh + tileD); if (!tw) tw = 1;   // GOB columns of a tile: the packaged width alignment, else those of a 64 KB tile
    int tiled = sparse_of(d) || pw;   // still in the tiled levels (a sparse texture's, or a packaged layout's with width alignment)
    /* r164 (02-7): w*sx, h*sy, tw*64, 8<<sh y 1<<tileD se
     * recalculaban en cada nivel del paseo. */
    uint32_t wsx = w * sx, hsy = h * sy, tw_bytes = tw * 64, tile_rows = 8u << sh, tile_slices = 1u << tileD;
    uint64_t off = 0;
    for (unsigned i = 0;; i++) {
        uint32_t lw = blk(mip(wsx, i), t.bw);
        uint32_t lh = dpl >= 2 ? blk(mip(hsy, i), t.bh) : 1;
        uint32_t ld = dpl >= 3 ? mip(z, i) : 1;
        uint32_t lwb = lw * t.bpb;
        unsigned th = adj_tile(tileH, 8, lh), td = adj_tile(tileD, 1, ld);
        uint32_t wg = (lwb + 63) / 64, hg = (lh + 7) / 8;
        tiled = tiled && lwb >= tw_bytes && lh >= tile_rows && ld >= tile_slices;
        if (tiled) wg = (wg + tw - 1) / tw * tw;
        if (i == level) { if (gobs) *gobs = wg; return off; }
        uint32_t ht = (hg + (1u << th) - 1) >> th, dt = (ld + (1u << td) - 1) >> td;
        /* wg·ht·dt con cada dimensión en su cota (2^22) envolvía en 64 bits a un tamaño
         * pequeño y el pool quedaba corto: saturar al tamaño imposible, como las dimensiones. */
        uint64_t term;
        if (__builtin_mul_overflow((uint64_t)wg * ht, (uint64_t)dt, &term) || term > (1ull << 62) >> (9 + th + td) ||
            __builtin_add_overflow(off, term << (9 + th + td), &off) || off > (1ull << 62))
            return 1ull << 62;
    }
}
static uint64_t level_offset(const nvn_texdesc *d, unsigned level, unsigned dpl, uint32_t w, uint32_t h, uint32_t z, unsigned tileH, unsigned tileD, fmt_t t) {
    return level_walk(d, level, dpl, w, h, z, tileH, tileD, t, 0);
}
// Bytes of one layer (all levels): a sparse texture's whole 64 KB tiles, a layered texture's layer aligned to its block (to its whole block times the width alignment of a packaged layout with one)
static uint64_t layer_bytes(const nvn_texdesc *d, unsigned dpl, int layered, uint32_t w, uint32_t h, uint32_t z, unsigned tileH, unsigned tileD, fmt_t t) {
    /* levels viene del guest sin validar (SetLevels(int) negativo =
     * uint32 enorme): level_walk iteraba levels veces, cuelgue.
     * Más de 32 niveles no existe (mip llega a 1x1). */
    unsigned levels = d->levels ? d->levels : 1; if (levels > 32) levels = 32;
    uint64_t ls = level_offset(d, levels, dpl, w, h, z, tileH, tileD, t);
    if (sparse_of(d)) ls = (ls + SPARSE_TILE - 1) & ~(uint64_t)(SPARSE_TILE - 1);
    if (layered) {
        uint32_t hh = blk(h, t.bh); unsigned th = tileH, td = tileD;
        while (th && hh <= (8u << (th - 1))) th--;
        while (td && z <= (1u << (td - 1))) td--;
        unsigned pw = packaged_width_log2(d);
        unsigned sh = pw ? pw + tileH + tileD + 9 : th + td + 9; uint64_t g = ls >> sh;
        if (ls != g << sh) ls = (g + 1) << sh;
    }
    return ls;
}

/* r163 (02-3): los ayudantes de nivel (offset/gobs/tiles/sparse)
 * llamaban a nvn_tex_layout entero solo por tileH/tileD: paseo de
 * niveles de layer_bytes (y dos con MINIMAL) por consulta, y
 * deswizzle_geom los encadenaba tres veces. El tile se calcula
 * aqui; devuelve el ls solo si la rama MINIMAL ya tuvo que
 * calcularlo para decidir (UINT64_MAX = aun no, calculalo tu). */
static uint64_t tex_tiles_ls(const nvn_texdesc *d, unsigned dpl, int layered, uint32_t w, uint32_t h, uint32_t z,
                             fmt_t t, uint32_t sx, uint32_t sy, unsigned *tileH_out, unsigned *tileD_out) {
    unsigned tileH = 0, tileD = 0;
    int sparse = sparse_of(d);   /* r183 (02-8): sparse_of (flags/target) en las dos ramas sparse y otra vez en la guarda MINIMAL */
    int sh2 = sparse_tile_h(t.bpb), sh3 = sparse_tile_h3(t.bpb), sd3 = sparse_tile_d3(t.bpb);   /* se pedian hasta tres veces por rama */
    if (d->pkg_layout) {                                              // packaged byte 0: low nibble block height, high nibble block depth
        unsigned pl = (unsigned)(d->pkg_layout - 1) & 0xff;
        /* Nibbles guest hasta 15: deswizzle ya rechaza th/td > 7, pero el layout desplazaba
         * 9+th+td y alineaba capas con ellos, envolviendo el tamaño a uno pequeño. Mismo tope. */
        if (dpl >= 2) tileH = (pl & 0xf) > 7 ? 7 : pl & 0xf;
        if (dpl == 3) tileD = (pl >> 4) > 7 ? 7 : pl >> 4;
    } else if (dpl == 2 && sparse && sh2 >= 0   /* r183 (02-8) */ && blk(w * sx, t.bw) * t.bpb >= (128u >> sh2) * 64
               && blk(h * sy, t.bh) >= 8u << sh2) tileH = (unsigned)sh2;
    else if (dpl == 3 && sparse && sh3 >= 0   /* r183 (02-8) */ && sd3 >= 0 && blk(w * sx, t.bw) * t.bpb >= (128u >> (sh3 + sd3)) * 64
             && blk(h * sy, t.bh) >= 8u << sh3 && z >= 1u << sd3) { tileH = (unsigned)sh3; tileD = (unsigned)sd3; }
    else if (dpl == 2) { uint32_t ah = blk(h * sy, t.bh); tileH = pick_tile(ah * 3 / 16); }
    else if (dpl == 3) tileD = pick_tile(z + z / 2);
    // NVN2 flag 0x2000 explicitly selects one-GOB blocks. MINIMAL_LAYOUT (0x200) takes precedence if both are set:
    // the driver keeps the automatic block height and depth only when the whole layer (every level, the layer alignment) is no larger than with 1-GOB blocks,
    // else it takes 1-GOB blocks (digitalhivehub's driver sweep, nxnative PR #11: no difference left outside SPARSE). A packaged layout and a sparse texture's tiles keep their own.
    // Tears of the Kingdom's Depths: two 320x320 RGB5A1 / RGB565 textures sit right before mesh data in one resource and take 204,800 bytes each; laid out with the automatic 16 GOBs
    // (245,760 bytes), WriteTexels overwrote the mesh behind them and the terrain came out as huge stretched walls (GitHub issue #183)
    uint64_t ls = UINT64_MAX;
    if ((d->flags & 0x2200) && !d->pkg_layout && !sparse && (tileH || tileD)) {   /* r183 (02-8) */
        ls = layer_bytes(d, dpl, layered, w, h, z, tileH, tileD, t);
        uint64_t one = layer_bytes(d, dpl, layered, w, h, z, 0, 0, t);
        if (!(d->flags & 0x200) || one != ls) { tileH = tileD = 0; ls = one; }
    }
    *tileH_out = tileH; *tileD_out = tileD;
    return ls;
}
void nvn_tex_layout(const nvn_texdesc *d, nvn_texlayout *o) {
    if (!d || !o) return;
    fmt_t t = fmt_of(d->format);
    /* Dimensiones guest sin validar: w*sx y lw*bpb en 32 bits
     * envolvían a un tamaño pequeño y el pool quedaba corto para
     * las escrituras. Muy por encima del HW (16K/32K): tamaño
     * imposible, no pequeño. */
    if (d->width > (1u << 22) || d->height > (1u << 22) || d->depth > (1u << 22) || (unsigned)d->target > 10 || d->samples < 0) {   /* r74: target inventado/samples negativo caían a 2D 1x */
        o->bpb = t.bpb; o->tileH = o->tileD = 0; o->layers = 1;
        o->size = o->layer_size = 1ull << 62; o->align = 512; return;
    }
    unsigned dpl; int layered; uint32_t w, h, z;
    shape(d, &dpl, &layered, &w, &h, &z);
    uint32_t sx, sy; samples_xy(d->samples, &sx, &sy);
    unsigned t_bpb = t.bpb;   /* r186 (02-9): t.bpb/d->flags y o->align/layer_size/size releidos por rama de layout */
    o->bpb = t_bpb; o->tileH = o->tileD = 0; o->layers = layered ? z : 1;
    if (!t_bpb) { o->size = 0; o->align = 512; o->layer_size = 0; return; }
    if (d->target == 10) {                                            // BUFFER
        o->layer_size = o->size = (uint64_t)t_bpb * d->width;
        o->align = t_bpb == 12 ? 4 : t_bpb; return;
    }
    // LINEAR_RENDER_TARGET (0x40) is linear by itself. Persona 5 Royal creates
    // a 16x16 RGBA8 target with flags 0x44 and stride 128; block-linear sizing
    // returned 1024 instead of 2048 bytes and tripped its surface-memory assertion.
    unsigned d_flags = d->flags;   /* r186 (02-9) */
    if (d_flags & 0x50) {                                            // LINEAR or LINEAR_RENDER_TARGET
        uint32_t align = (d_flags & 0x40) ? 128 : 32; o->align = align;
        uint32_t min_stride = (t_bpb * blk(w, t.bw) + align - 1) & ~(align - 1);
        uint32_t stride = d->stride > min_stride ? d->stride : min_stride;   /* r74: stride menor que la fila infracontaba */
        uint64_t layer_size = (uint64_t)stride * h; o->layer_size = layer_size;               // the driver counts pixel rows, also for block-compressed formats
        /* r74: size era solo una capa (array/cubo) o una slice (3D): el guest
         * reservaba eso y la capa 1+ escribía fuera del pool. */
        uint64_t nl = layered || dpl == 3 ? z : 1;
        uint64_t size = layer_size > (1ull << 62) / nl ? 1ull << 62 : layer_size * nl; o->size = size;
        if (dpl == 3) o->layer_size = size;
        return;
    }
    unsigned tileH, tileD;
    uint64_t ls = tex_tiles_ls(d, dpl, layered, w, h, z, t, sx, sy, &tileH, &tileD);   /* r163 (02-3) */
    if (ls == UINT64_MAX) ls = layer_bytes(d, dpl, layered, w, h, z, tileH, tileD, t);
    o->tileH = tileH; o->tileD = tileD;
    o->layer_size = ls;
    /* ls·capas envolvía con capas guest enormes: tamaño imposible, no pequeño. */
    o->size = layered ? (ls > (1ull << 62) / z ? 1ull << 62 : ls * z) : ls;
    o->align = sparse_of(d) ? SPARSE_TILE : 512;
    // Compressible memory kinds align total storage size and offset to the 64 KiB big-page boundary
    // (deko3d source/dk_image.cpp:472-479). Layer stride (layer_size) stays unpadded for array views.
    // STEINS;GATE ELITE (0100F160092D2000, SDK 5.4.0) asserts m_BuffSize == size on a 960x540 RGBA8
    // COMPRESSIBLE render target (0x258000 rounded up to 0x260000; GitHub issue #4406).
    if (compressible_of(d, t)) {
        uint64_t size = o->size; o->size = (size + BIG_PAGE - 1) & ~(uint64_t)(BIG_PAGE - 1);   /* r186 (02-9) */
        o->align = BIG_PAGE;
    }
}

uint64_t nvn_tex_data_size(const nvn_texlayout *l) {
    if (!l) return 0;
    uint64_t size = l->size, n;   /* r187 (02-9): l->size leido en el overflow y dos veces en el minimo */
    if (__builtin_mul_overflow(l->layer_size, (uint64_t)l->layers, &n)) return size;   /* envolvía a un tamaño pequeño */
    return n < size ? n : size;
}

static int dims_ok(const nvn_texdesc *d) { return d->width <= (1u << 22) && d->height <= (1u << 22) && d->depth <= (1u << 22); }
/* r124 (03-4): el layout rechazaba target inventado/samples negativo
 * con tamano imposible, pero los ayudantes de nivel solo miraban
 * dims_ok: shape() caia a 2D y samples_xy a 1x, y devolvian offsets
 * finitos que no describian la textura rechazada. La misma puerta. */
static int desc_ok(const nvn_texdesc *d) { return dims_ok(d) && (unsigned)d->target <= 10 && d->samples >= 0; }
uint64_t nvn_tex_level_offset(const nvn_texdesc *d, unsigned level) {
    if (!d) return 0;
    if (!desc_ok(d)) return 1ull << 62;   /* w*sx envolvía antes de la cota del layout: offset imposible, no pequeño; r124 (03-4) */
    fmt_t t = fmt_of(d->format);
    unsigned dpl; int layered; uint32_t w, h, z;
    shape(d, &dpl, &layered, &w, &h, &z);
    if (!t.bpb || (d->flags & 0x50) || d->target == 10) return 0;
    unsigned tileH, tileD; uint32_t sx, sy; samples_xy(d->samples, &sx, &sy);
    (void)tex_tiles_ls(d, dpl, layered, w, h, z, t, sx, sy, &tileH, &tileD);   /* r163 (02-3) */
    return level_offset(d, level, dpl, w, h, z, tileH, tileD, t);
}

uint32_t nvn_tex_level_gobs(const nvn_texdesc *d, unsigned level) {
    if (!d || !desc_ok(d)) return 0;   /* idem: gobs envueltos alimentaban la geometría de copia; r124 (03-4) */
    fmt_t t = fmt_of(d->format);
    unsigned dpl; int layered; uint32_t w, h, z, g = 0;
    shape(d, &dpl, &layered, &w, &h, &z);
    if (!t.bpb || (d->flags & 0x50) || d->target == 10) return 0;
    unsigned tileH, tileD; uint32_t sx, sy; samples_xy(d->samples, &sx, &sy);
    (void)tex_tiles_ls(d, dpl, layered, w, h, z, t, sx, sy, &tileH, &tileD);   /* r163 (02-3) */
    level_walk(d, level, dpl, w, h, z, tileH, tileD, t, &g);
    return g;
}

int nvn_tex_sparse_tiles(const nvn_texdesc *d, uint32_t *tw, uint32_t *th, uint32_t *td) {
    if (!d || !tw || !th || !td) return 0;
    fmt_t t = fmt_of(d->format);
    unsigned dpl; int layered; uint32_t w, h, z;
    shape(d, &dpl, &layered, &w, &h, &z);
    *tw = *th = *td = 0;
    __auto_type t_bpb = t.bpb; __auto_type t_bw = t.bw; __auto_type t_bh = t.bh; /* r212 (02-2): separados, neutro si nvn_fmt_info no diera el mismo tipo a los tres */   /* r187 (02-8): t.bpb comparado seis veces y t.bw/t.bh releidos en *tw/*th y por nivel */
    if (!sparse_of(d) || !t_bpb || !desc_ok(d)) return 0;   /* w*sx del bucle envolvía; r124 (03-4) */
    if (t_bpb != 1 && t_bpb != 2 && t_bpb != 4 && t_bpb != 8 && t_bpb != 16) return 0;   /* r110: bpb 3/6/12 truncaba *tw (o lo dejaba en 0) describiendo un tile que no es el de 64 KB */
    uint32_t sx, sy; samples_xy(d->samples, &sx, &sy);
    unsigned tileH, tileD;
    (void)tex_tiles_ls(d, dpl, layered, w, h, z, t, sx, sy, &tileH, &tileD);   /* r163 (02-3) */
    unsigned sh = tile_shape_h(d, dpl, t, tileH);
    uint32_t gw = 128u >> (sh + tileD); if (!gw) gw = 1;   // GOB columns of a tile, as level_walk
    *tw = gw * 64 / t_bpb * t_bw / sx; *th = dpl >= 2 ? (8u << sh) * t_bh / sy : 1; *td = dpl >= 3 ? 1u << tileD : 1;   /* r187 (02-8) */
    unsigned levels = d->levels ? d->levels : 1, n = 0; if (levels > 32) levels = 32;
    /* r184 (02-8): w*sx, h*sy, gw*64, 8<<sh y 1<<tileD recalculados por nivel */
    uint32_t wsx = w * sx, hsy = h * sy, gw_bytes = gw * 64, tile_rows = 8u << sh, tile_slices = 1u << tileD;
    for (; n < levels; n++) {   // the same test as level_walk's: a level at least one tile wide, high and deep
        uint32_t lwb = blk(mip(wsx, n), t_bw) * t_bpb, lh = dpl >= 2 ? blk(mip(hsy, n), t_bh) : 1, ld = dpl >= 3 ? mip(z, n) : 1;   /* r187 (02-8) */
        if (lwb < gw_bytes || lh < tile_rows || ld < tile_slices) break;
    }
    return (int)n;
}

void nvn_tex_level_tiles(const nvn_texdesc *d, unsigned level, unsigned *tileH, unsigned *tileD) {
    if (!d || !tileH || !tileD) return;
    if (!desc_ok(d)) { *tileH = *tileD = 0; return; }   /* h*sy envolvía; r124 (03-4) */
    fmt_t t = fmt_of(d->format);
    unsigned dpl; int layered; uint32_t w, h, z;
    shape(d, &dpl, &layered, &w, &h, &z);
    uint32_t sx, sy; samples_xy(d->samples, &sx, &sy);
    unsigned th0, td0;
    (void)tex_tiles_ls(d, dpl, layered, w, h, z, t, sx, sy, &th0, &td0);   /* r163 (02-3) */
    uint32_t lh = dpl >= 2 ? blk(mip(h * sy, level), t.bh) : 1;
    uint32_t ld = dpl >= 3 ? mip(z, level) : 1;
    *tileH = adj_tile(th0, 8, lh);
    *tileD = adj_tile(td0, 1, ld);
}

int nvn_tbuf_rows(uint64_t n, uint32_t bpb, uint32_t align, uint32_t *w, uint32_t *h, uint32_t *row) {
    if (!n || !bpb || !w || !h || !row) return 0;
    if (!align) align = 1;
    uint64_t hh = n / NVN_TBUF_ROW + (n % NVN_TBUF_ROW != 0);   /* r99: n cerca de UINT64_MAX envolvía la suma y hh salía pequeño, pasando la guarda de truncamiento */
    if (hh > 0xffffffffull) return 0;   /* *h truncaba a una altura pequeña para un buffer enorme */
    /* r124 (03-4): *w/*h se escribian antes de comprobar la fila: en
     * el fallo quedaban salidas a medias que un llamante podia usar.
     * Todo en locales; las salidas solo en el exito. */
    uint32_t ww = n < NVN_TBUF_ROW ? (uint32_t)n : NVN_TBUF_ROW;
    uint64_t r = (uint64_t)ww * bpb; r = (r + align - 1) / align * align;
    if (r > 0xffffffffull) return 0;   /* align guest enorme: *row truncaba */
    if (hh != 1 && r != (uint64_t)NVN_TBUF_ROW * bpb) return 0;   // several rows must lie back to back, as the wrapped address assumes
    *w = ww; *h = (uint32_t)hh; *row = (uint32_t)r;
    return 1;
}

// NVN storage class (NVNstorageClass): the GPU page-table storage kind with bit 8 (0x100) set.
// 0x100 is NVN_STORAGE_CLASS_BUFFER (pitch-linear: BUFFER target, LINEAR and LINEAR_RENDER_TARGET).
// On Maxwell (NVN1, nvn2 == 0), pitch-linear (0x100) and non-compressible block-linear (0x1FE = 0x100 | NV_MMU_PTE_KIND_GENERIC_16BX2) are separate storage classes.
// On Ampere (NVN2 / Switch 2, nvn2 != 0), Turing/Ampere unified pitch and non-compressible block-linear into generic memory (NVN_STORAGE_CLASS_BUFFER = 0x100):
// ELDEN RING Tarnished Edition routes storage class 0x100 to its 2176 MB main pool and everything else (other than the probe class) to dedicated COMPRESSIBLE pools (main+0x2eec11c);
// separating non-compressible block-linear from 0x100 on NVN2 left the 2176 MB pool unused and overflowed the 512 MB fallback pool on world load.
// Compressible textures (NVN_TEXTURE_FLAGS_COMPRESSIBLE) take distinct classes by depth/stencil format or color bytes-per-block and sample count.
int nvn_tex_storage_class(const nvn_texdesc *d, int nvn2) {
    if (!d || !desc_ok(d)) return 0x100;   /* r124 (03-4): target inventado/samples negativo caian a una clase compressible */
    int d_format = d->format, d_samples = d->samples;   /* r184 (02-9): format/samples releidos en fmt, ms y la clase depth/stencil */
    if (d->target == 0xA || (d->flags & 0x50)) return 0x100;   // NVN_STORAGE_CLASS_BUFFER (BUFFER target, LINEAR, LINEAR_RENDER_TARGET)
    fmt_t t = fmt_of(d_format);
    if (!compressible_of(d, t)) return nvn2 ? 0x100 : 0x1FE;   // Ampere NVN2 unifies non-compressible with 0x100; Maxwell NVN1 uses GENERIC_16BX2 (0x1FE)
    int ms = d_samples >= 8 ? 3 : d_samples >= 4 ? 2 : d_samples >= 2 ? 1 : 0;
    if (is_depth_stencil_fmt(d_format)) return 0x120 + (d_format - 0x31) * 4 + ms;
    return 0x140 + (t.bpb & 0x1F) * 4 + ms;
}

// Peanuts' external forms (its nvn_tex.c is the duplicate this file replaces, tanda 32): the format table above is the same one, and the linear write is
// portable as it stands -- it reads only format/flags/target/width/height/stride and the layout's size/layer_size, at identical offsets in both trees.
int nvn_fmt_bpb(int format, int *bw, int *bh) { fmt_t t = fmt_of(format); if (bw) *bw = t.bw; if (bh) *bh = t.bh; return t.bpb; }

size_t nvn_tex_linear_stride(const nvn_texdesc *d, const nvn_texlayout *l, size_t fallback) {
    if (!d || !l) return fallback;
    /* r108: el layout dimensiona con max(stride guest, fila mínima
     * alineada); devolver el guest corto dejaba layout y escritura
     * describiendo superficies distintas (rechazo o filas solapadas).
     * El mismo max, con la misma fila mínima que nvn_tex_layout. */
    int d_flags = d->flags; size_t d_stride = d->stride;   /* r185 (02-10): d->flags/stride/height releidos en cada rama del stride lineal */
    if (d_flags & 0x50) {
        fmt_t t = fmt_of(d->format);
        if (t.bpb && dims_ok(d)) {   /* sin cota, bpb*blk(w) envolvía como en el layout */
            unsigned dpl; int layered; uint32_t w, h, z;
            shape(d, &dpl, &layered, &w, &h, &z);
            uint32_t align = (d_flags & 0x40) ? 128 : 32;
            uint32_t min_stride = (t.bpb * blk(w, t.bw) + align - 1) & ~(align - 1);
            return d_stride > min_stride ? d_stride : min_stride;
        }
    }
    if (d->height && (d_flags & 0x50)) return (size_t)(l->layer_size / d->height);
    if (d_stride) return d_stride;
    return fallback;
}

int nvn_tex_write_linear(const nvn_texdesc *d, const nvn_texlayout *l, unsigned level, unsigned layer0,
                         int xoffset, int yoffset, int zoffset, int width, int height, int depth,
                         size_t row_stride, uint8_t *dst_base, const uint8_t *src,
                         size_t *out_stride, size_t *out_src_stride,
                         void (*prepare)(void *dst, size_t len)) {
    if (!d || !l || !dst_base || !src) return -1;
    int bw, bh, bpb = nvn_fmt_bpb(d->format, &bw, &bh);
    int nz = depth ? depth : 1;
    /* r135 (02-8): samples negativo/dimensiones fuera de cota: el
     * layout da tamano imposible y la escritura pasaba su chequeo de
     * span contra ese tamano; misma puerta desc_ok que los demas. */
    if (!desc_ok(d) || !bpb || !(d->flags & 0x50) || d->target != 1 || level || layer0 || zoffset || nz != 1 || bw != 1 || bh != 1 ||
        xoffset < 0 || yoffset < 0 || width < 0 || height < 0 ||
        (uint64_t)xoffset + (uint64_t)width > d->width || (uint64_t)yoffset + (uint64_t)height > d->height)
        return -1;
    if (!width || !height) return 0;
    size_t stride = nvn_tex_linear_stride(d, l, 0);
    size_t bytes = (size_t)width * (size_t)bpb, x = (size_t)xoffset * (size_t)bpb;
    size_t src_stride = row_stride ? row_stride : bytes;
    /* r129 (03-7): los outs se escribian antes de validar y un -2
     * los dejaba a medias (el llamante los loguea como si fueran los
     * strides de la escritura rechazada). Solo al pasar todo. */
    if (x + bytes > stride || src_stride < bytes || src_stride > (size_t)1 << 31 ||
        (height > 1 && src_stride > (size_t)PTRDIFF_MAX / (size_t)(height - 1))) return -2;   /* stride guest absurdo: src+y·stride envolvía (r28: y el extent entero) */
    size_t dst_off, span;
    if (__builtin_mul_overflow((size_t)yoffset, stride, &dst_off) || __builtin_add_overflow(dst_off, x, &dst_off) ||
        __builtin_mul_overflow((size_t)(height - 1), stride, &span) || __builtin_add_overflow(span, bytes, &span))
        return -2;   /* stride/offset grandes envolvían dst_off y span a valores pequeños */
    if (span > l->size || dst_off > l->size - span) return -2;
    if (out_stride) *out_stride = stride;
    if (out_src_stride) *out_src_stride = src_stride;
    uint8_t *dst = dst_base + dst_off;
    if (prepare) prepare(dst, span);
    /* r150 (02-5): escritura sobre si misma con el mismo stride
     * (guest-en-sitio exacto) copiaba toda la superficie a una
     * foto temporal para dejarla igual; y con filas contiguas en
     * ambos lados, un memmove entero en vez de uno por fila
     * (memmove ya resuelve el solape de r149). */
    if (src == dst && src_stride == stride) return 1;
    if (bytes == stride && bytes == src_stride) { memmove(dst, src, bytes * (size_t)height); return 1; }
    /* r149 (02-5): src es puntero guest y dst el almacenamiento de
     * la textura: WriteTexels desde la propia memoria de la
     * textura (guest-en-sitio, desplazamiento in-place) solapaba
     * src/dst y memcpy con solape es UB y embarraba filas. Con
     * solape, foto temporal del extent fuente; sin memoria para
     * ella, memmove por filas en el sentido seguro (parcial: con
     * strides distintos el embarrado entre filas puede quedar). */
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

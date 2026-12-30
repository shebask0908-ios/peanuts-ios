//     (x%64/32)·256 + (y%8/2)·64 + (x%32/16)·32 + (y%2)·16 + x%16
// Tegra X1 block-linear layout (public descriptions: deko3d / Ryujinx BlockLinearLayout):
//   GOB = 64 bytes × 8 rows = 512 bytes; offset of (x byte, y row) within a GOB =
//     (x%64/32)·256 + (y%8/2)·64 + (x%32/16)·32 + (y%2)·16 + x%16
//   The Switch 2 (NVN2) orders a GOB's 16-byte pieces otherwise: (x%64/32)·256 + (y%8/4)·128 + (x%32/16)·64 + (y%4/2)·32 + (y%2)·16 + x%16 (nvn_gob_order)
//   block = 1 GOB wide × 2^tileH GOBs high × 2^tileD GOBs deep, ordered y first then z within a block; blocks fill the level in x → y → z row-major order.
// Level / layer start offsets and the actual block height and block depth of this level come from nvn_tex.c; here we only do intra-level addressing and copying.
#include "nvn_deswizzle.h"
#include <string.h>

static uint32_t gob_off(uint32_t x, uint32_t y, int switch2) {
    if (switch2) return (x % 64 / 32) * 256 + (y % 8 / 4) * 128 + (x % 32 / 16) * 64 + (y % 4 / 2) * 32 + (y % 2) * 16 + x % 16;
    return (x % 64 / 32) * 256 + (y % 8 / 2) * 64 + (x % 32 / 16) * 32 + (y % 2) * 16 + x % 16;
}

// Byte offsets of a 16-byte segment in a GOB, split into its column and row.
typedef struct { uint16_t x[4], y[8]; } gob_segments;
static const gob_segments g_segments[2] = {
    {{0, 32, 256, 288}, {0, 16, 64, 80, 128, 144, 192, 208}},
    {{0, 64, 256, 320}, {0, 16, 32, 48, 128, 144, 160, 176}},
};

// Copy one row using constant-sized operations, leaving a short segment only at a clipped edge.
static inline void move_bl_row(uint8_t *bl, uint8_t *lin, uint32_t bytes, uint64_t block, const uint16_t x[4], int to_linear) {
    uint32_t nfull = bytes >> 4, tail = bytes & 15;
    if (to_linear) {
        for (uint32_t j = 0; j < nfull; j++) memcpy(lin + (j << 4), bl + (j >> 2) * block + x[j & 3], 16);
        if (tail) memcpy(lin + (nfull << 4), bl + (nfull >> 2) * block + x[nfull & 3], tail);
    } else {
        for (uint32_t j = 0; j < nfull; j++) memcpy(bl + (j >> 2) * block + x[j & 3], lin + (j << 4), 16);
        if (tail) memcpy(bl + (nfull >> 2) * block + x[nfull & 3], lin + (nfull << 4), tail);
    }
}

uint64_t nvn_bl_offset(uint32_t x, uint32_t y, uint32_t z, uint32_t row_bytes, uint32_t rows, unsigned th, unsigned td, int switch2) {
    if (th > 7 || td > 7) return UINT64_MAX;   /* r109: 0 es un offset valido; th/td imposibles saturan como el overflow de abajo */
    uint32_t bh = 1u << th, bd = 1u << td;
    uint64_t gobs_x = ((uint64_t)row_bytes + 63) / 64, blocks_y = ((uint64_t)rows + 8 * bh - 1) / (8 * bh);
    uint64_t block = 512ull * bh * bd;                                  // bytes in one block
    uint64_t total;
    if (__builtin_mul_overflow(gobs_x, blocks_y, &total) || __builtin_mul_overflow(total, block, &total)) return UINT64_MAX;   // r33: wrapped to a small offset inside the texture; callers are geom-bounded, saturation at least never aliases
    /* r109: total solo acotaba una capa; (z/bd)*total y las sumas
     * envolvian con x/y/z fuera de la superficie a un offset pequeno
     * dentro de la textura. Todo termino con overflow saturado. */
    uint64_t off, term;
    if (__builtin_mul_overflow((uint64_t)(z / bd), total, &off)) return UINT64_MAX;
    if (__builtin_mul_overflow((uint64_t)(y / (8 * bh)) * gobs_x, block, &term) || __builtin_add_overflow(off, term, &off)) return UINT64_MAX;
    if (__builtin_mul_overflow((uint64_t)(x / 64), block, &term) || __builtin_add_overflow(off, term, &off)) return UINT64_MAX;
    term = ((uint64_t)(z % bd) * bh + (y % (8 * bh)) / 8) * 512ull + gob_off(x, y, switch2);
    if (__builtin_add_overflow(off, term, &off)) return UINT64_MAX;
    return off;
}

static uint32_t mip(uint32_t s, unsigned l) { if (l >= 32) return 1; s >>= l; return s ? s : 1; }   /* l>=32: shift UB con levels/level del guest sin validar */

// Geometry of this level: width-in-blocks byte count, block row count, slice count, and where this level and layer starts in storage; returns -1 for unsupported textures
int nvn_deswizzle_geom_gobs_layout(const nvn_texdesc *d, const nvn_texlayout *layout, unsigned level, unsigned layer,
                                   uint32_t *row_bytes, uint32_t *rows, uint32_t *slices, uint64_t *base, unsigned *th, unsigned *td, uint32_t *bpb, uint32_t *gobs) {   /* r182 (02-10) */
    /* r196 (03-10): un fallo dejaba salidas del nivel anterior o a medias (bpb/rows/slices ya escritos); limpias al entrar, como tile con wb/rows. */
    if (row_bytes) *row_bytes = 0;
    if (rows) *rows = 0;
    if (slices) *slices = 0;
    if (base) *base = 0;
    if (th) *th = 0;
    if (td) *td = 0;
    if (bpb) *bpb = 0;
    if (gobs) *gobs = 0;
    if (!d || !row_bytes || !rows || !slices || !base || !th || !td || !bpb) return -1;   /* r163 (02-4) */
    /* r183 (02-9): target/levels/dimensiones releidos en la guarda,
     * one_d, los mip y slices, por encode/move de textura */
    int target = d->target; unsigned levels = d->levels;
    uint32_t dw = d->width, dh = d->height, dd = d->depth;
    if ((unsigned)target > 10 || target == 5 || target == 6 || target == 10 || (d->flags & 0x50) || d->samples < 0 || d->samples > 1) return -1;   // r74: target inventado / samples negativo pasaban como 2D 1x; MS / BUFFER / LINEAR
    /* Misma cota que nvn_tex_layout: sin ella rows/slices guest enormes hacían iterar
     * move/region/visit fuera de los buffers aunque el layout diera tamaño imposible. */
    if (dw > (1u << 22) || dh > (1u << 22) || dd > (1u << 22)) return -1;
    int bw, bh; *bpb = (uint32_t)nvn_fmt_bpb(d->format, &bw, &bh);
    if (!*bpb || level >= (levels ? (levels > 32 ? 32 : levels) : 1)) return -1;
    nvn_texlayout L; if (layout) L = *layout; else nvn_tex_layout(d, &L);   /* r182 (02-10): layout del llamante si ya lo calculo */
    if (layer >= L.layers || L.size >= (1ull << 62)) return -1;   /* tamaño imposible: base/total envolverían */
    int one_d = target == 0 || target == 3;   /* r183 (02-9) */
    uint32_t w = mip(dw, level), h = one_d ? 1 : mip(dh, level);
    *slices = target == 2 ? mip(dd ? dd : 1, level) : 1;
    { uint64_t rb = ((uint64_t)w + bw - 1) / bw * *bpb;
      if (rb > 0xffffffffull) return -1;   /* row_bytes envolvía en 32 bits */
      *row_bytes = (uint32_t)rb; }
    *rows = (h + bh - 1) / bh;
    *base = (uint64_t)layer * L.layer_size + nvn_tex_level_offset(d, level);
    nvn_tex_level_tiles(d, level, th, td);
    if (gobs) *gobs = nvn_tex_level_gobs(d, level);   /* r163 (02-4) */
    /* th/td vienen de nibbles del descriptor guest (pkg_layout):
     * sin cota, 1u<<th con th>=32 es UB en todos los move/region. */
    if (*th > 7 || *td > 7) return -1;
    return 0;
}

int nvn_deswizzle_geom_gobs(const nvn_texdesc *d, unsigned level, unsigned layer,
                            uint32_t *row_bytes, uint32_t *rows, uint32_t *slices, uint64_t *base, unsigned *th, unsigned *td, uint32_t *bpb, uint32_t *gobs) {
    return nvn_deswizzle_geom_gobs_layout(d, NULL, level, layer, row_bytes, rows, slices, base, th, td, bpb, gobs);   /* r182 (02-10): wrapper para el resto de llamantes */
}
int nvn_deswizzle_geom(const nvn_texdesc *d, unsigned level, unsigned layer,
                       uint32_t *row_bytes, uint32_t *rows, uint32_t *slices, uint64_t *base, unsigned *th, unsigned *td, uint32_t *bpb) {
    return nvn_deswizzle_geom_gobs(d, level, layer, row_bytes, rows, slices, base, th, td, bpb, NULL);   /* r163 (02-4) */
}
static int move(const nvn_texdesc *d, unsigned level, unsigned layer, uint8_t *bl, uint64_t bl_at, uint8_t *lin, size_t pitch, int to_linear) {   // bl: the storage from byte bl_at on
    if (!bl || !lin) return -1;
    uint32_t row_bytes, rows, slices, bpb, gobs; uint64_t base; unsigned th, td;
    if (nvn_deswizzle_geom_gobs(d, level, layer, &row_bytes, &rows, &slices, &base, &th, &td, &bpb, &gobs)) return -1;   /* r163 (02-4) */
    if (pitch < row_bytes || base < bl_at) return -1;
    if (rows && slices && pitch > SIZE_MAX / ((size_t)slices * rows)) return -1;   // r33: (z*rows+y)*pitch wrapped onto an earlier row
    bl += base - bl_at; uint32_t lb = gobs * 64;   // the row as laid out (padded in the tiled levels of a sparse texture or a packaged layout with width alignment)
    if (lb < row_bytes) lb = row_bytes;
    // Slice and row offsets are shared by every segment in the row.
    const gob_segments *gob = &g_segments[nvn_gob_order(d) != 0];
    uint32_t bh = 1u << th, bd = 1u << td;
    uint64_t block = 512ull * bh * bd, gobs_x = (uint64_t)(lb + 63) >> 6, blocks_y = ((uint64_t)rows + 8 * bh - 1) >> (3 + th);
    /* r164 (02-6): gobs_x*blocks_y*block y gobs_x*block se
     * remultiplicaban por slice/fila (idem region/visit). */
    uint64_t slice_stride = gobs_x * blocks_y * block, block_row_stride = gobs_x * block;
    for (uint32_t z = 0; z < slices; z++) {
        uint64_t zb = (uint64_t)(z >> td) * slice_stride + (uint64_t)(z & (bd - 1)) * bh * 512;
        for (uint32_t y = 0; y < rows; y++) {
            uint64_t p = (uint64_t)(y >> (3 + th)) * block_row_stride + (uint64_t)((y & (8 * bh - 1)) >> 3) * 512 + gob->y[y & 7];
            uint8_t *row = lin + ((size_t)z * rows + y) * pitch;
            move_bl_row(bl + zb + p, row, row_bytes, block, gob->x, to_linear);
        }
    }
    return 0;
}

int nvn_deswizzle(const nvn_texdesc *d, unsigned level, unsigned layer, const void *src, void *dst, size_t dst_pitch) {
    return move(d, level, layer, (uint8_t *)src, 0, (uint8_t *)dst, dst_pitch, 1);
}

int nvn_deswizzle_region(const nvn_texdesc *d, unsigned level, unsigned layer, const void *src, uint32_t x0, uint32_t y0, uint32_t z0,
                         uint32_t wb, uint32_t hb, uint32_t nz, void *dst, size_t pitch, size_t image) {
    if (!src || !dst) return -1;
    uint32_t row_bytes, rows, slices, bpb, gobs; uint64_t base; unsigned th, td;
    if (nvn_deswizzle_geom_gobs(d, level, layer, &row_bytes, &rows, &slices, &base, &th, &td, &bpb, &gobs)) return -1;   /* r163 (02-4) */
    if (x0 > row_bytes || wb > row_bytes - x0 || y0 > rows || hb > rows - y0 || z0 > slices || nz > slices - z0 || (hb > 1 && pitch < wb)) return -1;
    /* r95: pitch e image pasaban por separado y su suma envolvía el destino
     * (hb=nz=2, pitch=image=SIZE_MAX/2). Se acota el extent entero. */
    { size_t rs = 0, ss = 0;
      if ((hb > 1 && __builtin_mul_overflow((size_t)(hb - 1), pitch, &rs)) || (nz > 1 && __builtin_mul_overflow((size_t)(nz - 1), image, &ss)) ||
          rs > SIZE_MAX - wb || ss > SIZE_MAX - wb - rs) return -1;
      /* r110: extent sin envolver no basta: con image menor que el
       * span de una slice, la slice siguiente pisaba la anterior. */
      if (nz > 1 && image < rs + wb) return -1; }
    const uint8_t *bl = (const uint8_t *)src + base;
    uint32_t lb = gobs * 64;   // the row as laid out (move); r163 (02-4)
    if (lb < row_bytes) lb = row_bytes;
    const gob_segments *gob = &g_segments[nvn_gob_order(d) != 0];
    uint32_t bh = 1u << th, bd = 1u << td;
    uint64_t block = 512ull * bh * bd, gobs_x = (uint64_t)(lb + 63) >> 6, blocks_y = ((uint64_t)rows + 8 * bh - 1) >> (3 + th);
    uint64_t slice_stride = gobs_x * blocks_y * block, block_row_stride = gobs_x * block;   /* r164 (02-6) */
    for (uint32_t k = 0; k < nz; k++) {
        uint32_t z = z0 + k;
        uint64_t zb = (uint64_t)(z >> td) * slice_stride + (uint64_t)(z & (bd - 1)) * bh * 512;
        for (uint32_t j = 0; j < hb; j++) {
            uint32_t y = y0 + j;
            const uint8_t *r = bl + zb + (uint64_t)(y >> (3 + th)) * block_row_stride + (uint64_t)((y & (8 * bh - 1)) >> 3) * 512 + gob->y[y & 7];
            uint8_t *out = (uint8_t *)dst + (size_t)k * image + (size_t)j * pitch;
            uint32_t x = x0, end = x0 + wb, in = x & 15;
            // Constant 16-byte copies across full GOB segments, clipping only the first and last.
            if (in && x < end) {
                uint32_t s = x >> 4, n = 16 - in < end - x ? 16 - in : end - x;
                memcpy(out, r + (s >> 2) * block + gob->x[s & 3] + in, n);
                x += n; out += n;
            }
            for (; end - x >= 16; x += 16, out += 16) {
                uint32_t s = x >> 4;
                memcpy(out, r + (s >> 2) * block + gob->x[s & 3], 16);
            }
            if (x < end) {
                uint32_t s = x >> 4;
                memcpy(out, r + (s >> 2) * block + gob->x[s & 3], end - x);
            }
        }
    }
    return 0;
}
int nvn_swizzle(const nvn_texdesc *d, unsigned level, unsigned layer, const void *src, size_t src_pitch, void *dst) {
    return move(d, level, layer, (uint8_t *)dst, 0, (uint8_t *)src, src_pitch, 0);
}

// Every step-th block of every step-th block row of a level and layer (2D, one slice), from half a step in: the block in the middle of each step x step cell. nx x ny blocks, rows of
// nx blocks in dst. A block lies in one 16-byte piece of the storage, so only block sizes of 1, 2, 4, 8 and 16 bytes (-1 for others, and what nvn_deswizzle refuses)
int nvn_deswizzle_pick(const nvn_texdesc *d, unsigned level, unsigned layer, const void *src, uint32_t step, void *dst, uint32_t nx, uint32_t ny) {
    uint32_t row_bytes, rows, slices, bpb, gobs; uint64_t base; unsigned th, td;
    if (!step || !src || !dst || nvn_deswizzle_geom_gobs(d, level, layer, &row_bytes, &rows, &slices, &base, &th, &td, &bpb, &gobs) || slices != 1 || bpb > 16 || (bpb & (bpb - 1))) return -1;   /* r163 (02-4) */
    if (!nx || !ny) return 0;
    if ((size_t)nx > SIZE_MAX / ny / bpb) return -1;   // r33: j*nx*bpb wrapped in dst
    uint32_t lb = gobs * 64, bx = row_bytes / bpb;   // lb: the row as laid out (move)
    if (lb < row_bytes) lb = row_bytes;
    // r104: si la última celda pedida cae fuera del nivel es -1, como
    // el resto de geometrías no soportadas; antes se clampaba al
    // bloque del borde y la miniatura deformada parecía válida.
    if ((uint64_t)(nx - 1) * step + (step >> 1) >= bx || (uint64_t)(ny - 1) * step + (step >> 1) >= rows) return -1;
    const uint8_t *bl = (const uint8_t *)src + base;
    const gob_segments *gob = &g_segments[nvn_gob_order(d) != 0];
    uint32_t bh = 1u << th, bd = 1u << td, y_shift = 3 + th, y_mask = (8u * bh) - 1u, half = step >> 1;
    uint64_t block = 512ull * bh * bd, gobs_x = ((uint64_t)lb + 63) >> 6, row_stride = gobs_x * block;
    uint64_t xoff[256];
    for (uint32_t i0 = 0; i0 < nx; i0 += 256) {
        uint32_t n = nx - i0 < 256 ? nx - i0 : 256;
        for (uint32_t k = 0; k < n; k++) {
            uint64_t x64 = (uint64_t)(i0 + k) * step + half;   /* en 32 bits envolvía a un bloque válido */
            uint32_t x = x64 >= bx ? bx - 1 : (uint32_t)x64;
            uint32_t xb = x * bpb;
            xoff[k] = (uint64_t)(xb >> 6) * block + gob->x[(xb >> 4) & 3] + (xb & 15);
        }
        for (uint32_t j = 0; j < ny; j++) {
            uint64_t y64 = (uint64_t)j * step + half;
            uint32_t y = y64 >= rows ? rows - 1 : (uint32_t)y64;
            const uint8_t *row = bl + (uint64_t)(y >> y_shift) * row_stride + (uint64_t)((y & y_mask) >> 3) * 512ull + gob->y[y & 7];
            uint8_t *o = (uint8_t *)dst + ((size_t)j * nx + i0) * bpb;
            switch (bpb) {
            case 16: for (uint32_t k = 0; k < n; k++, o += 16) memcpy(o, row + xoff[k], 16); break;
            case 8:  for (uint32_t k = 0; k < n; k++, o += 8)  memcpy(o, row + xoff[k], 8);  break;
            case 4:  for (uint32_t k = 0; k < n; k++, o += 4)  memcpy(o, row + xoff[k], 4);  break;
            case 2:  for (uint32_t k = 0; k < n; k++, o += 2)  memcpy(o, row + xoff[k], 2);  break;
            case 1:  for (uint32_t k = 0; k < n; k++)          o[k] = row[xoff[k]];          break;
            }
        }
    }
    return 0;
}

// One 64 KB tile of a sparse texture's tiled level (2D, one slice). Such a level is laid out with its width padded to whole tiles (nvn_tex.c level_walk), and a tile is one block row of
// 128 / block height GOB columns: 64 KB of its own, at the level's start + (ty × tiles across + tx) × 64 KB. So it decodes as a block-linear surface of that size; the part inside the level
// goes to dst (block rows of pitch bytes). *wb and *rows: the bytes and block rows written (0 for a tile past the level)
int nvn_deswizzle_tile(const nvn_texdesc *d, unsigned level, uint32_t tx, uint32_t ty, const void *tile, void *dst, size_t pitch, uint32_t *wb, uint32_t *nrows) {
    uint32_t row_bytes, rows, slices, bpb; uint64_t base; unsigned th, td;
    if (!wb || !nrows || !tile || !dst) return -1;
    *wb = *nrows = 0;
    if (nvn_deswizzle_geom(d, level, 0, &row_bytes, &rows, &slices, &base, &th, &td, &bpb) || td || slices != 1 || th > 7) return -1;
    uint32_t trb = (128u >> th) * 64, trows = 8u << th;
    uint64_t x064 = (uint64_t)tx * trb, y064 = (uint64_t)ty * trows;
    if (x064 >= row_bytes || y064 >= rows) return 0;   /* tx*trb en 32 bits envolvía a un tile válido */
    uint32_t x0 = (uint32_t)x064, y0 = (uint32_t)y064;
    uint32_t w = row_bytes - x0 < trb ? row_bytes - x0 : trb, h = rows - y0 < trows ? rows - y0 : trows;
    if (pitch < w || (h > 1 && pitch > SIZE_MAX / h)) return -1;   /* r83: y*pitch envolvía (gemelo de region/move, que sí acotan) */
    const gob_segments *gob = &g_segments[nvn_gob_order(d) != 0];
    uint64_t block = 512ull << th;
    // The tile is one block row. Only the position within its GOB column varies with y.
    for (uint32_t y = 0; y < h; y++) {
        uint64_t offset = (uint64_t)(y >> 3) * 512 + gob->y[y & 7];
        move_bl_row((uint8_t *)tile + offset, (uint8_t *)dst + (size_t)y * pitch, w, block, gob->x, 1);
    }
    *wb = w; *nrows = h;
    return 0;
}
// One 64 KB tile (tx, ty, tz) of a sparse 3D texture's tiled level. The level's width is padded to whole tiles (nvn_tex.c level_walk), and a tile is one block row and one block slice of
// 128 / (block height × block depth) GOB columns: 64 KB of its own, at the level's start + ((tz × tiles_y + ty) × tiles_x + tx) × 64 KB. Decodes the part inside the level into dst.
int nvn_deswizzle_tile_3d(const nvn_texdesc *d, unsigned level, uint32_t tx, uint32_t ty, uint32_t tz, const void *tile, void *dst, size_t pitch, size_t image, uint32_t *wb, uint32_t *nrows, uint32_t *nslices) {
    uint32_t row_bytes, rows, slices, bpb; uint64_t base; unsigned th, td;
    if (!wb || !nrows || !nslices || !tile || !dst) return -1;
    *wb = *nrows = *nslices = 0;
    if (nvn_deswizzle_geom(d, level, 0, &row_bytes, &rows, &slices, &base, &th, &td, &bpb) || d->target != 2 || th + td > 7) return -1;
    uint32_t bh = 1u << th, bd = 1u << td;
    uint32_t trb = (128u >> (th + td)) * 64, trows = 8u << th;
    uint64_t x064 = (uint64_t)tx * trb, y064 = (uint64_t)ty * trows, z064 = (uint64_t)tz * bd;
    if (x064 >= row_bytes || y064 >= rows || z064 >= slices) return 0;
    uint32_t x0 = (uint32_t)x064, y0 = (uint32_t)y064, z0 = (uint32_t)z064;
    uint32_t w = row_bytes - x0 < trb ? row_bytes - x0 : trb, h = rows - y0 < trows ? rows - y0 : trows, nz = slices - z0 < bd ? slices - z0 : bd;
    if (pitch < w || (h && pitch > SIZE_MAX / h) || (nz > 1 && (image < (size_t)h * pitch || image > SIZE_MAX / nz))) return -1;   // r33; r83: z*image envolvía; r192 (03-10): con una slice image no se usa y exigir h*pitch rechazaba destinos validos (region ya solo lo exige con nz>1)
    const gob_segments *gob = &g_segments[nvn_gob_order(d) != 0];
    uint64_t block = 512ull << (th + td);
    for (uint32_t z = 0; z < nz; z++) {
        uint64_t zb = (uint64_t)z * bh * 512;
        uint8_t *slice = (uint8_t *)dst + (size_t)z * image;
        for (uint32_t y = 0; y < h; y++) {
            uint64_t offset = zb + (uint64_t)(y >> 3) * 512 + gob->y[y & 7];
            move_bl_row((uint8_t *)tile + offset, slice + (size_t)y * pitch, w, block, gob->x, 1);
        }
    }
    *wb = w; *nrows = h; *nslices = nz;
    return 0;
}
// nvn_deswizzle with the storage given from byte src_at on (a sparse texture's mip tail gathered on its own): the level must lie at or after it
int nvn_deswizzle_from(const nvn_texdesc *d, unsigned level, unsigned layer, const void *src, uint64_t src_at, void *dst, size_t dst_pitch) {
    return move(d, level, layer, (uint8_t *)src, src_at, (uint8_t *)dst, dst_pitch, 1);
}

int nvn_deswizzle_visit(const nvn_texdesc *d, unsigned level, unsigned layer, const void *src,
                        int (*fn)(const uint8_t *p, size_t n, void *ctx), void *ctx) {
    if (!d || !src || !fn) return -1;
    uint32_t row_bytes, rows, slices, bpb, gobs; uint64_t base; unsigned th, td;
    if (nvn_deswizzle_geom_gobs(d, level, layer, &row_bytes, &rows, &slices, &base, &th, &td, &bpb, &gobs)) return -1;   /* r163 (02-4) */
    const uint8_t *bl = (const uint8_t *)src + base;
    uint32_t lb = gobs * 64;
    if (lb < row_bytes) lb = row_bytes;
    uint32_t bh = 1u << th, bd = 1u << td;
    uint64_t block = 512ull * bh * bd, gobs_x = (uint64_t)(lb + 63) >> 6, blocks_y = ((uint64_t)rows + 8 * bh - 1) >> (3 + th);
    // When every GOB column, block row, and block depth slice is completely full, the level has no padding bytes.
    if ((row_bytes & 63u) == 0 && lb == row_bytes && (rows & (8u * bh - 1u)) == 0 && (slices & (bd - 1u)) == 0) {
        uint64_t total;
        if (__builtin_mul_overflow((uint64_t)(slices >> td) * blocks_y, gobs_x, &total) ||
            __builtin_mul_overflow(total, block, &total)) return -1;   /* total envolvía y fn recibía un tamaño falso */
        if (total > SIZE_MAX) return -1;   // r33: the cast truncated the span fn was handed
        return total && fn(bl, (size_t)total, ctx) ? 1 : 0;
    }
    const gob_segments *gob = &g_segments[nvn_gob_order(d) != 0];
    uint32_t nfull = row_bytes >> 4, tail = row_bytes & 15u;
    uint64_t slice_stride = gobs_x * blocks_y * block, block_row_stride = gobs_x * block;   /* r164 (02-6) */
    for (uint32_t z = 0; z < slices; z++) {
        uint64_t zb = (uint64_t)(z >> td) * slice_stride + (uint64_t)(z & (bd - 1u)) * bh * 512;
        for (uint32_t y = 0; y < rows; y++) {
            uint64_t p = (uint64_t)(y >> (3 + th)) * block_row_stride + (uint64_t)((y & (8u * bh - 1u)) >> 3) * 512 + gob->y[y & 7u];
            const uint8_t *r = bl + zb + p;
            for (uint32_t j = 0; j < nfull; j++)
                if (fn(r + (j >> 2) * block + gob->x[j & 3u], 16, ctx)) return 1;
            if (tail && fn(r + (nfull >> 2) * block + gob->x[nfull & 3u], tail, ctx)) return 1;
        }
    }
    return 0;
}

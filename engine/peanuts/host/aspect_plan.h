// exact-build aspect rows (game.tsv aspect_plan). A game that builds its screen shape from one 16:9 number (a ratio, or a
// width beside a fixed height) follows the picture's shape (DM_VK_PICTURE_ASPECT=<w>:<h>, vka_present.c) with a profile row and no
// code of its own: the loader checks the word the row expects and writes the value for the chosen shape, before code is sealed.
// Spec (DM_ASPECT_PLAN): "<main build, 32 hex>,<kind>,m0x<offset in main>,<expected word, 8 hex as in the file>" rows, ';' between.
// Kinds: ratio_f32 (a float 16/9 becomes the shape), width_movz (a MOVZ's imm16 width for 16:9 becomes the width for the shape),
// width_u32 (the same for a 32-bit width in data), area_width_u32 and area_height_u32 (a 16:9 width and height that change together,
// the pixel count about kept), nop (a BL the shape makes needless), ratio_fmov (an FDIV or LDR that leaves the ratio in a float
// register becomes FMOV #imm8: the nearest value that instruction holds, within 3.2 % of the shape), ratio_movz and ratio_movk (the two
// halves of the float 16/9 built in a register become the shape's). All rows are checked before any is written.
#ifndef DM_ASPECT_PLAN_H
#define DM_ASPECT_PLAN_H
#include "fpslocker_plan.h"
#include <math.h>
#include <stdio.h>
#define ASP_ROWS 64
#define ASP_TEXT 8192
#define ASP_K169 (16.0 / 9.0)
struct asp_row {
  char kind;   // 'r' ratio_f32, 'w' width_movz, 'u' width_u32, 'a' area_width_u32, 'h' area_height_u32, 'n' nop, 'f' ratio_fmov, 'l' ratio_movz, 'k' ratio_movk
  uint64_t off;
  uint32_t expected;
};
struct asp_plan {
  struct asp_row row[ASP_ROWS];
  unsigned n;
};
// DM_VK_PICTURE_ASPECT=<w>:<h> -> w / h, or 0 (unset, invalid, outside 0.4..4, or within 0.02 of 16:9): wide_shape.h's rule
static inline double asp_shape(const char *e) {
  long w = 0, h = 0;   // r75: sscanf %d overflow is UB; no sign either
  if (!e || strnlen(e, 65) > 64) return 0;   /* r195 (04-2): recorte/strtol escaneaban un env enorme entero por un <w>:<h> corto */
  while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;   // r139 (04-5); r171 (04-10): CRLF de cabeza, como la cola y el resto de lectores
  if (*e < '1' || *e > '9')   // r77
    return 0;
  char *end;
  w = strtol(e, &end, 10);
  if (*end != ':' || end[1] < '1' || end[1] > '9')
    return 0;
  h = strtol(end + 1, &end, 10);
  while (*end == ' ' || *end == '\t' || *end == '\r' || *end == '\n') end++;   // r139 (04-5)
  if (*end || w <= 0 || h <= 0 || w > 100000 || h > 100000)
    return 0;
  double a = (double)w / h;
  return a > 0.4 && a < 4.0 && fabs(a - ASP_K169) >= 0.02 ? a : 0;
}
// A 16:9 width for the shape: even, as render sizes are
static inline uint32_t asp_width(uint32_t w169, double shape) {
  double w = lround(w169 * shape / ASP_K169 / 2.0) * 2.0;
  return !(w >= 0) || w > 0x20000 ? 0x20000u : (uint32_t)w;   // r30: saturate, never wrap into range
}
// FMOV's 8-bit immediate nearest a shape, and its value: (16 + m) / 16 * 2^e, m 0..15, e -3..4. Between 0.4 and 4 a shape is within 3.2 % of one.
static inline double asp_fmov_value(unsigned imm8) {
  int r = ((imm8 & 0x40) ? 0 : 4) | ((imm8 >> 4) & 3);   // NOT(b):c:d
  return ldexp((16 + (imm8 & 15)) / 16.0, r - 3);
}
static inline unsigned asp_fmov_imm8(double shape) {
  unsigned best = 0x70;   // 1.0
  for (unsigned r = 0; r < 8; r++)
    for (unsigned m = 0; m < 16; m++) {
      unsigned imm8 = ((r & 4) ? 0 : 0x40) | ((r & 3) << 4) | m;
      if (fabs(asp_fmov_value(imm8) - shape) < fabs(asp_fmov_value(best) - shape))
        best = imm8;
    }
  return best;
}
// The word a row writes for the shape, from the word it expects; 0 when the expected word is not what the kind takes
static inline int asp_word(const struct asp_row *r, double shape, uint32_t *out) {
  if (!r || !out || !isfinite(shape) || shape <= 0.4 || shape >= 4.0)
    return 0;   // r30: a NaN shape was written into the image as the ratio
  if (r->kind == 'r') {
    float f;
    memcpy(&f, &r->expected, 4);
    if (!(fabs((double)f - ASP_K169) < 0.01))
      return 0;
    f = (float)shape;
    memcpy(out, &f, 4);
    return 1;
  }
  if (r->kind == 'w') {   // MOVZ, 32 or 64 bit, any shift: sf 10 100101 hw imm16 Rd
    if ((r->expected & 0x7f800000u) != 0x52800000u || (r->expected >> 21 & 3))   // r77
      return 0;
    uint32_t imm = (r->expected >> 5) & 0xffff, w = asp_width(imm, shape);
    if (imm < 64 || w < 64 || w > 0xffff)
      return 0;
    *out = (r->expected & ~(0xffffu << 5)) | (w << 5);
    return 1;
  }
  if (r->kind == 'u') {
    if (r->expected < 64 || r->expected > 16384)
      return 0;
    uint32_t w = asp_width(r->expected, shape);
    if (w < 64 || w > 65535)
      return 0;
    *out = w;
    return 1;
  }
  if (r->kind == 'a' || r->kind == 'h') {   // a width and a height kept beside each other: the shape with about the 16:9 size's pixel count
    if (r->expected < 64 || r->expected > 16384)
      return 0;
    double q = sqrt(shape / ASP_K169);
    double vd = lround(r->expected * (r->kind == 'a' ? q : 1.0 / q) / 2.0) * 2.0;
    uint32_t v = vd > 0x20000 ? 0x20000u : (uint32_t)vd;
    if (v < 64 || v > 65535)
      return 0;
    *out = v;
    return 1;
  }
  if (r->kind == 'f') {   // an instruction that leaves the 16:9 ratio in a float register (FDIV Sd,Sn,Sm or LDR St,[Xn,#imm]) becomes FMOV Sd,#imm8
    if ((r->expected & 0xffe0fc00u) != 0x1e201800u && (r->expected & 0xffc00000u) != 0xbd400000u)
      return 0;
    *out = 0x1e201000u | ((uint32_t)asp_fmov_imm8(shape) << 13) | (r->expected & 0x1f);
    return 1;
  }
  if (r->kind == 'l' || r->kind == 'k') {   // the float 16/9 built in a register: MOVZ Wn,#0x8e39 then MOVK Wn,#0x3fe3,LSL #16. Each half becomes the shape's
    float f = (float)shape;
    uint32_t bits;
    memcpy(&bits, &f, 4);
    if (r->kind == 'l' ? (r->expected & 0x7fffffe0u) != (0x52800000u | (0x8e39u << 5)) : (r->expected & 0x7fffffe0u) != (0x72a00000u | (0x3fe3u << 5)))
      return 0;
    *out = (r->expected & ~(0xffffu << 5)) | ((r->kind == 'l' ? bits & 0xffff : bits >> 16) << 5);
    return 1;
  }
  if (r->kind == 'n') {   // a call the shape makes needless (a BL), made a NOP
    if ((r->expected >> 26) != 0x25)
      return 0;
    *out = 0xd503201fu;
    return 1;
  }
  return 0;
}
// The rows of `build` (their count), or -1 on a malformed spec. A row of another build is checked for form and left out.
static inline int asp_plan_parse(const char *spec, const char *build, struct asp_plan *out) {
  struct asp_plan plan = {0};
  char buf[ASP_TEXT];
  if (!out)
    return -1;
  *out = plan;   /* r229 (04-3): un parse rechazado dejaba el plan anterior en out */
  if (!spec) {
    *out = plan;
    return 0;
  }
  /* r142 (04-1): idem fpslocker_plan.h: recorte exterior del spec.
   * r172 (04-4): la cabeza no recortaba CRLF (la cola si, y
   * asp_shape desde r171): un spec con CRLF inicial de env.txt
   * caia malformado entero. */
  if (strnlen(spec, ASP_TEXT + 257) > ASP_TEXT + 256) return -1;   /* r195 (04-2): strlen/recorte escaneaban un spec enorme entero antes del tope ASP_TEXT (como fpslocker r194) */
  while (*spec == ' ' || *spec == '\t' || *spec == '\r' || *spec == '\n') spec++;
  size_t sl = strlen(spec);
  while (sl && (spec[sl - 1] == ' ' || spec[sl - 1] == '\t' ||
                spec[sl - 1] == '\r' || spec[sl - 1] == '\n')) sl--;
  if (!sl) {
    *out = plan;
    return 0;
  }
  if (build) {   /* r193 (04-4): un build no-32hex-minuscula casaba cero filas en silencio como "otro build" */
    if (strnlen(build, 33) != 32) return -1;   /* r195 (04-2): strlen escaneaba un build enorme entero por 32 hex */
    for (unsigned i = 0; i < 32; i++) if (!strchr("0123456789abcdef", build[i])) return -1;
  }
  if (sl >= sizeof buf || spec[0] == ';' || spec[sl - 1] == ';')
    return -1;
  memcpy(buf, spec, sl); buf[sl] = 0;
  if (strstr(buf, ";;")) return -1;
  char *save = NULL;
  for (char *line = strtok_r(buf, ";", &save); line; line = strtok_r(NULL, ";", &save)) {
    char *f[4], *p = line;
    for (unsigned i = 0; i < 4; i++) {
      f[i] = p;
      char *comma = strchr(p, ',');
      if (i < 3) {
        if (!comma)
          return -1;
        *comma = 0;
        p = comma + 1;
      } else if (comma)
        return -1;
    }
    if (strlen(f[0]) != 32)
      return -1;
    for (unsigned i = 0; i < 32; i++)
      if (!strchr("0123456789abcdef", f[0][i]))
        return -1;
    struct asp_row r = {0};
    r.kind = !strcmp(f[1], "ratio_f32") ? 'r' : !strcmp(f[1], "width_movz") ? 'w' : !strcmp(f[1], "width_u32") ? 'u'
             : !strcmp(f[1], "area_width_u32") ? 'a' : !strcmp(f[1], "area_height_u32") ? 'h' : !strcmp(f[1], "nop") ? 'n' : !strcmp(f[1], "ratio_fmov") ? 'f'
             : !strcmp(f[1], "ratio_movz") ? 'l' : !strcmp(f[1], "ratio_movk") ? 'k' : 0;
    if (!r.kind || f[2][0] != 'm' || !fpw_plan_hex(f[2] + 1, &r.off) || !fpw_plan_word(f[3], &r.expected))
      return -1;
    if (strchr("wnflk", r.kind) && (r.off & 3))
      return -1;
    uint32_t probe;
    /* r136 (cierre r135 04-3): la sonda solo a 16:9 tumbaba el plan
     * entero por una fila width_movz de imm 65535 (a 16:9 redondea a
     * 65536 y no cabe en imm16), valida para una forma mas estrecha.
     * La sonda valida la forma de la fila, no la forma de pantalla:
     * basta que una de las tres formas la acepte; la real la
     * comprueba apply, como dice r114. */
    if (!asp_word(&r, ASP_K169, &probe) && !asp_word(&r, 1.0, &probe) &&
        !asp_word(&r, 3.0, &probe))
      return -1;
    if (build && !strcmp(f[0], build)) {
      if (plan.n == ASP_ROWS)
        return -1;
      for (unsigned i = 0; i < plan.n; i++)
        if (plan.row[i].off == r.off)
          return -1;   // r30: two kinds at one site: last silently won
      plan.row[plan.n++] = r;
    }
  }
  *out = plan;
  return (int)plan.n;
}
// Writes every row's word for the shape: the count, -1 (a site outside the image), -2 (a word that is not the expected one) or
// -3 (a width the shape cannot take). Nothing is written unless every row passes.
static inline int asp_plan_apply(const struct asp_plan *plan, uint8_t *image, uint64_t size, double shape) {
  uint32_t words[ASP_ROWS];
  if (!plan || !image || plan->n > ASP_ROWS || !isfinite(shape) ||
      shape <= 0.4 || shape >= 4.0)
    return -3;
  for (unsigned i = 0; i < plan->n; i++) {
    const struct asp_row *r = &plan->row[i];
    if (r->off > size || size - r->off < 4)
      return -1;
    uint32_t old;
    memcpy(&old, image + r->off, 4);
    if (!asp_word(r, shape, &words[i]))
      return -3;
    /* r234 (04-2): reaplicar el mismo plan/forma (o reintentar tras
     * una aplicacion a medias) daba -2 en la primera fila ya escrita
     * y el loader moria, aunque la imagen ya estaba en el estado
     * pedido. La palabra ya aplicada de esta forma vale como la
     * esperada; otra forma calcula otra palabra y sigue dando -2. */
    if (old != r->expected && old != words[i])
      return -2;
    for (unsigned k = 0; k < i; k++)
      if (plan->row[k].off < r->off + 4 && r->off < plan->row[k].off + 4)   // r75: partial overlap, last silently won
        return -3;
  }
  for (unsigned i = 0; i < plan->n; i++)
    memcpy(image + plan->row[i].off, &words[i], 4);
  return (int)plan->n;
}
#endif

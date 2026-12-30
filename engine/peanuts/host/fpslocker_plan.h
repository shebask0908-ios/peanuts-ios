// exact-build, expected-byte-checked Warehouse code plans, applied
// only before code is sealed.
#ifndef DM_FPSLOCKER_PLAN_H
#define DM_FPSLOCKER_PLAN_H
/* r190 (04-6): autosuficiente con -std=c11 estricto (pread/O_CLOEXEC/
 * strnlen/strtok_r no se declaran sin feature macros; el build real ya
 * las define, esto solo cubre inclusion standalone/primera). */
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE 1
#endif
#include <errno.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#if defined(__unix__) || defined(__APPLE__)
size_t strnlen(const char *, size_t);   /* r197: si string.h entro antes sin feature macros */
#endif
#define FPW_PLAN_ROWS 512   // NARUTO X BORUTO Ultimate Ninja STORM CONNECTIONS 1.70 frame-skip plan = 283 rows
#define FPW_PLAN_TEXT 65536   // 512 rows of about 60 characters
#define FPW_AUX_PAGE 0x4000u
struct fpw_insn {
  char where, op;
  uint64_t off, arg;
  uint32_t expected, word;
  unsigned reg;
};
struct fpw_plan {
  struct fpw_insn row[FPW_PLAN_ROWS];
  unsigned n, clock, aux;
};
static inline int fpw_plan_hex(const char *s, uint64_t *v) {
  if (!s || !v || strncmp(s, "0x", 2) || !s[2])
    return 0;
  for (const char *p = s + 2; *p; p++)
    if (!strchr("0123456789abcdefABCDEF", *p))
      return 0;
  errno = 0;
  char *end;
  *v = strtoull(s, &end, 16);
  return !errno && !*end;
}
static inline int fpw_plan_word(const char *s, uint32_t *word) {
  if (!s || !word || strlen(s) != 8)
    return 0;
  uint32_t v = 0;
  for (unsigned i = 0; i < 4; i++) {
    char b[5] = {'0', 'x', s[i * 2], s[i * 2 + 1], 0};
    uint64_t k;
    if (!fpw_plan_hex(b, &k))
      return 0;
    v |= (uint32_t)k << (8 * i);
  }
  *word = v;
  return 1;
}
static inline int fpw_plan_parse(const char *spec, const char *build,
                                 struct fpw_plan *out) {
  struct fpw_plan plan = {0};
  char buf[FPW_PLAN_TEXT];
  if (!out)
    return -1;
  *out = plan;   /* r229 (04-3): un parse rechazado dejaba el plan anterior en out */
  if (!spec) {
    *out = plan;
    return 0;
  }
  /* r142 (04-1): espacios/CRLF de env.txt alrededor del spec lo
   * hacian malformado entero (die en el loader); recorte exterior,
   * como el resto de lectores. Solo-espacios = no puesto. */
  if (strnlen(spec, FPW_PLAN_TEXT + 257) > FPW_PLAN_TEXT + 256) return -1;   /* r197 (04-4): el recorte de cabeza escaneaba un spec enorme de espacios antes del strnlen de r194 (como aspect r195) */
  while (*spec == ' ' || *spec == '\t' || *spec == '\r' || *spec == '\n') spec++;   /* r154 (04-5): CRLF inicial */
  size_t sl = strnlen(spec, sizeof buf);   /* r194 (04-3): strlen escaneaba un spec enorme entero antes del tope de 64 KiB */
  if (sl == sizeof buf) return -1;   /* r194 (04-3): pasado el tope no se mira la cola: un junk tras 64 KiB de espacios no se acepta en silencio */
  while (sl && (spec[sl - 1] == ' ' || spec[sl - 1] == '\t' ||
                spec[sl - 1] == '\r' || spec[sl - 1] == '\n')) sl--;
  if (!sl) {
    *out = plan;
    return 0;
  }
  if (build) {   /* r229 (04-2): build no-32hex-minuscula casaba cero filas en silencio (gemelo de aspect r193) */
    if (strnlen(build, 33) != 32) return -1;
    for (unsigned i = 0; i < 32; i++) if (!strchr("0123456789abcdef", build[i])) return -1;
  }
  if (sl >= sizeof buf || spec[0] == ';' || spec[sl - 1] == ';')
    return -1;   // r30: strtok_r silently skipped empty rows
  memcpy(buf, spec, sl); buf[sl] = 0;
  if (strstr(buf, ";;")) return -1;
  char *save = NULL;
  for (char *line = strtok_r(buf, ";", &save); line;
       line = strtok_r(NULL, ";", &save)) {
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
    int match = build && !strcmp(f[0], build);
    if (!strcmp(f[1], "clock")) {
      if (strcmp(f[2], "-") || strcmp(f[3], "1"))
        return -1;
      if (match && plan.clock)
        return -1;   // r77
      if (match)
        plan.clock = 1;
      continue;
    }
    struct fpw_insn r = {0};
    r.where = f[1][0];
    /* r30: strchr(set, '\0') matches the terminator, so an empty
     * where/op field passed and f[1]+1/f[3]+1 read the next field
     * (or past the spec). Empty is malformed. */
    if (!r.where || !strchr("mrcdo", r.where) ||
        !fpw_plan_hex(f[1] + 1, &r.off) ||
        (r.off & 3))
      return -1;
    if (r.where == 'c' || r.where == 'd') {
      if (strcmp(f[2], "-") || r.off > FPW_AUX_PAGE - 4)
        return -1;
    } else if (!fpw_plan_word(f[2], &r.expected))
      return -1;
    if (fpw_plan_word(f[3], &r.word))
      r.op = 'w';
    else {
      r.op = f[3][0];
      if (r.op == 'p' || r.op == 'q') {
        char *end;
        unsigned long reg = strtoul(f[3] + 1, &end, 10);
        if (f[3][1] < '0' || f[3][1] > '9' || (f[3][1] == '0' && f[3][2] != ':') ||   // r77
            end == f[3] + 1 || *end != ':' || reg > 31 ||
            !fpw_plan_hex(end + 1, &r.arg))
          return -1;
        r.reg = (unsigned)reg;
      } else if (!r.op || !strchr("bltu", r.op) ||
                 !fpw_plan_hex(f[3] + 1, &r.arg))
        return -1;
    }
    if ((r.where == 'r' || r.where == 'o' || r.where == 'd') && r.op != 'w')
      return -1;
    if (match) {
      if (plan.n == FPW_PLAN_ROWS)
        return -1;
      plan.row[plan.n++] = r;
      if (r.where == 'c' || r.where == 'd' || r.op != 'w')
        plan.aux = 1;
    }
  }
  *out = plan;
  return (int)plan.n;
}
// All bounds/expected words/relocations are validated before any word is
// changed.
static inline int fpw_plan_apply(const struct fpw_plan *plan, uint8_t *image,
                                 uint64_t original_size, uint64_t code_off,
                                 uint64_t data_off, int owned) {
  uint32_t words[FPW_PLAN_ROWS];
  uint64_t offsets[FPW_PLAN_ROWS];
  unsigned n = 0;
  if (!plan || !image || plan->n > FPW_PLAN_ROWS)
    return -1;
  for (unsigned i = 0; i < plan->n; i++) {
    const struct fpw_insn *r = &plan->row[i];
    if (owned ? r->where != 'r' && r->where != 'o' : r->where == 'o')
      continue;
    if (!r->where || !strchr("mrcdo", r->where) ||
        (r->op != 'w' && !strchr("bltupq", r->op)) ||
        ((r->op == 'p' || r->op == 'q') && r->reg > 31))
      return -4;
    /* r30: c/d rows read and wrote image+code_off/data_off+off with
     * no bound at all; with no aux pages reserved (code_off 0) they
     * silently patched the image head. Aux pages sit past the
     * original image (fpslocker_reserve) and do not overlap. */
    if (r->where == 'c' || r->where == 'd') {
      uint64_t base = r->where == 'c' ? code_off : data_off;
      uint64_t other = r->where == 'c' ? data_off : code_off;
      /* r191 (04-7): other > UINT64_MAX-AUX envolvia other+AUX y
       * la condicion de solape salia falsa: la pagina aux forjada
       * pasaba. Y un off no alineado a mano escribia la palabra
       * desalineada (el parser lo exige, apply no). */
      if (r->off > FPW_AUX_PAGE - 4 || (r->off & 3) || base < original_size ||
          base > UINT64_MAX - FPW_AUX_PAGE || !other ||
          other > UINT64_MAX - FPW_AUX_PAGE ||
          (base < other + FPW_AUX_PAGE && other < base + FPW_AUX_PAGE))
        return -1;
    }
    uint64_t off = r->where == 'c'   ? code_off + r->off
                   : r->where == 'd' ? data_off + r->off
                                     : r->off;
    if (r->where != 'c' && r->where != 'd' &&
        ((off & 3) || off > original_size || original_size - off < 4))   /* r191 (04-7) */
      return -1;
    for (unsigned k = 0; k < n; k++)
      if (offsets[k] < off + 4 && off < offsets[k] + 4)
        return -4;   // r30/r75: two words for one (or overlapping) site: last silently won
    uint32_t old;
    memcpy(&old, image + off, 4);
    if ((r->op == 'p' && r->arg >= FPW_AUX_PAGE) ||
        ((r->op == 'b' || r->op == 'l') && r->arg >= FPW_AUX_PAGE) ||
        ((r->op == 'q' || r->op == 't' || r->op == 'u') &&
         r->arg >= original_size))
      return -3;
    uint32_t word = r->word;
    uint64_t pc = (uint64_t)(uintptr_t)image + off;
    if (r->op == 'p' || r->op == 'q') {
      uint64_t target =
          (uint64_t)(uintptr_t)image + (r->op == 'p' ? data_off : 0) + r->arg;
      int64_t delta = (int64_t)(target & ~0xfffull) - (int64_t)(pc & ~0xfffull);
      int64_t pages = delta / 4096;
      if (pages < -(1 << 20) || pages >= (1 << 20))
        return -3;
      uint32_t imm = (uint32_t)pages & 0x1fffff;
      word = 0x90000000u | ((imm & 3) << 29) | ((imm >> 2) << 5) | r->reg;
    } else if (r->op != 'w') {
      uint64_t target = (uint64_t)(uintptr_t)image +
                        (r->op == 'b' || r->op == 'l' ? code_off : 0) + r->arg;
      int64_t delta = (int64_t)target - (int64_t)pc;
      if ((delta & 3) || delta < -(1ll << 27) || delta >= (1ll << 27))
        return -3;
      word = (r->op == 'l' || r->op == 'u' ? 0x94000000u : 0x14000000u) |
             ((uint32_t)(delta / 4) & 0x3ffffff);
    }
    /* r234 (04-1): reaplicar el plan (o reintentar tras una
     * aplicacion a medias) daba -2 en las filas 'm' ya escritas y el
     * loader moria, aunque la imagen ya estaba en el estado pedido;
     * solo 'r'/'o' aceptaban la palabra ya puesta. La palabra final
     * computada (tambien la de un salto) vale como la esperada en
     * todo sitio con expected; otra palabra sigue dando -2. */
    if (r->where != 'c' && r->where != 'd' && old != r->expected && old != word)
      return -2;
    offsets[n] = off;
    words[n++] = word;
  }
  for (unsigned i = 0; i < n; i++)
    memcpy(image + offsets[i], &words[i], 4);
  return (int)n;
}
#endif

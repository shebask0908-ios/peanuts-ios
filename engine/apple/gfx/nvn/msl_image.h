// A file inside a game's shader library image, <DM_MSL_DIR>/b-<chain>.img (dm/tools/shader_lib.py). The image is one flat folder in the RomFS image's format, read in place: one descriptor for the
// whole library, a binary search by name, and a mapping of only the pages a shader's file lies on, since an iPhone without extended addressing has about 6 GB of address space to share with the game.
#pragma once
#include <stddef.h>   /* tanda 38: size_t/uint64_t/strlen propios */
#include <stdint.h>
#include <string.h>
#include <errno.h>   /* r128 (02-7): errno/EINVAL propios, no de rebote por romfs_image.h */
#include <sys/stat.h>   /* r128 (02-7): fstat/struct stat propios */
#include "../../host/romfs_image.h"
#include <sys/mman.h>
#ifdef __cplusplus
extern "C" {   /* r270 (02-3): gemelo de r269 (02-1/02-2); un includer C++ manglaba getpagesize y no enlazaba con libSystem */
#endif
int getpagesize(void);   // tanda 23 (CI #47): idem nvn_rows.h
#ifdef __cplusplus
}   /* r270 (02-3) */
#endif

// A file by name in the image's root, NULL when it has none. Read only: any thread
static inline const img_ent *msl_image_find(const romfs_img *m, const char *name) {
    /* r146 (02-2): un nombre artesanal de megabytes se escaneaba
     * entero (strchr/strcmp/strlen); ningun nlen valido pasa de
     * 0x300, asi que uno mas largo no puede casar. */
    if (!m || !m->e || !m->names || !name || !*name || !m->n) return NULL;
    size_t len = strnlen(name, 0x301);
    if (len > 0x300 || memchr(name, '/', len) || memchr(name, '\\', len)
        || (len == 1 && name[0] == '.') || (len == 2 && name[0] == '.' && name[1] == '.')) return NULL;
    const img_ent *ents = m->e; const char *names = m->names;   /* r188 (02-1): m->e/m->names y x->nlen releidos por paso de la busqueda binaria */
    if (ents[0].type) return NULL;   /* r193 (03-9): raiz fichero: a/b son offset/tamano, no la corrida de hijos que se buscaba */
    uint64_t lo = ents[0].a, hi = lo + ents[0].b;
    if (hi < lo || hi > m->n) return NULL;   // a root run past the index would binary-search outside it
    while (lo < hi) {
        uint64_t mid = lo + (hi - lo) / 2; const img_ent *x = &ents[mid];
        uint32_t nlen = x->nlen;   /* r188 (02-1) */
        if (x->name > (256ull << 20)) return NULL;   /* r197 (03-2): un name forjado pasado el pool (romfs_image_open acota el indice a 256 MiB) leia fuera en el memcmp */
        int c = memcmp(names + x->name, name, nlen < len ? nlen : len);
        if (!c) c = nlen < len ? -1 : nlen > len;
        if (!c) return x->type == 1 && nlen <= 0x300 ? x : NULL;   /* r139 (02-2): un type>1 salia como fichero y msl_image_map lo rechazaba; nlen>0x300 no lo valida romfs_image_open */
        if (c < 0) lo = mid + 1; else hi = mid;
    }
    return NULL;
}

// The file's bytes mapped read only: data and size are the file's, base and base_len what munmap takes. 0 on failure, with errno set (an empty file maps nothing: EINVAL)
// MAP_SHARED: nothing writes through a read-only mapping, an image never changes in place (shader_lib.py publishes a new one by rename), and on a file this size a private mapping costs about 80 µs against 0.9 µs (Skyward Sword HD's 127 MB image)
typedef struct { const void *data; size_t size; void *base; size_t base_len; } msl_map;
static inline int msl_image_map(const romfs_img *m, const img_ent *x, msl_map *out) {
    if (out) memset(out, 0, sizeof *out);   /* r195 (03-6): un fallo dejaba data/base del mapeo anterior en out */
    if (!m || !x || !out) { errno = EINVAL; return 0; }
    int fd = m->fd; uint64_t xa = x->a, xb = x->b;   /* r188 (02-2): m->fd y x->a/x->b releidos en guardas, fstat, delta y mmap, por shader mapeado */
    if (fd < 0 || x->type != 1 || !xb) { errno = EINVAL; return 0; }
    /* r108: contrato — x viene de msl_image_find sobre una imagen
     * validada por romfs_image_open. Se exige, no se asume: x dentro
     * de m->e[0..m->n) y [x->a, x->a+x->b) dentro del fichero; un ent
     * forjado mapeaba más allá del EOF y el primer acceso era SIGBUS,
     * no un error de carga. */
    if (!m->e || !m->n) { errno = EINVAL; return 0; }
    { uintptr_t base = (uintptr_t)m->e, xp = (uintptr_t)x;
      if (xp < base || (xp - base) % sizeof(img_ent) || (xp - base) / sizeof(img_ent) >= m->n) { errno = EINVAL; return 0; } }
    { struct stat st;
      if (fstat(fd, &st) || st.st_size < 0 || xa > (uint64_t)st.st_size || xb > (uint64_t)st.st_size - xa) { errno = EINVAL; return 0; } }   /* r188 (02-2) */
    int ps = getpagesize();
    if (ps <= 0 || (ps & (ps - 1))) { errno = EINVAL; return 0; }   // r33: % 0 crashed, a non-power-of-two misaligns the map
    uint64_t delta = xa % (uint64_t)ps;   /* r188 (02-2) */
    if (xb > (uint64_t)SIZE_MAX - delta || xa - delta > (uint64_t)INT64_MAX) { errno = EINVAL; return 0; }   // length/offset would wrap
    void *p = mmap(NULL, (size_t)(xb + delta), PROT_READ, MAP_SHARED, fd, (off_t)(xa - delta));
    if (p == MAP_FAILED) return 0;
    out->base = p; out->base_len = (size_t)(xb + delta); out->data = (const char *)p + delta; out->size = (size_t)xb;
    return 1;
}

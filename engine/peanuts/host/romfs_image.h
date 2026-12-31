// DMROMFS1's index loader, shared by the host mount and iOS startup. Startup must validate the same index before replacing a working folder.
#pragma once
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
#include <limits.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

typedef struct { uint64_t a, b; uint32_t name; uint16_t nlen; uint8_t type, flags; } __attribute__((packed)) img_ent;   // directory: a = first child, b = children; file: a = offset, b = size
_Static_assert(sizeof(img_ent) == 24, "RomFS image entry layout");
#define IMG_ENT_DAMAGED 1    // in the image: this file failed a hash check when the image was made and was written as read
#define IMG_ENT_REPORTED 2   // in memory only: the host has named this damaged file in its log
// aux / aux_free: a NUP image's own state (nup_image.h: its compressed files and their cache), freed with the image; NULL for a DMROMFS1 image
typedef struct { int fd; uint64_t n, damaged; img_ent *e; const char *names; void *aux; void (*aux_free)(void *); } romfs_img;

static void romfs_image_close(romfs_img *m) {
    // a shared image (engine/peanuts/peanuts_nsp.c) manages its own refcount and frees itself via aux_free(m) when fd == -2
    if (m && m->fd == -2 && m->aux_free) { m->aux_free(m); return; }
    if (m) { if (m->fd >= 0) close(m->fd); free(m->e); if (m->aux_free) m->aux_free(m->aux); free(m); }   /* r114: close(-1/-2) */
}
static int romfs_image_read(int fd, void *buf, size_t size, off_t off) {
    if ((size && !buf) || off < 0 || (uint64_t)off > (uint64_t)INT64_MAX - size) { errno = EINVAL; return 0; }
    size_t got = 0;
    while (got < size) {
        ssize_t n = pread(fd, (char *)buf + got, size - got, off + (off_t)got);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { if (!n) errno = EINVAL; return 0; }
        got += (size_t)n;
    }
    return 1;
}
// NULL for an incomplete or invalid image (errno EINVAL), an I/O error, or allocation failure. The caller owns the descriptor and index on success.
static romfs_img *romfs_image_open(const char *path) {
    if (!path) { errno = EINVAL; return NULL; }
    int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC); struct stat st;   /* r114: el fd se heredaba a procesos hijos; r173 (04-1): un FIFO plantado colgaba el open antes del fstat que lo rechaza */ uint8_t h[32]; romfs_img *m = NULL; uint64_t ioff, isz, n, pool = 0, next_child = 1;   /* r272 (02-2): declaradas arriba: el goto bad cruzaba su inicializacion en C++ */
    if (fd < 0) return NULL;
    if (fstat(fd, &st)) goto bad;
    /* r141 (04-6): un directorio (o fifo/dispositivo) salia con el
     * errno rancio del llamante, no EINVAL como promete la cabecera;
     * el llamante distinguia "no es imagen" de un error de E/S por
     * un errno ajeno. */
    if (!S_ISREG(st.st_mode)) { errno = EINVAL; goto bad; }
    if (!romfs_image_read(fd, h, sizeof h, 0)) goto bad;
    errno = EINVAL;
    if (memcmp(h, "DMROMFS1", 8) || st.st_size < (off_t)sizeof h) goto bad;
    memcpy(&ioff, h + 8, 8); memcpy(&isz, h + 16, 8); memcpy(&n, h + 24, 8);
    /* r30: the index was malloc'd whole before any bound on its size;
     * a sparse file claiming a multi-GiB index OOM'd under
     * LiveContainer before validation could refuse it. 256 MiB is
     * ~10M entries with names, past any real RomFS. */
    if (!n || n > UINT32_MAX || ioff < sizeof h || ioff > (uint64_t)st.st_size || isz != (uint64_t)st.st_size - ioff || isz > (256ull << 20) || n > isz / sizeof(img_ent)) goto bad;
    if (!(m = (romfs_img *)calloc(1, sizeof *m))) goto bad;   /* r272 (02-2): msl_image.h/peanuts_nsp.h (extern "C") lo incluyen; sin cast no compilaba en C++ */
    m->fd = fd;
    if (!(m->e = (img_ent *)malloc((size_t)isz)) || !romfs_image_read(fd, m->e, (size_t)isz, (off_t)ioff)) goto bad;
    m->n = n; m->names = (const char *)m->e + n * sizeof(img_ent);
    pool = isz - n * sizeof(img_ent);
    errno = EINVAL;
    if (m->e[0].type || m->e[0].nlen || m->e[0].name) goto bad;
    for (uint64_t k = 0; k < n; k++) {
        const img_ent *x = &m->e[k];
        if ((uint64_t)x->name + x->nlen > pool || x->type > 1 || x->flags > (x->type ? IMG_ENT_DAMAGED : 0)) goto bad;
        m->damaged += x->flags;
        const char *name = m->names + x->name;
        if (k && (!x->nlen || x->nlen > 0x300 || memchr(name, '/', x->nlen) || memchr(name, '\\', x->nlen) || (x->nlen == 1 && name[0] == '.') || (x->nlen == 2 && !memcmp(name, "..", 2)))) goto bad;
        for (uint32_t j = 0; k && j < x->nlen; j++) if ((uint8_t)name[j] < 0x20 || (uint8_t)name[j] == 0x7f) goto bad;
        if (x->type) { if (x->a < sizeof h || x->a > ioff || x->b > ioff - x->a) goto bad; }
        else {
            // Breadth-first child runs partition entries 1..n-1; reject cycles, aliases and unreachable entries.
            if (x->a != next_child || x->a <= k || x->a > n || x->b > n - x->a) goto bad;
            next_child += x->b;
        }
    }
    if (next_child != n) goto bad;
    for (uint64_t k = 0; k < n; k++) {
        const img_ent *d = &m->e[k]; if (d->type) continue;
        for (uint64_t j = 1; j < d->b; j++) {
            const img_ent *a = &m->e[d->a + j - 1], *b = a + 1;
            size_t len = a->nlen < b->nlen ? a->nlen : b->nlen;
            int c = memcmp(m->names + a->name, m->names + b->name, len);
            if (c > 0 || (!c && a->nlen >= b->nlen)) goto bad;
        }
    }
    return m;
bad: {
    int e = errno ? errno : EINVAL;
    if (m) romfs_image_close(m); else close(fd);
    errno = e; return NULL;
    }
}

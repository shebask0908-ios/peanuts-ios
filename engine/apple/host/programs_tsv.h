// Shared reader for DM_PROGRAMS (programs.tsv), the tab-separated table of a multi-program application's programs:
//   <program index>\t<KEY=VALUE>\t...
// Written by build_ipa_from_nsp.py (Mac dev), dm/mac/launcher.c (Mac app) and dm/ios/Sources/main.m (iOS app).
// Used by hle_fs.c (cross-program MountRom by index) and nvn_mtl.m (sibling NVN shader libraries).
#pragma once
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE 1
#endif
#include <errno.h>
#include <fcntl.h>   /* r192 (04-2) */
#include <sys/stat.h>
#include <unistd.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// Extract KEY=VALUE from one programs.tsv row into out[0..n-1]. Returns 1 if present and non-empty and fits, 0 otherwise.
static int dm_programs_row_get(const char *row, const char *key, char *out, size_t n) {
    if (!row || !key || !*key || strchr(key, '=') || strchr(key, '\t') || !out || n < 2) return 0;
    size_t kl = strlen(key);
    const char *found = NULL; size_t found_len = 0;
    for (const char *f = strchr(row, '\t'); f && f[1]; f = strchr(f + 1, '\t')) {
        const char *p = f + 1;
        if (!strncmp(p, key, kl) && p[kl] == '=') {
            /* r31: a key twice in one row took the first value in
             * silence (a torn/mixed row could point a program at the
             * other build's RomFS/shader library). Twice names none. */
            if (found) return 0;
            const char *val = p + kl + 1;
            const char *end = strchr(val, '\t');
            found = val; found_len = end ? (size_t)(end - val) : strlen(val);
        }
    }
    if (!found || !found_len || found_len >= n) return 0;
    memmove(out, found, found_len);   /* r230 (04-7): out dentro de la fila (extraer en sitio) con memcpy solapado era UB; found ya esta localizado */
    out[found_len] = '\0';
    return 1;
}

static int dm_programs_parse_index(const char *line, int *out_idx) {
    if (!line || !out_idx || *line < '0' || *line > '9' || (line[0] == '0' && line[1] >= '0' && line[1] <= '9')) return 0;   // r76: NULL out, 01 as 1
    char *end = NULL;
    errno = 0;
    long v = strtol(line, &end, 10);
    if (errno || !end || *end != '\t' || v < 0 || v > INT_MAX) return 0;
    *out_idx = (int)v;
    return 1;
}

// r27: DM_PROGRAMS is not a protected key, so the player's env.txt can
// point it at any file. getline() made one newline-free file allocate
// without bound before either consumer could reject it, and an embedded
// NUL silently truncated the row the C-string parsers then trusted.
// Rows are bounded and consumed whole: an overlong or NUL-bearing row
// is skipped entire (never its prefix), with one [RED] per call, and
// the following rows still parse. 16 KiB is far beyond a generated row
// (index plus a handful of paths; consumers cap values at 2048).
#define DM_PROGRAMS_LINE_MAX 16384
/* r29: the row was bounded, the file was not: a newline-free device
 * or a table of millions of rows (DM_PROGRAMS is the player's env)
 * was read to its end on every lookup. A generated table holds at
 * most a row a program (index byte: 256) of at most the row cap, so
 * 4 MiB is past any real one; past it the rest is not read at all. */
#define DM_PROGRAMS_TOTAL_MAX (4u << 20)
static int dm_programs_next(FILE *fp, char *line, int *warned, size_t *budget) {
    size_t len = 0;
    int bad = 0, any = 0, c;
    while ((c = fgetc(fp)) != EOF) {
        if (!*budget) {
            if (*warned != 2) {
                *warned = 2;
                fprintf(stderr, "[RED] DM_PROGRAMS: table over %u bytes, the rest was not read\n",
                        DM_PROGRAMS_TOTAL_MAX);
            }
            return -2;
        }
        (*budget)--;
        any = 1;
        if (c == '\n') break;
        if (c == '\0') bad = 1;
        if (len < DM_PROGRAMS_LINE_MAX) line[len++] = (char)c;
        else bad = 1;
    }
    if (!any) {
        if (ferror(fp)) {   // r31: a read error with no byte read read as a clean EOF
            if (*warned != 2) { *warned = 2; fprintf(stderr, "[RED] DM_PROGRAMS: read error, the rest was not read\n"); }
            return -2;
        }
        return 0;
    }
    if (ferror(fp)) { bad = 1; clearerr(fp); }   // r30: a read error mid-row trusted its prefix; r192 (04-3): el indicador es pegajoso y las filas siguientes (y el EOF limpio) salian malas para siempre, como bounded_row antes de r191
    line[len] = '\0';
    if (bad) {
        if (!*warned) {
            *warned = 1;
            fprintf(stderr, "[RED] DM_PROGRAMS: a row over %d bytes or with an embedded NUL was skipped whole\n",
                    DM_PROGRAMS_LINE_MAX);
        }
        return -1;
    }
    while (len > 0 && line[len - 1] == '\r') line[--len] = '\0';
    return 1;
}

/* r142 (04-5): DM_PROGRAMS con espacios/CRLF de env.txt abria otra
 * ruta (o ninguna) en silencio; copia recortada, vacio = no puesto. */
static FILE *dm_programs_open(void) {
    const char *pf = getenv("DM_PROGRAMS");
    if (!pf || strnlen(pf, 4353) > 4352) return NULL;   /* r196 (04-4): recorte y strlen escaneaban un env enorme entero por una ruta de <4096 */
    while (*pf == ' ' || *pf == '\t' || *pf == '\r' || *pf == '\n') pf++;   /* r192 (04-4): CRLF de cabeza de env.txt abria otra ruta (la cola ya se recortaba) */
    size_t n = strnlen(pf, 4353);
    while (n && (pf[n - 1] == ' ' || pf[n - 1] == '\t' || pf[n - 1] == '\r' || pf[n - 1] == '\n')) n--;
    if (!n || n >= 4096) return NULL;
    char path[4096]; memcpy(path, pf, n); path[n] = 0;
    /* r192 (04-2): fopen de un FIFO plantado como DM_PROGRAMS
     * colgaba lookup/each sin lector (la env es del jugador);
     * solo regular, sin bloquear, como pack_modules/romfs. */
    int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return NULL;
    struct stat st;
    if (fstat(fd, &st) || !S_ISREG(st.st_mode)) { close(fd); return NULL; }
    FILE *fp = fdopen(fd, "r");
    if (!fp) close(fd);
    return fp;
}

// Iterate every valid program row in DM_PROGRAMS in file order. Strips trailing CR/LF before passing row to cb.
static void dm_programs_each(void (*cb)(int idx, const char *row, void *ctx), void *ctx) {
    if (!cb) return;
    FILE *fp = dm_programs_open();
    if (!fp) return;
    char line[DM_PROGRAMS_LINE_MAX + 1];
    int *seen = NULL, *dup = NULL; size_t nseen = 0, capseen = 0, ndup = 0, capdup = 0;
    /* r139 (04-1): una fila rota o el corte por presupuesto en la
     * primera pasada se saltaba y las demas se fiaban, aunque la
     * fila rota podia ser el duplicado de un indice (lookup ya lo
     * cerraba en r114; each no). Tabla no probada entera: ninguna
     * fila se entrega. */
    int table_bad = 0;
        for (int pass = 0; pass < 2 && !table_bad; pass++) {
        int warned = 0, rc; size_t budget = DM_PROGRAMS_TOTAL_MAX;
        if (pass && fseek(fp, 0, SEEK_SET)) { fprintf(stderr, "[RED] DM_PROGRAMS: table could not be rewound, no row was delivered\n"); break; }   /* r228 (04-10): la segunda pasada no arrancaba y ninguna fila se entregaba en silencio */
        while ((rc = dm_programs_next(fp, line, &warned, &budget)) > 0 || rc == -1) {
            if (rc < 0) { if (!pass) table_bad = 1; continue; }
            int idx = -1;
            if (!dm_programs_parse_index(line, &idx)) continue;
            size_t i = 0; while (i < nseen && seen[i] != idx) i++;
            if (!pass) {
                if (i < nseen) {
                    size_t j = 0; while (j < ndup && dup[j] != idx) j++;
                    if (j == ndup) {
                        if (ndup == capdup) { size_t nc = capdup ? capdup * 2 : 16; int *q = realloc(dup, nc * sizeof *q); if (!q) goto out; dup = q; capdup = nc; }
                        dup[ndup++] = idx;
                        fprintf(stderr, "[RED] DM_PROGRAMS: program %d listed twice, no row is trusted\n", idx);
                    }
                    continue;
                }
                if (nseen == capseen) { size_t nc = capseen ? capseen * 2 : 16; int *q = realloc(seen, nc * sizeof *q); if (!q) goto out; seen = q; capseen = nc; }
                seen[nseen++] = idx;
            } else {
                size_t j = 0; while (j < ndup && dup[j] != idx) j++;
                if (j == ndup && i < nseen) { seen[i] = -1; cb(idx, line, ctx); }   // once: a repeat's first row is skipped too
            }
        }
        if (!pass && rc == -2) table_bad = 1;   // r139 (04-1): resto no leido, duplicados sin probar
    }
out:
    free(seen); free(dup);
    fclose(fp);
}

// Look up KEY=VALUE on the row for program index idx in DM_PROGRAMS. Returns 1 if found, 0 otherwise.
static int dm_programs_lookup(int idx, const char *key, char *out, size_t n) {
    if (out && n) out[0] = '\0';   /* r194 (04-2): un duplicado/fila rota tras copiar el valor devolvia 0 con out lleno del valor no fiado */
    if (idx < 0 || !key || !*key || !out || n < 2) return 0;
    FILE *fp = dm_programs_open();   /* r142 (04-5) */
    if (!fp) return 0;
    char line[DM_PROGRAMS_LINE_MAX + 1];
    int warned = 0, rc, found = 0, bad_row = 0;
    size_t budget = DM_PROGRAMS_TOTAL_MAX;
    while ((rc = dm_programs_next(fp, line, &warned, &budget)) > 0 || rc == -1) {
        /* r114: una fila rota se saltaba y la buena se fiaba igual: la
         * rota podia ser la segunda fila del mismo indice (la unicidad
         * que el duplicado protege no se puede probar). */
        if (rc < 0) { bad_row = 1; continue; }   // r139 (04-1): -1 en el bucle; el -2 de corte se mira abajo
        int row_idx = -1;
        if (dm_programs_parse_index(line, &row_idx) && row_idx == idx) {
            /* r31: the first row for an index won in silence; a second
             * row for it (torn/mixed table) makes the answer none. The
             * scan runs to the end, still under the total cap. */
            if (found) { if (!warned) { warned = 1; fprintf(stderr, "[RED] DM_PROGRAMS: program %d listed twice, no row is trusted\n", idx); } found = 0; break; }
            found = dm_programs_row_get(line, key, out, n) ? 1 : -1;
        }
    }
    if (found < 0 || bad_row || rc == -2) found = 0;   /* r114; r139 (04-1): corte por presupuesto/error, el resto podia duplicar el indice */
    if (!found && out && n) out[0] = '\0';   /* r194 (04-2): el valor copiado de la primera fila no sobrevive al rechazo */
    fclose(fp);
    return found;
}

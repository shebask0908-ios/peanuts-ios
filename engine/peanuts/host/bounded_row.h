// One bounded row from a pack table (fixups/gates/nro.tsv, pack.tsv,
// programs.tsv): the row is consumed whole and stored truncated, so a
// newline-free or torn file never allocates its whole length first
// (getline did, and the >255/>1023 checks of r27/r28 ran only after
// that allocation -- a one-line gigabyte table was an OOM under
// LiveContainer before it could be refused). Pure C, no host state.
#pragma once
#include <stddef.h>
#include <stdint.h>   /* r230 (04-5): uintptr_t propio */
#include <stdio.h>
#include <string.h>
#if defined(__unix__) || defined(__APPLE__)
/* r189 (04-5): con -std=c11 estricto stdio.h no las declara sin
 * _POSIX_C_SOURCE; declaradas aqui con su firma POSIX (compatible
 * si stdio.h ya las declaro). */
void flockfile(FILE *fp);
void funlockfile(FILE *fp);
int getc_unlocked(FILE *fp);
#define PN_ROW_GETC(fp) getc_unlocked(fp)
#define PN_ROW_LOCK(fp) flockfile(fp)
#define PN_ROW_UNLOCK(fp) funlockfile(fp)
#else
#define PN_ROW_GETC(fp) fgetc(fp)
#define PN_ROW_LOCK(fp) ((void)0)
#define PN_ROW_UNLOCK(fp) ((void)0)
#endif

// Reads one row (up to and including its '\n', or to EOF) into buf,
// NUL-terminated, storing at most cap-1 bytes. Returns 1 for a row,
// 0 at EOF with nothing read, -1 on a read error with nothing read
// (r31: that returned 0 too, so a torn table read as a clean EOF and
// its rows so far were trusted whole; *bad is set as well). *len
// (when given) is the row's real
// length in bytes, newline included, saturating at SIZE_MAX; *bad
// (when given) is set when the row did not fit or held an embedded
// NUL -- either way the stored prefix must not be trusted as the row.
static inline int pn_bounded_row(FILE *fp, char *buf, size_t cap,
                                 size_t *len, int *bad) {
    size_t real = 0, stored = 0;
    int any = 0, b = 0, c;
    /* r230 (04-5): len/bad dentro de buf (o solapados entre si): la
     * escritura final de len/bad pisaba el prefijo guardado y su
     * NUL. Sin sitio donde escribirlos no hay fila que fiar. */
    if (buf && cap) { uintptr_t lo = (uintptr_t)buf, hi = lo + cap;
        if ((len && (uintptr_t)len >= lo && (uintptr_t)len < hi) || (bad && (uintptr_t)bad >= lo && (uintptr_t)bad < hi)) return -1; }
    if (len && bad && (uintptr_t)len < (uintptr_t)bad + sizeof *bad && (uintptr_t)bad < (uintptr_t)len + sizeof *len) return -1;
    if (len) *len = 0;
    if (bad) *bad = 0;
    if (!fp || !buf || !cap) { if (buf && cap) buf[0] = '\0'; if (bad) *bad = 1; return -1; }   // r75: read as a clean EOF
    /* r189 (04-5): fgetc bloqueaba por byte: una fila artesanal
     * enorme costaba una llamada con lock por byte. Un solo
     * flockfile y getc_unlocked donde existe; misma semantica
     * (longitud, NUL, truncado, error, no pasar del salto). */
    PN_ROW_LOCK(fp);
    clearerr(fp);   /* r195 (04-5): un error previo pegajoso marcaba mala la primera fila buena / EOF como -1; el error que cuenta es el de esta lectura */
    while ((c = PN_ROW_GETC(fp)) != EOF) {
        any = 1;
        if (real < (size_t)-1) real++;
        if (c == '\0') b = 1;
        if (stored + 1 < cap) buf[stored++] = (char)c;
        else b = 1;
        if (c == '\n') break;
    }
    int read_err = ferror(fp);
    /* r191 (04-8): el indicador de error es pegajoso: sin clearerr
     * una fila posterior leida bien se marcaba mala y un EOF limpio
     * devolvia -1 para siempre tras un error transitorio. */
    if (read_err) clearerr(fp);
    PN_ROW_UNLOCK(fp);
    if (!any) { buf[0] = '\0'; if (read_err) { if (bad) *bad = 1; return -1; } return 0; }   /* r171 (04-7): en EOF limpio buf quedaba con la fila anterior sin terminar */
    if (read_err) b = 1;   // r30: a read error mid-row returned its prefix as a whole row
    buf[stored] = '\0';
    if (len) *len = real;
    if (bad) *bad = b;
    return 1;
}

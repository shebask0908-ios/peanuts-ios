// the hook guard, in a run with an exlaunch-style hook module (dm.h g_hook_pack). exlaunch writes into main through a writable view (hle_svc.c process_view): a hook is one
// word, `b <callback>`, when the callback is within a branch's reach (the normal case: the hook module stands right after the game's modules), else four or five words
// (`ldr x17, #8; br x17` and the address, after a nop for alignment); the displaced words go to a trampoline, which runs them when the callback calls the original. A
// code patch writes its own instructions. Here main runs rewritten (packer/patch_nso.py), and main.changed.tsv lists every text word whose instruction no longer runs as
// the file has it, with the file's own bytes of those words in main.orig.bin. A write meets such a word in three ways:
//   - the word was changed in place (an x18 site's branch to its stub, a cut, a lock acquire made ldaxr, the first word of a moved sequence): a one-word hook works, as its
//     trampoline runs that word and the stub returns to the word after it; a patch replaces the rewritten word, as it replaces the file's;
//   - the word still holds the file's instruction but runs from a copy (the middle of a sequence the rewriter moved, a spin wait after its first pass): what is written
//     there does not run, or only once; logged in red;
//   - a far hook over any changed word: the stub or the copy returns into the hook's own words, which would crash the game; refused, the words written back.
// The same lines peanuts_helper.cpp (CheckMainTargets) and peanuts_patches.cpp draw for a companion's patches. Reads the tables once, at the first view of main
#include "dm.h"
#include <fcntl.h>
#include <sys/stat.h>   /* r152 (04-10) */
#include <strings.h>
#include <stdatomic.h>   /* r157 (04-4) */
#include <unistd.h>

#define HOOK_LOG(...) do { static _Atomic int said_; if (atomic_load_explicit(&said_, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_, 1, memory_order_relaxed) < 8 /* r164 (04-5): contador de log sin carga previa, envolvia y reabría el log */) LOG(__VA_ARGS__); } while (0)   /* r157 (04-4): log por escritura guest */
typedef struct { uint32_t off, len, pos; } run_t;   // a changed run of main's text, and where its file bytes start in main.orig.bin
static run_t *g_run; static int g_nrun; static uint8_t *g_orig; static int g_state;   // 0 not read, 1 read, -1 not there

static void tables_load(void) {
    g_state = -1;
    char p[1100], line[128], bid[40] = "";
    /* r118 (04-4): la ruta truncada en silencio abria otro archivo */
    if (snprintf(p, sizeof p, "%s/main.changed.tsv", dm_main_dir()) >= (int)sizeof p) { LOG("[RED] hooks: main's directory path is too long: hooks into main are not checked"); return; }
    /* r152 (04-10): fopen sobre un FIFO plantado colgaba la primera
     * vista de main. Solo regular/no bloqueante. */
    int tfd = open(p, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    struct stat tst; FILE *f = tfd >= 0 && !fstat(tfd, &tst) && S_ISREG(tst.st_mode) ? fdopen(tfd, "r") : NULL;
    if (!f) { if (tfd >= 0) close(tfd); LOG("[RED] hooks: no %s: what a hook module writes into main is not checked", p); return; }
    int cap = 0, have_bid = 0; uint32_t pos = 0; unsigned long off, len; uint64_t prev_end = 0;
    size_t total = 0;   /* r199 (04-7): sin cota total, un main.changed.tsv de GiB de comentarios se leia entero en la primera vista de main; pasado el tope, como ilegible: hooks sin comprobar */
    while (fgets(line, sizeof line, f)) {
        size_t ll = strlen(line);   // r76: as hle_cheats.c's twin: junk lines were skipped, not refused whole
        total += ll;
        if (total > (128u << 20)) { LOG("[RED] hooks: %s is over %d bytes: hooks into main are not checked", p, 128 << 20); fclose(f); g_nrun = 0; return; }
        if ((ll == sizeof line - 1 && line[ll - 1] != '\n' && fgetc(f) != EOF) || ferror(f))   /* r166 (04-5): ultima linea de exactamente 127 bytes sin newline se rechazaba como ilegible entera */ { LOG("[RED] hooks: %s is not readable whole: hooks into main are not checked", p); fclose(f); g_nrun = 0; return; }
        char *s = line; while (*s == ' ' || *s == '\t') s++;
        if (*s == '\n' || *s == '\r' || !*s) continue;
        if (!strncmp(s, "# BUILD_ID ", 11)) {
            char *t = s + 11, *e = t; while (*e && *e != ' ' && *e != '\t' && *e != '\r' && *e != '\n') e++;
            char *r = e; while (*r == ' ' || *r == '\t' || *r == '\r' || *r == '\n') r++;
            if (have_bid || e == t || (size_t)(e - t) >= sizeof bid || *r) { LOG("[RED] hooks: %s has a bad or repeated BUILD_ID: hooks into main are not checked", p); fclose(f); g_nrun = 0; return; }
            memcpy(bid, t, (size_t)(e - t)); bid[e - t] = 0; have_bid = 1; continue;
        }
        if (*s == '#') continue;
        char *e1, *e2; errno = 0; off = strtoul(s, &e1, 16);
        char *q = e1; while (*q == ' ' || *q == '\t') q++;
        len = e1 > s && q > e1 && *q != '-' && *q != '+' ? strtoul(e1, &e2, 16) : 0;
        if (e1 > s && len) { while (*e2 == ' ' || *e2 == '\t' || *e2 == '\r' || *e2 == '\n') e2++; } else e2 = (char *)"x";
        if (*s == '-' || *s == '+' || e1 == s || !len || len > (1u << 24) || errno || *e2) {
            LOG("[RED] hooks: %s has a run line this host cannot take as written: hooks into main are not checked", p); fclose(f); g_nrun = 0; return;
        }
        // run_at binary-searches: runs must be sorted, disjoint and fit the u32 table and main.orig.bin; a damaged table is refused whole, not half-trusted
        if (off > UINT32_MAX - len || off < prev_end || pos > (256u << 20) - len) { LOG("[RED] hooks: %s has a run out of order or too large: hooks into main are not checked", p); fclose(f); g_nrun = 0; return; }
        prev_end = off + len;
        if (g_nrun == cap) { if (cap > (1 << 24)) { LOG("[RED] hooks: %s has too many runs: hooks into main are not checked", p); fclose(f); g_nrun = 0; return; } cap = cap ? 2 * cap : 1024; run_t *r = realloc(g_run, (size_t)cap * sizeof *r); if (!r) { LOG("[RED] hooks: no memory for the runs of %s: hooks into main are not checked", p); fclose(f); g_nrun = 0; return; } g_run = r; }   /* r188 (04-4): los demas fallos de carga logueaban, estos dos no */
        g_run[g_nrun++] = (run_t){(uint32_t)off, (uint32_t)len, pos}; pos += (uint32_t)len;
    }
    if (ferror(f)) { LOG("[RED] hooks: %s could not be read whole: hooks into main are not checked", p); fclose(f); g_nrun = 0; return; }
    fclose(f);
    const char *mb = dm_main_build(); if (!mb) mb = "";   // r91: a main with no build id crashed strcasecmp
    if (!have_bid || strcasecmp(bid, mb)) { LOG("[RED] hooks: %s is for build %s, not main's %s: hooks into main are not checked", p, bid, mb); g_nrun = 0; return; }
    if (snprintf(p, sizeof p, "%s/main.orig.bin", dm_main_dir()) >= (int)sizeof p) { LOG("[RED] hooks: main's directory path is too long: hooks into main are not checked"); g_nrun = 0; return; }   /* r118 (04-4) */
    int fd = open(p, O_RDONLY | O_NONBLOCK | O_CLOEXEC);   /* r152 (04-10): FIFO colgaba la lectura */
    { struct stat ost; if (fd >= 0 && (fstat(fd, &ost) || !S_ISREG(ost.st_mode))) { close(fd); fd = -1; } }
    char more; size_t got = 0;
    if (fd >= 0 && (g_orig = malloc(pos ? pos : 1))) while (got < pos) { ssize_t k = read(fd, g_orig + got, pos - got); if (k < 0 && errno == EINTR) continue; if (k <= 0) break; got += (size_t)k; }   // a short read is not a short file; r134 (04-7): EINTR no es un archivo corto
    ssize_t extra; do { extra = fd >= 0 ? read(fd, &more, 1) : -1; } while (extra < 0 && errno == EINTR);   /* r134 (04-7) */
    if (fd < 0 || !g_orig || got != pos || extra != 0) {
        LOG("[RED] hooks: %s is missing or not the size main.changed.tsv says: hooks into main are not checked (build the game again)", p);
        if (fd >= 0) close(fd);
        g_nrun = 0; return;
    }
    close(fd);
    g_state = 1;
}
static int run_at(uint64_t off) {   // the changed run holding the word at off, or -1
    int lo = 0, hi = g_nrun;
    while (lo < hi) { int mid = (lo + hi) / 2; if ((uint64_t)g_run[mid].off + g_run[mid].len <= off) lo = mid + 1; else hi = mid; }
    return lo < g_nrun && g_run[lo].off <= off ? lo : -1;
}

int dm_hook_guard(const module_t *m, uint64_t off, uint8_t *view, const uint8_t *before, size_t n) {
    if (!m || !view || !before || off > UINT64_MAX - n) return 0;
    /* r91: two guest threads writing main at once both ran tables_load:
     * realloc of g_run under the other's binary search, g_state torn. */
    static pthread_once_t tables_once = PTHREAD_ONCE_INIT;
    pthread_once(&tables_once, tables_load);
    int refused = 0;
    for (size_t i = 0, j; i + 4 <= n; i = j) {
        if (!memcmp(view + i, before + i, 4)) { j = i + 4; continue; }
        for (j = i; j + 4 <= n && memcmp(view + j, before + j, 4); j += 4) {}   // [i, j): words written in one piece
        unsigned long long at = off + i; unsigned words = (unsigned)((j - i) / 4);
        if (at >= m->text_end) { HOOK_LOG("hooks: main+%#llx: %u word%s of data written", at, words, words == 1 ? "" : "s"); continue; }
        if (g_state < 0) { HOOK_LOG("[RED] hooks: main+%#llx: %u word%s written, not checked", at, words, words == 1 ? "" : "s"); continue; }
        unsigned changed = 0, copied = 0;
        for (uint64_t w = at; w < off + j; w += 4) {
            int k = run_at(w); if (k < 0) continue;
            changed++;
            if (g_run[k].pos + (w - g_run[k].off) + 4 <= (uint64_t)g_run[k].pos + g_run[k].len &&
                !memcmp(before + (w - off), g_orig + g_run[k].pos + (w - g_run[k].off), 4)) copied++;   // the file's own word, run from a copy
        }
        /* r107 (04-6): el patron solo se miraba al principio del chunk;
         * un far-hook pegado a otro cambio (patch en la palabra
         * anterior, dos hooks adyacentes, primera palabra igual a la
         * original) empezaba despues y no se rechazaba. Se busca en
         * cada posicion que caiga sobre una palabra cambiada, y en las
         * dos anteriores al chunk por si su primera palabra no cambio. */
        int far = 0;
        for (size_t s = i >= 8 ? i - 8 : 0; s + 8 <= n && s < j && !far; s += 4) {
            uint32_t w[3] = {0}; memcpy(w, view + s, n - s < sizeof w ? n - s : sizeof w);
            int len = (w[0] == 0x58000051u && w[1] == 0xd61f0220u) ? 8
                    : (w[0] == 0xd503201fu && w[1] == 0x58000051u && w[2] == 0xd61f0220u) ? 12 : 0;   // ldr x17, #8; br x17 (after a nop)
            if (!len || s + (size_t)len > n) continue;
            for (size_t q = s; q < s + (size_t)len; q += 4)
                if (q >= i && q < j && run_at(off + q) >= 0) far = 1;
        }
        if (changed && far) {
            memcpy(view + i, before + i, j - i);
            /* r176 (04-5): refused (int) sumaba words sin cota: una
             * escritura guest enorme envolvia el conteo a negativo y
             * el llamante leia "nada rechazado". Satura. */
            refused = words > (unsigned)(INT32_MAX - refused) ? INT32_MAX : refused + (int)words;
            HOOK_LOG("[RED] hooks: main+%#llx refused: a %u-word hook over %u word(s) the rewriter changed, whose stub or copy would return into it (main+%#llx stays as rewritten)", at, words, changed, at);
        } else if (copied) HOOK_LOG("[RED] hooks: main+%#llx (%u word%s): %u run from a copy the rewriter made (a moved sequence or a spin wait), so what was written there does not run", at, words, words == 1 ? "" : "s", copied);
        else if (changed) HOOK_LOG("hooks: main+%#llx (%u word%s): on %u word(s) the rewriter changed in place, which keep working through the rewritten word", at, words, words == 1 ? "" : "s", changed);
        else HOOK_LOG("hooks: main+%#llx (%u word%s) written", at, words, words == 1 ? "" : "s");
    }
    /* r118 (04-4): el bucle solo mira palabras enteras: una
     * escritura de 1-3 bytes al final del rango (o todo el rango,
     * si es menor que una palabra) no se clasificaba ni se
     * registraba, aunque cayera sobre texto cambiado por el
     * rewriter y corrompiera la palabra reescrita. La cola parcial
     * se clasifica byte a byte contra los runs: sobre texto
     * cambiado se rechaza (se restaura), fuera se registra. */
    size_t tail = n & ~(size_t)3;
    if (tail < n && memcmp(view + tail, before + tail, n - tail)) {
        unsigned long long at = off + tail;
        int on_changed = 0;
        if (g_state >= 0) for (size_t q = tail; q < n; q++) if (run_at(off + q) >= 0) on_changed = 1;
        if (at < m->text_end && on_changed) {
            memcpy(view + tail, before + tail, n - tail);
            if (refused < INT32_MAX) refused++;   /* r181 (04-6): la cola parcial sumaba sin cota sobre el contador ya saturado (r176): UB y conteo negativo */
            HOOK_LOG("[RED] hooks: main+%#llx refused: a %zu-byte partial-word write over text the rewriter changed (main+%#llx stays as rewritten)", at, n - tail, at);
        } else if (at < m->text_end && g_state < 0) HOOK_LOG("[RED] hooks: main+%#llx: %zu byte(s) written, not checked", at, n - tail);
        else HOOK_LOG("hooks: main+%#llx: %zu byte(s) of a partial word written", at, n - tail);
    }
    return refused;
}

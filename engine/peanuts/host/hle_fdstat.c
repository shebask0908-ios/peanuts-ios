// Diagnostic DM_FD_LOG=<seconds>: every this many seconds log one line with "the number and breakdown of file descriptors the process has in use" (whether long play sessions will hit the open file limit: the iOS soft limit defaults to 256, raised to 4096 at startup in host_preload, main.c).
// fstat each descriptor to determine its type; for regular files / directories get the path (plat_fd_path: fcntl F_GETPATH, /proc/self/fd) and classify by where it points. Read-only, touches no descriptor; no thread is started when the variable is unset.
#include "hle.h"
#if defined(__unix__) || defined(__APPLE__)
size_t strnlen(const char *, size_t);   /* r198 (04-9): -std=c11 estricto no la declara sin feature macros */
#endif
#include "dm.h"
#include <fcntl.h>
#include <errno.h>   /* r157 (04-10) */
#include <time.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/param.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>

static void *fdstat_main(void *arg) {
    int every = (int)(intptr_t)arg; char prev[1024] = "";
    for (unsigned round = 1;; round++) {
        /* r157 (04-10): sleep interrumpido adelantaba la ronda y un
         * getrlimit fallido logueaba "soft limit 0". */
        { struct timespec left = {(time_t)every, 0}; while (nanosleep(&left, &left) && errno == EINTR) {} }
        struct rlimit rl = {0}; int rl_ok = !getrlimit(RLIMIT_NOFILE, &rl); long sc = sysconf(_SC_OPEN_MAX);
        /* r106: el tope fijo 8192 dejaba fuera todo fd >= 8192 cuando el
         * limite blando era mayor: el diagnostico infracontaba justo en
         * la fuga que busca. Se escanea hasta el limite (acotado). */
        long want = sc > 0 ? sc : 8192; if (rl_ok && rl.rlim_cur != RLIM_INFINITY && rl.rlim_cur > (rlim_t)want) want = rl.rlim_cur > 262144 ? 262144 : (long)rl.rlim_cur;
        int max = want > 262144 ? 262144 : (int)want;
        int total = 0, romfs = 0, save = 0, logf = 0, cache = 0, dev = 0, sock = 0, pipe_ = 0, kq = 0, dir = 0, other = 0, hi = -1; char sample[400] = ""; int sk = 0;
        for (int fd = 0; fd < max; fd++) { struct stat st; if (fstat(fd, &st)) continue; total++; hi = fd;
            if (S_ISSOCK(st.st_mode)) { sock++; continue; } if (S_ISFIFO(st.st_mode)) { pipe_++; continue; } if (S_ISCHR(st.st_mode) || S_ISBLK(st.st_mode)) { dev++; continue; }
            /* r127 (04-6): categorias excluyentes. Un directorio sumaba en
             * dir y ademas en su categoria, y el desglose superaba el
             * total. Directorio = categoria propia, sin sumar dos veces.
             * r176 (04-7): el directorio se contaba tras pedir su ruta
             * (plat_fd_path por fd, en cada ronda) para tirarla. */
            if (S_ISDIR(st.st_mode)) { dir++; continue; }
            char p[1024] = ""; int prc = plat_fd_path(fd, p, sizeof p); p[sizeof p - 1] = 0;   // r94: a path filling the buffer without a NUL made strstr read past it
            if (prc || !p[0]) { if (S_ISREG(st.st_mode)) other++; else kq++; continue; }
            if (strstr(p, "romfs") || strstr(p, "RomFS")) romfs++;
            else if (strstr(p, "/save")) save++;
            else if (strstr(p, ".log") || strstr(p, "boot.txt") || strstr(p, ".jsonl") || strstr(p, ".tsv")) logf++;
            else if (strstr(p, "/Caches/") || strstr(p, "/cache/") || strstr(p, ".metallib") || strstr(p, "/tmp/") || strstr(p, "/var/folders/")) cache++;
            else { other++; if (sk < 300) { const char *b = strrchr(p, '/'); b = b ? b + 1 : p;
                /* r127 (04-6): el basename tal cual en la linea: un nombre
                 * con salto de linea forjaba lineas del diagnostico.
                 * Controles saneados a '?', acotado a la muestra. */
                char clean[128]; size_t ci = 0;
                for (; b[ci] && ci < sizeof clean - 1; ci++) clean[ci] = (unsigned char)b[ci] < 0x20 || (unsigned char)b[ci] == 0x7f ? '?' : b[ci];
                clean[ci] = 0;
                int w = snprintf(sample + sk, sizeof sample - sk, " %s", clean);
                if (w > 0) sk += w < (int)sizeof sample - sk ? w : (int)sizeof sample - sk - 1; } } }   // snprintf counts what it would have written: sk must stay inside sample
        /* r169 (04-5): getrlimit fallido imprimia el limite blando
         * como 18446744073709551615, un maximo que no consta. */
        /* r171 (04-1): RLIM_INFINITY se imprimia como
         * 18446744073709551615, un limite que no consta (como el
         * getrlimit fallido de r169). */
        char soft[32]; if (rl_ok && rl.rlim_cur == RLIM_INFINITY) snprintf(soft, sizeof soft, "infinity");
        else if (rl_ok) snprintf(soft, sizeof soft, "%llu", (unsigned long long)rl.rlim_cur); else snprintf(soft, sizeof soft, "unknown");
        /* r181 (04-9): el escaneo se capaba a 262144 sin decirlo y
         * la linea imprimia el limite entero como si el conteo
         * fuera completo, justo en la fuga que busca. */
        int capped = sc > 262144 || (rl_ok && rl.rlim_cur != RLIM_INFINITY && rl.rlim_cur > 262144);
        char line[1024]; snprintf(line, sizeof line, "in use %d (highest %d, soft limit %s): resource archives %d, save data %d, logs %d, cache / temp %d, devices %d, sockets %d, pipes %d, other kernel objects %d, other files %d%s%s, directories %d%s",
                                   total, hi, soft, romfs,   /* r157 (04-10) */ save, logf, cache, dev, sock, pipe_, kq, other, other ? ":" : "", other ? sample : "", dir, capped ? " (scan capped at 262144)" : "");
        LOG("descriptors round %u (every %d s) %s%s", round, every, line, strcmp(line, prev) ? "" : " (same as last time)"); strlcpy(prev, line, sizeof prev);
    }
    return NULL;
}
__attribute__((constructor)) static void fdstat_init(void) {
    /* r94: strtol accepted "5junk" and a negative past -2^31 wrapped in
     * the (int) cast to a positive interval, starting the diagnostic
     * thread for a value that asked for none. Exact digits only. */
    const char *e = getenv("DM_FD_LOG"); long v = 0;
    if (e && strnlen(e, 257) > 256) e = "largo";   /* r198 (04-9): recorte/strlen/bucle escaneaban un env enorme entero por unos segundos cortos; cae al [RED]/off como la basura */
    /* r152 (04-4): sin recorte, "30\r\n" apagaba con [RED]. */
    if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; }
    size_t en = e ? strlen(e) : 0;
    while (en && (e[en - 1] == ' ' || e[en - 1] == '\t' || e[en - 1] == '\r' || e[en - 1] == '\n')) en--;
    if (!en) return;
    /* r124 (04-10): basura se ignoraba en silencio, un valor enorme se
     * clampaba sin decirlo y si pthread_create fallaba el diagnostico
     * pedido no existia sin una linea. Todo dicho una vez. */
    int clamped = 0;
    for (const char *q = e; q < e + en; q++) {
        if (*q < '0' || *q > '9') { LOG("[RED] DM_FD_LOG: want seconds 1..86400; descriptor log off"); return; }
        /* r134 (04-1): al clampaba se dejaba de mirar el resto y
         * "99999junk" arrancaba el diagnostico en vez de rechazarse. */
        if (!clamped) { v = v * 10 + (*q - '0'); if (v > 86400) { v = 86400; clamped = 1; } }
    }
    if (clamped) LOG("[RED] DM_FD_LOG: over 86400 s; clamped to 86400");
    int every = (int)v;
    if (every <= 0) { LOG("[RED] DM_FD_LOG: want seconds 1..86400; descriptor log off"); return; }
    pthread_t t;
    if (pthread_create(&t, NULL, fdstat_main, (void *)(intptr_t)every))
        LOG("[RED] DM_FD_LOG: cannot start the descriptor log thread");
    else pthread_detach(t);
}

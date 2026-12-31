// Probes DM_PROBE: when the debugger needs a system authorization prompt on the Mac, use this to print registers and a backtrace at a guest address.
#include "dm.h"
#include <math.h>
#include <signal.h>
#include <dlfcn.h>
#include <sys/mman.h>
#include <pthread.h>
#include <stdatomic.h>
#include <unistd.h>
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <fcntl.h>   /* r153 (04-6) */
#include <sys/stat.h>
void crash_set_trap_hook(int (*fn)(ucontext_t *uc));
/* r122 (04-4/04-5/04-6): los specs de diagnostico se parseaban con
 * sscanf/strto* / atoi sin endptr ni cotas: basura tras el numero
 * valia, un enorme era UB en %d/%lx y un registro x32 se enmascaraba
 * a x0. Parseo exacto acotado compartido; el llamante decide die/log.
 * r207 (04-2): el comentario se cerraba en «strto* /» y el resto
 * quedaba como codigo: no compilaba. */
static int probe_u64(const char **pp, int base, uint64_t max, uint64_t *out) {
    const char *p = *pp; if (!p || !*p) return 0;
    uint64_t v = 0; int any = 0;
    for (; *p; p++) {
        int d;
        if (*p >= '0' && *p <= '9') d = *p - '0';
        else if (base == 16 && *p >= 'a' && *p <= 'f') d = *p - 'a' + 10;
        else if (base == 16 && *p >= 'A' && *p <= 'F') d = *p - 'A' + 10;
        else break;
        if ((uint64_t)d >= (uint64_t)base || v > (max - (uint64_t)d) / (uint64_t)base) return 0;
        v = v * (uint64_t)base + (uint64_t)d; any = 1;
    }
    if (!any) return 0;
    *pp = p; *out = v; return 1;
}
static int probe_exact_u64(const char *s, int base, uint64_t max, uint64_t *out) {
    const char *p = s; return probe_u64(&p, base, max, out) && !*p;
}
static int probe_reg(const char **pp, int *out) {   // xN con N 0..30: x31+ no se enmascara a otro registro
    const char *p = *pp; if (!p || *p != 'x') return 0; p++;
    uint64_t v; if (!probe_u64(&p, 10, 30, &v)) return 0;
    *pp = p; *out = (int)v; return 1;
}
// Syntax module:offset[@x0 offset]. Put a brk at the guest address; on hit print x0..x3 (and the readable strings they point to) and a backtrace, then execute the original instruction from a trampoline slot and jump back.
// The trampoline borrows x16: place probes only at function entries or at points where x16 is dead; the original instruction must not be PC-relative (adr/adrp/b/bl/ldr literal/cbz...).
#define MAX_PROBE 64
typedef void (*probe_fn)(ucontext_t *uc);
static struct { uint64_t at; uint32_t *slot; unsigned hits, seen; char name[40]; long dump, dpost; probe_fn fn; int freg; long foff; uint64_t fval; int hreg; int once; } g_probe[MAX_PROBE];   // once: removed after its callback's first hit   // dpost: @*xN+off+dpost

// !xN: treat xN as a sead::ExpHeap and print its free and used blocks (block size at block +0x18, alignment pad at +0x12). Settings (peanuts-docs/agents/05-debugging.md):
// DM_PROBE_HEAP=<name>,<start>,<size>,<free list>,<used list> layout by sead version (hex; node offset at list +0x14), default SMBW 0,28,30,b0,c8 (no name), BotW 28,38,40,e0,f8;
// DM_PROBE_HEAPNAME=<text> only heaps whose name contains it; the DM_PROBE option heapwords: each used block's first two words; DM_PROBE_HEAPFRAME=<vtable offset in main> heaps of that class
// are frame heaps (head +0xe0, tail +0xe8); the DM_PROBE option heapraw: the heap object's first 0x130 bytes
static struct { _Atomic int init; int words, raw; long lay[5], frame_vt; const char *want; } g_hw = { .lay = { 0, 0x28, 0x30, 0xb0, 0xc8 } };
static void probe_heapcfg(void) {
    /* r122 (04-5): sscanf %lx sin cotas (enorme UB, parciales y
     * basura aceptados, layout negativo/enorme envolvia h+lay) y
     * init plano entre hilos. Exacto: 5 offsets hex <=0x10000 o se
     * quedan los defaults dicho en rojo; publicacion una vez. */
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&mu);
    if (atomic_load(&g_hw.init)) { pthread_mutex_unlock(&mu); return; }
    const char *e = getenv("DM_PROBE_HEAP");
    if (e && *e) {
        long lay[5]; const char *p = e; int ok = 1;
        for (int i = 0; i < 5 && ok; i++) {
            uint64_t v; ok = probe_u64(&p, 16, 0x10000, &v); lay[i] = (long)v;
            if (ok && i < 4) ok = *p == ',' && (p++, 1);
        }
        if (ok && !*p) memcpy(g_hw.lay, lay, sizeof lay);
        else LOG("[RED] DM_PROBE_HEAP: want 5 hex offsets <=10000 comma separated: keeping the default layout");
    }
    e = getenv("DM_PROBE_HEAPFRAME");
    uint64_t fv;
    g_hw.frame_vt = e && *e && probe_exact_u64(e, 16, 0x7fffffffffffULL, &fv) ? (long)fv : -1;
    if (e && *e && g_hw.frame_vt < 0) LOG("[RED] DM_PROBE_HEAPFRAME: not a hex offset: ignored");
    g_hw.want = getenv("DM_PROBE_HEAPNAME");
    atomic_store_explicit(&g_hw.init, 1, memory_order_release);
    pthread_mutex_unlock(&mu);
}
static int rd64(uint64_t a, uint64_t *v) { return !plat_mem_read(a, v, 8); }
static void probe_word(uint64_t v) {   // A word as module+offset when it points into a module (a vtable names the object)
    module_t *m = v > 0x10000 ? module_of((void *)v) : NULL;
    if (m) fprintf(stderr, "%s+%llx", m->name, (unsigned long long)(v - (uint64_t)m->base)); else fprintf(stderr, "%llx", (unsigned long long)v);
}
static void probe_heapname(uint64_t h, char *nm, size_t n) {   // sead heaps are named (resource heaps after their file)
    uint64_t np = 0; nm[0] = 0;
    if (g_hw.lay[0] && rd64(h + g_hw.lay[0], &np) && np) { nm[plat_mem_read(np, nm, n - 1) ? 0 : n - 1] = 0; for (int k = 0; nm[k]; k++) if (nm[k] < 0x20 || nm[k] > 0x7e) { nm[k] = 0; break; } }
}
static void probe_heapwalk(uint64_t h) {
    char nm[128]; probe_heapname(h, nm, sizeof nm);
    uint64_t start = 0, size = 0, vt = 0; rd64(h + g_hw.lay[1], &start); rd64(h + g_hw.lay[2], &size); rd64(h, &vt);
    module_t *vm = vt ? module_of((void *)vt) : NULL;
    if (g_hw.frame_vt > 0 && vm && !strcmp(vm->name, "main") && vt - (uint64_t)vm->base == (uint64_t)g_hw.frame_vt) {
        uint64_t hd = 0, tl = 0; rd64(h + 0xe0, &hd); rd64(h + 0xe8, &tl);
        fprintf(stderr, "[dm]   FrameHeap %#llx \"%s\" size %#llx head +%#llx tail +%#llx free %#llx\n", (unsigned long long)h, nm, (unsigned long long)size, (unsigned long long)(hd - start), (unsigned long long)(tl - start), (unsigned long long)(tl - hd));
        return;
    }
    fprintf(stderr, "[dm]   ExpHeap %#llx \"%s\" start %#llx size %#llx\n", (unsigned long long)h, nm, (unsigned long long)start, (unsigned long long)size);
    if (g_hw.raw) { fprintf(stderr, "[dm]   heap words:"); for (int k = 0; k < 0x130; k += 8) { uint64_t v = 0; rd64(h + k, &v); fprintf(stderr, "%s+%x=", k % 64 ? " " : "\n[dm]     ", k); probe_word(v); } fputc('\n', stderr); }
    static const char *L[2] = { "free", "used" };
    for (int k = 0; k < 2; k++) {
        uint64_t list = h + g_hw.lay[3 + k], offw = 0, node = 0, sum = 0, pads = 0; int n = 0; rd64(list + 0x14, &offw); int32_t off = (int32_t)offw;
        rd64(list + 8, &node);
        fprintf(stderr, "[dm]   %s:", L[k]);
        while (node && node != list && n < 4000) {
            uint64_t blk = node - off, bsz = 0, w2 = 0; rd64(blk + 0x18, &bsz); rd64(blk + 0x10, &w2);
            unsigned pad = (unsigned)(w2 >> 16) & 0xffff;
            if (g_hw.words && k) {
                uint64_t a = 0, b = 0; rd64(blk + 0x20, &a); rd64(blk + 0x28, &b);
                fprintf(stderr, "\n[dm]     %llx+%llx pad %x: ", (unsigned long long)(blk - start), (unsigned long long)bsz, pad); probe_word(a); fputc(' ', stderr); probe_word(b);
            } else {
                fprintf(stderr, "%s%llx+%llx", n % 8 ? " " : "\n[dm]     ", (unsigned long long)(blk - start), (unsigned long long)bsz);
                if (pad) fprintf(stderr, "p%x", pad);
            }
            sum += bsz; pads += pad; n++;
            if (!rd64(node + 8, &node)) break;
        }
        fprintf(stderr, "\n[dm]   %s %d blocks %#llx bytes, alignment pads %#llx\n", L[k], n, (unsigned long long)sum, (unsigned long long)pads);
    }
}   // dump: on hit print 16 bytes at [x0+dump] (-1 = do not print); fn: dedicated handler (replaces the default print)
static int g_nprobe;
static uint64_t g_probe_frame_first, g_probe_frame_last = UINT64_MAX;
static int g_probe_all;      // DM_PROBE option all: also print x8-x18
static long g_probe_x2;      // DM_PROBE option x2=<hex bytes>: also print the memory x2 points to (to read object fields)
static unsigned g_probe_limit, g_probe_every;   // DM_PROBE_LIMIT printed hits per probe; DM_PROBE_EVERY=N every hit counts, every N-th prints (#N is then the true hit count: rates; nxnative d0182aa2)
uint64_t dm_guest_frame(void);
static void probe_str(uint64_t p) {
    char buf[80]; size_t got = sizeof buf - 1;
    if (p < 0x1000 || plat_mem_read(p, buf, got)) return;
    buf[got] = 0; int n = 0; while (buf[n] >= 0x20 && buf[n] < 0x7f) n++;
    if (n >= 3 && (buf[n] == 0 || n == (int)got)) { fprintf(stderr, " \"%.*s\"", n, buf); return; }
    // Game string object {char* pointer, u64 length, u64 capacity|top bit} (the path argument of 0xdf67f0 FJSONUtils has exactly this layout)
    if (got >= 24) {
        uint64_t ptr, len; memcpy(&ptr, buf, 8); memcpy(&len, buf + 8, 8);
        char t[96];
        if (len >= 3 && len < sizeof t && !plat_mem_read(ptr, t, len)) {
            int k = 0; while (k < (int)len && t[k] >= 0x20 && t[k] < 0x7f) k++;
            if (k == (int)len) fprintf(stderr, " S\"%.*s\"", (int)len, t);
        }
    }
}
// DM_PROBE_DUMP=module:offset:length[:file]: on the first hit of any probe, write that range of guest memory to a file (default run/platform/probe_dump.bin)
static void probe_dump_once(void) {
    /* r122 (04-4): spec truncada en silencio, strtok colapsaba
     * campos vacios, offset/longitud sin validar y fwrite desde
     * m->base+offset sin comprobar el modulo: leia fuera, tumbaba
     * el host o escribia un archivo enorme. Exacto y dentro del
     * modulo; fwrite/fclose comprobados; done atomico. */
    static _Atomic int done; const char *e = getenv("DM_PROBE_DUMP");
    if (!e || atomic_exchange(&done, 1)) return;
    /* r153 (04-6): la spec no se recortaba (CRLF de env.txt entraba
     * en el ultimo campo/ruta) y fopen("wb") seguia un symlink
     * plantado truncando su destino; los logs ecoaban la ruta. */
    while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;
    size_t el = strlen(e);
    while (el && (e[el - 1] == ' ' || e[el - 1] == '\t' || e[el - 1] == '\r' || e[el - 1] == '\n')) el--;
    if (!el) return;
    if (el >= 512) { LOG("[RED] DM_PROBE_DUMP: spec too long: not dumping"); return; }
    char spec[512]; memcpy(spec, e, el); spec[el] = 0;
    char *fields[4]; int nf = 0;
    for (char *p = spec;;) {
        if (nf == 4) { LOG("[RED] DM_PROBE_DUMP format: module:offset:length[:file]"); return; }
        fields[nf++] = p;
        char *colon = strchr(p, ':'); if (!colon) break;
        *colon = 0; p = colon + 1;
    }
    if (nf < 3 || !*fields[0] || !*fields[1] || !*fields[2] || (nf == 4 && !*fields[3])) { LOG("[RED] DM_PROBE_DUMP format: module:offset:length[:file]"); return; }
    module_t *m = NULL; for (int i = 0; i < g_nmod; i++) if (!strcmp(g_mod[i].name, fields[0])) m = &g_mod[i];
    uint64_t off, len;
    if (!m || !probe_exact_u64(fields[1], 16, UINT64_MAX, &off) || !probe_exact_u64(fields[2], 16, UINT64_MAX, &len)
        || !len || off > m->size || len > m->size - off) {
        LOG("[RED] DM_PROBE_DUMP: %s+%s length %s is not a range inside the module: not dumping", fields[0], fields[1], fields[2]); return;
    }
    const char *root = getenv("DM_ROOT"), *home = getenv("HOME");
    char def[512];
    int dn = snprintf(def, sizeof def, "%s%s/run/platform/probe_dump.bin", root && *root ? root : home && *home ? home : ".",
                      root && *root ? "" : "/dm-work");
    if (nf < 4 && (dn < 0 || dn >= (int)sizeof def)) { LOG("[RED] DM_PROBE_DUMP: default path too long: not dumping"); return; }
    const char *path = nf == 4 ? fields[3] : def;
    int pfd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0644);   /* r153 (04-6); r175 (04-2): un FIFO como destino del probe dump colgaba el primer hit sin lector (abierto que dejo r174) */
    FILE *fp = pfd >= 0 ? fdopen(pfd, "wb") : NULL;
    if (!fp) { if (pfd >= 0) close(pfd); LOG("[RED] probe dump: cannot open the dump file"); return; }
    size_t wrote = fwrite(m->base + off, 1, (size_t)len, fp);
    int closed = fclose(fp);
    if (wrote != (size_t)len || closed) { LOG("[RED] probe dump %s+%llx length %llx failed (%zu bytes written)", fields[0], (unsigned long long)off, (unsigned long long)len, wrote); return; }
    LOG("probe dump %s+%llx length %llx written", fields[0], (unsigned long long)off, (unsigned long long)len);
}
static int probe_hit(ucontext_t *uc) {   // Registered by probe_install with the SIGTRAP branch of crash.c
    uint64_t pc = PLAT_UC_PC(uc);
    int n = __atomic_load_n(&g_nprobe, __ATOMIC_ACQUIRE);   // probe_add publishes an entry before its brk is written
    for (int i = 0; i < n; i++) if (g_probe[i].at == pc) {
        if (g_probe[i].fn) { g_probe[i].hits++; g_probe[i].fn(uc); PLAT_UC_PC(uc) = (uint64_t)g_probe[i].slot;
            if (g_probe[i].once) {   // the original instruction back in place (this hit still resumes through the slot)
                uint32_t *w = (uint32_t *)(uintptr_t)g_probe[i].at; uint64_t ps = (uint64_t)plat_page_size(), pg = g_probe[i].at & ~(ps - 1);   /* r261 (10-2): pagina cruda <=0/no potencia de dos torcia mascara y mprotect del slot/restaurar/watch */
                if (!mprotect((void *)pg, ps, PROT_READ | PROT_WRITE)) { *w = g_probe[i].slot[0]; if (mprotect((void *)pg, ps, PROT_READ | PROT_EXEC)) LOG("[RED] probe: code page not made executable again (r242 10-5)"); plat_icache_invalidate(w, 4); }
                else LOG("[RED] probe: code page not made writable to restore the original instruction; the brk stays and the next hit traps unhandled (r245 10-2)");
                g_probe[i].at = 0;
            }
            return 1; }
        uint64_t frame = dm_guest_frame();
        if (g_probe_every && frame >= g_probe_frame_first && frame <= g_probe_frame_last && ++g_probe[i].seen % g_probe_every) { PLAT_UC_PC(uc) = (uint64_t)g_probe[i].slot; return 1; }
        if (frame < g_probe_frame_first || frame > g_probe_frame_last || (g_probe_limit && g_probe[i].hits >= g_probe_limit)) {
            PLAT_UC_PC(uc) = (uint64_t)g_probe[i].slot; return 1;
        }
        if (g_probe[i].freg >= 0) {   // ?xN=value / ?[xN+offset]=value: pass through silently when it does not match
            uint64_t v = PLAT_UC_X(uc, g_probe[i].freg);
            if (g_probe[i].foff >= 0 && plat_mem_read(v + g_probe[i].foff, &v, 8)) v = ~g_probe[i].fval;
            if (v != g_probe[i].fval) { PLAT_UC_PC(uc) = (uint64_t)g_probe[i].slot; return 1; }
        }
        if (g_probe[i].hreg >= 0 && g_hw.want) {   // !xN with DM_PROBE_HEAPNAME: report only hits on heaps of that name
            char nm[128]; probe_heapname(PLAT_UC_X(uc, g_probe[i].hreg), nm, sizeof nm);
            if (!strstr(nm, g_hw.want)) { PLAT_UC_PC(uc) = (uint64_t)g_probe[i].slot; return 1; }
        }
        probe_dump_once();
        flockfile(stderr);   // One block per hit when threads hit at once
        { extern uint64_t g_t0_ns; uint64_t now_ns(void); uint32_t thr_cur_handle(void); ++g_probe[i].hits; fprintf(stderr, "[dm] PROBE %s #%u [%.4fs] F=%llu T=%x", g_probe[i].name, g_probe_every ? g_probe[i].seen : g_probe[i].hits, (now_ns() - g_t0_ns) / 1e9, (unsigned long long)frame, thr_cur_handle()); }
        for (int r = 0; r < 8; r++) { uint64_t v = PLAT_UC_X(uc, r); fprintf(stderr, " x%d=%#llx", r, v); probe_str(v); }
        for (int r = 19; r < 24; r++) fprintf(stderr, " x%d=%#llx", r, PLAT_UC_X(uc, r));
        if (g_probe_all) for (int r = 8; r < 19; r++) fprintf(stderr, " x%d=%#llx", r, PLAT_UC_X(uc, r));   // also print x8–x18
        fprintf(stderr, " lr=%#llx", PLAT_UC_LR(uc));
        { uint64_t x8 = PLAT_UC_X(uc, 8); Dl_info di; fprintf(stderr, " x8=%#llx", x8);   // x8: indirect call targets are often here (probe placed before blr x8)
          if (dladdr((void *)x8, &di) && di.dli_sname) fprintf(stderr, " (%s+%#lx)", di.dli_sname, (unsigned long)(x8 - (uint64_t)di.dli_saddr)); }
        if (g_probe[i].dump >= 0) {
            uint8_t b[16];
            int dr = (g_probe[i].dump >> 25) & 31;                                    // @xN+offset: based on xN
            uint64_t at = PLAT_UC_X(uc, dr) + (g_probe[i].dump & 0xffffff);
            if (g_probe[i].dump & 0x1000000) { uint64_t p = 0; if (!plat_mem_read(at, &p, 8) && p) at = p + g_probe[i].dpost; else at = 0; }   // @*offset[+post]: dereference first, then dump (post bytes further on)
            if (at && !plat_mem_read(at, b, 16)) {
                fprintf(stderr, " [%sx%d+%#lx]", (g_probe[i].dump & 0x1000000) ? "*" : "", dr, g_probe[i].dump & 0xffffff);
                if (g_probe[i].dpost) fprintf(stderr, "+%#lx", g_probe[i].dpost);
                fputc('=', stderr); for (int k = 0; k < 16; k++) fprintf(stderr, "%02x", b[k]); }
        }
        fputc('\n', stderr);
        { if (g_probe_x2 > 0) { uint64_t at = PLAT_UC_X(uc, 2); uint8_t b[512]; long n = g_probe_x2 > 512 ? 512 : g_probe_x2, got = n;
            if (!plat_mem_read(at, b, (size_t)n)) { fprintf(stderr, "[dm]   [x2]:"); for (long k = 0; k < (long)got; k += 8) { uint64_t v; memcpy(&v, b + k, 8); fprintf(stderr, "%s%llx", k % 32 ? " " : "\n[dm]   ", (unsigned long long)v); } fputc('\n', stderr); } } }
        if (g_probe[i].hreg >= 0) probe_heapwalk(PLAT_UC_X(uc, g_probe[i].hreg));
        dm_backtrace(PLAT_UC_FP(uc));
        funlockfile(stderr);
        PLAT_UC_PC(uc) = (uint64_t)g_probe[i].slot;
        return 1;
    }
    return 0;
}
static uint32_t *g_slots; static int g_slots_sealed;
static void probe_add(module_t *m, uint64_t off, long dump, probe_fn fn) {
    if (g_nprobe >= MAX_PROBE) die("too many probes");
    /* r95: el offset de DM_PROBE/live no se acotaba: leía y parcheaba un
     * brk fuera del módulo (o en una página ajena con mprotect). */
    if (!m || (off & 3) || off > m->size || m->size - off < 4) die("probe %s+%#llx outside the module", m ? m->name : "?", (unsigned long long)off);
    if (!g_slots) { g_slots = mmap(NULL, 0x4000, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0); if (g_slots == MAP_FAILED) die("probe slots mmap"); }
    uint64_t at = (uint64_t)m->base + off;
    uint32_t *w = (uint32_t *)at, *sl = g_slots + g_nprobe * 8;
    /* r242 (10-5): abrir/sellar sin comprobar: si el RWX
     * fallaba (W^X) se escribia el slot sobre la pagina RX
     * y caia sin mensaje; si el sellado fallaba, el slot
     * quedaba no ejecutable y el primer hit saltaba a el.
     * Como el mprotect de la pagina de codigo: die. */
    if (g_slots_sealed && mprotect(g_slots, 0x4000, PROT_READ | PROT_WRITE | PROT_EXEC)) die("probe slots mprotect (open)");   // a probe added while the game runs: the slot page opened for it (still executable: other probes resume through it)
    sl[0] = *w;                                  // Original instruction
    sl[1] = 0x58000050;                          // ldr x16, #8
    sl[2] = 0xD61F0200;                          // br x16
    *(uint64_t *)(sl + 3) = at + 4;
    if (g_slots_sealed) { if (mprotect(g_slots, 0x4000, PROT_READ | PROT_EXEC)) die("probe slots mprotect (seal)"); plat_icache_invalidate(sl, 32); }
    // The entry is complete and counted before the brk is written: a thread of the running game can reach the brk at once (a live probe), and a trap that probe_hit
    // finds no entry for is an unhandled one
    int k = g_nprobe;
    g_probe[k].at = at; g_probe[k].slot = sl; g_probe[k].dump = dump; g_probe[k].fn = fn; g_probe[k].freg = -1; g_probe[k].hreg = -1;
    snprintf(g_probe[k].name, sizeof g_probe[0].name, "%s+%#llx", m->name, off);
    __atomic_store_n(&g_nprobe, k + 1, __ATOMIC_RELEASE);
    uint64_t ps = (uint64_t)plat_page_size(), pg = at & ~(ps - 1);   /* r261 (10-2) */   // the host's page (4 KB on Android): a 16 KB block could take a data page next to the code read-only
    int px = g_slots_sealed ? PROT_EXEC : 0;   // while the game runs the page stays executable: other threads may be running code on it
    if (mprotect((void *)pg, ps, PROT_READ | PROT_WRITE | px)) die("probe mprotect");
    __atomic_store_n(w, 0xD43E0000u, __ATOMIC_RELEASE);   // brk #0xf000
    if (mprotect((void *)pg, ps, PROT_READ | PROT_EXEC)) die("probe mprotect (restore)");   /* r242 (10-5) */
    plat_icache_invalidate(w, 4);
    LOG("probe %s (original instruction %08x)", g_probe[k].name, sl[0]);
}

// DM_PROBE_WATCH=<address>[+<length>] (hex guest address, length 8 by default): who writes these bytes, without a debugger. Their host page is write-protected for good once it is writable,
// and every store that faults on it is carried out by the fault handler through a writable alias of the page (STR / STUR / STP of general and SIMD registers in their immediate, pre- and
// post-index forms, register-offset STR, DC ZVA), so a burst of stores to a busy page cannot slip past. A store reaching the watched bytes prints the thread, pc, lr, the store address,
// the old and new values and a backtrace. Any other instruction (atomics, exclusives) is logged once per pc and the page is unprotected for it, then protected again a millisecond later
// (a store in that millisecond goes unseen). STEINS;GATE RE:BOOT: the engine object's page takes bursts of stores every frame, and a watch that unprotected the page for each fault missed
// the one that matters; this one found it at once (main+0x389e90, a setter its start-up code calls with 0: the game renders 1280x720 docked by its own choice)
static void watch_start(void);
static atomic_flag g_wlk = ATOMIC_FLAG_INIT;   // held while the watched page is opened and shut around one store (handler threads, the arming thread)
static uint64_t g_wat, g_wlen, g_wpg, g_wpsz; static uint8_t *g_walias; static _Atomic int g_warmed;
static void watch_where(const char *tag, uint64_t a) {
    module_t *m = module_of((void *)a); Dl_info di;
    if (m) fprintf(stderr, " %s=%s+%#llx", tag, m->name, (unsigned long long)(a - (uint64_t)m->base));
    else if (dladdr((void *)a, &di) && di.dli_sname) fprintf(stderr, " %s=%s+%#lx", tag, di.dli_sname, (unsigned long)(a - (uint64_t)di.dli_saddr));
    else fprintf(stderr, " %s=%#llx", tag, (unsigned long long)a);
}
static uint64_t watch_val(void) { uint64_t v = 0; memcpy(&v, (void *)g_wat, g_wlen < 8 ? g_wlen : 8); return v; }
// Decode the store at pc: its address, size and data (up to 64 bytes); the base register write-back (wb: register number, value) for pre- and post-index forms. 0 when not a decodable store
static int watch_decode(ucontext_t *uc, uint32_t in, uint64_t *ea, unsigned *len, uint8_t *data, int *wb, uint64_t *wbv) {
#define XN(r) ((r) == 31 ? PLAT_UC_SP(uc) : (r) == 29 ? PLAT_UC_FP(uc) : (r) == 30 ? PLAT_UC_LR(uc) : PLAT_UC_X(uc, r))   // base register: 31 = sp
#define XT(r) ((r) == 31 ? 0 : (r) == 29 ? PLAT_UC_FP(uc) : (r) == 30 ? PLAT_UC_LR(uc) : PLAT_UC_X(uc, r))           // data register: 31 = zero
    unsigned rt = in & 31, rn = (in >> 5) & 31, v = (in >> 26) & 1; *wb = -1;
    if ((in & 0xffffffe0) == 0xd50b7420) {                        // DC ZVA: zero the 64-byte block
        *ea = XT(rt) & ~63ull; *len = 64; memset(data, 0, 64); return 1; }
    if ((in & 0x3a000000) == 0x28000000) {                                                               // STP / STNP: opc 101 V 0 type L imm7
        if (in & (1u << 22)) return 0;                                                                   // LDP
        unsigned opc = in >> 30, type = (in >> 23) & 3, sz = v ? 4u << opc : (opc & 2 ? 8 : 4);
        if ((!v && opc == 1) || opc == 3) return 0;                                                      // STGP / LDPSW, reserved
        int64_t imm = ((int64_t)(int32_t)(in << 10) >> 25) * (int64_t)sz; uint64_t base = XN(rn);
        *ea = type == 1 ? base : base + imm; *len = 2 * sz;
        unsigned r2 = (in >> 10) & 31;
        if (v) { memcpy(data, &PLAT_UC_V(uc)[rt], sz); memcpy(data + sz, &PLAT_UC_V(uc)[r2], sz); }
        else { uint64_t a = XT(rt), b = XT(r2); memcpy(data, &a, sz); memcpy(data + sz, &b, sz); }
        if (type == 1 || type == 3) { *wb = (int)rn; *wbv = base + imm; }
        return 1;
    }
    if ((in & 0x3b000000) == 0x39000000 || (in & 0x3b200000) == 0x38000000 || (in & 0x3b200c00) == 0x38200800) {   // STR (unsigned offset) / STUR, STR pre / post / STR (register)
        unsigned size = in >> 30, opc = (in >> 22) & 3, sz;
        if (v) { if (opc == 0) sz = 1u << size; else if (opc == 2 && size == 0) sz = 16; else return 0; }
        else { if (opc != 0) return 0; sz = 1u << size; }
        uint64_t base = XN(rn), addr;
        if ((in & 0x3b000000) == 0x39000000) addr = base + (uint64_t)((in >> 10) & 0xfff) * sz;          // unsigned offset
        else if (!(in & (1u << 21))) {                                                                   // imm9: unscaled, post (01), pre (11)
            int64_t imm = (int64_t)(int32_t)(in << 11) >> 23; unsigned k = (in >> 10) & 3;
            if (k == 2) return 0;                                                                        // STTR
            addr = k == 1 ? base : base + imm;
            if (k == 1 || k == 3) { *wb = (int)rn; *wbv = base + imm; }
        } else {                                                                                         // register offset: option (15:13), S (12)
            unsigned rm = (in >> 16) & 31, opt = (in >> 13) & 7, s = (in >> 12) & 1; uint64_t x = XT(rm);
            if (opt == 2) x = (uint32_t)x; else if (opt == 6) x = (uint64_t)(int64_t)(int32_t)x; else if (opt != 3 && opt != 7) return 0;
            addr = base + (s ? x << __builtin_ctz(sz) : x);
        }
        *ea = addr; *len = sz;
        if (v) memcpy(data, &PLAT_UC_V(uc)[rt], sz); else { uint64_t a = XT(rt); memcpy(data, &a, sz); }
        return 1;
    }
    return 0;
#undef XN
#undef XT
}
static int watch_fault(void *addr, int is_write, void *ucv) {
    uint64_t a = (uint64_t)addr;
    if (!is_write || a < g_wpg || a >= g_wpg + g_wpsz) return 0;
    ucontext_t *uc = ucv; uint64_t pc = PLAT_UC_PC(uc), ea = 0, wbv = 0; unsigned len = 0; int wb = -1; uint8_t data[64];
    if (watch_decode(uc, *(uint32_t *)pc, &ea, &len, data, &wb, &wbv)) {   // (no alias mapping, Android: the page is opened for this one store and shut again, microseconds)
        int hit = ea < g_wat + g_wlen && ea + len > g_wat; uint64_t old = hit ? watch_val() : 0;
        if (!g_walias) { while (atomic_flag_test_and_set(&g_wlk)) {} mprotect((void *)g_wpg, g_wpsz, PROT_READ | PROT_WRITE); }
        for (unsigned i = 0; i < len; i++) {   // bytes in the watched page go through the alias; a store crossing into the next page writes the rest directly
            uint64_t b = ea + i;
            if (g_walias && b >= g_wpg && b < g_wpg + g_wpsz) g_walias[b - g_wpg] = data[i]; else *(volatile uint8_t *)b = data[i];
        }
        if (!g_walias) { if (atomic_load(&g_warmed)) mprotect((void *)g_wpg, g_wpsz, PROT_READ); atomic_flag_clear(&g_wlk); }
        if (wb >= 0) { if (wb == 31) PLAT_UC_SP(uc) = wbv; else if (wb == 29) PLAT_UC_FP(uc) = wbv; else if (wb == 30) PLAT_UC_LR(uc) = wbv; else PLAT_UC_X(uc, wb) = wbv; }
        PLAT_UC_PC(uc) = pc + 4;
        if (hit) {
            flockfile(stderr);
            { extern uint64_t g_t0_ns; uint64_t now_ns(void); uint32_t thr_cur_handle(void);
              fprintf(stderr, "[dm] WATCH %#llx [%.4fs] T=%x store of %u bytes at %#llx: %#llx → %#llx", (unsigned long long)g_wat, (now_ns() - g_t0_ns) / 1e9, thr_cur_handle(), len, (unsigned long long)ea, (unsigned long long)old, (unsigned long long)watch_val()); }
            watch_where("pc", pc); watch_where("lr", PLAT_UC_LR(uc)); fputc('\n', stderr);
            dm_backtrace(PLAT_UC_FP(uc));
            funlockfile(stderr);
        }
        return 1;
    }
    // CAS / CASA / CASL / CASAL (all sizes) carried out here, without an alias: every store to the page faults, so doing them one at a time under a lock is atomic
    // for all writers (Donkey Kong Bananza: a lock on the watched page takes thousands a second; opening the page for each let the stage name's write slip through)
    { uint32_t in = *(uint32_t *)pc;
      if ((in & 0x3fa07c00) == 0x08a07c00) {
          unsigned sz = 1u << (in >> 30), rs = (in >> 16) & 31, rn = (in >> 5) & 31, rt = in & 31;
          uint64_t a = rn == 31 ? PLAT_UC_SP(uc) : PLAT_UC_X(uc, rn), mask = sz == 8 ? ~0ull : (1ull << (8 * sz)) - 1;
          uint64_t cmp = (rs == 31 ? 0 : PLAT_UC_X(uc, rs)) & mask, nv = (rt == 31 ? 0 : PLAT_UC_X(uc, rt)) & mask, old = 0;
          while (atomic_flag_test_and_set(&g_wlk)) {}
          mprotect((void *)g_wpg, g_wpsz, PROT_READ | PROT_WRITE);
          memcpy(&old, (void *)a, sz);
          int hit = old == cmp && a < g_wat + g_wlen && a + sz > g_wat;
          if (old == cmp) { __atomic_thread_fence(__ATOMIC_SEQ_CST); memcpy((void *)a, &nv, sz); __atomic_thread_fence(__ATOMIC_SEQ_CST); }
          if (atomic_load(&g_warmed)) mprotect((void *)g_wpg, g_wpsz, PROT_READ);
          atomic_flag_clear(&g_wlk);
          if (rs != 31) PLAT_UC_X(uc, rs) = old;
          PLAT_UC_PC(uc) = pc + 4;
          if (hit) { flockfile(stderr); fprintf(stderr, "[dm] WATCH %#llx compare-and-swap at %#llx: %#llx -> %#llx", (unsigned long long)g_wat, (unsigned long long)a, (unsigned long long)old, (unsigned long long)nv);
                     watch_where("pc", pc); watch_where("lr", PLAT_UC_LR(uc)); fputc('\n', stderr); dm_backtrace(PLAT_UC_FP(uc)); funlockfile(stderr); }
          return 1;
      } }
    // Exclusive and atomic stores (STXR / STLXR / STLR / STXP, CAS, SWP, LD<op>) address [Xn] with no offset: one that reaches the watched bytes is reported like a store, every time
    // (its new value lands when it runs on the unprotected page). Tears of the Kingdom's memory-shortage flag is set by such a store, and the page it lies on takes many of them
    { uint32_t in = *(uint32_t *)pc; int ex = (in & 0x3f000000) == 0x08000000, at = (in & 0x3f200c00) == 0x38200000;   // exclusive class (CAS / CASP among them); LD<op> / SWP
      if (ex || at) {
          unsigned rn = (in >> 5) & 31, sz = 1u << (in >> 30);
          uint64_t base = rn == 31 ? PLAT_UC_SP(uc) : rn == 29 ? PLAT_UC_FP(uc) : rn == 30 ? PLAT_UC_LR(uc) : PLAT_UC_X(uc, rn);
          if ((in & 0xbfa00000) == 0x88200000) sz *= 2;   // STXP / STLXP: a register pair
          if (base < g_wat + g_wlen && base + sz > g_wat) {
              flockfile(stderr);
              { extern uint64_t g_t0_ns; uint64_t now_ns(void); uint32_t thr_cur_handle(void);
                fprintf(stderr, "[dm] WATCH %#llx [%.4fs] T=%x %s store of %u bytes at %#llx (instruction %08x, not emulated), value before %#llx", (unsigned long long)g_wat, (now_ns() - g_t0_ns) / 1e9, thr_cur_handle(),
                        ex ? "exclusive" : "atomic", sz, (unsigned long long)base, in, (unsigned long long)watch_val()); }
              watch_where("pc", pc); watch_where("lr", PLAT_UC_LR(uc)); fputc('\n', stderr);
              dm_backtrace(PLAT_UC_FP(uc));
              funlockfile(stderr);
          }
      } }
    { static uint64_t seen[16]; static _Atomic int ns; int k = 0, n = atomic_load(&ns);   // not a store form the handler carries out: let it run on an unprotected page
      while (k < n && k < 16 && seen[k] != pc) k++;
      if (k == n && n < 16) { seen[atomic_fetch_add(&ns, 1) & 15] = pc; flockfile(stderr); fprintf(stderr, "[dm] WATCH: instruction %08x not emulated, page unprotected for it:", *(uint32_t *)pc); watch_where("pc", pc); fputc('\n', stderr); funlockfile(stderr); } }
    while (atomic_flag_test_and_set(&g_wlk)) {}
    mprotect((void *)g_wpg, g_wpsz, PROT_READ | PROT_WRITE); atomic_store(&g_warmed, 0);
    atomic_flag_clear(&g_wlk);
    return 1;
}
static void *watch_arm(void *p) {
    (void)p;
    for (;;) {
        if (!atomic_load(&g_warmed)) {
            uint64_t ra = 0, rs = 0; int prot = 0;
            if (!plat_mem_region(g_wpg, &ra, &rs, &prot) && ra <= g_wpg && (prot & PROT_WRITE)) {
                if (!g_walias) {   // a second, writable mapping of the same page, for the handler's stores
                    g_walias = plat_mem_alias((void *)g_wpg, g_wpsz);
                    static uint64_t told; if (told != g_wat) { told = g_wat; LOG("WATCH %#llx armed, value %#llx%s", (unsigned long long)g_wat, (unsigned long long)watch_val(), g_walias ? "" : " (no alias mapping: each store goes through with the page opened for it)"); }
                }
                while (atomic_flag_test_and_set(&g_wlk)) {}
                atomic_store(&g_warmed, 1); mprotect((void *)g_wpg, g_wpsz, PROT_READ);
                atomic_flag_clear(&g_wlk); }
        }
        usleep(1000);
    }
    return NULL;
}
// DM_PROBE_POLL=<address>[+<length>] (hex guest address, up to 8 bytes, 4 by default): when even the watch above misses a write (a page that atomics keep unprotected), a host thread spins on
// the bytes and, on each change, prints old → new and dumps every guest thread with its backtrace (svc_thread_dump, the first 8 changes): the writer is still inside the code that wrote.
// Tears of the Kingdom's memory-shortage flag (a word its frame check compares with 1 and clears) lies on such a page. A suffix =<value> (hex) snapshots and dumps only the changes to that value,
// for a word that changes thousands of times before the bad store (Mario vs. Donkey Kong: a heap block's list link, rewritten by every allocation beside it, until 0x3f landed in it)
static uint64_t g_poll, g_plen, g_pval; static int g_pwant;
// All threads but this one stopped at once, then their pc, lr and 8 frame-pointer frames read and printed after they run again: the writer is caught a few microseconds after its store
static void poll_snap(void) {
    enum { MT = 256, NF = 8 }; static uint64_t fr[MT][NF + 2]; static plat_thread_t keep[MT];
    plat_thread_t *ths; unsigned nth = 0, ns = 0; plat_thread_t self = plat_thread_self();
    if (plat_threads(&ths, &nth)) return;
    for (unsigned i = 0; i < nth && ns < MT; i++) if (ths[i] != self && !plat_thread_suspend(ths[i])) keep[ns++] = ths[i];
    for (unsigned i = 0; i < ns; i++) {
        plat_regs_t st; memset(fr[i], 0, sizeof fr[i]);
        if (plat_thread_get_regs(keep[i], &st)) continue;
        fr[i][0] = st.pc; fr[i][1] = st.lr;
        uint64_t fp = st.fp, w[2];
        for (int k = 0; k < NF && fp > 0x100000000ull && !plat_mem_read(fp, w, 16); k++) { fr[i][2 + k] = w[1]; fp = w[0]; }
    }
    for (unsigned i = 0; i < ns; i++) plat_thread_resume(keep[i]);
    plat_threads_release(ths, nth); plat_thread_self_release(self);
    flockfile(stderr);
    for (unsigned i = 0; i < ns; i++) {   // threads with guest code anywhere in their first frames
        int guest = 0; for (int k = 0; k < NF + 2; k++) guest |= module_of((void *)fr[i][k]) != NULL;
        if (!guest) continue;
        fprintf(stderr, "[dm] POLL thread %u:", i); watch_where("pc", fr[i][0]); watch_where("lr", fr[i][1]);
        for (int k = 2; k < NF + 2 && fr[i][k]; k++) watch_where("<", fr[i][k]);
        fputc('\n', stderr);
    }
    funlockfile(stderr);
}
static void *poll_run(void *p) {
    (void)p; void svc_thread_dump(void); extern uint64_t g_t0_ns; uint64_t now_ns(void);
    uint64_t old = 0;   // read through the kernel: the address is not readable until the game maps it (the heap before SetHeapSize)
    while (plat_mem_read(g_poll, &old, g_plen)) usleep(1000);
    LOG("POLL %#llx + %llu armed, value %#llx", (unsigned long long)g_poll, (unsigned long long)g_plen, (unsigned long long)old);
    for (int n = 0;;) {
        uint64_t v = 0;
        if (plat_mem_read(g_poll, &v, g_plen) || v == old) continue;
        int hit = !g_pwant || v == g_pval;
        if (hit && n < 8) poll_snap();
        fprintf(stderr, "[dm] POLL %#llx [%.4fs] %#llx → %#llx\n", (unsigned long long)g_poll, (now_ns() - g_t0_ns) / 1e9, (unsigned long long)old, (unsigned long long)v);
        old = v;
        if (hit && n++ < 2) svc_thread_dump();
    }
    return NULL;
}
static void watch_install(void) {
    { const char *e = getenv("DM_PROBE_POLL");
      /* r122 (04-6): basura tras direccion/longitud/valor valia. */
      if (e) { const char *p = e; uint64_t plen = 4, pval = 0; int pwant = 0, ok = probe_u64(&p, 16, UINT64_MAX, &g_poll);
               if (ok && *p == '+') { p++; ok = probe_u64(&p, 16, 8, &plen); }
               if (ok && *p == '=') { p++; pwant = 1; ok = probe_u64(&p, 16, UINT64_MAX, &pval); }
               g_plen = plen; g_pwant = pwant; g_pval = pval;
               if (!ok || *p || !g_poll || !g_plen || g_plen > 8) die("DM_PROBE_POLL format: <address>[+<length up to 8>][=<value>] (hex)");
               /* r200 (04-2): create sin comprobar + detach indeterminado (UB) en los tres hilos de probe, con log de «on». */
               pthread_t t; if (pthread_create(&t, NULL, poll_run, NULL)) LOG("[RED] DM_PROBE_POLL: cannot start the poll thread"); else pthread_detach(t); } }
    watch_start();
}
// A switch the live control can change (DM_PROBE_LIVE, DM_PROBE_WATCH, DM_DRS): its table first (vka_ctl.c vka_env_str: an "env KEY=VALUE" line never reaches the
// process environment, vka_ctlenv.h), the environment on a host without it. NULL when unset or empty; the text is in b
int vka_env_str(const char *key, char *out, size_t n) __attribute__((weak));
static const char *live_env(const char *key, char *b, size_t n) {
    if (vka_env_str) return vka_env_str(key, b, n) ? b : NULL;
    const char *e = getenv(key); if (!e || !*e) return NULL;
    strlcpy(b, e, n); return b;
}
static void watch_start(void) {   // DM_PROBE_WATCH at start, or later through the live control (probe_live)
    char wb[128]; const char *e = live_env("DM_PROBE_WATCH", wb, sizeof wb); if (!e) return;
    /* r122 (04-6): al mover en vivo no se validaba want/longitud ni
     * el cruce de pagina y se aceptaba basura: protegia la pagina
     * equivocada. Se parsea y valida entero antes de mover nada;
     * invalido en vivo = se queda el anterior dicho en rojo. El
     * alias de la pagina anterior no tiene API de liberacion: se
     * conserva el puntero (una pagina por movimiento) en vez de
     * perderlo con NULL mientras el handler puede leerlo. */
    const char *p = e; uint64_t want = 0, wlen = 8;
    int ok = probe_u64(&p, 16, UINT64_MAX, &want);
    if (ok && *p == '+') { p++; ok = probe_u64(&p, 16, UINT64_MAX, &wlen); }
    uint64_t psz = g_wpsz ? g_wpsz : (uint64_t)plat_page_size();   /* r261 (10-2) */
    uint64_t pg = want & ~(psz - 1);
    ok = ok && !*p && want && wlen && wlen <= psz && want - pg <= psz - wlen;
    if (g_wat) {   // a new address through the live control: the old page writable again, the arming thread takes the new one
        if (!ok) { LOG("[RED] DM_PROBE_WATCH: not <address>[+<length>] in one host page: keeping the watch at %#llx", (unsigned long long)g_wat); return; }
        if (want == g_wat && wlen == g_wlen) return;
        atomic_store(&g_warmed, 1); mprotect((void *)g_wpg, g_wpsz, PROT_READ | PROT_WRITE);
        if (pg != g_wpg) g_walias = NULL;   // the arming thread maps the new page's alias; the old mapping leaks (no unalias API)
        g_wlen = wlen; g_wpg = pg; g_wat = want; atomic_store(&g_warmed, 0);
        LOG("write watch moved to %#llx + %#llx", (unsigned long long)g_wat, (unsigned long long)g_wlen); return;
    }
    if (!ok) die("DM_PROBE_WATCH format: <address>[+<length>] (hex), the watched bytes in one host page");
    g_wat = want; g_wlen = wlen;
    g_wpsz = psz; g_wpg = pg;
    /* r300 (04-2): si pthread_create fallaba, g_wat quedaba
     * puesto sin hilo de armado: el reintento en vivo con la
     * misma direccion volvia por «ya es esa» y con otra
     * «movia» el watch, pero nadie lo armaba nunca y tras el
     * primer [RED] era silencio. Sin hilo no hay watch: se
     * deshace el estado (el hook, registrado una sola vez,
     * con g_wpg/g_wpsz a cero no casa ninguna pagina) y el
     * siguiente aviso en vivo lo intenta entero otra vez. */
    static int hook_puesto;
    if (!hook_puesto) { dm_fault_hook_register(watch_fault); hook_puesto = 1; }
    pthread_t t;
    if (pthread_create(&t, NULL, watch_arm, NULL)) { g_wat = 0; g_wlen = 0; g_wpg = 0; g_wpsz = 0; LOG("[RED] DM_PROBE_WATCH: cannot start the arming thread; the watch is not armed"); return; }   /* r200 (04-2) */
    pthread_detach(t);
    LOG("write watch on %#llx + %#llx (host page %#llx)", (unsigned long long)g_wat, (unsigned long long)g_wlen, (unsigned long long)g_wpg);
}


// ---------- Dev tools, changed while the game runs (DM_DEVTOOLS=1 at start; off by default, nothing below runs without it) ----------
// A thread looks at the live control's generation (vka_ctl.c: an "env KEY=VALUE" line in DM_CTL, tools/nxctl.sh env) five times a second and, when it moved,
// reads DM_PROBE_LIVE and DM_PROBE_WATCH again
extern _Atomic uint32_t vka_env_gen __attribute__((weak));
static int devtools_on(void) {   /* r122 (04-6): atoi (enorme UB, "1junk" encendia) y cache plana */
    static _Atomic int on = -1; int v = atomic_load(&on);
    if (v < 0) {
        const char *e = getenv("DM_DEVTOOLS");
        /* r153 (04-10): sin recorte, "1\r\n" dejaba devtools off
         * con [RED] de basura. */
        if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; }
        size_t en = e ? strlen(e) : 0;
        while (en && (e[en - 1] == ' ' || e[en - 1] == '\t' || e[en - 1] == '\r' || e[en - 1] == '\n')) en--;
        char ebuf[16]; const char *ev = NULL;
        if (en && en < sizeof ebuf) { memcpy(ebuf, e, en); ebuf[en] = 0; ev = ebuf; } else if (en) ev = "?";
        v = ev && (!strcmp(ev, "1") || !strcmp(ev, "true") || !strcmp(ev, "on"));
        if (ev && !v && strcmp(ev, "0") && strcmp(ev, "false") && strcmp(ev, "off")) LOG("[RED] DM_DEVTOOLS: want 1/true/on or 0/false/off: off");
        int expected = -1; if (!atomic_compare_exchange_strong(&on, &expected, v)) v = expected;
    }
    return v;
}
static module_t *main_mod(void) { for (int i = 0; i < g_nmod; i++) if (!strcmp(g_mod[i].name, "main")) return &g_mod[i]; return NULL; }
// DM_PROBE_LIVE=<hex offset>[?xN=<hex>][,...] (into main): each new offset gets a printing probe while the game runs, no restart (at most 6 printed hits each unless
// DM_PROBE_LIMIT says otherwise). The same rules as DM_PROBE: function entries, never a PC-relative instruction
static void probe_live(void) {
    watch_start();
    module_t *m = main_mod(); char lb[512]; const char *e = live_env("DM_PROBE_LIVE", lb, sizeof lb); if (!e || !m) return;
    if (!g_probe_limit) g_probe_limit = 6;
    /* r122 (04-6): spec truncada en silencio y offset/filtro laxos
     * con registro enmascarado. Token invalido se salta dicho. */
    if (strlen(e) >= 512) { LOG("[RED] DM_PROBE_LIVE: spec too long: ignored"); return; }
    char spec[512]; strlcpy(spec, e, sizeof spec);
    for (char *t = spec;;) {
        char *comma = strchr(t, ','); if (comma) *comma = 0;
        const char *p = t; uint64_t off = 0;
        int ok = probe_u64(&p, 16, UINT64_MAX, &off);
        int freg = -1; uint64_t fval = 0;
        if (ok && *p == '?') {
            p++;
            ok = probe_reg(&p, &freg) && *p == '=';
            if (ok) { p++; ok = probe_u64(&p, 16, UINT64_MAX, &fval); }
        }
        ok = ok && !*p && off;
        if (!ok) LOG("[RED] DM_PROBE_LIVE: token %s is not <hex offset>[?xN=<hex>]: skipped", t);
        else {
            uint64_t at = (uint64_t)m->base + off; int have = 0;
            for (int i = 0; i < g_nprobe; i++) if (g_probe[i].at == at) have = 1;
            if (!have && g_nprobe < MAX_PROBE) {
                probe_add(m, off, -1, NULL);
                if (freg >= 0) { g_probe[g_nprobe - 1].freg = freg; g_probe[g_nprobe - 1].foff = -1; g_probe[g_nprobe - 1].fval = fval; }
                LOG("probe: main+%#llx added while running%s", (unsigned long long)off, freg >= 0 ? " (with a register filter)" : "");
            }
        }
        if (!comma) break;
        t = comma + 1;
    }
}
static void *devtools_run(void *arg) {
    (void)arg; uint32_t gen = 0;
    for (;;) { usleep(200000); uint32_t g = atomic_load_explicit(&vka_env_gen, memory_order_relaxed); if (g != gen) { gen = g; probe_live(); } }
    return NULL;
}
static void devtools_start(void) {
    if (!devtools_on()) return;
    if (!&vka_env_gen) { LOG("[RED] dev tools: this host has no live control (vka_env_gen): DM_DEVTOOLS does nothing"); return; }
    pthread_t t;
    if (pthread_create(&t, NULL, devtools_run, NULL)) { LOG("[RED] dev tools: cannot start the live-control thread; DM_DEVTOOLS does nothing"); return; }   /* r200 (04-2) */
    pthread_detach(t);
    LOG("dev tools on (DM_DEVTOOLS): DM_PROBE_LIVE and DM_PROBE_WATCH are read again at each live control change");
}

// ---------- A game's dynamic resolution range (the profile's drs_ctl rows: Donkey Kong Bananza) ----------
// The game picks its render size between NdsrUpscaleMinRate and NdsrUpscaleMaxRate below its upscaler's target (ProjectGraphicsParam; the level's 1.375 and 2.0: 73 % to
// 50 % of the target on each side), holding the GPU near MaintainGpuPercentage. Its controller reads both from their parameter objects on every decision (update
// at main+0x38e0f0: [params+0x5d0]+0x64 the max rate, main+0x38dd00: [params+0x5c8]+0x64 the min rate, params = [controller+0x10]), so a store there applies at once.
// The parameter object is found by a probe at main+0x38e100 (ldr x8, [x10, #0x5d0]: x10 is it), removed after its first hit. DM_DRS=<min %>,<max %> of the target at
// start (100,100: always the full target, the upscaler a 1:1 copy), live nxhost_drs_set; unset or 0: the game's own range. The addresses below are Bananza's main e25c90c1; each build's come from its drs_ctl row
static uint64_t g_drs_pick, g_drs_budget, g_drs_preset;   // the drs_ctl row's places for the controller's pick, its GPU budget load and the preset's automatic flag
static _Atomic uint64_t g_drs_params; static _Atomic uint32_t g_drs_want; static float g_drs_orig[2]; static _Atomic int g_drs_have_orig;
static pthread_mutex_t g_drs_mu = PTHREAD_MUTEX_INITIALIZER;   /* r122 (04-5): orig/have_orig y el estado de clamp/budget sin sincronizar */
/* r122 (04-5): DM_DRS con sscanf %d (enorme UB, basura tras los
 * numeros, parciales). Exacto: "0" o "min,max" decimales; otra cosa
 * es el rango propio dicho en rojo. */
static int drs_parse(const char *e, int *lo, int *hi) {
    *lo = *hi = 0;
    if (!e || !*e) return 1;
    const char *p = e; uint64_t a, b;
    if (!probe_u64(&p, 10, 100000, &a)) return 0;
    if (!*p) return a == 0;
    if (*p != ',') return 0;
    p++;
    if (!probe_u64(&p, 10, 100000, &b) || *p) return 0;
    *lo = (int)a; *hi = (int)b; return 1;
}
static void drs_apply(void) {
    uint64_t p = atomic_load(&g_drs_params), pmin, pmax; if (!p) return;
    if (plat_mem_read(p + 0x5c8, &pmin, 8) || plat_mem_read(p + 0x5d0, &pmax, 8) || !pmin || !pmax) return;
    /* r122 (04-5): *fmin/*fmax guest en sitio sin comprobar. */
    uint64_t amin = pmin + 0x64, amax = pmax + 0x64;
    float cur[2];
    if (plat_mem_read(amin, &cur[0], 4) || plat_mem_read(amax, &cur[1], 4)) {
        static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] dynamic resolution: the rate objects are not readable: range not applied");
        return;
    }
    pthread_mutex_lock(&g_drs_mu);
    if (!atomic_load(&g_drs_have_orig)) { g_drs_orig[0] = cur[0]; g_drs_orig[1] = cur[1]; atomic_store(&g_drs_have_orig, 1); }
    float orig[2] = {g_drs_orig[0], g_drs_orig[1]};
    pthread_mutex_unlock(&g_drs_mu);
    uint32_t w = atomic_load(&g_drs_want), lo = w >> 16, hi = w & 0xffff;
    float want[2];
    if (!w) { want[0] = orig[0]; want[1] = orig[1]; }
    else { want[0] = 100.0f / (float)hi; want[1] = 100.0f / (float)lo; }   // (the smaller rate is the larger size)
    if (plat_mem_write(amin, &want[0], 4) || plat_mem_write(amax, &want[1], 4)) {
        static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] dynamic resolution: the rate objects are not writable: range not applied");
        return;
    }
    if (!w) LOG("dynamic resolution: the game's own range (rates %.3f-%.3f)", orig[0], orig[1]);
    else LOG("dynamic resolution: %u-%u %% of the upscaler's target (rates %.3f-%.3f)", lo, hi, want[0], want[1]);
}
// The controller's own paths do not all honor the range: when the frame rate falls below 30 (and when a caller hands it a rate, [x1+0x2c]) it picks a rate of its own,
// the level's 2.0 at 1080p, so with the range at 100 % the picture still dropped to half size for a stretch about every 0.6 s (blurred, with a hitch at each switch;
// 2026-11-05). Every path meets at main+0x38de2c (ldr x9, [x19, #0xf0]) with its pick in s8, before it is snapped to the rate steps and stored: a second probe there
// (kept: one trap a decision, a frame) clamps s8 into the range chosen, or the game's own range when none is: it is installed at start
#if defined(__linux__) && defined(__aarch64__)
#include <asm/sigcontext.h>
static float *uc_sreg(ucontext_t *uc, int n) {   // the low lane of vector register n in the signal frame (written back at the signal's return)
    struct _aarch64_ctx *h = (struct _aarch64_ctx *)(void *)uc->uc_mcontext.__reserved;
    for (int k = 0; k < 32 && h->magic && h->size; k++) { if (h->magic == FPSIMD_MAGIC) return (float *)(void *)&((struct fpsimd_context *)(void *)h)->vregs[n]; h = (struct _aarch64_ctx *)(void *)((char *)h + h->size); }
    return NULL;
}
#else
static float *uc_sreg(ucontext_t *uc, int n) { (void)uc; (void)n; return NULL; }
#endif
static module_t *g_drs_mod;
extern _Atomic uint32_t vka_env_gen __attribute__((weak));   // the live control's generation (vka_ctl.c): DM_DRS changed while the game runs is taken at the next decision
#if defined(__APPLE__)
int nxhost_fps(float *out, int n) __attribute__((weak_import));   // the measured frame rate (vka_fps.c); weak_import + -Wl,-U,_nxhost_fps in OTHER_LDFLAGS: plain weak is not a weak reference on Mach-O, and weak_import alone does not link when no library defines it (tandas 39-40)
#else
int nxhost_fps(float *out, int n) __attribute__((weak));   // the measured frame rate (vka_fps.c)
#endif
int nxhost_fps_limit_get(void) __attribute__((weak));   // a frame limiter's cap where the host has one
static int drs_cap(void) {   // the frame rate the dynamic resolution aims at: the limiter's cap, else the frame rate cap (DM_FPS_TARGET; 0 or unset: the game's 60)
    int c = &nxhost_fps_limit_get ? nxhost_fps_limit_get() : 0;
    if (c <= 0) {   /* r21: no resucitar del env crudo un DM_FPS_LIMIT que el limitador rechazó (el toggle del catálogo emitía =1 y DRS apuntaba a 1 fps) */
        /* r122 (04-5): atoi aceptaba "60junk"/basura y un enorme era
         * UB; exacto conservando las listas permitidas de r21. */
        const char *e = getenv("DM_FPS_LIMIT"); uint64_t v = 0;
        c = e && probe_exact_u64(e, 10, 1000, &v) ? (int)v : 0;
        if (!(c == 15 || c == 20 || c == 30 || c == 40 || c == 45 || c == 60 || c == 90 || c == 120)) {
            e = getenv("DM_FPS_TARGET"); v = 0;
            c = e && probe_exact_u64(e, 10, 1000, &v) ? (int)v : 0;
        }
        if (!(c == 15 || c == 20 || c == 30 || c == 40 || c == 45 || c == 60)) c = 0;
    }
    return c > 0 && c <= 60 ? c : 60;
}
static void drs_clamp(ucontext_t *uc) {
    if (&vka_env_gen) { static _Atomic uint32_t gen; uint32_t g = atomic_load_explicit(&vka_env_gen, memory_order_relaxed);
        if (g != atomic_load(&gen)) { atomic_store(&gen, g); char db[32]; const char *e = live_env("DM_DRS", db, sizeof db); int a = 0, b = 0;
            if (e && !drs_parse(e, &a, &b)) { static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] DM_DRS: want min,max percents or 0: the game's own range"); }
            if (a < 10 || b < a) a = b = 0; if (b > 100) b = 100; uint32_t w = a > 0 ? (uint32_t)a << 16 | (uint32_t)b : 0;
            if (e && w != atomic_load(&g_drs_want)) atomic_store(&g_drs_want, w); } }   // the range chosen, else the game's own (its picks went to rate 1.0 for 0.6 s every few seconds: full size the GPU could not hold)
    uint32_t w = atomic_load(&g_drs_want); float lo, hi;
    if (w) { lo = 100.0f / (float)(w & 0xffff); hi = 100.0f / (float)(w >> 16); }   // rates: lo the full size end
    else if (atomic_load(&g_drs_have_orig)) { pthread_mutex_lock(&g_drs_mu); lo = g_drs_orig[0]; hi = g_drs_orig[1]; pthread_mutex_unlock(&g_drs_mu); }
    else return;
    float *s8 = uc_sreg(uc, 8), *s9 = uc_sreg(uc, 9); if (!s8 || !s9) return;
    float pick = *s8, cur = *s9, out = pick;   // s9: the rate in use (the controller loads it first, [[ctrl+0xf0]+0x270]+0xc)
    if (out < lo) out = lo; else if (out > hi) out = hi;
    // A step to a larger size only after a wait: every change of the rate in use cost the GPU several slow frames (Donkey Kong Bananza at 1080p, a light area: the
    // controller flipped 2.0 / 1.833 every few frames, five frames at three times their GPU time about once a second, the hitching gone with a fixed size). A smaller size
    // at once; a larger one only when the last step down is 1 s behind, a wait that doubles (to 30 s) each time a step up is taken back within
    // 2 s and halves after 10 s without one
    // Slack: a smaller size only once the game's measured frame rate (nxhost_fps, a 1 s window) is 15 % under the cap chosen: at 60, below 51 fps; the
    // game's own GPU budget alone stepped down at frame rates the player could not tell from 60 (2026-11-06)
    {   const int slack = 15;
        float v[1]; int cap = drs_cap();
        if (out > cur + 0.001f && &nxhost_fps && nxhost_fps(v, 1) && v[0] >= cap * (100 - slack) / 100.0f) out = cur;
    }
    /* r122 (04-5): estado de clamp plano entre hilos de trap. */
    static float base = -1, wait_s, last_out; static double last_down, last_up, calm_since;
    pthread_mutex_lock(&g_drs_mu);
    if (base < 0) { base = 1.0f; wait_s = base; }
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts); double now = (double)ts.tv_sec + ts.tv_nsec / 1e9;
    if (cur >= lo && cur <= hi + 0.001f) {
        if (out > cur + 0.001f) {   // smaller: at once; a step up taken back soon doubles the wait
            if (now - last_up < 2.0) { wait_s = wait_s * 2 > 30 ? 30 : wait_s * 2; calm_since = now; }
            last_down = now;
        } else if (out < cur - 0.001f) {   // larger: only after the wait
            if (now - last_down < wait_s) out = cur; else last_up = now;
        }
        if (now - calm_since > 10 && wait_s > base) { wait_s = wait_s / 2 < base ? base : wait_s / 2; calm_since = now; }
    }
    *s8 = out;
    static _Atomic unsigned nlog;   /* r171 (04-4): sin carga previa envolvia y reabria */
    int changed = out != last_out; float wait_now = wait_s;
    last_out = out;
    pthread_mutex_unlock(&g_drs_mu);
    if (changed && atomic_load(&nlog) < 300 && atomic_fetch_add(&nlog, 1) < 300)
        { float v[1] = {0}; if (&nxhost_fps) nxhost_fps(v, 1);
          LOG("dynamic resolution: rate %.3f at %.2f s (controller picked %.3f, in use %.3f, range %.3f-%.3f, step-up wait %.0f s, %.1f fps)", out, now, pick, cur, lo, hi, wait_now, v[0]); }
}
// The controller holds the GPU time under a budget, [x1+8] minus a margin [ctrl+0xe8] (main+0x38dcb8: ldr s1, [x20, #8]), the game's 60 fps frame whatever the frame
// limiter allows; with a cap of 30 it still shrank the picture to fit 16.7 ms. A third probe, on the next instruction (main+0x38dcbc, ldr s2, [x19, #0xe8]: s1 is loaded,
// x16 unused here), sets s1 to the frame time of the cap the player chose (drs_cap), in the unit the game's own value is in
static void drs_budget(ucontext_t *uc) {
    float *s1 = uc_sreg(uc, 1); if (!s1) return;
    static _Atomic int noted; if (!atomic_exchange(&noted, 1)) LOG("dynamic resolution: the game's GPU budget %.1f %% of its frame", *s1);
    int cap = drs_cap();
    *s1 *= 60.0f / (float)cap;   // the budget is a share of the game's 60 fps frame (the frame-rate controller is held at 1 interval): a cap of 30 allows twice the GPU time
    static _Atomic int last; if (atomic_exchange(&last, cap) != cap) LOG("dynamic resolution: aimed at %d fps (budget %.1f %% of a 60 fps frame)", cap, *s1);   /* r122 (04-5) */
}
// Some areas' presets turn the dynamic resolution off ([preset+0x29] = 0: a fixed rate, [preset+0x2c], 1.5 in the Wild level's battle stages): with a range chosen the flag
// is set before the controller reads it (main+0x38dbc8, ldrb w8, [x20, #0x29]), so every area adapts within the range
static void drs_auto(ucontext_t *uc) {
    if (!atomic_load(&g_drs_want)) return;
    /* r122 (04-5): byte y float guest en sitio sin comprobar. */
    uint64_t f = PLAT_UC_X(uc, 20) + 0x29; uint8_t flag;
    if (plat_mem_read(f, &flag, 1)) return;
    if (!flag) {
        uint8_t one = 1;
        if (plat_mem_write(f, &one, 1)) return;
        static _Atomic unsigned n;   /* r171 (04-4) */
        if (atomic_load(&n) < 20 && atomic_fetch_add(&n, 1) < 20) { float rate = 0; (void)plat_mem_read(f + 3, &rate, 4); LOG("dynamic resolution: preset %#llx made automatic (its fixed rate %.3f)", (unsigned long long)PLAT_UC_X(uc, 20), rate); }
    }
}
static _Atomic int g_drs_clamp_on;
static void drs_hit(ucontext_t *uc) { if (!atomic_load(&g_drs_params)) { atomic_store(&g_drs_params, PLAT_UC_X(uc, 10)); drs_apply(); } }
/* r122 (04-5): la instruccion se leia en m->base+off sin comprobar
 * off contra el tamano del modulo (probe_add valida despues, pero
 * la lectura ya habia ocurrido fuera). */
static int drs_insn_is(module_t *m, uint64_t off, uint32_t want) {
    return m && off <= m->size && m->size - off >= 4 && *(uint32_t *)(m->base + off) == want;
}
__attribute__((visibility("default"))) void nxhost_drs_set(int min_pct, int max_pct) {
    if (min_pct < 10) min_pct = 0; if (max_pct > 100) max_pct = 100; if (min_pct > max_pct) min_pct = max_pct;
    atomic_store(&g_drs_want, min_pct > 0 ? (uint32_t)min_pct << 16 | (uint32_t)max_pct : 0); drs_apply();
    if (g_drs_mod && !atomic_exchange(&g_drs_clamp_on, 1)) {
        // each place is checked for the instruction it must hold (the profile row could be for another build): a mismatch leaves that part out, with a red line
        if (drs_insn_is(g_drs_mod, g_drs_pick, 0xf9407a69u)) { probe_add(g_drs_mod, g_drs_pick, -1, drs_clamp); LOG("dynamic resolution: the controller's own picks clamped into the range too"); }
        else LOG("[RED] dynamic resolution: main+%#llx (drs_ctl) is not ldr x9, [x19, #0xf0], the controller's meeting point: its own picks stay", (unsigned long long)g_drs_pick);
        if (drs_insn_is(g_drs_mod, g_drs_budget, 0xbd40ea62u)) probe_add(g_drs_mod, g_drs_budget, -1, drs_budget);
        else LOG("[RED] dynamic resolution: main+%#llx (drs_ctl) is not ldr s2, [x19, #0xe8], the budget load: it aims at the game's own frame rate", (unsigned long long)g_drs_budget);
        if (drs_insn_is(g_drs_mod, g_drs_preset, 0x3940a688u)) probe_add(g_drs_mod, g_drs_preset, -1, drs_auto);
        else LOG("[RED] dynamic resolution: main+%#llx (drs_ctl) is not ldrb w8, [x20, #0x29], the preset's automatic flag: fixed-rate areas stay fixed", (unsigned long long)g_drs_preset);
    }
}
static void drs_install(void) {
    module_t *m = NULL; for (int i = 0; i < g_nmod; i++) if (!strcmp(g_mod[i].name, "main")) m = &g_mod[i];
#ifdef DM_RUNTIME_PROFILE   // the generic host reads the profile's own table instead of a static const initialized from the macro
    dm_pf_drs_ctl_t *rows = g_profile.drs_ctl;
#else
    static const struct { const char *build; uint64_t params, pick, budget, preset; } rows[] = DM_GAME_DRS_CTL;
#endif
    int r = -1; for (int k = 0; m && k < (int)DM_GAME_NDRS_CTL; k++) if (!strcmp(rows[k].build, m->build_id)) r = k;
    if (r < 0) return;   // no drs_ctl row for this main: the game keeps its own range
    if (!drs_insn_is(m, rows[r].params, 0xf942e948u)) { LOG("[RED] dynamic resolution: main+%#llx (drs_ctl) is not ldr x8, [x10, #0x5d0]: the game keeps its own range", (unsigned long long)rows[r].params); return; }
    probe_add(m, rows[r].params, -1, drs_hit); g_probe[g_nprobe - 1].once = 1;
    g_drs_pick = rows[r].pick; g_drs_budget = rows[r].budget; g_drs_preset = rows[r].preset;
    g_drs_mod = m;
    const char *e = getenv("DM_DRS"); int lo = 0, hi = 0;
    if (e && !drs_parse(e, &lo, &hi)) LOG("[RED] DM_DRS: want min,max percents or 0: the game's own range");   /* r122 (04-5) */
    nxhost_drs_set(lo, hi);   // (also the game's own: its range clamps the controller's own picks)
}
void probe_install(void) {
    drs_install();
    crash_set_trap_hook(probe_hit);
    /* r122 (04-6): EVERY/LIMIT con strtoul sin endptr (negativo
     * envolvia, truncado a unsigned) y el spec DM_PROBE truncado en
     * silencio con offset/dump/registros/filtros laxos y registros
     * enmascarados &31. Todo exacto; spec invalida muere como antes. */
    const char *every = getenv("DM_PROBE_EVERY"); uint64_t uv;
    if (every && *every) {
        if (!probe_exact_u64(every, 10, 1000000000, &uv)) die("DM_PROBE_EVERY format: a decimal count");
        g_probe_every = (unsigned)uv;
    }
    const char *limit = getenv("DM_PROBE_LIMIT");
    if (limit && *limit) {
        if (!probe_exact_u64(limit, 10, 1000000000, &uv)) die("DM_PROBE_LIMIT format: a decimal count");
        g_probe_limit = (unsigned)uv;
    }
    const char *e = getenv("DM_PROBE");
    if (e && *e) {
        if (strlen(e) >= 512) die("DM_PROBE: spec too long");
        char spec[512]; strlcpy(spec, e, sizeof spec);
        for (char *t = spec;;) {
            char *comma = strchr(t, ','); if (comma) *comma = 0;
            if (!*t) die("DM_PROBE format: module:offset, or the option all, x2=<hex>, heapraw, heapwords, frames=<n>[-<m>]");
            char *c = strchr(t, ':');
            if (!c) {   // an option: all (x8-x18 too), x2=<hex bytes> (the memory x2 points to), heapraw, heapwords (the !xN heap walk's extras), frames=<n>[-<m>] (only those presented frames print)
                if (!strcmp(t, "all")) g_probe_all = 1;
                else if (!strcmp(t, "heapraw")) g_hw.raw = 1;
                else if (!strcmp(t, "heapwords")) g_hw.words = 1;
                else if (!strncmp(t, "x2=", 3)) {
                    if (!probe_exact_u64(t + 3, 16, 0x7fffffff, &uv)) die("DM_PROBE x2 format: x2=<hex bytes>");
                    g_probe_x2 = (long)uv;
                } else if (!strncmp(t, "frames=", 7)) {
                    const char *q = t + 7; uint64_t first, last;
                    if (!probe_u64(&q, 10, UINT64_MAX, &first)) die("DM_PROBE frames format: frames=<n>[-<m>]");
                    last = first;
                    if (*q == '-') { q++; if (!probe_u64(&q, 10, UINT64_MAX, &last)) die("DM_PROBE frames format: frames=<n>[-<m>]"); }
                    if (*q || last < first) die("DM_PROBE frames format: frames=<n>[-<m>] with n <= m");
                    g_probe_frame_first = first; g_probe_frame_last = last;
                }
                else die("DM_PROBE format: module:offset, or the option all, x2=<hex>, heapraw, heapwords, frames=<n>[-<m>]");
            } else {
                *c = 0; module_t *m = NULL;
                for (int i = 0; i < g_nmod; i++) if (!strcmp(g_mod[i].name, t)) m = &g_mod[i];
                if (!m) die("DM_PROBE: no such module %s", t);
                const char *q = c + 1; uint64_t off;
                if (!probe_u64(&q, 16, UINT64_MAX, &off)) die("DM_PROBE format: module:<hex offset>[@...][?filter][!xN]");
                long dump = -1, post = 0; int hreg = -1, freg = -1; long foff = -1; uint64_t fval = 0;
                while (*q) {
                    if (*q == '@' && dump < 0) {   // @offset / @*offset / @xN+offset / @*xN+offset / @*xN+offset+post
                        q++; long deref = 0; int reg = 0; uint64_t doff = 0, dpost = 0;
                        if (*q == '*') { deref = 0x1000000; q++; }
                        if (*q == 'x') {
                            if (!probe_reg(&q, &reg)) die("DM_PROBE @ format: @[*][xN+]<hex offset>[+<hex post>]");
                            if (*q == '+') { q++; if (!probe_u64(&q, 16, 0xffffff, &doff)) die("DM_PROBE @ format: @[*][xN+]<hex offset>[+<hex post>]"); }
                        } else if (!probe_u64(&q, 16, 0xffffff, &doff)) die("DM_PROBE @ format: @[*][xN+]<hex offset>[+<hex post>]");
                        if (deref && *q == '+') { q++; if (!probe_u64(&q, 16, 0x7fffffff, &dpost)) die("DM_PROBE @ format: @[*][xN+]<hex offset>[+<hex post>]"); }
                        dump = deref | ((long)reg << 25) | (long)doff; post = (long)dpost;
                    } else if (*q == '!' && hreg < 0) {
                        q++;
                        if (!probe_reg(&q, &hreg)) die("DM_PROBE ! format: !xN with N 0..30");
                    } else if (*q == '?' && freg < 0) {   // Filter: ?x0=706c400000 or ?[x0+38]=781548 (hex)
                        q++; int br = *q == '['; if (br) q++;
                        if (!probe_reg(&q, &freg)) die("DM_PROBE filter format: ?xN=value or ?[xN+offset]=value");
                        if (br) {
                            uint64_t fo = 0;
                            if (*q == '+') { q++; if (!probe_u64(&q, 16, 0x7fffffff, &fo)) die("DM_PROBE filter format: ?[xN+offset]=value"); }
                            if (*q != ']') die("DM_PROBE filter format: ?[xN+offset]=value");
                            q++; foff = (long)fo;
                        }
                        if (*q != '=') die("DM_PROBE filter missing =");
                        q++;
                        if (!probe_u64(&q, 16, UINT64_MAX, &fval)) die("DM_PROBE filter format: ?xN=<hex value>");
                    } else die("DM_PROBE format: module:<hex offset>[@...][?filter][!xN]");
                }
                probe_add(m, off, dump, NULL);
                g_probe[g_nprobe - 1].dpost = post;
                if (hreg >= 0) { g_probe[g_nprobe - 1].hreg = hreg; probe_heapcfg(); }
                if (freg >= 0) { g_probe[g_nprobe - 1].freg = freg; g_probe[g_nprobe - 1].foff = foff; g_probe[g_nprobe - 1].fval = fval; }
            }
            if (!comma) break;
            t = comma + 1;
        }
    }
    if (devtools_on() && !g_slots) { g_slots = mmap(NULL, 0x4000, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0); if (g_slots == MAP_FAILED) g_slots = NULL; }   // live probes need the slot page sealed now
    if (g_slots && !g_slots_sealed) { if (mprotect(g_slots, 0x4000, PROT_READ | PROT_EXEC)) die("probe slots mprotect (install)"); plat_icache_invalidate(g_slots, 0x4000); g_slots_sealed = 1; }   /* r242 (10-5): sellado marcado aunque el mprotect fallara */
    watch_install();
    devtools_start();
}

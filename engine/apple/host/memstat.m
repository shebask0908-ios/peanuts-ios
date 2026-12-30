// Memory accounting: when DM_MEMSTAT=<tsv path> is set, one line is logged per second (common to Mac / iOS).
//   DM_MEMSTAT_WALK=<N>: run the region walk below every N seconds (default 1); lines between walks repeat the last walk's class columns while the totals (task_info) stay per second (between walks, unattributed reflects the footprint delta since the last walk).
//   The walk is the costly part: vm_region_recurse_64 over the whole address space (~9.4 M cycles/frame on another core in OoT), every second; setting DM_MEMSTAT_WALK=30 cuts the memstat thread's CPU ~25x while keeping per-second totals.
//   Totals: phys_footprint (task_info TASK_VM_INFO, which the iOS memory limit is based on), os_proc_available_memory (iOS only), Metal currentAllocatedSize
//   Breakdown: walk this process's VM regions (vm_region_recurse_64, VM_REGION_SUBMAP_INFO_64), classify by region, and for each class record
//         virtual = address space size (reserved-only counts too), resident = pages_resident, charged = dirty pages + compressed/swapped-out pages, deduplicated by VM object (≈ the part that goes into phys_footprint)
//         dedup key = (object id, offset within the object); reason for dedup: Metal wraps the guest memory pool with "no copy", so the same object is mapped in several places (share_mode TRUESHARED, ref_count>1), and summing region by region would double count;
// measured on Mac, after per-object dedup Σcharged is 2,139 MiB against phys_footprint 2,111 MiB (+1.3%)
//   Classes: guest (the whole guest address space block, including the SetHeapSize heap, alias, stacks; data read from RomFS through pread also lands here), code (embedded / loaded module images),
//         malloc (host heap), gpu (IOAccelerator / IOSurface / Metal tagged regions), stack, file (file mappings), other
//   The part where charged ≠ phys_footprint (GPU private memory accounted by IOKit is not in any VM region) is listed separately as "unattributed" = footprint − Σcharged.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <TargetConditionals.h>
#include <limits.h>
#include <mach/mach.h>
#include <mach/vm_statistics.h>
#include <stdatomic.h>
#include <fcntl.h>   /* r118-11 */
#include <errno.h>   /* r122-13 */
#include <time.h>    /* r122-13 */
#include <unistd.h>
#include <sys/stat.h>  /* r120-11 */
#if TARGET_OS_IPHONE
#include <os/proc.h>
#endif
#include "dm.h"

void svc_guest_range(uint8_t **base, size_t *size);
/* r122-13: sleep() interrumpido por una senal despertaba
 * el hilo antes de tiempo: memstat muestreaba duplicado
 * y el walk (por contador de despertares, no por reloj)
 * podia correr muchas veces por segundo, y thrcpu
 * reseteaba su base con dt~0 perdiendo la atribucion.
 * Dormir el resto hasta cumplir el intervalo. */
static void dormir_segundos(int segundos) {
    struct timespec req = { segundos, 0 }, rem;
    while (nanosleep(&req, &rem) != 0 && errno == EINTR)
        req = rem;
}
enum { C_GUEST, C_CODE, C_MALLOC, C_GPU, C_STACK, C_FILE, C_OTHER, NC };
enum { C_SYS = NC, NCC };
static const char *k_cls[NCC] = {"guest", "code", "malloc", "gpu", "stack", "file", "other", "system"};

/* r119-11: los TSV principales se abrian con fopen("w"),
 * que sigue un symlink plantado en la ruta DM_MEMSTAT/
 * DM_THRCPU y truncaba su destino (r118-11 cerro solo
 * el dump .regions). Abrir sin seguir enlaces.
 * r119-12: la ruta viajaba cruda al LOG: un salto/ESC
 * en el env inyectaba lineas/ANSI (gemelo de r118-15).
 * Copia saneada acotada para el log. */
static FILE *abrir_tsv(const char *path) {
    /* r120-11: O_WRONLY sin O_NONBLOCK sobre un FIFO
     * plantado en la ruta bloqueaba el hilo para
     * siempre (y un dispositivo se truncaba/escribia);
     * sin seguir enlaces no basta: regular afirmado. */
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC
                  | O_NOFOLLOW | O_NONBLOCK, 0644);
    if (fd < 0) return NULL;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        close(fd);
        return NULL;
    }
    FILE *f = fdopen(fd, "w");
    if (!f) close(fd);
    return f;
}
static const char *ruta_log(const char *s) {
    static _Thread_local char buf[256];
    if (!s) s = "?";
    /* r120-12: UTF-8 invalido de la ruta viajaba
     * tal cual (gemelo de r119-15); byte a '?'. */
    size_t i = 0, o = 0;
    while (s[i] && o + 1 < sizeof buf) {
        unsigned char c = (unsigned char)s[i];
        if (c < 0x80) {
            buf[o++] = c < 0x20 || c == 0x7f ? ' ' : (char)c;
            i++;
            continue;
        }
        size_t want = c >= 0xF0 ? 4 : c >= 0xE0 ? 3
                    : c >= 0xC2 ? 2 : 0;
        int ok = want && o + want < sizeof buf;
        for (size_t j = 1; ok && j < want; j++)
            ok = ((unsigned char)s[i + j] & 0xC0) == 0x80;
        if (ok && want == 3) {
            unsigned v = ((c & 0x0F) << 12)
                | (((unsigned char)s[i + 1] & 0x3F) << 6)
                | ((unsigned char)s[i + 2] & 0x3F);
            ok = v >= 0x800 && !(v >= 0xD800 && v <= 0xDFFF);
        }
        if (ok && want == 4) {
            unsigned v = ((c & 0x07) << 18)
                | (((unsigned char)s[i + 1] & 0x3F) << 12)
                | (((unsigned char)s[i + 2] & 0x3F) << 6)
                | ((unsigned char)s[i + 3] & 0x3F);
            ok = v >= 0x10000 && v <= 0x10FFFF;
        }
        if (!ok) {
            if (want && o + want >= sizeof buf
                    && s[i + 1]) break;
            buf[o++] = '?'; i++;
        } else {
            for (size_t j = 0; j < want; j++) buf[o++] = s[i++];
        }
    }
    buf[o] = 0;
    return buf;
}

static int classify(vm_address_t a, const vm_region_submap_info_data_64_t *in) {
    uint8_t *gb; size_t gs; svc_guest_range(&gb, &gs);
    if (gb && a >= (vm_address_t)gb && a - (vm_address_t)gb < gs) return C_GUEST;   /* r83: base+size envolvía */
    for (int i = 0; i < g_nmod; i++)
        if (a >= (vm_address_t)g_mod[i].base && a - (vm_address_t)g_mod[i].base < g_mod[i].size) return C_CODE;
    switch (in->user_tag) {
        case VM_MEMORY_MALLOC: case VM_MEMORY_MALLOC_SMALL: case VM_MEMORY_MALLOC_LARGE: case VM_MEMORY_MALLOC_HUGE:
        case VM_MEMORY_MALLOC_TINY: case VM_MEMORY_MALLOC_LARGE_REUSABLE: case VM_MEMORY_MALLOC_LARGE_REUSED:
        case VM_MEMORY_MALLOC_NANO: case VM_MEMORY_MALLOC_MEDIUM: return C_MALLOC;
        case VM_MEMORY_IOACCELERATOR: case VM_MEMORY_IOSURFACE: case VM_MEMORY_IOKIT: return C_GPU;
        case VM_MEMORY_STACK: return C_STACK;
    }
    if (in->external_pager) return C_FILE;
    return C_OTHER;
}

// Top-level span of the dyld shared cache: [first, last) of VM_MEMORY_SHARED_PMAP / VM_MEMORY_UNSHARED_PMAP submaps.
// Walking at depth=0 avoids descending silently into adjacent shared-cache submaps (a persistent depth>0 skipped
// is_submap on the next submap, misclassifying ~55 GB of dyld shared cache into "file" and "other tag 0" and crowding
// out real mappings from top file / top other). Only mach calls: safe in the crash signal handler.
static void shared_pmap_span(uint64_t *lo_out, uint64_t *hi_out) {
    uint64_t lo = UINT64_MAX, hi = 0;
    vm_address_t a = 0; vm_size_t sz;
    for (;;) {
        natural_t depth = 0;
        vm_region_submap_info_data_64_t in; mach_msg_type_number_t cnt = VM_REGION_SUBMAP_INFO_COUNT_64;
        if (vm_region_recurse_64(mach_task_self(), &a, &sz, &depth, (vm_region_recurse_info_t)&in, &cnt) != KERN_SUCCESS) break;
        if (in.is_submap && (in.user_tag == VM_MEMORY_SHARED_PMAP || in.user_tag == VM_MEMORY_UNSHARED_PMAP)) {
            uint64_t s = (uint64_t)a;
            /* r113-13: s+sz envolvia cerca de 2^64 y el
             * span/censo salia con fin menor que inicio. */
            uint64_t e = sz > UINT64_MAX - s
                ? UINT64_MAX : s + (uint64_t)sz;
            if (s < lo) lo = s;
            if (e > hi) hi = e;
        }
        if (!sz || sz > UINT64_MAX - (uint64_t)a) break;
        a += sz;
    }
    *lo_out = lo < hi ? lo : 0;
    *hi_out = lo < hi ? hi : 0;
}

static int classify_top(vm_address_t a, vm_size_t sz, const vm_region_submap_info_data_64_t *in, uint64_t sh_lo, uint64_t sh_hi) {
    int c = classify(a, in);
    if (c == C_GUEST || c == C_CODE) return c;
    uint64_t s = (uint64_t)a;
    uint64_t e = sz > UINT64_MAX - s  /* r113-13 */
        ? UINT64_MAX : s + (uint64_t)sz;
    if (in->is_submap || (sh_hi > sh_lo && s >= sh_lo && e <= sh_hi)) return C_SYS;
    return c;
}

// DM_MEMSTAT_DUMP=seconds: once elapsed time reaches that second, write every top-level VM region ≥1 MiB (virtual or resident) line by line to <tsv>.regions
int dm_memstat_dump_regions(const char *path) {
    /* r118-11: fopen("w") seguia un symlink plantado
     * en <tsv>.regions y truncaba su destino (los
     * tools ya rechazan salidas enlace); abrir sin
     * seguir enlaces, como _origen_igual. */
    /* r120-11: gemelo en el dump .regions (FIFO). */
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC
                  | O_NOFOLLOW | O_NONBLOCK, 0644);
    if (fd < 0) return 0;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        close(fd);
        return 0;
    }
    FILE *f = fdopen(fd, "w");
    if (!f) { close(fd); return 0; }
    fprintf(f, "start\tsize MiB\tclass\tuser_tag\tshare_mode\tobj_id\tref_count\tresident MiB\tdirty MiB\tswapped MiB\tfile\n");
    uint64_t sh_lo = 0, sh_hi = 0;
    shared_pmap_span(&sh_lo, &sh_hi);
    vm_address_t a = 0; vm_size_t sz; vm_size_t pg = vm_page_size;
    for (;;) {
        natural_t depth = 0;
        vm_region_submap_info_data_64_t in; mach_msg_type_number_t cnt = VM_REGION_SUBMAP_INFO_COUNT_64;
        if (vm_region_recurse_64(mach_task_self(), &a, &sz, &depth, (vm_region_recurse_info_t)&in, &cnt) != KERN_SUCCESS) break;
        int c = classify_top(a, sz, &in, sh_lo, sh_hi);
        /* r116-20: sz >> 20 truncaba a MiB enteros (1,9
         * MiB salia como 1) y el umbral de inclusion
         * usaba el residente ya truncado: el dump que se
         * lee tras un OOM ordenaba y comparaba con error
         * de casi 1 MiB por columna. MiB con decimales,
         * como vm_fmt_size, y umbral sin truncar. */
        if (sz >= (1ull << 20) || (uint64_t)in.pages_resident * pg >= (1ull << 20))
            fprintf(f, "%#lx\t%.2f\t%s\t%u\t%u\t%#x\t%u\t%.2f\t%.2f\t%.2f\t%d\n", a, sz / 1048576.0, k_cls[c], in.user_tag, in.share_mode,
                    in.object_id, in.ref_count, (uint64_t)in.pages_resident * pg / 1048576.0, (uint64_t)in.pages_dirtied * pg / 1048576.0, (uint64_t)in.pages_swapped_out * pg / 1048576.0, in.external_pager);
        if (!sz || sz > UINT64_MAX - (uint64_t)a) break;
        a += sz;
    }
    /* r113-19: fclose/ferror ignorados: un dump truncado
     * por disco lleno se logueaba como escrito. */
    int mal = ferror(f);
    if (fclose(f) != 0) mal = 1;
    return !mal;
}

// The address-space census the crash handler writes after every crash and abort (crash.c on_crash): how much of the process's address space each class holds, the largest free gaps
// between the lowest and highest address the task may use (TASK_VM_INFO min / max_address) and the thread count. An iPhone without the extended-virtual-addressing entitlement has
// a few GB of address space (docs/reference/memory.md): a thread's stack, a realloc or a Metal heap that finds no room aborts there with the footprint far below the memory limit
// (GitHub issue #2444). Regions inside a submap (the dyld shared cache) are "system" here and never a gap. Only mach calls and fprintf: it runs in the signal handler
static void vm_fmt_size(char *b, size_t n, uint64_t v) {
    if (v >= (1ull << 30)) snprintf(b, n, "%.2f GB", v / 1073741824.0);
    else if (v >= (1ull << 20)) snprintf(b, n, "%.2f MB", v / 1048576.0);
    else if (v >= (1ull << 10)) snprintf(b, n, "%.1f KB", v / 1024.0);
    else snprintf(b, n, "%llu B", (unsigned long long)v);
}
typedef struct { uint64_t addr, size; uint32_t tag, prot; } vm_top_reg_t;
static void vm_top_add(vm_top_reg_t top[4], uint64_t addr, uint64_t size, uint32_t tag, uint32_t prot) {
    for (int i = 0; i < 4; i++) {
        if (size > top[i].size) {
            for (int j = 3; j > i; j--) top[j] = top[j - 1];
            top[i] = (vm_top_reg_t){addr, size, tag, prot};
            return;
        }
    }
}
void dm_vm_census(FILE *f) {
    uint64_t virt[NCC] = {0}, rcnt[NCC] = {0}, gap[3] = {0}, gap_at = 0, prev = 0, lo = 0, hi = 0, nreg = 0;
    /* r115-20: tag[in.user_tag & 255] fusionaba tags que
     * difieren solo en bits altos y el censo atribuia el
     * tamano a la categoria equivocada. Tabla fija por
     * tag completo (sin malloc: corre en el manejador de
     * crash) y cubo «otros» explicito si se llena. */
    struct { uint32_t tag; uint64_t size; } tag[64] = {{0}};
    int ntag = 0; uint64_t tag_otros = 0;
    vm_top_reg_t top_file[4] = {{0}}, top_other[4] = {{0}};
    /* r83: vi sin inicializar si task_info fallaba y el fprintf de
     * abajo leía phys_footprint de la pila (en el manejador de crash,
     * justo cuando el censo importa). */
    task_vm_info_data_t vi = {0}; mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) == KERN_SUCCESS && n >= TASK_VM_INFO_REV2_COUNT) { lo = vi.min_address; hi = vi.max_address; }
    prev = lo;
    uint64_t sh_lo = 0, sh_hi = 0;
    shared_pmap_span(&sh_lo, &sh_hi);
    vm_address_t a = 0; vm_size_t sz;
    for (;;) {
        natural_t depth = 0;
        vm_region_submap_info_data_64_t in; mach_msg_type_number_t cnt = VM_REGION_SUBMAP_INFO_COUNT_64;
        if (vm_region_recurse_64(mach_task_self(), &a, &sz, &depth, (vm_region_recurse_info_t)&in, &cnt) != KERN_SUCCESS) break;
        uint64_t s = a, e = sz > UINT64_MAX - s  /* r113-13 */
            ? UINT64_MAX : s + (uint64_t)sz;
        if (s > prev) {   // free address space between the last region and this one: keep the three largest
            uint64_t g = s - prev;
            if (g > gap[0]) { gap[2] = gap[1]; gap[1] = gap[0]; gap[0] = g; gap_at = prev; } else if (g > gap[1]) { gap[2] = gap[1]; gap[1] = g; } else if (g > gap[2]) gap[2] = g;
        }
        if (e > prev) prev = e;
        int c = classify_top(a, sz, &in, sh_lo, sh_hi); virt[c] += sz; rcnt[c]++; nreg++;
        if (c == C_FILE) vm_top_add(top_file, s, (uint64_t)sz, in.user_tag, (uint32_t)in.protection);
        if (c == C_OTHER) {
            int ti = 0;
            while (ti < ntag && tag[ti].tag != in.user_tag) ti++;
            if (ti < ntag) tag[ti].size += sz;
            else if (ntag < 64) { tag[ntag].tag = in.user_tag; tag[ntag].size = sz; ntag++; }
            else tag_otros += sz;   // r115-20
            if (in.user_tag != VM_MEMORY_GUARD) vm_top_add(top_other, s, (uint64_t)sz, in.user_tag, (uint32_t)in.protection);
        }
        if (!sz || sz > UINT64_MAX - (uint64_t)a) break;
        a += sz;
    }
    if (hi > prev) { uint64_t g = hi - prev; if (g > gap[0]) { gap[2] = gap[1]; gap[1] = gap[0]; gap[0] = g; gap_at = prev; } else if (g > gap[1]) { gap[2] = gap[1]; gap[1] = g; } else if (g > gap[2]) gap[2] = g; }
    uint64_t used = 0; for (int c = 0; c < NCC; c++) used += virt[c];
    thread_act_array_t th; mach_msg_type_number_t nt = 0; int threads = -1;
    if (task_threads(mach_task_self(), &th, &nt) == KERN_SUCCESS) {
        threads = (int)nt;
        for (mach_msg_type_number_t i = 0; i < nt; i++) mach_port_deallocate(mach_task_self(), th[i]);
        vm_deallocate(mach_task_self(), (vm_address_t)th, nt * sizeof *th);
    }
    const double G = 1073741824.0;
    char g0[32], g1[32], g2[32]; vm_fmt_size(g0, sizeof g0, gap[0]); vm_fmt_size(g1, sizeof g1, gap[1]); vm_fmt_size(g2, sizeof g2, gap[2]);
    fprintf(f, "[dm] address space: %.2f GB in %llu regions between %#llx and %#llx (%.2f GB); largest free %s at %#llx, then %s and %s; threads %d\n",
            used / G, (unsigned long long)nreg, (unsigned long long)lo, (unsigned long long)hi, (hi > lo ? hi - lo : 0) / G, g0, (unsigned long long)gap_at, g1, g2, threads);  /* r113-13: hi<lo underflow */
    fprintf(f, "[dm] address space by class (GB):");
    for (int c = 0; c < NCC; c++) fprintf(f, " %s %.2f", k_cls[c], virt[c] / G);
    fprintf(f, "; footprint %.2f GB; other by VM tag:", vi.phys_footprint / G);
    for (int k = 0; k < 3; k++) {   // the three largest tags of "other" (mach/vm_statistics.h VM_MEMORY_*; 0 = untagged, which holds plain mmap reservations)
        int best = -1; for (int t = 0; t < ntag; t++) if (tag[t].size && (best < 0 || tag[t].size > tag[best].size)) best = t;
        if (best < 0) break;
        fprintf(f, " %u %.2f", tag[best].tag, tag[best].size / G); tag[best].size = 0;
    }
    if (tag_otros) fprintf(f, " otros %.2f", tag_otros / G);   // r115-20: tags que no cupieron en la tabla, nombrados
    fputc('\n', f);
    fprintf(f, "[dm] address space regions: malloc %llu, gpu %llu, file %llu, other %llu; top file:",
            (unsigned long long)rcnt[C_MALLOC], (unsigned long long)rcnt[C_GPU], (unsigned long long)rcnt[C_FILE], (unsigned long long)rcnt[C_OTHER]);
    for (int i = 0; i < 4 && top_file[i].size; i++) {
        char sb[32]; vm_fmt_size(sb, sizeof sb, top_file[i].size);
        uint32_t pr = top_file[i].prot;
        fprintf(f, " %#llx+%s(%c%c%c)", (unsigned long long)top_file[i].addr, sb,
                (pr & VM_PROT_READ) ? 'r' : '-', (pr & VM_PROT_WRITE) ? 'w' : '-', (pr & VM_PROT_EXECUTE) ? 'x' : '-');
    }
    fprintf(f, "; top other(!31):");
    for (int i = 0; i < 4 && top_other[i].size; i++) {
        char sb[32]; vm_fmt_size(sb, sizeof sb, top_other[i].size);
        uint32_t pr = top_other[i].prot;
        fprintf(f, " %#llx+%s(tag=%u,%c%c%c)", (unsigned long long)top_other[i].addr, sb, top_other[i].tag,
                (pr & VM_PROT_READ) ? 'r' : '-', (pr & VM_PROT_WRITE) ? 'w' : '-', (pr & VM_PROT_EXECUTE) ? 'x' : '-');
    }
    fputc('\n', f);
}

/* r228 (04-2): DM_MEMSTAT_WALK/DUMP sin recorte ni cota: " 30\r\n" de
 * env.txt caia al defecto en [RED] y un env enorme se escaneaba entero
 * (strtol/ruta_log) por un numero corto, como el resto de lectores.
 * Recorta, acepta '+' y deja s en el primer digito; 0 si no hay numero. */
static int memstat_numero(const char **sp) {
    const char *s = *sp;
    if (!s || strnlen(s, 257) > 256) return 0;
    while (*s == ' ' || *s == '\t' || *s == '\r' || *s == '\n') s++;
    if (*s == '+') s++;
    if (!*s) return 0;
    *sp = s;
    return 1;
}
static int memstat_cola_ok(const char *end) {
    if (!end) return 0;
    while (*end == ' ' || *end == '\t' || *end == '\r' || *end == '\n') end++;
    return *end == '\0';
}
int dm_memstat_walk_interval(const char *s) {
    /* r120-20: basura en DM_MEMSTAT_WALK/DUMP y en el
     * intervalo thrcpu caia al defecto en silencio
     * (clase r108-15); defecto y [RED] saneado. */
    if (!s) return 1;
    { const char *t = s; if (!memstat_numero(&t)) { if (strnlen(s, 257) > 256 || *s) LOG("[RED] memstat: DM_MEMSTAT_WALK=%s no es un numero; queda 1", ruta_log(s)); return 1; } s = t; }   /* r228 (04-2) */
    /* r124-14: «010» pasaba como 10 (los parsers
     * estrictos de deadzone/programs rechazan 01). */
    if (s[0] < '0' || s[0] > '9'
            || (s[0] == '0' && s[1] >= '0' && s[1] <= '9')) {
        LOG("[RED] memstat: DM_MEMSTAT_WALK=%s no es un "
            "numero; queda 1", ruta_log(s));
        return 1;
    }
    errno = 0;
    char *end = NULL;
    long v = strtol(s, &end, 10);
    /* r121-11: un WALK enorme valido (INT_MAX) pasaba y
     * el walk solo corria en el segundo 0: columnas de
     * clases congeladas toda la sesion sin decirlo.
     * Tope 3600, como el intervalo thrcpu. */
    if (errno != 0 || !memstat_cola_ok(end) || v < 1 || v > 3600)   /* r228 (04-2) */ {
        LOG("[RED] memstat: DM_MEMSTAT_WALK=%s no es un "
            "numero en 1..3600; queda 1", ruta_log(s));
        return 1;
    }
    return (int)v;
}

int dm_memstat_dump_at(const char *s) {
    if (!s) return -1;
    { const char *t = s; if (!memstat_numero(&t)) { if (strnlen(s, 257) > 256 || *s) LOG("[RED] memstat: DM_MEMSTAT_DUMP=%s no es un numero; sin dump", ruta_log(s)); return -1; } s = t; }   /* r228 (04-2) */
    /* r124-14: «010» pasaba como 10 (los parsers
     * estrictos de deadzone/programs rechazan 01). */
    if (s[0] < '0' || s[0] > '9'
            || (s[0] == '0' && s[1] >= '0' && s[1] <= '9')) {
        LOG("[RED] memstat: DM_MEMSTAT_DUMP=%s no es un "
            "numero; sin dump", ruta_log(s));
        return -1;
    }
    errno = 0;
    char *end = NULL;
    long v = strtol(s, &end, 10);
    /* r121-12: gemelo de r121-11: un DUMP enorme valido
     * no llegaba nunca y el dump pedido no salia sin
     * decirlo. Tope un dia. */
    if (errno != 0 || !memstat_cola_ok(end) || v < 0 || v > 86400)   /* r228 (04-2) */ {
        LOG("[RED] memstat: DM_MEMSTAT_DUMP=%s no es un "
            "numero en 0..86400; sin dump", ruta_log(s));
        return -1;
    }
    return (int)v;
}

// Match the %.0f elapsed seconds printed in memstat.tsv so a run that logs second N never misses DM_MEMSTAT_DUMP=N when each walk + sleep(1) exceeds 1 s.
int dm_memstat_should_dump(int dump_at, double elapsed_s) {
    return dump_at >= 0 && elapsed_s + 0.5 >= (double)dump_at;
}

// Objects already counted in this sample (open addressing, generation-tagged so a walk does not clear
// the table). It grows at half load like sbw/ubq in nvn_mtl.m: it was a fixed 65,536 slots with no
// probe bound, so a walk with more distinct (object, offset) keys than slots — a guest pool split by
// dirty-tracking mprotect into tens of thousands of regions, each its own key — filled the table and
// the next lookup probed for ever, spinning the memstat thread at 100% and ending the samples.
/* r107-18: clave exacta (object_id, offset entero), no
 * oid<<32 ^ offset>>14: el shift suponia pagina de 16 KB
 * (en Mac 4 KB fusionaba piezas) y el XOR mezclaba bits
 * altos del offset con el oid. */
typedef struct { uint64_t oid, offset; } ms_key;
static uint64_t ms_key_hash(ms_key k) {
    uint64_t h = k.oid * 0x9E3779B97F4A7C15ull;
    h ^= (k.offset + 0x9E3779B97F4A7C15ull) * 0xBF58476D1CE4E5B9ull;
    h ^= h >> 29;
    return h;
}
static uint32_t *g_ms_seen; static ms_key *g_ms_key; static uint32_t g_ms_cap, g_ms_gen, g_ms_used;
static int ms_seen_grow(void) {
    uint32_t ncap = g_ms_cap ? g_ms_cap * 2 : 1u << 16;
    if (ncap <= g_ms_cap) return 0;
    uint32_t *ns = calloc(ncap, sizeof *ns);
    ms_key *nk = malloc((size_t)ncap * sizeof *nk);
    if (!ns || !nk) { free(ns); free(nk); return 0; }
    unsigned shift = 64 - (unsigned)__builtin_ctz(ncap);
    for (uint32_t i = 0; i < g_ms_cap; i++) {
        if (g_ms_seen[i] != g_ms_gen) continue;
        uint32_t h = (uint32_t)(ms_key_hash(g_ms_key[i]) >> shift);
        while (ns[h] == g_ms_gen) h = (h + 1) & (ncap - 1);
        ns[h] = g_ms_gen; nk[h] = g_ms_key[i];
    }
    free(g_ms_seen); free(g_ms_key);
    g_ms_seen = ns; g_ms_key = nk; g_ms_cap = ncap;
    return 1;
}

void dm_memstat_sample(FILE *f, double t, id<MTLDevice> dev, int walk) {
    task_vm_info_data_t vi = {0}; mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    uint64_t fp = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) == KERN_SUCCESS ? vi.phys_footprint : 0;
    uint64_t avail = 0;
#if TARGET_OS_IPHONE
    avail = os_proc_available_memory();
#endif
    static uint64_t virt[NC], res[NC], bill[NC];   // kept between walks: a line without a walk repeats the last one's classes
    if (walk) {
        memset(virt, 0, sizeof virt); memset(res, 0, sizeof res); memset(bill, 0, sizeof bill);
        g_ms_gen++; if (!g_ms_gen) { memset(g_ms_seen, 0, (size_t)g_ms_cap * sizeof *g_ms_seen); g_ms_gen = 1; }
        g_ms_used = 0;
        int saturated = 0;   // no room to grow: count without dedup for the rest of this walk, never probe for ever
        vm_address_t a = 0; vm_size_t sz; natural_t depth = 0; vm_size_t pg = vm_page_size;
        for (;;) {
            vm_region_submap_info_data_64_t in; mach_msg_type_number_t cnt = VM_REGION_SUBMAP_INFO_COUNT_64;
            if (vm_region_recurse_64(mach_task_self(), &a, &sz, &depth, (vm_region_recurse_info_t)&in, &cnt) != KERN_SUCCESS) break;
            if (in.is_submap) { depth++; continue; }
            int c = classify(a, &in);
            virt[c] += sz; res[c] += (uint64_t)in.pages_resident * pg;
            if (!in.external_pager) {                             // File pages are reclaimable and do not count toward footprint
                // Key = (object id, offset within the object): the pieces of one object split apart by mprotect cover different pages and must not be merged
                ms_key k = { (uint64_t)in.object_id, (uint64_t)in.offset };
                uint32_t dup = 0;
                if (!saturated && (g_ms_used * 2 >= g_ms_cap) && !ms_seen_grow()) {
                    saturated = 1;
                    static int said; if (!said++) LOG("[RED] memstat: dedup table cannot grow past %u objects: charged columns may double-count shared objects", g_ms_cap);
                }
                if (!saturated) {
                    unsigned shift = 64 - (unsigned)__builtin_ctz(g_ms_cap);
                    uint32_t h = (uint32_t)(ms_key_hash(k) >> shift);
                    for (uint32_t probes = 0; probes < g_ms_cap && g_ms_seen[h] == g_ms_gen; probes++) {
                        if (g_ms_key[h].oid == k.oid && g_ms_key[h].offset == k.offset) { dup = 1; break; }
                        h = (h + 1) & (g_ms_cap - 1);
                    }
                    if (!dup) { g_ms_seen[h] = g_ms_gen; g_ms_key[h] = k; g_ms_used++; }
                }
                if (!dup) bill[c] += ((uint64_t)in.pages_dirtied + in.pages_swapped_out) * pg;
            }
            if (!sz || sz > UINT64_MAX - (uint64_t)a) break;   // as the census loops above: a zero-size region would walk for ever
            a += sz;
        }
    }
    uint64_t sum = 0; for (int c = 0; c < NC; c++) sum += bill[c];
    /* r117-12: el TSV por segundo truncaba a MiB
     * enteros con >> 20 (gemelo de r116-20 en el dump
     * .regions): una clase de 1,9 MiB salia como 1 y
     * unattributed perdia el signo bajo 1 MiB. MiB con
     * decimales; la cabecera ya dice «unit MiB» y no
     * hay parser en el arbol que espere enteros. */
    const double MIB = 1048576.0;
    fprintf(f, "%.0f\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f", t, fp / MIB, avail / MIB, dev.currentAllocatedSize / MIB,
            vi.internal / MIB, vi.compressed / MIB, (vi.ledger_tag_graphics_footprint + vi.ledger_tag_graphics_footprint_compressed) / MIB,
            vi.limit_bytes_remaining / MIB);
    for (int c = 0; c < NC; c++) fprintf(f, "\t%.2f/%.2f/%.2f", virt[c] / MIB, res[c] / MIB, bill[c] / MIB);
    fprintf(f, "\t%.2f\t%.2f\n", sum / MIB, ((int64_t)fp - (int64_t)sum) / MIB);
    /* r118-14: fflush/ferror ignorados: con el disco
     * lleno el TSV dejaba de crecer en silencio y el
     * hilo seguia muestreando como si escribiera
     * (gemelo de r113-19 en el dump). Una vez. */
    if (fflush(f) != 0 || ferror(f)) {
        static int said;
        if (!said++) LOG("[RED] memstat: cannot write TSV (disk full?); samples are being lost");
    }
}

typedef struct {
    char *path;
    int walk_every;
} memstat_cfg_t;

static void *memstat_thread(void *arg) {
    memstat_cfg_t *cfg = (memstat_cfg_t *)arg;
    pthread_setname_np("memstat");   // named, so DM_THRCPU and profiles show its cost
    FILE *f = abrir_tsv(cfg->path);  /* r119-11 */
    if (!f) { LOG("memstat: cannot open %s", ruta_log(cfg->path));  /* r119-12 */ free(cfg->path); free(cfg); return NULL; }
    LOG("memstat: regions every %d s", cfg->walk_every);
    fprintf(f, "# unit MiB; kernel accounting internal / compressed / graphics ledger / headroom to the limit; class columns = virtual/resident/charged (deduplicated per object); charged total = Σ private charged; unattributed = phys_footprint − charged total\nseconds\tphys_footprint\tavailable\tmetal_alloc\tinternal\tcompressed\tgraphics\theadroom");
    for (int c = 0; c < NC; c++) fprintf(f, "\t%s", k_cls[c]);
    fprintf(f, "\tcharged total\tunattributed\n");
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();   // The same device object as the graphics backend (the system default device singleton)
    uint64_t t0 = now_ns();
    int dump_at = dm_memstat_dump_at(getenv("DM_MEMSTAT_DUMP"));
    int dumped = 0;
    /* r110-15: con una ruta de 1099+ caracteres el
     * snprintf truncaba y dp podia ser la propia ruta
     * del TSV: el dump lo truncaba con fopen("w") a
     * mitad de la sesion. Sin sitio, no hay dump. */
    char dp[1100];
    int dp_ok = snprintf(dp, sizeof dp, "%s.regions",
                         cfg->path) < (int)sizeof dp;
    if (!dp_ok)
        LOG("memstat: ruta demasiado larga para el dump .regions; sin dump");
    int walk_every = cfg->walk_every;
    free(cfg->path); free(cfg);
    for (int sec = 0;; sec++) {
        double elapsed = (now_ns() - t0) / 1e9;
        dm_memstat_sample(f, elapsed, dev, sec % walk_every == 0);
        if (!dumped && dp_ok && dm_memstat_should_dump(dump_at, elapsed)) {
            dumped = 1;
            if (dm_memstat_dump_regions(dp)) LOG("memstat: wrote regions to %s at %.1f s", ruta_log(dp), elapsed);  /* r119-12 */
            else LOG("memstat: cannot write regions to %s", ruta_log(dp));
        }
        dormir_segundos(1);   /* r122-13 */
    }
    return NULL;
}

static void memstat_start(void) {
    const char *p = getenv("DM_MEMSTAT");
    if (!p || !*p) return;
    char *path = NULL;
#if TARGET_OS_IPHONE
    if (*p != '/') { const char *home = getenv("HOME"); if (!home || !*home) { LOG("memstat: HOME vacio; sin memstat"); return; } /* r118-13: HOME="" daba /Documents en la raiz */ size_t n = strlen(home) + strlen(p) + 16; path = malloc(n); if (path) snprintf(path, n, "%s/Documents/%s", home, p); }   // Relative name → the container's Documents (the container path is not known before launch)
    else
#endif
    path = strdup(p);
    memstat_cfg_t *cfg = malloc(sizeof *cfg);
    /* r122-12: DM_MEMSTAT pedido y sin hilo (malloc o
     * pthread_create fallando) moria en silencio: sin
     * TSV y sin decirlo, como el thrcpu de r118-13. */
    if (!cfg || !path) { LOG("[RED] memstat: sin memoria para arrancar DM_MEMSTAT; sin memstat"); free(path); free(cfg); return; }
    cfg->path = path;
    cfg->walk_every = dm_memstat_walk_interval(getenv("DM_MEMSTAT_WALK"));
    pthread_t th;
    if (pthread_create(&th, NULL, memstat_thread, cfg) != 0) { LOG("[RED] memstat: no se pudo crear el hilo DM_MEMSTAT; sin memstat"); free(cfg->path); free(cfg); return; }   /* r122-12 */
    pthread_detach(th);
}

// ---------- Per-thread CPU: DM_THRCPU=<tsv path>[,interval in seconds (default 10)] (common to Mac / iOS; on iOS a relative name → the container's Documents) ----------
// Every interval, walk all threads of this process (task_threads), take the thread name and user + system CPU time (ns) from THREAD_EXTENDED_INFO, and difference them by thread id:
// each line is "seconds, thread id, thread name, CPU% (100 = one core)"; the last line is "seconds, -, total, CPU%". Used for heat attribution (which thread eats CPU); enable together with DM_HEAT to compare against thermal state.
#include <mach/thread_info.h>
#define THR_MAX 512
static void *thrcpu_thread(void *p) {
    char path[1024]; int iv = 10; { const char *c = strchr((const char *)p, ',');
        /* r111-15: una ruta de 1024+ se truncaba y el
         * fopen("w") truncaba otro archivo (el prefijo);
         * y el intervalo aceptaba basura tras los digitos
         * («10abc» paceaba a 10 en silencio). */
        size_t plen = c ? (size_t)(c - (const char *)p) : strlen(p);
        /* r112-17: spec (strdup en thrcpu_start) no se
         * liberaba nunca, tampoco en esta salida. */
        /* r123-18: DM_THRCPU=,10 dejaba plen 0 y el
         * fallo salia como «cannot open » sin nombrar
         * que falta la ruta. */
        if (!plen) { LOG("[RED] memstat: DM_THRCPU sin ruta (solo intervalo); sin thrcpu"); free((void *)p); return NULL; }
        if (plen >= sizeof path) { LOG("memstat: ruta DM_THRCPU demasiado larga; sin thrcpu"); free((void *)p); return NULL; }
        snprintf(path, sizeof path, "%.*s", (int)plen, (const char *)p);
        if (c) { char *end = NULL; errno = 0; long v = strtol(c + 1, &end, 10);
            /* r122-11: un intervalo valido fuera de 1..3600
             * (0, -5, 999999) se clampaba en silencio, la
             * clase que r121-11/12 cerro en WALK/DUMP y
             * r121-13 solo en el desbordamiento. [RED] y 10. */
            /* r124-13: strtol saltaba blanco y aceptaba
             * «+10»/«010» como intervalo limpio, contra
             * el parser estricto de WALK/DUMP. */
            if (errno == 0 && end != c + 1 && end && !*end
                    && c[1] >= '1' && c[1] <= '9'
                    && v >= 1 && v <= 3600) iv = (int)v;
            else LOG("[RED] memstat: intervalo DM_THRCPU=%s no es un numero en 1..3600; queda 10", ruta_log(c + 1)); }  /* r120-20; r121-13 */
            free((void *)p); }
    FILE *f = abrir_tsv(path);  /* r119-11 */
    /* r118-13: thrcpu moria en silencio si no podia
     * abrir (memstat si lo nombra). */
    if (!f) { LOG("memstat: cannot open %s (thrcpu)", ruta_log(path)); return NULL; }  /* r119-12 */
    fprintf(f, "seconds\tthread ID\tthread name\tCPU%%\n");
    /* r121-14: el fflush de la cabecera se ignoraba
     * (r118-14 cerro el del bucle): disco lleno al
     * arrancar y el TSV no nacia sin decirlo. */
    if (fflush(f) != 0 || ferror(f))
        LOG("[RED] memstat: cannot write thrcpu TSV header (disk full?); samples are being lost");
    static uint64_t ids[THR_MAX], last[THR_MAX]; static uint8_t seen[THR_MAX]; int n = 0; uint64_t t0 = now_ns(), tl = t0;
    for (;;) {
        dormir_segundos(iv); uint64_t t = now_ns();   /* r122-13 */ double dt = (t - tl) / 1e9, tot = 0; tl = t;
        memset(seen, 0, sizeof seen);   /* r109-17: podar muertos abajo */
        thread_act_array_t th; mach_msg_type_number_t nt = 0;
        if (task_threads(mach_task_self(), &th, &nt) != KERN_SUCCESS) continue;
        for (mach_msg_type_number_t i = 0; i < nt; i++) {
            thread_extended_info_data_t ei; mach_msg_type_number_t c1 = THREAD_EXTENDED_INFO_COUNT;
            thread_identifier_info_data_t ii; mach_msg_type_number_t c2 = THREAD_IDENTIFIER_INFO_COUNT;
            if (thread_info(th[i], THREAD_EXTENDED_INFO, (thread_info_t)&ei, &c1) == KERN_SUCCESS && thread_info(th[i], THREAD_IDENTIFIER_INFO, (thread_info_t)&ii, &c2) == KERN_SUCCESS) {
                uint64_t cpu = ei.pth_user_time + ei.pth_system_time; int k = 0; while (k < n && ids[k] != ii.thread_id) k++;
                if (k == n && n < THR_MAX) { ids[n] = ii.thread_id; last[n] = cpu; seen[n] = 1; n++; }   // New thread: only record the baseline this round
                else if (k < n) { seen[k] = 1;
                    /* r110-16: un thread_id reusado por un
                     * hilo nuevo dentro del intervalo trae
                     * cpu < last y la resta uint64 daba un
                     * porcentaje astronomico en el TSV. */
                    /* r111-16: sleep interrumpido por senal
                     * con dt ~0 daba pct inf/nan en el TSV. */
                    double pct = cpu >= last[k] && dt > 0.001 ? (cpu - last[k]) / 1e9 / dt * 100 : 0;
                    last[k] = cpu; tot += pct;
                    if (pct >= 0.5) { char gn[96]; int thr_name_of(pthread_t, char *, size_t); pthread_t pt = pthread_from_mach_thread_np(th[i]);
                        const char *nm = pt && thr_name_of(pt, gn, sizeof gn) ? gn : ei.pth_name[0] ? ei.pth_name : "-";   // Guest thread: handle + guest name; host thread: pthread name
                        /* r112-17: un nombre con tab/salto
                         * (guest) partia la fila del TSV en
                         * columnas/filas falsas.
                         * r113-12: pth_name[64] sin NUL (nombre
                         * de 64 justos) hacia leer hasta el
                         * indice 94, fuera del struct. */
                        size_t nlen = nm == ei.pth_name
                            ? strnlen(nm, sizeof ei.pth_name)
                            : strlen(nm);
                        char clean[96]; size_t ci = 0;
                        /* r117-13: solo tab/salto se
                         * limpiaban; un ESC/ANSI u otro
                         * control en el nombre guest
                         * viajaba crudo al TSV y al log
                         * que lo ensene. Todo control a
                         * espacio, como sin_controles. */
                        for (; ci < nlen && ci + 1 < sizeof clean; ci++)
                            clean[ci] = (unsigned char)nm[ci] < 0x20 || (unsigned char)nm[ci] == 0x7f ? ' ' : nm[ci];
                        /* r118-12: cortar a 95 partia un
                         * caracter UTF-8 del nombre guest
                         * y el TSV quedaba no UTF-8
                         * (gemelo de r110-18 en cp_text). */
                        { size_t k = ci;
                          while (k > 0 && ci - k < 3
                                 && ((unsigned char)clean[k - 1] & 0xC0) == 0x80) k--;
                          if (k > 0 && ((unsigned char)clean[k - 1] & 0xC0) == 0xC0) {
                              unsigned char lead = (unsigned char)clean[k - 1];
                              size_t want = lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : 2;
                              if (ci - (k - 1) < want) ci = k - 1;
                          } }
                        /* r120-14: el nombre guest no
                         * UTF-8 viajaba tal cual al TSV
                         * (r118-12 solo evito partirlo). */
                        for (size_t k2 = 0; k2 < ci;) {
                            unsigned char c2 =
                                (unsigned char)clean[k2];
                            if (c2 < 0x80) { k2++; continue; }
                            size_t want2 = c2 >= 0xF0 ? 4
                                : c2 >= 0xE0 ? 3
                                : c2 >= 0xC2 ? 2 : 0;
                            int ok2 = want2 && k2 + want2 <= ci;
                            for (size_t j2 = 1; ok2 && j2 < want2; j2++)
                                ok2 = ((unsigned char)
                                       clean[k2 + j2] & 0xC0)
                                    == 0x80;
                            if (ok2 && want2 == 3) {
                                unsigned v2 = ((c2 & 0x0F) << 12)
                                    | (((unsigned char)
                                        clean[k2 + 1] & 0x3F) << 6)
                                    | ((unsigned char)
                                       clean[k2 + 2] & 0x3F);
                                ok2 = v2 >= 0x800
                                    && !(v2 >= 0xD800
                                         && v2 <= 0xDFFF);
                            }
                            if (ok2 && want2 == 4) {
                                unsigned v2 = ((c2 & 0x07) << 18)
                                    | (((unsigned char)
                                        clean[k2 + 1] & 0x3F) << 12)
                                    | (((unsigned char)
                                        clean[k2 + 2] & 0x3F) << 6)
                                    | ((unsigned char)
                                       clean[k2 + 3] & 0x3F);
                                ok2 = v2 >= 0x10000
                                    && v2 <= 0x10FFFF;
                            }
                            if (!ok2) { clean[k2] = '?'; k2++; }
                            else k2 += want2;
                        }
                        clean[ci] = 0;
                        fprintf(f, "%.0f\t%llu\t%s\t%.1f\n", (t - t0) / 1e9, ii.thread_id, clean, pct); } }
            }
            mach_port_deallocate(mach_task_self(), th[i]);
        }
        vm_deallocate(mach_task_self(), (vm_address_t)th, nt * sizeof *th);
        /* r109-17: sin poda, 512 hilos acumulados (muertos
         * incluidos) llenaban la tabla y los nuevos dejaban
         * de medirse el resto de la sesion. */
        { int w = 0; for (int r = 0; r < n; r++) if (seen[r]) { ids[w] = ids[r]; last[w] = last[r]; w++; } n = w; }
        fprintf(f, "%.0f\t-\ttotal\t%.1f\n", (t - t0) / 1e9, tot);
        if (fflush(f) != 0 || ferror(f)) {   /* r118-14 */
            static int said;
            if (!said++) LOG("[RED] memstat: cannot write thrcpu TSV (disk full?); samples are being lost");
        }
    }
    return NULL;
}
static void thrcpu_start(void) {
    const char *p = getenv("DM_THRCPU");
    if (!p || !*p) return;
    char *spec = strdup(p);
    if (!spec) { LOG("[RED] memstat: sin memoria para arrancar DM_THRCPU; sin thrcpu"); return; }   /* r122-12 */
#if TARGET_OS_IPHONE
    if (*p != '/') { const char *home = getenv("HOME"); if (!home || !*home) { LOG("memstat: HOME vacio; sin thrcpu"); free(spec); return; } /* r118-13 */
        size_t n = strlen(home) + strlen(p) + 16; char *full = malloc(n);
        if (!full) { LOG("[RED] memstat: sin memoria para arrancar DM_THRCPU; sin thrcpu"); free(spec); return; }   /* r122-12 */
        snprintf(full, n, "%s/Documents/%s", home, p); free(spec); spec = full; }
#endif
    pthread_t th;
    if (pthread_create(&th, NULL, thrcpu_thread, spec) != 0) { LOG("[RED] memstat: no se pudo crear el hilo DM_THRCPU; sin thrcpu"); free(spec); return; }   /* r122-12 */
    pthread_detach(th);
}
// DM_MEMSTAT and DM_THRCPU, started once by the host's loading (main.c host_preload), not by a constructor: on iOS a constructor runs before the app's main() sets what Documents/env.txt
// holds, so either switch set there did nothing (GitHub issue #1184)
void dm_diag_samplers_start(void) {
    static atomic_int once;
    if (atomic_exchange(&once, 1)) return;
    memstat_start(); thrcpu_start();
}

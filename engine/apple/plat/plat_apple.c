/*
 * Implementación Apple (iOS arm64) de la interfaz plat.h de Peanuts 0.2.3.
 * Código nuevo de este port (GPL-3.0, como el conjunto), escrito contra los
 * comentarios de plat.h, que ya describían el lado Apple borrado el
 * 2026-12-09: mach_absolute_time, vm_read_overwrite/vm_write, vm_remap,
 * claves pthread sobre tpidrro_el0, dispatch_semaphore, clonefile,
 * RENAME_SWAP, CommonCrypto, mergesort.
 *
 * Huecos declarados (no fingidos):
 * - JIT/W^X: aquí no se pide ningún permiso; el código reescrito se mapea
 *   como en DmIOS y depende del JIT de LiveContainer/SideInstaller. Si el
 *   mapeo ejecutable se deniega, plat_mem_alias/reserve devuelven NULL y el
 *   llamante usa su fallback, como en Android.
 * - Audio/entrada/ventana no van en plat.h: front_ios.m (nxnative) +
 *   front_peanuts.m de este port.
 */
#define _GNU_SOURCE 1
#include "../../peanuts/host/plat/plat.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <mach-o/getsect.h>
#include <mach-o/ldsyms.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <malloc/malloc.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/clonefile.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/xattr.h>
#include <time.h>
#include <unistd.h>
#include <CommonCrypto/CommonDigest.h>
#include <dispatch/dispatch.h>
#include <libkern/OSCacheControl.h>
#if __has_include(<pthread/qos.h>)
#include <pthread/qos.h>   /* pthread_override_qos_class_start/end_np */
#endif

/* ---- Tablas Mach-O ---- */
/* La imagen que lleva las tablas es la propia (__dso_handle, como el
 * DM_HOST_IMAGE de nxnative), no _mh_execute_header: en LiveContainer
 * el ejecutable anfitrión no contiene nuestras secciones __DATA,sw*.
 * ldsyms.h se incluye igualmente: declara _mh_execute_header y deja
 * la dependencia explícita que pedía el compilador en CI #34. */
extern const struct mach_header_64 __dso_handle;
const void *plat_table(const char *name, unsigned long *size) {
    if (!name) { if (size) *size = 0; return NULL; }
    unsigned long n = 0;
    uint8_t *p = getsectiondata(&__dso_handle, "__DATA", name, &n);
    if (size) *size = n;
    return p;
}

/* ---- Tiempo ---- */
uint64_t plat_abs_time(void) { return mach_absolute_time(); }
void plat_timebase(plat_timebase_t *tb) {
    if (!tb) return;
    /* r115-19: retorno sin mirar e info sin inicializar:
     * si mach_timebase_info fallaba se copiaban numer/
     * denom de pila (incluido un posible denom = 0) y
     * todo calculo de tiempo/JIT salia con basura. */
    mach_timebase_info_data_t info = {1, 1};
    /* r123-17: numer = 0 pasaba (solo se miraba denom)
     * y todo tiempo/JIT salia congelado a cero. */
    if (mach_timebase_info(&info) == KERN_SUCCESS
            && info.numer != 0 && info.denom != 0) {
        tb->numer = info.numer; tb->denom = info.denom;
    } else {
        tb->numer = 1; tb->denom = 1;
    }
}
void plat_wait_until(uint64_t abs) { mach_wait_until(abs); }
uint64_t plat_clock_ns(clockid_t c) {
    struct timespec ts;
    if (clock_gettime(c, &ts) != 0 || ts.tv_sec < 0) return 0;
    /* r113-16: sec enorme (reloj de pared muy futuro)
     * envolvia el producto y el tiempo retrocedia;
     * saturar, y tv_nsec fuera de rango se acota. */
    uint64_t sec = (uint64_t)ts.tv_sec;
    uint64_t nsec = ts.tv_nsec < 0 ? 0
        : ts.tv_nsec > 999999999 ? 999999999
        : (uint64_t)ts.tv_nsec;
    if (sec > (UINT64_MAX - nsec) / 1000000000ull)
        return UINT64_MAX;
    return sec * 1000000000ull + nsec;
}
int64_t plat_process_age_ns(void) {
    struct timeval tv;
    if (gettimeofday(&tv, NULL) != 0) return -1;
    /* Sin fecha de creación fiable sin sysctl de proceso propio: se usa el
     * arranque de este módulo como cota inferior declarada. */
    static _Atomic int64_t inicio;
    /* r113-16: tv_sec muy futuro desbordaba int64 (UB)
     * en el producto; acotar a un ahora saturado. */
    int64_t sec = tv.tv_sec > INT64_MAX / 1000000000ll
        ? INT64_MAX / 1000000000ll
        : tv.tv_sec < 0 ? 0 : (int64_t)tv.tv_sec;
    int64_t ahora = sec * 1000000000ll
        + (tv.tv_usec < 0 ? 0
           : tv.tv_usec > 999999 ? 999999000ll
           : tv.tv_usec * 1000ll);
    int64_t ini = atomic_load(&inicio);
    if (!ini) {
        /* CAS: dos hilos a la vez ponían cada uno su inicio y el
         * segundo pisaba el primero (edad que retrocede). */
        if (atomic_compare_exchange_strong(&inicio, &ini, ahora)) return 0;
    }
    /* Reloj de pared: un ajuste hacia atrás daba edad negativa. */
    return ahora > ini ? ahora - ini : 0;
}

/* ---- Memoria ---- */
int plat_mem_read(uint64_t addr, void *out, size_t len) {
    /* r112-18: out NULL con len>0, o addr+len envolviendo
     * el espacio de direcciones, no son una lectura. */
    /* r122-19: len 0 llegaba a vm_read_overwrite y podia
     * decir fallo (addr 0/out NULL) donde plat_mem_write
     * con len 0 dice exito: leer nada es exito. */
    if (!len) return 0;
    if (!out) return -1;
    if (len > UINT64_MAX - addr) return -1;
    vm_size_t got = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)addr,
                                         (vm_size_t)len, (vm_address_t)out, &got);
    return (kr == KERN_SUCCESS && got == len) ? 0 : -1;
}
int plat_mem_write(uint64_t addr, const void *src, size_t len) {
    /* r112-18: sin guarda, addr cerca de 2^64 envolvia
     * al sumar el trozo y el resto se escribia abajo. */
    if (len && !src) return -1;
    if (len > UINT64_MAX - addr) return -1;
    /* mach_msg_type_number_t es de 32 bits: un len > 4 GiB se truncaba
     * y escribía solo el resto módulo 2^32 diciendo éxito. Por trozos. */
    const uint8_t *p = src;
    while (len) {
        mach_msg_type_number_t trozo =
            len > 0x40000000u ? 0x40000000u : (mach_msg_type_number_t)len;
        kern_return_t kr = vm_write(mach_task_self(), (vm_address_t)addr,
                                    (vm_offset_t)p, trozo);
        if (kr != KERN_SUCCESS) return -1;
        addr += trozo; p += trozo; len -= trozo;
    }
    return 0;
}
int plat_mem_region(uint64_t addr, uint64_t *start, uint64_t *size, int *prot) {
    vm_address_t a = (vm_address_t)addr; vm_size_t n = 0;
    vm_region_basic_info_data_64_t info; mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t obj = MACH_PORT_NULL;
    kern_return_t kr = vm_region_64(mach_task_self(), &a, &n, VM_REGION_BASIC_INFO_64,
                                    (vm_region_info_t)&info, &cnt, &obj);
    if (obj != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), obj);
    if (kr != KERN_SUCCESS || addr < a || addr - a >= n) return -1;   /* a+n envolvía */
    if (start) *start = a;
    if (size) *size = n;
    if (prot) *prot = ((info.protection & VM_PROT_READ) ? PROT_READ : 0) |
                      ((info.protection & VM_PROT_WRITE) ? PROT_WRITE : 0) |
                      ((info.protection & VM_PROT_EXECUTE) ? PROT_EXEC : 0);
    return 0;
}
void *plat_mem_alias(void *addr, size_t len) {
    /* r121-20: len 0 o addr NULL llegaban a vm_remap y
     * el alias vacio podia decir exito sin mapear nada
     * (el llamante del JIT lo usaria como codigo). */
    if (!addr || !len) return NULL;
    vm_address_t dst = 0;
    vm_prot_t cur = 0, max = 0;
    kern_return_t kr = vm_remap(mach_task_self(), &dst, (vm_size_t)len, 0,
                                     VM_FLAGS_ANYWHERE, mach_task_self(),
                                     (vm_address_t)addr, FALSE, &cur, &max,
                                     VM_INHERIT_NONE);
    if (kr != KERN_SUCCESS) return NULL;
    if (vm_protect(mach_task_self(), dst, (vm_size_t)len, FALSE,
                        VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS) {
        vm_deallocate(mach_task_self(), dst, (vm_size_t)len);
        return NULL;
    }
    return (void *)dst;
}
int plat_mem_alias_at(void *at, void *addr, size_t len) {
    if (!at || !addr || !len) return -1;   /* r121-20 */
    vm_address_t dst = (vm_address_t)at;
    vm_prot_t cur = 0, max = 0;
    kern_return_t kr = vm_remap(mach_task_self(), &dst, (vm_size_t)len, 0,
                                     VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE, mach_task_self(),
                                     (vm_address_t)addr, FALSE, &cur, &max,
                                     VM_INHERIT_NONE);
    if (kr != KERN_SUCCESS) return -1;
    if (vm_protect(mach_task_self(), dst, (vm_size_t)len, FALSE,
                   VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS) {
        /* El remap con OVERWRITE ya destruyó el mapeo anterior: dejar
         * el alias puesto tras decir «falló» hacía que el llamante
         * (que suelta el rango al fallar, hle_svc process_view)
         * creyera el destino libre mientras seguía aliasando el
         * módulo. Se desmapea: hueco que faulta, no alias silencioso. */
        vm_deallocate(mach_task_self(), dst, (vm_size_t)len);
        return -1;
    }
    return 0;
}
void *plat_mem_reserve_shared(size_t size) {
    if (!size) return NULL;   /* r122-17: reserva vacia como exito (gemelo r121-20) */
    void *p = mmap(NULL, size, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
    return p == MAP_FAILED ? NULL : p;
}
void plat_icache_invalidate(void *p, size_t len) {
    if (!p || !len) return;   /* r121-20 */
    sys_icache_invalidate(p, len);
}
size_t plat_page_size(void) {
    /* r122-17: getpagesize() <= 0 se casteaba a un size_t
     * enorme y todo redondeo a pagina del JIT salia roto. */
    int ps = getpagesize();
    /* r258 (10-3): una pagina no potencia de dos pasaba y
     * toda mascara pg-1 del JIT/memoria salia torcida, como
     * ya guardaba nvn_dirty (r129). */
    return ps > 0 && !(ps & (ps - 1)) ? (size_t)ps : 16384;
}
void *plat_mem_reserve(size_t size) {
    if (!size) return NULL;   /* r122-17 */
    vm_address_t a = 0;
    if (vm_allocate(mach_task_self(), &a, (vm_size_t)size,
                         VM_FLAGS_ANYWHERE) != KERN_SUCCESS) return NULL;
    /* Sin comprobar, un vm_protect denegado devolvía memoria RW donde
     * el llamante espera una reserva inaccesible (guardia): mejor NULL. */
    if (vm_protect(mach_task_self(), a, (vm_size_t)size, FALSE,
                   VM_PROT_NONE) != KERN_SUCCESS) {
        vm_deallocate(mach_task_self(), a, (vm_size_t)size);
        return NULL;
    }
    return (void *)a;
}
int64_t plat_footprint_bytes(void) {
    task_vm_info_data_t info; mach_msg_type_number_t cnt = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &cnt) != KERN_SUCCESS)
        return -1;
    /* r121-20: huella >INT64_MAX se casteaba a negativo
     * y el llamante la leia como error/sin memoria. */
    return info.phys_footprint > (uint64_t)INT64_MAX
        ? INT64_MAX : (int64_t)info.phys_footprint;
}
void plat_mem_name_guest(void *p, size_t n) { (void)p; (void)n; }
/* Tras cargar módulos / aviso de memoria baja: devolver al
 * sistema las páginas libres del asignador para que el pico
 * transitorio no quede en la huella física (loader.c lo llama
 * débil: en Android no existe y no hace falta). */
void plat_pressure_relief(void) { malloc_zone_pressure_relief(NULL, 0); }
int plat_maps_count(int *max) { if (max) *max = -1; return -1; }

struct plat_zone { malloc_zone_t *z; };
plat_zone_t *plat_zone_create(const char *name) {
    plat_zone_t *z = calloc(1, sizeof *z);
    if (z) { z->z = malloc_create_zone(0, 0); if (z->z && name) malloc_set_zone_name(z->z, name); }
    /* r107-15: sin zona propia todo cae a la zona por
     * defecto (plat_zone_* lo tolera) pero en silencio el
     * llamante creia tener aislamiento para el heap guest. */
    if (!z || !z->z) {
        /* r121-18: el nombre viajaba crudo y sin tope al
         * log (salto/ESC inyectaba lineas/ANSI). Copia
         * saneada acotada, como nombre_log. */
        char limpio[65]; size_t li = 0;
        const char *nn = name ? name : "?";
        for (; nn[li] && li + 1 < sizeof limpio; li++)
            limpio[li] = (unsigned char)nn[li] < 0x20
                || (unsigned char)nn[li] == 0x7f
                ? ' ' : nn[li];
        /* r122-20: r121-18 limpio controles pero el UTF-8
         * invalido/overlong/surrogate del nombre viajaba
         * tal cual y el log quedaba no UTF-8 (gemelo
         * r121-17 en input_map); byte malo a '?'. */
        for (size_t k = 0; k < li;) {
            unsigned char c = (unsigned char)limpio[k];
            if (c < 0x80) { k++; continue; }
            size_t want = c >= 0xF0 ? 4 : c >= 0xE0 ? 3
                        : c >= 0xC2 ? 2 : 0;
            int ok = want && k + want <= li;
            for (size_t j = 1; ok && j < want; j++)
                ok = ((unsigned char)limpio[k + j] & 0xC0) == 0x80;
            if (ok && want == 3) {
                unsigned v = ((c & 0x0F) << 12)
                    | (((unsigned char)limpio[k + 1] & 0x3F) << 6)
                    | ((unsigned char)limpio[k + 2] & 0x3F);
                ok = v >= 0x800 && !(v >= 0xD800 && v <= 0xDFFF);
            }
            if (ok && want == 4) {
                unsigned v = ((c & 0x07) << 18)
                    | (((unsigned char)limpio[k + 1] & 0x3F) << 12)
                    | (((unsigned char)limpio[k + 2] & 0x3F) << 6)
                    | ((unsigned char)limpio[k + 3] & 0x3F);
                ok = v >= 0x10000 && v <= 0x10FFFF;
            }
            if (!ok) { limpio[k] = '?'; k++; }
            else k += want;
        }
        limpio[li] = 0;
        fprintf(stderr, "[RED] plat: malloc_create_zone(%s) "
                "fallo; el heap guest cae a la zona por "
                "defecto sin aislamiento\n", limpio);
    }
    return z;
}
void *plat_zone_malloc(plat_zone_t *z, size_t n) { return z && z->z ? malloc_zone_malloc(z->z, n) : malloc(n); }
void *plat_zone_memalign(plat_zone_t *z, size_t align, size_t n) {
    /* r114-18: la normalizacion solo corria en la caida a
     * aligned_alloc; con zona, un align que no es potencia
     * de dos (o menor que sizeof(void*)) llegaba crudo a
     * malloc_zone_memalign, cuyo contrato es el de
     * posix_memalign. Mismo align efectivo con y sin zona. */
    if (align < sizeof(void *)) align = sizeof(void *);
    /* aligned_alloc exige potencia de dos: un align que no lo es
     * dejaba la máscara de redondeo mal y UB.
     * Se sube a la siguiente potencia de dos, con tope. */
    size_t a2 = sizeof(void *);
    while (a2 < align) { if (a2 > SIZE_MAX / 2) return NULL; a2 <<= 1; }
    align = a2;
    if (z && z->z) return malloc_zone_memalign(z->z, align, n);
    /* aligned_alloc exige n múltiplo de align (UB si no, y la zona no
     * lo exige): redondear el tamaño en la caída a malloc. */
    if (n > SIZE_MAX - (align - 1)) return NULL;
    size_t redondo = (n + align - 1) & ~(align - 1);
    return aligned_alloc(align, redondo ? redondo : align);
}
/* r108-17: despachar a la zona que asigno el puntero; uno
 * nacido en la caida a la zona por defecto (r107-15) o en
 * malloc normal y liberado por la zona guest violaba el
 * contrato de libmalloc. Sin zona conocida, la de siempre. */
void *plat_zone_realloc(plat_zone_t *z, void *p, size_t n) {
    malloc_zone_t *real = p ? malloc_zone_from_ptr(p) : NULL;
    if (real) return malloc_zone_realloc(real, p, n);
    return z && z->z ? malloc_zone_realloc(z->z, p, n) : realloc(p, n);
}
void plat_zone_free(plat_zone_t *z, void *p) {
    malloc_zone_t *real = p ? malloc_zone_from_ptr(p) : NULL;
    if (real) malloc_zone_free(real, p);
    else if (z && z->z) malloc_zone_free(z->z, p);
    else free(p);
}
/* r260 (04-1): plat_pressure_relief alivia la zona por defecto
 * (la nula); el heap de Unreal vive en su zona propia y el Trim de
 * r256 no la tocaba. Alivio de la zona dada (sin zona propia,
 * la por defecto, que es donde cayo el heap). */
void plat_zone_pressure_relief(plat_zone_t *z) { malloc_zone_pressure_relief(z ? z->z : NULL, 0); }
size_t plat_malloc_size(const void *p) { return malloc_size(p); }
size_t plat_malloc_good_size(size_t n) { return malloc_good_size(n); }

/* Tabla por puntero: hash abierto propio (sin CFDictionary para no arrastrar
 * CoreFoundation al núcleo C). */
struct plat_ptrmap { const void **k; void **v; size_t cap, n; pthread_mutex_t mu; };
plat_ptrmap_t *plat_ptrmap_create(void) {
    plat_ptrmap_t *m = calloc(1, sizeof *m);
    if (m) { m->cap = 64; m->k = calloc(m->cap, sizeof *m->k); m->v = calloc(m->cap, sizeof *m->v);
             pthread_mutex_init(&m->mu, NULL); if (!m->k || !m->v) { free(m->k); free(m->v); free(m); return NULL; } }
    return m;
}
/* Finalizador splitmix64: con (p >> 4) las claves que no son punteros
 * —los seriales de programa NVN, clave serial+2 (nvn_progkeys.h), densos
 * y crecientes— caían 16 por cubeta y el sondeo lineal las dejaba en un
 * bloque contiguo: buscar costaba ~n/2 sondas de media bajo el mutex, y
 * pk_copy/ps_bind lo hacen por BindProgram y por tabla (medido: 938
 * sondas medias con 2.000 programas, 1,5 con la mezcla). */
static size_t ptr_hash(const void *p, size_t cap) {
    uint64_t x = (uint64_t)(uintptr_t)p;
    x ^= x >> 30; x *= 0xbf58476d1ce4e5b9ull;
    x ^= x >> 27; x *= 0x94d049bb133111ebull;
    x ^= x >> 31;
    return (size_t)x & (cap - 1);
}
void *plat_ptrmap_get(plat_ptrmap_t *m, const void *k) {
    if (!m || !k || !m->k || !m->v || !m->cap || (m->cap & (m->cap - 1))) return NULL;   // r35: cap 0/non-power-of-two masked wrong / divided the hash
    pthread_mutex_lock(&m->mu);
    size_t i = ptr_hash(k, m->cap); void *r = NULL;
    /* Tope de vueltas como en set: con la tabla llena (crecimiento
     * fallido por OOM) buscar una clave ausente giraba para siempre
     * con el mutex tomado. */
    for (size_t vueltas = 0; m->k[i] && vueltas < m->cap; vueltas++) {
        if (m->k[i] == k) { r = m->v[i]; break; }
        i = (i + 1) & (m->cap - 1);
    }
    pthread_mutex_unlock(&m->mu); return r;
}
void plat_ptrmap_set(plat_ptrmap_t *m, const void *k, void *v) {
    if (!m || !k || !m->k || !m->v || !m->cap || (m->cap & (m->cap - 1))) return;   // r35
    pthread_mutex_lock(&m->mu);
    if ((m->n + 1) * 2 >= m->cap) { /* crecer */
        size_t ncap = m->cap > SIZE_MAX / 2 ? 0 : m->cap * 2; const void **nk = ncap ? calloc(ncap, sizeof *nk) : NULL; void **nv = ncap ? calloc(ncap, sizeof *nv) : NULL;   // r35: cap doubling wrap
        if (nk && nv) { for (size_t j = 0; j < m->cap; j++) if (m->k[j]) { size_t i = ptr_hash(m->k[j], ncap);
            while (nk[i]) i = (i + 1) & (ncap - 1); nk[i] = m->k[j]; nv[i] = m->v[j]; }
            free(m->k); free(m->v); m->k = nk; m->v = nv; m->cap = ncap; } else { free(nk); free(nv); }
    }
    size_t i = ptr_hash(k, m->cap);
    size_t vueltas = 0;
    while (m->k[i] && m->k[i] != k && vueltas < m->cap) {
        i = (i + 1) & (m->cap - 1);
        vueltas++;
    }
    /* Tabla llena (el crecimiento falló por OOM y se siguió insertando):
     * sin este tope el sondeo giraba para siempre con el mutex tomado. */
    if (m->k[i] && m->k[i] != k) { pthread_mutex_unlock(&m->mu); return; }
    if (!m->k[i]) m->n++;
    m->k[i] = k; m->v[i] = v;
    pthread_mutex_unlock(&m->mu);
}
void plat_ptrmap_remove(plat_ptrmap_t *m, const void *k) {
    if (!m || !k || !m->k || !m->v || !m->cap || (m->cap & (m->cap - 1))) return;   // r74: gemelo de la guarda r35 de get/set
    pthread_mutex_lock(&m->mu);
    size_t i = ptr_hash(k, m->cap);
    size_t vueltas = 0;
    while (m->k[i] && m->k[i] != k && vueltas < m->cap) {
        i = (i + 1) & (m->cap - 1);
        vueltas++;
    }
    if (m->k[i] == k) { /* rehash del clúster */
        m->k[i] = NULL; m->v[i] = NULL; m->n--;
        size_t j = (i + 1) & (m->cap - 1);
        /* Sin tope, una tabla llena (crecimiento fallido) giraba con el mutex tomado. */
        for (size_t vueltas2 = 0; m->k[j] && vueltas2 <= 2 * m->cap; vueltas2++) { const void *kk = m->k[j]; void *vv = m->v[j]; m->k[j] = NULL; m->v[j] = NULL; m->n--;
            size_t t = ptr_hash(kk, m->cap); size_t sondas = 0; while (m->k[t] && sondas < m->cap) { t = (t + 1) & (m->cap - 1); sondas++; }
            if (m->k[t]) { m->n++; break; }   /* sin hueco: la entrada se pierde, no se cuelga */
            m->k[t] = kk; m->v[t] = vv; m->n++; j = (j + 1) & (m->cap - 1); }
    }
    pthread_mutex_unlock(&m->mu);
}

/* ---- Slots de hilo guest ----
 * Cada slot es una clave pthread propia y la entrada de la key page es
 * clave*8: el código reescrito (--target apple) lee/escribe directamente
 * tpidrro_el0 + entrada, como en nxnative (loader.c create_keys,
 * tsd_check). Antes había un bloque heap tras una sola clave y entradas
 * 0/8/16/24: el guest pisaba TSD[0..3] (slots internos de pthread) y el
 * host leía el bloque; nunca se veían. Sin destructor: los valores son
 * del guest/host (TLS y TLR los libera thread.c por su propia clave). */
static pthread_key_t g_slot_keys[PLAT_SLOT_N];
static pthread_once_t g_slot_once = PTHREAD_ONCE_INIT;
static _Atomic int g_slot_listos;
static void slot_keys_make(void) {
    for (unsigned i = 0; i < PLAT_SLOT_N; i++)
        if (pthread_key_create(&g_slot_keys[i], NULL)) abort();
    atomic_store_explicit(&g_slot_listos, 1, memory_order_release);
}
void plat_slots_init(void) { pthread_once(&g_slot_once, slot_keys_make); }
uint64_t plat_slot_key_entry(unsigned slot) {
    plat_slots_init();
    return slot < PLAT_SLOT_N ? (uint64_t)g_slot_keys[slot] * sizeof(void *) : 0;
}
void *plat_slot_value(unsigned slot) {
    if (slot >= PLAT_SLOT_N) return NULL;
    /* Sin pthread_once aquí: se anuncia segura en manejador de señal y
     * pthread_once no lo es. Si nadie inicializó aún, no hay valor. */
    if (!atomic_load_explicit(&g_slot_listos, memory_order_acquire)) return NULL;
    /* Lectura directa del array TSD, la misma que hace el código
     * reescrito: sin asignar y segura en manejador de señal. El bit bajo
     * de tpidrro_el0 es de la biblioteca (tsd_check de nxnative). */
    uint64_t base;
    __asm__ volatile("mrs %0, tpidrro_el0" : "=r"(base));
    if (!(base & ~7ull)) return NULL;   /* hilo sin TSD: no desreferenciar 0 */
    return ((void **)(uintptr_t)(base & ~7ull))[g_slot_keys[slot]];
}
int plat_slot_store(unsigned slot, void *v) {
    if (slot >= PLAT_SLOT_N) return -1;
    plat_slots_init();
    return pthread_setspecific(g_slot_keys[slot], v);
}
void plat_slot_check(uint64_t k18_entry) {
    /* Como tsd_check de nxnative: escribir por la clave y leer por la
     * entrada de la key page, que es lo que hará el código reescrito.
     * La comprobación anterior solo comparaba el número consigo mismo. */
    plat_slots_init();
    if (!k18_entry || k18_entry != plat_slot_key_entry(PLAT_SLOT_K18)) abort();
    /* Guardar y restaurar el valor previo: poner NULL al salir borraba
     * el x18 que el hilo ya tuviera si el chequeo corría tras fijarlo. */
    void *previo = pthread_getspecific(g_slot_keys[PLAT_SLOT_K18]);
    pthread_setspecific(g_slot_keys[PLAT_SLOT_K18], (void *)0x1234);
    uint64_t base;
    __asm__ volatile("mrs %0, tpidrro_el0" : "=r"(base));
    if (!(base & ~7ull)) abort();   /* hilo sin TSD: no desreferenciar 0 */
    if (((uint64_t *)(uintptr_t)(base & ~7ull))[k18_entry / 8] != 0x1234) abort();
    pthread_setspecific(g_slot_keys[PLAT_SLOT_K18], previo);
}

/* ---- Hilos ---- */
plat_thread_t plat_thread_of(pthread_t t) { return (plat_thread_t)pthread_mach_thread_np(t); }
plat_thread_t plat_thread_self(void) { return (plat_thread_t)mach_thread_self(); }
void plat_thread_self_release(plat_thread_t t) { mach_port_deallocate(mach_task_self(), (mach_port_t)t); }
void plat_thread_set_name(const char *name) { if (name) pthread_setname_np(name); }
int plat_thread_suspend(plat_thread_t t) { return thread_suspend((thread_act_t)t) == KERN_SUCCESS ? 0 : -1; }
int plat_thread_get_regs(plat_thread_t t, plat_regs_t *r) {
    if (!r) return -1;
    arm_thread_state64_t st; mach_msg_type_number_t cnt = ARM_THREAD_STATE64_COUNT;
    if (thread_get_state((thread_act_t)t, ARM_THREAD_STATE64, (thread_state_t)&st, &cnt) != KERN_SUCCESS) return -1;
    memcpy(r->x, st.__x, sizeof r->x);
    r->fp = st.__fp; r->lr = st.__lr; r->sp = st.__sp; r->pc = st.__pc; r->cpsr = st.__cpsr;
    return 0;
}
void plat_thread_resume(plat_thread_t t) { thread_resume((thread_act_t)t); }
void plat_thread_stack(uint64_t *top, uint64_t *size) {
    pthread_t me = pthread_self();
    if (top) *top = (uint64_t)pthread_get_stackaddr_np(me);
    if (size) *size = pthread_get_stacksize_np(me);
}
int plat_thread_run_state(plat_thread_t t) {
    thread_basic_info_data_t info; mach_msg_type_number_t cnt = THREAD_BASIC_INFO_COUNT;
    if (thread_info((thread_act_t)t, THREAD_BASIC_INFO, (thread_info_t)&info, &cnt) != KERN_SUCCESS) return -1;
    return info.run_state;
}
int64_t plat_thread_cpu_us(plat_thread_t t) {
    thread_basic_info_data_t info; mach_msg_type_number_t cnt = THREAD_BASIC_INFO_COUNT;
    if (thread_info((thread_act_t)t, THREAD_BASIC_INFO, (thread_info_t)&info, &cnt) != KERN_SUCCESS) return -1;
    return (int64_t)info.user_time.seconds * 1000000 + info.user_time.microseconds +
           (int64_t)info.system_time.seconds * 1000000 + info.system_time.microseconds;
}
int plat_threads(plat_thread_t **list, unsigned *n) {
    if (!list || !n) return -1;
    thread_act_array_t arr = NULL; mach_msg_type_number_t cnt = 0;
    if (task_threads(mach_task_self(), &arr, &cnt) != KERN_SUCCESS) return -1;
    *list = (plat_thread_t *)arr; *n = cnt; return 0;
}
void plat_threads_release(plat_thread_t *list, unsigned n) {
    if (!list) return;
    for (unsigned i = 0; i < n; i++) mach_port_deallocate(mach_task_self(), (mach_port_t)list[i]);
    vm_deallocate(mach_task_self(), (vm_address_t)list, n * sizeof *list);
}
int plat_qos_set_self(plat_qos_t q) {
    return pthread_set_qos_class_self_np((qos_class_t)q, 0) == 0 ? 0 : -1;
}
plat_qos_t plat_qos_of(pthread_t t) {
    qos_class_t q; int rel;
    if (pthread_get_qos_class_np(t, &q, &rel) != 0) return PLAT_QOS_UNSPECIFIED;
    return (plat_qos_t)q;
}
/* Prestar una clase QoS a otro hilo: pthread_override_qos_class_*_np.
 * El handle opaco viaja como void*; NULL si no hay clase que prestar
 * o el sistema lo deniega (el llamante ya lo contempla). */
void *plat_qos_override_start(pthread_t t, plat_qos_t q) {
    if (q == PLAT_QOS_UNSPECIFIED) return NULL;
    return (void *)pthread_override_qos_class_start_np(t, (qos_class_t)q, 0);
}
void plat_qos_override_end(void *ov) {
    if (ov) pthread_override_qos_class_end_np((pthread_override_t)ov);
}

struct plat_sem { dispatch_semaphore_t s; };
plat_sem_t *plat_sem_create(long value) {
    /* r123-20: dispatch_semaphore_create con negativo
     * o por encima de INT_MAX es comportamiento no
     * definido (su contador interno es de 32 bits);
     * solo se rechazaba el negativo. */
    if (value < 0 || value > INT_MAX) return NULL;
    plat_sem_t *s = calloc(1, sizeof *s);
    if (s) {
        s->s = dispatch_semaphore_create(value);
        if (!s->s) { free(s); return NULL; }
    }
    return s;
}
void plat_sem_signal(plat_sem_t *s) { if (s) dispatch_semaphore_signal(s->s); }
int plat_sem_wait_ns(plat_sem_t *s, int64_t ns) {
    if (!s) return -1;
    /* r109-15: ns cerca de INT64_MAX desbordaba dispatch_time
     * y la espera salia ya vencida; tope como el cond (~1 ano). */
    if (ns > 31536000ll * 1000000000ll) ns = 31536000ll * 1000000000ll;
    dispatch_time_t t = ns < 0 ? DISPATCH_TIME_FOREVER : dispatch_time(DISPATCH_TIME_NOW, ns);
    return dispatch_semaphore_wait(s->s, t) == 0 ? 0 : -1;
}
void plat_sem_destroy(plat_sem_t *s) {
    if (!s) return;
    if (s->s) dispatch_release(s->s);
    free(s);
}
int plat_cond_timedwait_rel(pthread_cond_t *cv, pthread_mutex_t *mu, const struct timespec *rel) {
    if (!cv || !mu || !rel) return EINVAL;
    /* Normalizar: tv_nsec fuera de [0,1e9) o un rel negativo daban
     * un abstime inválido (EINVAL) o ya pasado sin decir ETIMEDOUT.
     * tv_sec enorme desbordaba el producto: capar a ~1 año. */
    int64_t sec = rel->tv_sec > 31536000 ? 31536000 :
                  rel->tv_sec < -31536000 ? -31536000 : (int64_t)rel->tv_sec;
    /* tv_nsec sin cota desbordaba la suma aunque tv_sec estuviera capado. */
    int64_t nsec = rel->tv_nsec > 1000000000000ll ? 1000000000000ll :
                   rel->tv_nsec < -1000000000000ll ? -1000000000000ll : (int64_t)rel->tv_nsec;
    int64_t ns = sec * 1000000000ll + nsec;
    /* r83: la espera es relativa y Darwin tiene la forma relativa
     * (pthread_cond_timedwait_relative_np, la que ya usa el
     * hle_movie Apple y plat_cond_timedwait_mono): convertirla a un
     * abstime de reloj de pared dejaba que un salto de hora (NTP,
     * suspensión) acortara o alargara la espera, la clase que r81
     * cerró en los demás temporizadores. */
    /* r109-11: se llamaba rel como el parametro: redeclaracion
     * en el mismo ambito, plat_apple.c no compilaba. */
    struct timespec rel_norm = {0, 0};
    if (ns > 0) {
        rel_norm.tv_sec = (time_t)(ns / 1000000000ll);
        rel_norm.tv_nsec = (long)(ns % 1000000000ll);
    }
    return pthread_cond_timedwait_relative_np(cv, mu, &rel_norm);
}
struct plat_queue { dispatch_queue_t q; };
plat_queue_t *plat_queue_create(const char *name) {
    plat_queue_t *q = calloc(1, sizeof *q);
    if (q) {
        q->q = dispatch_queue_create(name ? name : "peanuts", DISPATCH_QUEUE_SERIAL);
        if (!q->q) { free(q); return NULL; }   /* sin cola, async/drain caían en NULL */
    }
    return q;
}
void plat_queue_async(plat_queue_t *q, void (*fn)(void *), void *ctx) {
    if (q && q->q && fn) dispatch_async_f(q->q, ctx, fn);
}
void plat_queue_drain(plat_queue_t *q) {
    if (!q || !q->q) return;
    /* dispatch_sync sobre la cola serial desde un trabajo de esa misma
     * cola es deadlock seguro; dispatch_get_current_queue está
     * deprecado pero sigue siendo la única forma de detectarlo. */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (dispatch_get_current_queue() == q->q) return;
#pragma clang diagnostic pop
    dispatch_sync_f(q->q, NULL, (dispatch_function_t)plat_queue_drain);
}
void plat_after_ns(uint64_t ns, void (*fn)(void *), void *ctx) {
    if (!fn) return;
    /* r111-11: el tope era INT64_MAX y dispatch_time
     * sumaba ahora+ns envolviendo a pasado (fn inmediata
     * en vez de tardia); tope ~1 ano como sem/cond. */
    if (ns > 31536000ull * 1000000000ull)
        ns = 31536000ull * 1000000000ull;
    dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, (int64_t)ns),
                     dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ctx, fn);
}
void plat_on_signal(int sig, void (*fn)(void *), void *ctx) {
    if (!fn) return;   /* sin handler no se ignora la señal en silencio */
    /* r121-19: una senal invalida (<=0 o >=NSIG) creaba
     * la fuente con el numero casteado a uintptr y el
     * signal() fallaba ignorado: ni handler ni error. */
    /* r122-18: SIGKILL/SIGSTOP estan en rango pero no se
     * pueden ignorar: la fuente nacia y el handler no
     * llegaba nunca, sin decirlo. */
    if (sig <= 0 || sig >= NSIG || sig == SIGKILL
            || sig == SIGSTOP) return;
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, (uintptr_t)sig, 0,
                                                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    /* r109-14: ignorar antes de crear la fuente dejaba la
     * senal (SIGTERM) ignorada para siempre si la creacion
     * fallaba: ni accion por defecto ni handler. */
    if (!src) return;   /* sin fuente, set_event_handler/resume caían en NULL */
    /* r122-18: el retorno de signal() se ignoraba; si
     * fallaba, la accion por defecto seguia viva junto a
     * la fuente y el proceso moria al llegar la senal
     * creyendo tener handler. Sin ignorar, no hay fuente. */
    if (signal(sig, SIG_IGN) == SIG_ERR) {
        dispatch_release(src);
        return;
    }
    dispatch_source_set_event_handler_f(src, fn);
    dispatch_set_context(src, ctx);
    dispatch_resume(src); /* vive lo que vive el proceso, como el original */
}

/* ---- Contextos de señal ---- */
struct fpsimd_context *plat_uc_fpsimd(ucontext_t *uc) { (void)uc; return NULL; }
uint64_t plat_uc_esr(ucontext_t *uc) { return uc && uc->uc_mcontext ? uc->uc_mcontext->__es.__esr : 0; }

/* ---- Archivos ---- */
int plat_fd_path(int fd, char *out, size_t n) {
    char buf[PATH_MAX];
    if (!out || !n) return -1;
    if (fcntl(fd, F_GETPATH, buf) != 0) return -1;
    /* Truncar en silencio devolvía éxito con una ruta que apunta a
     * otra cosa: si no cabe entera, es fallo. */
    if (strlen(buf) >= n) return -1;
    memcpy(out, buf, strlen(buf) + 1);
    return 0;
}
int plat_clone_tree(const char *from, const char *to) { return clonefile(from, to, 0); }
int plat_rename_swap(const char *a, const char *b) {
    return renamex_np(a, b, RENAME_SWAP);
}
void plat_swap_recover(const char *b) { (void)b; }
int plat_clone_changed(const char *from, const char *base, const char *to) {
    (void)base; return clonefile(from, to, 0);
}
int plat_update_tree(const char *from, const char *to) { return clonefile(from, to, 0); }
ssize_t plat_getxattr(const char *path, const char *name, void *buf, size_t n) {
    return getxattr(path, name, buf, n, 0, XATTR_NOFOLLOW);
}
int plat_setxattr(const char *path, const char *name, const void *buf, size_t n) {
    return setxattr(path, name, buf, n, 0, XATTR_NOFOLLOW);
}
int plat_removexattr(const char *path, const char *name) {
    return removexattr(path, name, XATTR_NOFOLLOW);
}

/* ---- Dispositivo ---- */
void plat_device_model(char *out, size_t n) {
    if (!out || !n) return;
    /* r123-16: con un buffer menor que el modelo,
     * sysctlbyname fallaba sin tocar out y el llamante
     * leia basura sin NUL; y un exito que llena justo
     * el buffer tampoco garantizaba terminador. */
    out[0] = 0;
    size_t len = n;
    if (sysctlbyname("hw.machine", out, &len, NULL, 0) != 0)
        out[0] = 0;
    else
        out[n - 1] = 0;
}
void plat_build_commit(char *out, size_t n) { (void)out; (void)n; }

/* ---- SHA-256 ---- */
void plat_sha256_init(plat_sha256_t *c) { if (c) CC_SHA256_Init((CC_SHA256_CTX *)c); }
void plat_sha256_update(plat_sha256_t *c, const void *p, size_t n) {
    if (!c || (!p && n)) return;
    /* CC_LONG es de 32 bits: trocear para no hashear solo n mod 2^32. */
    const uint8_t *b = p;
    while (n) {
        CC_LONG trozo = n > 0x40000000u ? 0x40000000u : (CC_LONG)n;
        CC_SHA256_Update((CC_SHA256_CTX *)c, b, trozo);
        b += trozo; n -= trozo;
    }
}
void plat_sha256_final(uint8_t out[32], plat_sha256_t *c) { if (out && c) CC_SHA256_Final(out, (CC_SHA256_CTX *)c); }
void plat_sha256(const void *p, size_t n, uint8_t out[32]) {
    plat_sha256_t c;
    plat_sha256_init(&c);
    plat_sha256_update(&c, p, n);
    plat_sha256_final(out, &c);
}

int plat_sort_stable(void *base, size_t n, size_t size, int (*cmp)(const void *, const void *)) {
    if (!cmp || (n && (!base || !size))) return -1;
    /* r124-16: ordenar nada (n=0, base/size a cero)
     * llegaba a mergesort y podia decir fallo donde
     * el resto de plat dice exito con len 0. */
    if (!n) return 0;
    return mergesort(base, n, size, cmp);
}

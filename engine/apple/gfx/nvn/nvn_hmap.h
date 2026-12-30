// Open-addressing hash table from fixed-length byte keys -> pointers (linear probing + backward shift on deletion, no tombstones).
// The replay hot path uses it instead of NSDictionary: keys are not boxed, no allocation, a lookup does only one hash + memcmp.
// No locking: callers protect it with their own locks. Ownership of values belongs to the caller (put / del return the replaced / deleted old value). Unit test tests/t_hmap.c.
#pragma once
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct { uint8_t *keys; void **vals; uint32_t klen, cap, n, grow_failed_cap; uint64_t seed; } nvn_hmap;   // vals[i] == NULL means an empty slot; seed: r147 (02-1), 0 = hash historico (tablas pobladas a mano); grow_failed_cap: r149 (02-4)

static inline uint64_t nvn_hm_hash(const void *k, uint32_t len, uint64_t seed) {
    if (!k) len = 0;   // r31: a NULL key with a length read through it
    /* r147 (02-1): hash determinista y sondeo lineal: claves
     * guest/artesanales precalculadas con los mismos bits bajos
     * (alias_key por pool/offset/descripcion, contenido de
     * programas) formaban un cluster y put/get/del degradaban a
     * O(n^2) bajo los locks del owner. Semilla aleatoria por
     * tabla al nacer (grow desde cap 0); seed 0 da el hash de
     * siempre para no invalidar tablas ya pobladas a mano. */
    const uint8_t *p = (const uint8_t *)k; uint64_t h = 0x9e3779b97f4a7c15ull ^ len ^ (seed * 0xff51afd7ed558ccdull);
    for (; len >= 8; p += 8, len -= 8) { uint64_t w; memcpy(&w, p, 8); h = (h ^ w) * 0xff51afd7ed558ccdull; h ^= h >> 32; }
    if (len) { uint64_t w = 0; memcpy(&w, p, len); h = (h ^ w) * 0xff51afd7ed558ccdull; }
    h ^= h >> 33; h *= 0xc4ceb9fe1a85ec53ull; h ^= h >> 33;
    return h;
}
static inline void nvn_hm_init(nvn_hmap *m, uint32_t klen) { if (!m) return; memset(m, 0, sizeof *m); m->klen = klen ? klen : 8; }   /* klen 0: todas las claves iguales, memcmp con NULL */
/* r31: cap is a power of two by construction (64, doubled); a cap
 * that is not, or arrays that are NULL under a live cap, made the
 * mask probe a subset of the slots (misses for present keys) or read
 * through NULL. Such a table answers as empty / refuses, never probes. */
static inline int nvn_hm_sound(const nvn_hmap *m) {
    return m && m->klen && (!m->cap || (m->keys && m->vals && !(m->cap & (m->cap - 1))));
}
static inline void *nvn_hm_get(const nvn_hmap *m, const void *k) {
    if (!k || !nvn_hm_sound(m) || !m->cap) return NULL;   // r79
    /* r178 (02-6): cap/mask/vals/keys/klen/seed releidos en cada
     * sonda del camino caliente; locales de la llamada, mismas
     * sondas y misma respuesta. */
    uint32_t cap = m->cap, mask = cap - 1, klen = m->klen;
    void **vals = m->vals; const uint8_t *keys = m->keys; uint64_t seed = m->seed;
    if (klen == 8) {   // 8-byte keys (serials, pointers): one word compared per probe instead of a memcmp call with a run-time length (same probes, same answer; MacNativeGames 7431eb7)
        uint64_t kk; memcpy(&kk, k, 8);
        for (uint32_t sondas = 0, i = (uint32_t)nvn_hm_hash(k, 8, seed) & mask; sondas < cap; sondas++, i = (i + 1) & mask) {   /* tabla llena/corrupta: sin tope giraba */
            if (!vals[i]) return NULL;
            uint64_t ki; memcpy(&ki, keys + (size_t)i * 8, 8);
            if (ki == kk) return vals[i];
        }
        return NULL;
    }
    if (klen == 16) {
        uint64_t kk[2]; memcpy(kk, k, 16);
        for (uint32_t sondas = 0, i = (uint32_t)nvn_hm_hash(k, 16, seed) & mask; sondas < cap; sondas++, i = (i + 1) & mask) {   /* tabla llena/corrupta: sin tope giraba */
            if (!vals[i]) return NULL;
            uint64_t p[2]; memcpy(p, keys + (size_t)i * 16, 16);
            if (p[0] == kk[0] && p[1] == kk[1]) return vals[i];
        }
        return NULL;
    }
    if (klen == 24) {
        uint64_t kk[3]; memcpy(kk, k, 24);   // NOLINT(clang-analyzer-unix.cstring.UninitializedRead): klen == 24 guarantees a 24-byte key
        for (uint32_t sondas = 0, i = (uint32_t)nvn_hm_hash(k, 24, seed) & mask; sondas < cap; sondas++, i = (i + 1) & mask) {   /* tabla llena/corrupta: sin tope giraba */
            if (!vals[i]) return NULL;
            uint64_t p[3]; memcpy(p, keys + (size_t)i * 24, 24);
            if (p[0] == kk[0] && p[1] == kk[1] && p[2] == kk[2]) return vals[i];
        }
        return NULL;
    }
    for (uint32_t sondas = 0, i = (uint32_t)nvn_hm_hash(k, klen, seed) & mask; sondas < cap; sondas++, i = (i + 1) & mask) {
        if (!vals[i]) return NULL;
        if (!memcmp(keys + (size_t)i * klen, k, klen)) return vals[i];
    }
    return NULL;
}
static inline void *nvn_hm_put(nvn_hmap *m, const void *k, void *v);
static inline void *nvn_hm_del(nvn_hmap *m, const void *k);
/* r146 (03-1): crecer era abort() ante claves guest sin fin (texturas,
 * programas, pools): sin memoria o en el tope se conserva la tabla
 * vieja y put sigue en ella; solo una tabla realmente llena sin poder
 * crecer rechaza la entrada nueva (devuelve v, no almacenado). */
static inline int nvn_hm_grow(nvn_hmap *m) {
    nvn_hmap o = *m;
    if (o.cap >= (1u << 30)) { m->grow_failed_cap = o.cap; return 0; }   /* cap·2 envolvía y la tabla quedaba corrupta */
    uint32_t ncap = o.cap ? o.cap * 2 : 64;
    if (!o.cap && !m->seed) { m->seed = ((uint64_t)arc4random() << 32) | arc4random(); if (!m->seed) m->seed = 1; }   /* r147 (02-1) */
    if ((size_t)o.klen > (size_t)-1 / ncap) { m->grow_failed_cap = o.cap; return 0; }   // r31: cap * klen wrapped to a small allocation
    uint8_t *keys = (uint8_t *)malloc((size_t)ncap * o.klen);
    void **vals = (void **)calloc(ncap, sizeof *vals);
    if (!keys || !vals) { free(keys); free(vals); m->grow_failed_cap = o.cap; return 0; }   /* r149 (02-4) */
    m->keys = keys; m->vals = vals; m->cap = ncap; m->n = 0; m->grow_failed_cap = 0;
    for (uint32_t i = 0; i < o.cap; i++) if (o.vals[i]) nvn_hm_put(m, o.keys + (size_t)i * o.klen, o.vals[i]);
    free(o.keys); free(o.vals);
    return 1;
}
// v must not be NULL; returns the old value for the same key (NULL if none)
static inline void *nvn_hm_put(nvn_hmap *m, const void *k, void *v) {
    /* r192 (02-6): clave nula o tabla no sana devolvia NULL,
     * que el contrato lee como «almacenado sin valor viejo»,
     * aunque no se guardo nada. Devolver v, la misma senal de
     * no almacenado que ya usan tabla llena/OOM (quien libera
     * al ver su propio v, p. ej. nvn_owner, queda cubierto). */
    if (!k || !nvn_hm_sound(m)) return v;
    if (!v) return nvn_hm_del(m, k);   /* NULL es el hueco vacío: guardarlo rompía el invariante */
    /* r230 (03-5): k dentro de las claves de la propia tabla: el
     * grow de abajo libera ese array y el hash/memcmp leia memoria
     * liberada. Copia mientras la tabla vieja sigue viva. */
    if (m->cap && (uintptr_t)k >= (uintptr_t)m->keys && (uintptr_t)k - (uintptr_t)m->keys < (size_t)m->cap * m->klen) {
        uint8_t *copy = (uint8_t *)malloc(m->klen);
        if (!copy) return v;
        memcpy(copy, k, m->klen);
        void *old = nvn_hm_put(m, copy, v);
        free(copy);
        return old;
    }
    if (m->cap && m->n > m->cap) { uint32_t c = 0; for (uint32_t q = 0; q < m->cap; q++) c += m->vals[q] != NULL; m->n = c; }   /* r194 (03-3): n corrupto >cap envolvia a 0 al insertar y el factor de carga dejaba de crecer */
    if (!m->cap && !nvn_hm_grow(m)) return v;   /* r146 (03-1): sin tabla ni memoria, no sondear cap 0 */
    /* r149 (02-4): tras un grow fallido por OOM, cada put repetia
     * el malloc/calloc grande antes de sondear (claves guest sin
     * fin, bajo locks del owner). No reintentar al mismo cap en el
     * camino de factor de carga; el de tabla llena si reintenta,
     * por si la memoria volvio. */
    if (((uint64_t)m->n + 1) * 4 > (uint64_t)m->cap * 3 && m->grow_failed_cap != m->cap) (void)nvn_hm_grow(m);   // Load factor <= 3/4; r146 (03-1): sin crecer, la tabla vieja aun puede aceptar
    for (int intento = 0; intento < 2; intento++) {
        /* r179 (02-8): cap/klen/seed/keys/vals releidos en cada
         * sonda de put (get ya los localizo en r178 (02-6)); locales
         * del intento, que el grow entre intentos refresca. */
        uint32_t cap = m->cap, mask = cap - 1, klen = m->klen;
        uint8_t *keys = m->keys; void **vals = m->vals; uint64_t seed = m->seed;
        uint32_t sondas = 0;
        for (uint32_t i = (uint32_t)nvn_hm_hash(k, klen, seed) & mask; sondas < cap; sondas++, i = (i + 1) & mask) {
            uint8_t *ki = keys + (size_t)i * klen;
            if (!vals[i]) { memcpy(ki, k, klen); vals[i] = v; m->n++; return NULL; }
            if (!memcmp(ki, k, klen)) { void *old = vals[i]; vals[i] = v; if (!m->n) { for (uint32_t q = 0; q < cap; q++) m->n += vals[q] != NULL; } return old == v ? NULL : old; }   /* r109: n desincronizado a 0 se recontaba como 1 con la tabla llena; r230 (03-6): re-put del mismo v devolvia v, la senal de no guardado, y quien libera al verlo (geo_ix_put) liberaba lo guardado */
        }
        /* Tabla llena con n desincronizado: get/del ya tenían tope de
         * sondas; put giraba para siempre. Crecer y reintentar una vez. */
        if (!intento && nvn_hm_grow(m)) continue;
        break;
    }
    return v;   /* r146 (03-1): llena y sin memoria para crecer: no almacenado, no abort() guest */
}
// After deletion, shift back later entries on the same probe chain to fill the hole, so that a lookup can stop at the first empty slot
static inline void *nvn_hm_del(nvn_hmap *m, const void *k) {
    if (!k || !nvn_hm_sound(m) || !m->cap) return NULL;   // r79
    /* r180 (02-10): cap/klen/seed/keys/vals releidos en cada sonda
     * y paso del shift de del (get/put ya los localizaron en
     * r178/r179); locales de la llamada, mismas sondas. */
    uint32_t cap = m->cap, klen = m->klen, mask = cap - 1;
    uint8_t *keys = m->keys; void **vals = m->vals; uint64_t seed = m->seed;
    uint32_t i = (uint32_t)nvn_hm_hash(k, klen, seed) & mask;
    uint32_t sondas = 0;
    for (;; i = (i + 1) & mask) {
        if (!vals[i] || sondas++ >= cap) return NULL;   /* idem; r180 (02-10) */
        if (!memcmp(keys + (size_t)i * klen, k, klen)) break;   /* r180 (02-10) */
    }
    void *old = vals[i];   /* r180 (02-10) */
    for (uint32_t j = i;;) {
        vals[i] = NULL;   /* r180 (02-10) */
        uint32_t pasos = 0;
        for (;;) {
            j = (j + 1) & mask;
            if (!vals[j]) { if (m->n) m->n--; return old; }   /* r180 (02-10) */
            if (++pasos >= cap) { if (m->n) m->n--; return old; }   /* tabla llena/corrupta sin hueco: el shift giraba; el hueco queda en i; r180 (02-10) */
            uint32_t h = (uint32_t)nvn_hm_hash(keys + (size_t)j * klen, klen, seed) & mask;   /* r180 (02-10) */
            if (i <= j ? (i < h && h <= j) : (i < h || h <= j)) continue;   // Ideal position is within (i, j]: cannot move forward
            break;
        }
        memcpy(keys + (size_t)i * klen, keys + (size_t)j * klen, klen); vals[i] = vals[j];   /* r180 (02-10) */
        i = j;
    }
}
// Clear; when rel is non-null, call it once for each value (releasing ownership)
static inline void nvn_hm_clear(nvn_hmap *m, void (*rel)(void *)) {
    /* r192 (03-6): una tabla no sana (klen 0 con vals vivos) salia
     * con n=0 sin liberar ni soltar: si el campo corrupto volvia a
     * su valor, las entradas viejas resucitaban sin rel. Con cap
     * potencia de dos la forma de la asignacion es la de siempre:
     * liberar y soltar la tabla entera. */
    if (!m) return;
    if (!nvn_hm_sound(m)) {
        /* r232 (03-3): con cap no potencia de dos los valores se
         * fugaban sin rel aunque la tabla se liberaba; el cap real
         * nunca pasa de 2^30 (grow), y ese tope tambien acota un
         * cap forjado en la via potencia de dos. */
        if (m->vals && m->cap && m->cap <= (1u << 30))
            for (uint32_t i = 0; i < m->cap; i++) if (m->vals[i] && rel) rel(m->vals[i]);
        free(m->keys); free(m->vals);   /* r196 (03-9): soltar sin liberar fugaba la tabla entera en cada clear no sano */
        m->keys = NULL; m->vals = NULL; m->cap = 0; m->n = 0; m->grow_failed_cap = 0;
        return;
    }
    if (!m->vals) { m->n = 0; return; }
    uint32_t cap = m->cap; void **vals = m->vals;   /* r180 (02-10): m->cap/m->vals releidos por ranura al limpiar */
    for (uint32_t i = 0; i < cap; i++) if (vals[i]) { if (rel) rel(vals[i]); vals[i] = NULL; }   /* r180 (02-10) */
    m->n = 0;
}

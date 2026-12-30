// The guest block's alias region size (hle_svc.c mem_init_once). Horizon gives a process with a 39-bit address space a 64 GB alias region; games size their own reservations
// for it (Monolith's 60 GB malloc region, the nu:: engine's 62 GB one, Snowdrop's three 4 GB ranges). The host gives a game whose profile states that type (address_space 39, the
// NPDM's address space type) the same size, reserved without commit: only address space grows, the application pool still bounds what is mapped (mem_map_limit), and the heap
// and stack regions stay as the profile has them (the block grows by the difference). A profile without the key keeps its own mem_alias, as before. iOS keeps the profile's size
// unless the block would pass 5.5 GiB, when only the alias is trimmed to fit (a single reservation there is at most about 6 GB). DM_ALIAS_SIZE=<bytes> sets the size for one run over both, on every platform (at least 256 MB, whole host pages).
// The iOS trim below logs to stderr when it cuts; otherwise pure, so that the unit test (tests/t_guest_layout.c) checks it without a game or a platform
#pragma once
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>   /* r140 (04-4): strlen del recorte */

#define GL_SWITCH_ALIAS_39 UINT64_C(0x1000000000)   // Horizon's alias region in a 39-bit address space: 64 GB
#define GL_ALIAS_MIN UINT64_C(0x10000000)           // DM_ALIAS_SIZE's floor, 256 MB
#define GL_IOS_RESERVE_MAX UINT64_C(0x160000000)    // iOS: one reservation is at most about 6 GB without the extended-virtual-addressing entitlement (hle_svc.c: 6 GB succeeds, 7 fails, and Metal still needs address space), so the block is kept at 5.5 GiB

enum { GL_PROFILE, GL_SWITCH, GL_ENV, GL_BAD_ENV, GL_IOS_TRIM };   // where the size comes from (GL_BAD_ENV: DM_ALIAS_SIZE is not a size the host can use; the caller stops; GL_IOS_TRIM: the profile's alias cut to fit GL_IOS_RESERVE_MAX)
typedef struct { uint64_t alias, reserve; int from; } guest_alias_t;

// reserve / profile_alias: the profile's mem_reserve and mem_alias; as_bits: its address_space (0 = not stated); ios: the platform keeps the profile's size, trimmed as below; env: DM_ALIAS_SIZE
// (NULL or empty: not set); pg: the host page size. Returns the alias region's size, the block's size (reserve less the profile's alias plus the one chosen) and where it came from.
// iOS trim: with no DM_ALIAS_SIZE (an explicit size still wins, on every platform) and a profile block over GL_IOS_RESERVE_MAX, only the alias region is cut -- by exactly the excess,
// page-aligned down, never below GL_ALIAS_MIN -- so the heap and stack regions (and the fixed head before the alias, hle_svc.c mem_init_once) keep their sizes: reserve falls by
// the same amount as the alias. If even GL_ALIAS_MIN leaves the block over the cap, the floor stands and the reservation may still fail, as it would have untrimmed. A deep cut can
// leave the alias under what newer SDKs take at its start (hle_svc.c: ~1 GB node area + the game's VirtualAddressMemory); that fails later and softer than a reservation the
// system refuses outright, and the log line says the cut happened.
static inline guest_alias_t guest_alias(uint64_t reserve, uint64_t profile_alias, unsigned as_bits, int ios, const char *env, uint64_t pg) {
    guest_alias_t r = {profile_alias, reserve, GL_PROFILE};
    if (reserve < profile_alias) return r;   // invalid profile; the caller stops on its own checks before this
    /* r140 (04-4): " 0x10000000 " de un env.txt era GL_BAD_ENV y
     * el llamante paraba; recortar como los demas lectores de env
     * (solo-espacios = no puesto). */
    const char *e = env;
    if (e) { size_t hn = 0; while (hn <= 4096 && (e[hn] == ' ' || e[hn] == '\t' || e[hn] == '\r' || e[hn] == '\n')) hn++;   /* r196 (04-5): la cabeza escaneaba un env enorme de espacios (la cola ya se acota a 4096, r194) */
             if (hn > 4096) { r.from = GL_BAD_ENV; return r; } e += hn; }   /* r146 (04-8): CRLF inicial */
    /* r194 (04-7): strlen+strtoull escaneaban un env enorme entero
     * (digitos o espacios de cola) por un tamano de <=20 digitos.
     * Sin medir la cadena: corrida de digitos y cola acotadas. */
    if (e && *e == '+' && e[1] >= '0' && e[1] <= '9') e++;   /* r229 (04-5): "+268435456" era GL_BAD_ENV y el llamante paraba; el resto de lectores acepta el signo (aniso r191, deadzone r228) */
    if (e && *e) {
        /* r30: trailing junk was accepted and an overflowing size
         * wrapped reserve to a fraction of the alias it claimed. */
        char *end = NULL; errno = 0;
        size_t dn = 0; while (dn < 33 && ((e[dn] >= '0' && e[dn] <= '9') || (e[dn] >= 'a' && e[dn] <= 'f') || (e[dn] >= 'A' && e[dn] <= 'F') || e[dn] == 'x' || e[dn] == 'X')) dn++;
        if (dn > 32 || *e < '0' || *e > '9' || (e[0] == '0' && e[1] >= '0' && e[1] <= '9') || ((e[1] == 'x' || e[1] == 'X') && e[2] == '0' && e[3] && e[3] != ' ' && e[3] != '\t' && e[3] != '\r' && e[3] != '\n') || !pg || (pg & (pg - 1))) { r.from = GL_BAD_ENV; return r; }
        uint64_t v = (uint64_t)strtoull(e, &end, (e[1] == 'x' || e[1] == 'X') ? 16 : 10);
        size_t tn = 0; if (end) while (tn < 4096 && (end[tn] == ' ' || end[tn] == '\t' || end[tn] == '\r' || end[tn] == '\n')) tn++;
        if (errno || !end || end[tn] || v < GL_ALIAS_MIN || (v & (pg - 1)) ||
            v > UINT64_MAX - (reserve - profile_alias)) { r.from = GL_BAD_ENV; return r; }
        r.alias = v; r.from = GL_ENV;
    } else if (!ios && as_bits == 39 && profile_alias < GL_SWITCH_ALIAS_39 && reserve - profile_alias <= UINT64_MAX - GL_SWITCH_ALIAS_39) {   /* r232 (04-2): la rama env ya acotaba reserve-profile+v; la de Switch envolvia reserve a un bloque pequeno reclamando 64 GB de alias */
        r.alias = GL_SWITCH_ALIAS_39; r.from = GL_SWITCH;
    } else if (ios && reserve > GL_IOS_RESERVE_MAX) {
        uint64_t rest = reserve - profile_alias;   // head + stack + heap: kept whole
        uint64_t room = GL_IOS_RESERVE_MAX > rest ? GL_IOS_RESERVE_MAX - rest : 0;
        if (pg && !(pg & (pg - 1))) room &= ~(pg - 1);   // r75: a non-power-of-two pg masked nonsense
        r.alias = room < GL_ALIAS_MIN ? GL_ALIAS_MIN : room;
        if (r.alias < profile_alias) {
            r.from = GL_IOS_TRIM;
            fprintf(stderr, "[mem] iOS: alias region trimmed %.2f -> %.2f GB so the guest block fits %.2f GB (heap and stack unchanged)\n",
                    profile_alias / 1073741824.0, r.alias / 1073741824.0, GL_IOS_RESERVE_MAX / 1073741824.0);
        } else {
            r.alias = profile_alias;   // floor above the profile's alias: nothing to cut
        }
    }
    r.reserve = reserve - profile_alias + r.alias;
    return r;
}

// SDK 0.12.17 constructs the stack allocator at resource manager + 0x40 in nnosInitialize. Its byte range is
// [0x8000000, 0x80000000) with four guard pages added to the stored end. Only take that initialized layout in writable data.
static inline uint64_t *guest_legacy_stack(uint8_t *base, size_t data_off, size_t key_page_off, const void *resource) {
    if (!base || !resource || (uintptr_t)base % _Alignof(uint64_t) || (uintptr_t)resource < (uintptr_t)base || (uintptr_t)resource % _Alignof(uint64_t)) return NULL;   /* r192 (04-9): base desalineada dejaba stack[] desalineado aunque resource estuviera alineado */
    size_t off = (uintptr_t)resource - (uintptr_t)base;
    const size_t stack_off = 0x40;
    if (off < data_off || off > key_page_off || key_page_off - off < stack_off + 4 * sizeof(uint64_t)) return NULL;
    uint64_t *stack = (uint64_t *)(base + off + stack_off);
    return stack[1] == 0x8000 && stack[2] == 0x80004 && stack[3] == 4 ? stack : NULL;
}

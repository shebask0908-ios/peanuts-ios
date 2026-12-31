// NVN counter timestamps are 614.4 MHz ticks (384 ticks per 625 ns), not the CPU's 19.2 MHz system counter;
// on NVN2 (Switch 2) the raw unit is the nanosecond (the Apple copy of this header documents the nn::gfx
// evidence). Keep the guest clock's epoch in both directions. Wide products avoid overflow on long host uptimes.
#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {   /* r264 (02-3): el simbolo compartido es C; en C++ se manglaba */
#endif

/* r111: esta copia viva no tenia el modo NVN2 de la copia Apple y
 * nadie ponia nvn_timestamp_ns: en NVN2 el timestamp crudo (ns) se
 * escalaba por 625/384 en GetTimestampInNanoseconds y el escritor
 * del counter report que usa la cabecera Apple convertia ns a
 * ticks X1. Un solo simbolo compartido por las dos copias,
 * puesto en nvnDeviceInitialize (dm_sdk_ounce). r128 (02-3):
 * extern aqui y en la copia Apple; la unica definicion vive en
 * nvn_device.c, no debil en la cabecera. */
extern int nvn_timestamp_ns;   // 1: the raw unit is the nanosecond (NVN2)

/* r32: the quotient can pass 2^64 and the cast wrapped it to a small
 * time (the live copy; r31 fixed only the apple one). Saturate. */
/* r173 (03-10): el flag se escribe en DeviceInitialize y se lee en
 * cualquier hilo que convierte: acceso pelado = carrera (la copia
 * Apple sigue pelada, otro frente). Atomico relajado en esta copia. */
static inline uint64_t nvn_timestamp_from_ns(uint64_t ns) { if (__atomic_load_n(&nvn_timestamp_ns, __ATOMIC_RELAXED)) return ns;   /* r111 */ __uint128_t v = (__uint128_t)ns * 384 / 625; return v > UINT64_MAX ? UINT64_MAX : (uint64_t)v; }
static inline uint64_t nvn_timestamp_to_ns(uint64_t ticks) { if (__atomic_load_n(&nvn_timestamp_ns, __ATOMIC_RELAXED)) return ticks;   /* r111 */ __uint128_t v = (__uint128_t)ticks * 625 / 384; return v > UINT64_MAX ? UINT64_MAX : (uint64_t)v; }
#ifdef __cplusplus
}
#endif

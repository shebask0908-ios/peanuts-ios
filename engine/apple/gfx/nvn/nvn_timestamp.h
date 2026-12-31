// NVN counter timestamps, the raw value a counter report records: on the Switch (NVN, the X1) 614.4 MHz ticks (384 ticks per 625 ns), not the CPU's 19.2 MHz system counter;
// on the Switch 2 (NVN2) nanoseconds. nn::gfx shows both: its GetDuration subtracts two raw timestamps and converts the difference, by 625 / 384 in its NVN backend (ApiVersion 8,
// Mario Golf: Super Rush main+0xaad0, tail to main+0x7210) and not at all in its NVN2 backend (ApiVersion 200, Welcome Tour main+0x613610, tail to a bare ret).
// nvn_timestamp_ns is set with the device (nvnDeviceInitialize: dm_sdk_ounce). Keep the guest clock's epoch in both directions. Wide products avoid overflow on long host uptimes.
#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {   /* r264 (02-3): el simbolo compartido es C; en C++ se manglaba */
#endif

extern int nvn_timestamp_ns;   // 1: the raw unit is the nanosecond (NVN2); r128 (02-3): defined once in nvn_device.c, not weak in this header

/* r31: the wide product does not overflow, but the quotient can pass
 * 2^64 (ticks above ~1.1e19) and the cast wrapped it to a small
 * time. Saturate at the clock's end instead. */
static inline uint64_t nvn_timestamp_from_ns(uint64_t ns) {
    if (__atomic_load_n(&nvn_timestamp_ns, __ATOMIC_RELAXED)) return ns;   /* r192 (03-1): la copia peanuts ya leia atomico (r173); esta seguia pelada contra la escritura de DeviceInitialize */
    __uint128_t v = (__uint128_t)ns * 384 / 625;
    return v > UINT64_MAX ? UINT64_MAX : (uint64_t)v;
}
static inline uint64_t nvn_timestamp_to_ns(uint64_t ticks) {
    if (__atomic_load_n(&nvn_timestamp_ns, __ATOMIC_RELAXED)) return ticks;   /* r192 (03-1) */
    __uint128_t v = (__uint128_t)ticks * 625 / 384;
    return v > UINT64_MAX ? UINT64_MAX : (uint64_t)v;
}
#ifdef __cplusplus
}
#endif

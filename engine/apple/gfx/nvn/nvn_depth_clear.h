// A Depth16Unorm load-clear value that lands where a fragment writing the same depth lands. Apple GPUs truncate a load-clear but round a fragment's depth: 0.5 clears
// to 32767 and a fragment writes 32768, so an EQUAL test after a clear failed in whole tiles (MacNativeGames 3d90e41: a tile grid in Tears of the Kingdom's Ultrahand
// and Recall highlights). Take the nearest D16 value, then a point inside both its truncation and its rounding bin: dividing by 65535 alone can fall below the integer
// when Metal converts the descriptor's double to float, hence the quarter-unit margin. Other depth formats and the in-pass clears (fragments, clear_ds_tri) need no change
#pragma once
#include <math.h>
#include <string.h>   /* r81: memcpy para el test de bits */
#include <stdint.h>

static inline double nvn_clear_depth_value(double depth) {   // r57: every depth format, not only Depth16 (r32 clamped only inside the D16 helper, Depth32Float took the guest value raw)
    uint64_t b; memcpy(&b, &depth, 8);
    if ((b & 0x7fffffffffffffffULL) >= 0x7ff0000000000000ULL) return (b >> 63) && !(b & 0x000fffffffffffffULL) ? 0.0 : 1.0;   /* r193 (03-1): -Inf caia en el 1.0 de NaN/+Inf; acotado es 0 como todo depth<0 */ // r81: NaN/Inf por bits
    return depth < 0.0 ? 0.0 : depth > 1.0 ? 1.0 : depth;   // Metal takes [0,1]
}
static inline double nvn_depth16_clear_value(double depth) {
    uint64_t b; memcpy(&b, &depth, 8);
    if ((b & 0x7fffffffffffffffULL) >= 0x7ff0000000000000ULL || depth <= 0.0 || depth >= 1.0) return nvn_clear_depth_value(depth);   /* r81 */
    double q = round(depth * 65535.0);
    return q >= 65535.0 ? 1.0 : (q + 0.25) / 65535.0;
}

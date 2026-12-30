// libnximport: the NACP icon (JPEG) → PNG with stb_image / stb_image_write (third_party/stb, public domain / MIT). Kept in its own file so the
// stb implementations are compiled once, static, and never clash with the host's or peanuts.c's copies.
#define STB_IMAGE_IMPLEMENTATION
#define STB_IMAGE_STATIC
#define STBI_ONLY_JPEG
#define STBI_NO_STDIO
#include "../../third_party/stb/stb_image.h"   // r35: was ../../../ (one level too deep in this tree)
#define STB_IMAGE_WRITE_IMPLEMENTATION
#define STB_IMAGE_WRITE_STATIC
#include "../../third_party/stb/stb_image_write.h"
#include "nx_internal.h"
#include <limits.h>
#include <stddef.h>   /* r211 (06-8): size_t abajo, no de rebote por stb/nx_internal.h */
#include <stdint.h>   /* r211 (06-8): uint8_t/int64_t abajo */

int nx_jpeg_to_png(const uint8_t *jpg, size_t n, const char *out_png) {
    int w = 0, h = 0, comp = 0;
    if (!jpg || !n || n > INT_MAX || !out_png || !*out_png) { nx_err("icon: no JPEG or no output path"); return -1; }   // r35: (int)n wrapped negative; NULLs into stb
    // r86: the header alone could declare e.g. 30000x30000 and stb allocated ~2.7 GiB
    // (jetsam) before the size check below ever ran. stbi_info reads only the header:
    // a NACP icon is 256x256, so 8192 a side / 32 Mpx (mod_assets' r54 cap) is generous.
    if (!stbi_info_from_memory(jpg, (int)n, &w, &h, &comp) || w <= 0 || h <= 0 || w > 8192 || h > 8192 ||
        (int64_t)w * h > 32 * 1024 * 1024) { nx_err("icon: implausible JPEG size %dx%d", w, h); return -1; }
    unsigned char *px = stbi_load_from_memory(jpg, (int)n, &w, &h, &comp, 3);
    if (!px) { const char *why = stbi_failure_reason(); nx_err("icon: not a JPEG the decoder reads (%s)", why ? why : "unknown"); return -1; }
    if (w <= 0 || h <= 0 || w > 8192 || h > 8192 || (int64_t)w * h > 32 * 1024 * 1024) { stbi_image_free(px); nx_err("icon: implausible JPEG size %dx%d", w, h); return -1; }   // r86: the decoded size must match the header that was capped
    int ok = stbi_write_png(out_png, w, h, 3, px, w * 3);
    stbi_image_free(px);
    if (!ok) { nx_err("icon: cannot write %s", out_png); return -1; }
    return 0;
}

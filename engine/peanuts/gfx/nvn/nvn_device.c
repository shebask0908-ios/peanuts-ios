// NVN device: initialization, the API version and device info, handles, window origin and depth mode, timestamps, object serials
#include "nvn_internal.h"
/* r128 (02-3): unica definicion de nvn_timestamp_ns (extern en las
 * dos copias de nvn_timestamp.h); debil para ceder ante una
 * definicion fuerte reunida, como hacia la de la cabecera. */
__attribute__((weak)) int nvn_timestamp_ns;
static _Atomic uint64_t g_serial;
uint64_t nvn_new_serial(void) {   /* r167 (03-7): ++ envolvia de UINT64_MAX a 0 (el serial reservado "sin serial") y luego aliasaba los primeros; nvn_serial_floor(UINT64_MAX) hacia el borde alcanzable sin 2^64 llamadas. Saturar: en el tope se repite el maximo, nunca 0 ni un serial viejo */
    uint64_t c = atomic_load(&g_serial);
    while (c < UINT64_MAX && !atomic_compare_exchange_weak(&g_serial, &c, c + 1)) {}
    return c < UINT64_MAX ? c + 1 : UINT64_MAX;
}
void nvn_serial_floor(uint64_t s) { uint64_t c = atomic_load(&g_serial); while (c < s && !atomic_compare_exchange_weak(&g_serial, &c, s)) {} }
/* r154 (03-1): Initialize/Finalize/InstallDebugCallback/SetOrigin/
 * SetDepth leian la foto guest y reescribian el struct entero sin
 * serializar: un setter concurrente con Finalize resucitaba el magic
 * DEV tras el finalize, y origin/depth/debug se pisaban entre si
 * (lost update). Un mutex serializa el RMW del host; la mutacion
 * directa del guest sigue siendo TOCTOU (parcial). */
static pthread_mutex_t g_dev_mu = PTHREAD_MUTEX_INITIALIZER;

// ---------- Device ----------
NVN(nvnDeviceBuilderSetDefaults, void, NVNdeviceBuilder *b) { if (!b) LOG8("[RED] nvnDeviceBuilderSetDefaults with no builder: defaults not set");   /* r185 (03-3): builder nulo mudo */ pthread_mutex_lock(&g_dev_mu); if (b) { dev_builder_t h = {0}; if (plat_mem_write((uint64_t)(uintptr_t)b, &h, sizeof h)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-2): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] nvnDeviceBuilderSetDefaults: the builder is not writable: defaults not set"); } } pthread_mutex_unlock(&g_dev_mu); }   /* r158 (03-5); r176 (03-6): el builder se escribia sin g_dev_mu, contra el Initialize que lo lee bajo el (r154 dejo el builder fuera) (el fallo se callaba y el guest seguia con un builder sin inicializar) */   /* r129 (03-3): defaults compuestos en host y entregados acotados; el memset guest en sitio tumbaba el host con un builder corto/solo-lectura/al borde de pagina */
NVN(nvnDeviceBuilderSetFlags, void, NVNdeviceBuilder *b, int f) { if (!b) LOG8("[RED] nvnDeviceBuilderSetFlags with no builder: flags not set");   /* r185 (03-3) */ pthread_mutex_lock(&g_dev_mu); if (b) { dev_builder_t h = {(uint32_t)f}; if (plat_mem_write((uint64_t)(uintptr_t)b, &h, sizeof h)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-2): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] nvnDeviceBuilderSetFlags: the builder is not writable: flags not set"); } } pthread_mutex_unlock(&g_dev_mu); }   /* r158 (03-5); r176 (03-6): idem */   /* r129 (03-6): setter guest en sitio */
NVN(nvnDeviceInitialize, NVNboolean, NVNdevice *d, const NVNdeviceBuilder *b) {
    if (!d || !b) { LOG8("[RED] nvnDeviceInitialize with no device or builder: refused"); return 0; }   /* r188 (03-1): rechazo mudo */
    pthread_mutex_lock(&g_dev_mu);   /* r154 (03-1) */
    /* r129 (03-6): builder leido y device compuesto en host; si no
     * aterriza entero, Initialize falla sin tocar globales. */
    dev_builder_t bh; if (plat_mem_read((uint64_t)(uintptr_t)b, &bh, sizeof bh)) { pthread_mutex_unlock(&g_dev_mu); LOG8("[RED] nvnDeviceInitialize: the builder is not readable: refused"); return 0; }   /* r188 (03-1) */
    dev_t_ host_o = {0}; dev_t_ *o = &host_o;
    o->magic = MAGIC('D', 'E', 'V', 0); o->flags = bh.flags;
    o->origin = NVN_WINDOW_ORIGIN_MODE_LOWER_LEFT;
    if (plat_mem_write((uint64_t)(uintptr_t)d, o, sizeof *o)) { pthread_mutex_unlock(&g_dev_mu); LOG8("[RED] nvnDeviceInitialize: the device object is not writable: refused"); return 0; }   /* r129 (03-6); r188 (03-1) */
    nvn_gob_switch2 = dm_sdk_ounce();   // the Switch 2's order inside a GOB, for the textures the game tiled itself (nvn_deswizzle.h)
    __atomic_store_n(&nvn_timestamp_ns, dm_sdk_ounce(), __ATOMIC_RELAXED);   /* r111: NVN2 raw timestamps are nanoseconds (nvn_timestamp.h); r173 (03-10) */
    gpb_set_origin_lower_left(1);   // NVN's default; every game so far switched to upper-left right away, Link's Awakening keeps it
    gpb_set_depth_zero(0);   // NVN's default depth mode: near = -w (GL)
    OLOG("DeviceInitialize %p flags=%#x", (void *)d, o->flags);
    pthread_mutex_unlock(&g_dev_mu);
    return 1;
}
NVN(nvnDeviceFinalize, void, NVNdevice *d) { pthread_mutex_lock(&g_dev_mu); dev_t_ o; if (d && !plat_mem_read((uint64_t)(uintptr_t)d, &o, sizeof o) && o.magic == MAGIC('D', 'E', 'V', 0)) { o.magic = 0; if (plat_mem_write((uint64_t)(uintptr_t)d, &o, sizeof o)) LOG8("[RED] nvnDeviceFinalize: the magic clear is not writable: the device stays live"); }   /* r161 (03-8) */ else LOG8("[RED] nvnDeviceFinalize on a device that is not live: nothing finalized");   /* r188 (03-1): finalize mudo */ pthread_mutex_unlock(&g_dev_mu); }   /* r154 (03-1) */   /* r129 (03-6): magic guest en sitio */
NVN(nvnDeviceGetProcAddress, PFNNVNGENERICFUNCPTRPROC, const NVNdevice *d, const char *name) {
    /* r188 (03-3): el device se ignoraba entero (nulo/finalizado
     * acunaba proc addresses plausibles en silencio, como los
     * getters de r183); la respuesta no cambia. */
    dev_t_ o; if (!d || plat_mem_read((uint64_t)(uintptr_t)d, &o, sizeof o) || o.magic != MAGIC('D', 'E', 'V', 0)) LOG8("[RED] nvnDeviceGetProcAddress on a device that is not live: answering anyway");
    return (PFNNVNGENERICFUNCPTRPROC)nvn_lookup(name);
}

static void nvn_api(int api[2]);
static int g_api[2]; static pthread_once_t g_api_once = PTHREAD_ONCE_INIT;
static void api_find(void) { int api[2] = {-1, -1}; nvn_api(api); const char *e = getenv("DM_NVN_API");
    /* r90: sscanf %d de un valor enorme es UB; strtol y solo valores
     * plausibles de version sustituyen a la detectada. */
    /* r146 (03-8): CRLF/espacios de env.txt al final rechazaban el
     * valor y solo-espacios salia [RED] en vez de no puesto. */
    if (e && strnlen(e, 257) > 256) e = "largo";   /* r197 (03-4): recorte/strtol escaneaban un env enorme entero por un major.minor corto; pasado eso, invalido como la basura */
    if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; }
    if (e && *e) { char *dot; long maj = strtol(e, &dot, 10); int ok = 0;
             /* r157 (03-10): strtol aceptaba "+55.+15"/"55. 15" como
              * version; solo digitos, como el resto de env. */
             if (dot != e && *e >= '0' && *e <= '9' && *dot == '.' && dot[1] >= '0' && dot[1] <= '9' && maj >= 0 && maj <= 100000) { char *end; long min = strtol(dot + 1, &end, 10);
                 while (*end == ' ' || *end == '\t' || *end == '\r' || *end == '\n') end++;
                 if (end != dot + 1 && !*end && min >= 0 && min <= 100000) { api[0] = (int)maj; api[1] = (int)min; ok = 1; } }
             /* r134 (03-7): un DM_NVN_API invalido se ignoraba en silencio
              * y el juego recibia otra version sin decir por que. */
             if (!ok) LOG("[RED] DM_NVN_API: want major.minor; keeping the detected %d.%d", api[0], api[1]); }   /* r113: "55.15basura" se aceptaba como 55.15 */
    g_api[0] = api[0]; g_api[1] = api[1]; }
// Device properties: values measured on Tegra X1 (nnheaders nvn_DeviceConstantsNX.h, obtained by calling nvnDeviceGetInteger item by item on SMO)
static const int g_devinfo[] = {
    // API version: 55.15 here, 53.313 for SDK 10 and older (nvn_api below): SMBW (SDK 16) requires major == 55 and minor >= 15 (main 0x5a7b48); Super Mario 3D World + Bowser's Fury (SDK 10) requires major == 53 and minor >= 313 (main+0x711c88),
    // and on a mismatch it creates no device and leaves the device pointer null, which crashes in nnMain right after. DM_NVN_API=major.minor overrides
    [0x00] = 55, [0x01] = 15,
    [0x02] = 14, [0x03] = 65536, [0x04] = 256, [0x05] = 8, [0x06] = 16, [0x07] = 4, [0x08] = 16, [0x09] = 32,
    [0x0A] = 16, [0x0B] = 4, [0x0C] = 4, [0x0D] = 4, [0x0E] = 16, [0x0F] = 32, [0x10] = 32, [0x11] = 256, [0x12] = 256,
    [0x13] = 4, [0x14] = 8, [0x15] = 512, [0x16] = 256, [0x17] = 2, [0x18] = 256, [0x19] = 4096, [0x1A] = 131072,
    [0x1B] = 16, [0x1C] = 1536, [0x1D] = 1024, [0x1E] = 64, [0x1F] = 1536, [0x20] = 65535, [0x21] = 65535, [0x22] = 65535,
    [0x23] = 8, [0x24] = 1048576, [0x25] = 4096, [0x26] = 16, [0x27] = 4096, [0x28] = 1, [0x29] = 1, [0x2A] = 1,
    [0x2B] = 262144, [0x2C] = 15, [0x2D] = 2048, [0x2E] = 1, [0x2F] = 1, [0x30] = 14, [0x31] = 5, [0x32] = 1, [0x33] = 8,
    [0x34] = 8, [0x35] = 4, [0x36] = 32, [0x37] = 128, [0x38] = 32, [0x39] = 128, [0x3A] = 65536, [0x3B] = 1, [0x3C] = 4,
    [0x3D] = 16384, [0x3E] = 134217728, [0x3F] = 2048, [0x40] = 16384, [0x41] = 16384, [0x42] = 1, [0x43] = 1, [0x44] = 1,
    [0x45] = 1, [0x46] = 5, [0x47] = 1, [0x48] = 1, [0x49] = 1, [0x4A] = 1, [0x4B] = 1, [0x4C] = 1, [0x4D] = 16,
    [0x4E] = 1024, [0x4F] = 32, [0x50] = 4096, [0x51] = 65536, [0x52] = 65536, [0x53] = 256, [0x54] = 16384,
    [0x55] = 262144, [0x56] = 4096, [0x57] = 1, [0x58] = 4, [0x59] = 2, [0x5A] = 0, [0x5B] = 4096, [0x5C] = 16384,
    [0x5D] = 4096, [0x5E] = 128, [0x5F] = 4096,
};
// The Switch 2's values: NVN2 compiled into the game's own sdk answers from constants (Donkey Kong Bananza, sdk 20.5.19: the switch at sdk+0x5d9960 and its table lookup
// sdk+0x5c0a20, read statically; the switch's own constants, among them the versions, are read from the game's sdk at run time, dm_sdk_nvn2_item, and this table has the newest seen, SDK 21.4.4's).
// The item numbers are NVN's: API 231.39 at 0 / 1 and GPU code 201.0-201.20 at 0x2E-0x31 (0xc9 = the version of its shaders' control sections).
// Ampere differs from the X1 in: 32 vertex bindings and attributes (the host keeps 16, all its tables hold), 1,024 compute threads, an unbounded dispatch width, 16 texture
// levels, 16 KB scratch granularity, 2 KB shader code padding, 32 separate sampler bindings, and items up to 0xA9. DEVINFO_RT: items NVN2 reads from the device's own GPU
// description at run time (scratch scale factors, L2 size, layers, texture sizes, linear stride alignment, pool page size, …), not knowable from the binary: these keep the X1 table's
// value below 0x60, and above it answer 0 with a red line as before
enum { DEVINFO_RT = -1 };
static const int g_devinfo2[] = {
    [0x00] = 231, [0x01] = 39, [0x02] = 14, [0x03] = 65536, [0x04] = 256, [0x05] = 8, [0x06] = 16 /* NVN2 32 */, [0x07] = 4, [0x08] = 16, [0x09] = 32, [0x0A] = 16, [0x0B] = 4,
    [0x0C] = 4, [0x0D] = 4, [0x0E] = 16 /* NVN2 32 */, [0x0F] = 32, [0x10] = 32, [0x11] = 256, [0x12] = 256, [0x13] = 4, [0x14] = 8, [0x15] = 512, [0x16] = 256, [0x17] = DEVINFO_RT,
    [0x18] = DEVINFO_RT, [0x19] = 4096, [0x1A] = 16384, [0x1B] = 16, [0x1C] = 1024, [0x1D] = 1024, [0x1E] = 64, [0x1F] = 1024, [0x20] = 2147483647, [0x21] = 65535, [0x22] = 65535,
    [0x23] = 8, [0x24] = 1048576, [0x25] = 4096, [0x26] = 16, [0x27] = 4096, [0x28] = 1, [0x29] = 1, [0x2A] = 1, [0x2B] = DEVINFO_RT, [0x2C] = 16, [0x2D] = DEVINFO_RT,
    [0x2E] = 201, [0x2F] = 201, [0x30] = 20, [0x31] = 0, [0x32] = 1, [0x33] = 8, [0x34] = 8, [0x35] = 4, [0x36] = 32, [0x37] = DEVINFO_RT, [0x38] = DEVINFO_RT, [0x39] = 128,
    [0x3A] = DEVINFO_RT, [0x3B] = 1, [0x3C] = 4, [0x3D] = DEVINFO_RT, [0x3E] = DEVINFO_RT, [0x3F] = DEVINFO_RT, [0x40] = DEVINFO_RT, [0x41] = DEVINFO_RT, [0x42] = 1, [0x43] = 1,
    [0x44] = 1, [0x45] = 1, [0x46] = 5, [0x47] = 1, [0x48] = 1, [0x49] = 1, [0x4A] = 1, [0x4B] = 1, [0x4C] = 1, [0x4D] = 16, [0x4E] = 2048, [0x4F] = 32, [0x50] = 4096,
    [0x51] = 65536, [0x52] = 65536, [0x53] = 256, [0x54] = 16384, [0x55] = 262144, [0x56] = 4096, [0x57] = 1, [0x58] = 4, [0x59] = 2, [0x5A] = 0, [0x5B] = 4096, [0x5C] = 16384,
    [0x5D] = 4096, [0x5E] = 128, [0x5F] = 32, [0x60] = 65535, [0x61] = 1, [0x62] = DEVINFO_RT, [0x63] = 256, [0x64] = 16, [0x65] = 65535, [0x66] = 65535, [0x67] = 256,
    [0x68] = 1, [0x69] = 16, [0x6A] = 16, [0x6B] = 16, [0x6C] = 1, [0x6D] = 1, [0x6E] = 1, [0x6F] = 256, [0x70] = 0, [0x71] = 16, [0x72] = 8, [0x73] = 16, [0x74] = 32,
    [0x75] = 31, [0x76] = 536870912, [0x77] = 16777216, [0x78] = 16777216, [0x79] = 1073741824, [0x7A] = 32, [0x7B] = 1, [0x7C] = 64, [0x7D] = DEVINFO_RT, [0x7E] = 1,
    [0x7F] = 2147483647, [0x80] = 32, [0x81] = 32, [0x82] = 4194303, [0x83] = 512, [0x84] = 256, [0x85] = 32, [0x86] = 16383, [0x87] = DEVINFO_RT, [0x88] = 8, [0x89] = 0,
    [0x8A] = 0, [0x8B] = 4, [0x8C] = 256, [0x8D] = 16, [0x8E] = 0, [0x8F] = 1, [0x90] = 31, [0x91] = 0, [0x92] = 64, [0x93] = 1, [0x94] = 58368, [0x95] = 24576, [0x96] = 0,
    [0x97] = 256, [0x98] = 262144, [0x99] = DEVINFO_RT, [0x9A] = DEVINFO_RT, [0x9B] = 0, [0x9C] = 201, [0x9D] = 14, [0x9E] = 201, [0x9F] = 20, [0xA0] = 163840, [0xA1] = 8,
    [0xA2] = 4, [0xA3] = 256, [0xA4] = 256, [0xA5] = 4, [0xA6] = 65536, [0xA7] = 201, [0xA8] = 5, [0xA9] = 1,
};
// The NVN API version the game's own driver would report follows its SDK: games check it and create no device on a mismatch. SDK 10 and older are API 53 (Super Mario 3D World 10.4,
// Age of Calamity 9.6, Link's Awakening 8, Odyssey 7.3, Three Houses 6.5); SDK 11 and later take 55.15
__attribute__((weak)) int dm_sdk_major(void) { return 0; }   // loader.c; graphics unit tests have no loader
__attribute__((weak)) int dm_sdk_ounce(void) { return 0; }
__attribute__((weak)) int dm_sdk_nvn2_item(unsigned item, int *out) { (void)item; (void)out; return 0; }
__attribute__((weak)) int dm_glslc_gpu_code(int *major, int *minor) { if (!major || !minor) return 0; *major = *minor = 0; return 0; }   /* r171 (03-6): la fuerte (hle_glslc) si mira nulos; la debil desreferenciaba */   // hle_glslc.c: the game's own GLSLC's GPU code version
// One rule for every game, from what the game's own sdk module states (its SDK version string, its build spec, NVN2's constants); no profile key sets it
static void nvn_api(int api[2]) {
    // The Switch 2's NVN2 is API 231, and its minor moves with the SDK: the game's sdk holds the answer of its own driver (dm_sdk_nvn2_item). Games require it and create their graphics system
    // only then: Donkey Kong Bananza (SDK 20.5.19) major == 231 and minor >= 30 (main+0x5c61a4), Splatoon Raiders (SDK 21.4.4) minor >= 39 (main+0x31b86b0)
    int m = dm_sdk_major();
    if (dm_sdk_ounce()) { api[0] = 231; if (!dm_sdk_nvn2_item(1, &api[1])) api[1] = g_devinfo2[1]; }
    else { api[0] = DM_SDK_OLD(m) ? 53 : g_devinfo[0]; api[1] = DM_SDK_OLD(m) ? 313 : g_devinfo[1]; }
    LOG("[nvn] device API %d.%d (SDK %d%s)", api[0], api[1], m, dm_sdk_ounce() ? ", Switch 2" : "");
}
NVN(nvnDeviceGetInteger, void, const NVNdevice *d, NVNdeviceInfo what, int *out) {
    /* r185 (03-2): residual de r183 (03-9): este getter ignoraba el
     * device (nulo/finalizado respondia igual) y un out nulo se
     * callaba. Se dice acotado y la respuesta no cambia. */
    { dev_t_ o; if (!d || plat_mem_read((uint64_t)(uintptr_t)d, &o, sizeof o) || o.magic != MAGIC('D', 'E', 'V', 0)) LOG8("[RED] nvnDeviceGetInteger on a device that is not live: answering anyway"); }
    if (!out) { LOG8("[RED] nvnDeviceGetInteger with no out: nothing written"); return; }   // r90: cada rama escribia *out
    /* r119 (03-5): out guest se escribia en sitio en cada rama; se
     * compone en host y se entrega acotado al salir (un solo punto). */
    int host_out = 0; int *out_guest = out; out = &host_out;
#define DEV_OUT_RETURN() do { if (plat_mem_write((uint64_t)(uintptr_t)out_guest, &host_out, sizeof host_out)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] nvnDeviceGetInteger: the out is not writable"); } return; } while (0)   /* r160 (03-3): out mudo, el guest leia su valor rancio */
    unsigned w = (unsigned)what;
    // 0x5F separate sampler binding count and 0x60/0x61 are not in the table measured on SMO: 0x5F is given 4096 per the sampler pool limit, unverified; 0x60/0x61 report a failure and return 0
    // 0x67 (SDK 19): FINAL FANTASY TACTICS - The Ivalice Chronicles reads it before every program it loads and passes it as the alignment of its copies of the shader's control section and code
    // (main+0x49800; its allocator raises anything below 8 to 8). Not measured on hardware: 256, the alignment of shader code in a memory pool; the host reads shaders by key, so any value works
    if (dm_sdk_ounce() && w < sizeof g_devinfo2 / sizeof *g_devinfo2 && (g_devinfo2[w] != DEVINFO_RT || w >= sizeof g_devinfo / sizeof *g_devinfo)) {
        if (g_devinfo2[w] == DEVINFO_RT) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-2): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] nvnDeviceGetInteger item %#x: NVN2 reads it from the GPU at run time, not known here; returning 0", w); *out = 0; DEV_OUT_RETURN(); }   /* r154 (03-10): log por llamada sin acotar */
        *out = w <= 1 ? 0 : g_devinfo2[w];
        if (w > 1) { dm_sdk_nvn2_item(w, out); OLOG("DeviceGetInteger %#x -> %d (NVN2)", w, *out); DEV_OUT_RETURN(); }   // the sdk's own constant where its switch has one: the GPU code versions move with the SDK
    } else if (w == 0x67) { *out = 256; DEV_OUT_RETURN(); }
    if (w >= sizeof g_devinfo / sizeof *g_devinfo) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-2): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] nvnDeviceGetInteger unknown item %#x, returning 0", w); *out = 0; DEV_OUT_RETURN(); }   /* r154 (03-10) */
    *out = g_devinfo[w];
    // 0x2E / 0x30 describe the GPU code the host can translate, not the linked SDK's driver. Precompiled shaders can come from a newer compiler: ASTRAL CHAIN links SDK 6.4 but its
    // hwfillcolor.vso is 1.15; main+0x9e97d0 rejects the old SDK-based answer 1.14 and initialization unwinds into a null read at main+0x9c0d1c. Our chain translates through 1.16
    // (Bayonetta 3), so advertise that range for every SDK. Retain the floor from a game's own run-time GLSLC (Catherine: Full Body), whose outputs the build also translates.
    if (w == 0x2E || w == 0x30) {
        int gv[2], cur[2] = {1, 16};
        if (dm_glslc_gpu_code(&gv[0], &gv[1]) && (gv[0] > cur[0] || (gv[0] == cur[0] && gv[1] > cur[1]))) { cur[0] = gv[0]; cur[1] = gv[1]; }
        *out = w == 0x2E ? cur[0] : cur[1];
    }
    if (w <= 1) { pthread_once(&g_api_once, api_find); *out = g_api[w]; }   // once for every thread: a second thread reading api[] half written answered minor -1 (Mario Kart World then makes no graphics system)
    OLOG("DeviceGetInteger %#x -> %d", w, *out);
    DEV_OUT_RETURN();
#undef DEV_OUT_RETURN
}
/* r150 (03-9): el handle de imagen es un indice del pool de
 * texturas (20 bits, como el separado r136); un id negativo o
 * enorme se extendia/envolvia a otro descriptor al bindear. */
/* r183 (03-9): los getters de handle/timestamp ignoraban el device:
 * uno nulo/finalizado/ajeno acunaba handles y timestamps plausibles
 * en silencio, a diferencia de los demas metodos de device. Se dice
 * acotado y se conserva la respuesta (dominio de error sin inventar). */
static void dev_getter_check(const NVNdevice *d, const char *what) { dev_t_ o; if (!d || plat_mem_read((uint64_t)(uintptr_t)d, &o, sizeof o) || o.magic != MAGIC('D', 'E', 'V', 0)) LOG8("[RED] %s on a device that is not live: answering anyway", what); }
NVN(nvnDeviceGetImageHandle, NVNimageHandle, const NVNdevice *d, int id) { dev_getter_check(d, "DeviceGetImageHandle"); if (id < 0 || id >= (1 << 20)) LOG8("[RED] DeviceGetImageHandle id %d out of range: answering handle 0", id); return (NVNimageHandle)(id >= 0 && id < (1 << 20) ? (uint64_t)(uint32_t)id : 0); }
// Separate texture / sampler handles: value = descriptor index (the sampler index goes in bit 20 and above, consistent with the bit layout of combined handles)
/* r106: (uint64_t)id extendia el signo de un id negativo y el handle
 * separado no coincidia con el combinado del mismo id, que pasa por
 * uint32_t. */
/* r136 (cierre r135 03-7): el handle combinado es de 32 bits
 * (bind_rec: textura en los 20 bajos, sampler en los 12 altos) y el
 * 0 es "sin textura/sampler". Un id fuera de ese rango solapaba los
 * bits del otro o envolvia a un id ajeno; fuera de rango = handle 0,
 * no un alias de otra textura. */
NVN(nvnDeviceGetSeparateTextureHandle, NVNseparateTextureHandle, const NVNdevice *d, int id) { dev_getter_check(d, "DeviceGetSeparateTextureHandle"); if (id < 0 || id >= (1 << 20)) LOG8("[RED] DeviceGetSeparateTextureHandle id %d out of range: answering handle 0", id); return (NVNseparateTextureHandle){id >= 0 && id < (1 << 20) ? (uint64_t)(uint32_t)id : 0}; }
NVN(nvnDeviceGetSeparateSamplerHandle, NVNseparateSamplerHandle, const NVNdevice *d, int id) { dev_getter_check(d, "DeviceGetSeparateSamplerHandle"); if (id < 0 || id >= (1 << 12)) LOG8("[RED] DeviceGetSeparateSamplerHandle id %d out of range: answering handle 0", id); return (NVNseparateSamplerHandle){id >= 0 && id < (1 << 12) ? (uint64_t)(uint32_t)id << 20 : 0}; }
NVN(nvnDeviceInstallDebugCallback, void, NVNdevice *d, const PFNNVNDEBUGCALLBACKPROC cb, void *data, uint32_t enable) {
    pthread_mutex_lock(&g_dev_mu);   /* r154 (03-1) */
    dev_t_ host_o; if (!d || plat_mem_read((uint64_t)(uintptr_t)d, &host_o, sizeof host_o) || host_o.magic != MAGIC('D', 'E', 'V', 0)) { pthread_mutex_unlock(&g_dev_mu); LOG8("[RED] nvnDeviceInstallDebugCallback on a device that is not live: dropped"); return; }   /* r129 (03-6); r188 (03-2) */
    /* r157 (03-4): enable con cb nulo guardaba callback activo sin
     * funcion, desactivar conservaba dbg_data anterior y una
     * escritura que no aterrizaba se callaba. */
    if (B(enable) && !cb) { pthread_mutex_unlock(&g_dev_mu); LOG8("[RED] nvnDeviceInstallDebugCallback enabled with no callback: dropped"); return; }   /* r188 (03-2) */
    host_o.dbg_cb = B(enable) ? (void *)cb : NULL; host_o.dbg_data = B(enable) ? data : NULL;
    if (plat_mem_write((uint64_t)(uintptr_t)d, &host_o, sizeof host_o)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-2): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] nvnDeviceInstallDebugCallback: the device object is not writable: callback not installed"); }
    pthread_mutex_unlock(&g_dev_mu);
}
NVN(nvnDeviceSetWindowOriginMode, void, NVNdevice *d, NVNwindowOriginMode m) { pthread_mutex_lock(&g_dev_mu); dev_t_ o; if (!d || plat_mem_read((uint64_t)(uintptr_t)d, &o, sizeof o) || o.magic != MAGIC('D', 'E', 'V', 0) || ((int)m != 0 && (int)m != 1)) { pthread_mutex_unlock(&g_dev_mu); LOG8("[RED] nvnDeviceSetWindowOriginMode %d on a device that is not live or with an invalid mode: dropped", (int)m); return; }   /* r188 (03-2): setter mudo */   /* r129 (03-6): device guest en sitio */ int changed = o.origin != (uint32_t)m; o.origin = m; if (plat_mem_write((uint64_t)(uintptr_t)d, &o, sizeof o)) { pthread_mutex_unlock(&g_dev_mu); LOG8("[RED] nvnDeviceSetWindowOriginMode: the device object is not writable: mode not set"); return; }   /* r188 (03-2) */ gpb_set_origin_lower_left(m == NVN_WINDOW_ORIGIN_MODE_LOWER_LEFT); if (changed) LOG8("[nvn] window origin %s", m ? "upper left (as D3D / Metal)" : "lower left (GL)");   /* r157 (03-3): log por llamada guest; solo al cambiar; r163 (03-4): alternando inundaba, LOG8 */ pthread_mutex_unlock(&g_dev_mu); }   /* r154 (03-1) */
NVN(nvnDeviceSetDepthMode, void, NVNdevice *d, NVNdepthMode m) { pthread_mutex_lock(&g_dev_mu); dev_t_ o; if (!d || plat_mem_read((uint64_t)(uintptr_t)d, &o, sizeof o) || o.magic != MAGIC('D', 'E', 'V', 0) || ((int)m != 0 && (int)m != 1)) { pthread_mutex_unlock(&g_dev_mu); LOG8("[RED] nvnDeviceSetDepthMode %d on a device that is not live or with an invalid mode: dropped", (int)m); return; }   /* r188 (03-2): setter mudo */   /* r129 (03-6) */ int changed = o.depth_mode != (uint32_t)m; o.depth_mode = m; if (plat_mem_write((uint64_t)(uintptr_t)d, &o, sizeof o)) { pthread_mutex_unlock(&g_dev_mu); LOG8("[RED] nvnDeviceSetDepthMode: the device object is not writable: mode not set"); return; }   /* r188 (03-2) */ gpb_set_depth_zero(m != 0); if (changed) LOG8("[nvn] depth mode %s", m ? "near=0 (as D3D / Metal)" : "near=-w (GL)");   /* r157 (03-3); r163 (03-4) */ pthread_mutex_unlock(&g_dev_mu); }   /* r154 (03-1) */
// Pokémon Sword sets neither mode and reads both, keeping NVN's defaults (lower-left origin, near = -w); the two were red stubs
NVN(nvnDeviceGetWindowOriginMode, NVNwindowOriginMode, const NVNdevice *d) { dev_getter_check(d, "DeviceGetWindowOriginMode"); dev_t_ o; return d && !plat_mem_read((uint64_t)(uintptr_t)d, &o, sizeof o) && o.magic == MAGIC('D', 'E', 'V', 0) && ((int)o.origin == 0 || (int)o.origin == 1) ? (NVNwindowOriginMode)o.origin : NVN_WINDOW_ORIGIN_MODE_LOWER_LEFT; }   /* r129 (03-6); r155 (03-10): el setter valida 0/1 y el getter devolvia el campo guest mutado tal cual */
NVN(nvnDeviceGetDepthMode, NVNdepthMode, const NVNdevice *d) { dev_getter_check(d, "DeviceGetDepthMode"); dev_t_ o; return d && !plat_mem_read((uint64_t)(uintptr_t)d, &o, sizeof o) && o.magic == MAGIC('D', 'E', 'V', 0) && ((int)o.depth_mode == 0 || (int)o.depth_mode == 1) ? (NVNdepthMode)o.depth_mode : 0; }   /* r129 (03-6); r155 (03-10) */
NVN(nvnDeviceFinalizeCommandHandle, void, NVNdevice *d, NVNcommandHandle h) { (void)h;
    /* r182 (03-8): no-op mudo con cualquier device/handle. Device no
     * vivo dicho acotado como los demas metodos de device y lo no
     * soportado anunciado una vez; dominio del handle sin inventar. */
    dev_t_ o; if (!d || plat_mem_read((uint64_t)(uintptr_t)d, &o, sizeof o) || o.magic != MAGIC('D', 'E', 'V', 0)) LOG8("[RED] nvnDeviceFinalizeCommandHandle on a device that is not live: nothing finalized");
    static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] [nvn] DeviceFinalizeCommandHandle: not supported on the host (no command handles kept); later calls not logged"); }
// The driver's external graphics debugger switch (Nsight / NVN debugger attach): Super Smash Bros. Ultimate fetches it with nvnDeviceGetProcAddress(NULL, …) before creating its device and calls
// it without a null check (main+0x37fe92c); the host has no debugger to attach
NVN_NOPROTO(nvnSetExternalDebuggerEnabledNVX, void, NVNboolean enable) { if (enable & 0xff) { static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] [nvn] SetExternalDebuggerEnabledNVX on: the host has no external graphics debugger to attach; later calls not logged"); } }   /* r183 (03-10): interruptor mudo total */

// Device: combined texture handle = texture id | sampler id << 20 (same encoding as the separate handles)
NVN(nvnDeviceGetTextureHandle, NVNtextureHandle, const NVNdevice *d, int tex, int samp) { dev_getter_check(d, "DeviceGetTextureHandle"); if (tex < 0 || tex >= (1 << 20) || samp < 0 || samp >= (1 << 12)) LOG8("[RED] DeviceGetTextureHandle tex %d samp %d out of range: answering handle 0", tex, samp); return (NVNtextureHandle)(tex >= 0 && tex < (1 << 20) && samp >= 0 && samp < (1 << 12) ? (uint64_t)(uint32_t)tex | (uint64_t)(uint32_t)samp << 20 : 0); }   /* r136 (cierre r135 03-7) */
// Handle for texel fetches only (Monster Hunter Rise): a fetch reads the texture descriptor and no sampler, so the handle is the texture ID with sampler ID 0
NVN(nvnDeviceGetTexelFetchHandle, NVNtextureHandle, const NVNdevice *d, int tex) { dev_getter_check(d, "DeviceGetTexelFetchHandle"); if (tex < 0 || tex >= (1 << 20)) LOG8("[RED] DeviceGetTexelFetchHandle tex %d out of range: answering handle 0", tex); return (NVNtextureHandle)(tex >= 0 && tex < (1 << 20) ? (uint64_t)(uint32_t)tex : 0); }   /* r136 (cierre r135 03-7) */
// Convert the raw 614.4 MHz report to ns on the same guest clock as GetCurrentTimestampInNanoseconds.
NVN(nvnDeviceGetTimestampInNanoseconds, uint64_t, const NVNdevice *d, const NVNcounterData *c) { dev_getter_check(d, "DeviceGetTimestampInNanoseconds"); NVNcounterData h; if (!c || plat_mem_read((uint64_t)(uintptr_t)c, &h, sizeof h)) { LOG8("[RED] DeviceGetTimestampInNanoseconds with no readable counter: answering 0"); return 0; } return nvn_timestamp_to_ns(h.timestamp); }   /* r186 (03-9) */   /* r119 (03-5): c guest en sitio */
// Current GPU time (ns): the same clock as the counter timestamps -- the guest clock (guest_ns, nvn_mtl.m gpu_ticks)
NVN(nvnDeviceGetCurrentTimestampInNanoseconds, uint64_t, const NVNdevice *d) { dev_getter_check(d, "DeviceGetCurrentTimestampInNanoseconds"); return guest_ns(); }
NVN(nvnDeviceRegisterFastClearColor, NVNboolean, NVNdevice *d, const float *c, NVNformat f) { (void)f; dev_t_ o; float rgba[4];
    /* r178 (03-10): un color/depth no finito se registraba con
     * exito (solo hint, pero el guest cree que quedo registrado).
     * Sin rango inventado: solo finitud. */
    if (!d || plat_mem_read((uint64_t)(uintptr_t)d, &o, sizeof o) || o.magic != MAGIC('D','E','V',0) || !c || plat_mem_read((uint64_t)(uintptr_t)c, rgba, sizeof rgba)) { LOG8("[RED] RegisterFastClearColor on a device that is not live or with no readable colour: refused"); return 0; }   /* r188 (03-3) */
    for (int i = 0; i < 4; i++) { uint32_t b; memcpy(&b, &rgba[i], 4); if ((b & 0x7f800000u) == 0x7f800000u) { LOG8("[RED] RegisterFastClearColor colour is not finite: refused"); return 0; } }
    return 1; }   /* r129 (03-6); r155 (03-10): c solo se comprobaba no nulo, un color ilegible registraba igual */
// Same as the color one: a fast clear value is only a hint to the Tegra hardware (Tears of the Kingdom registers its depth clear at startup)
NVN(nvnDeviceRegisterFastClearDepth, NVNboolean, NVNdevice *d, float v) { dev_t_ o; uint32_t b; memcpy(&b, &v, 4); if ((b & 0x7f800000u) == 0x7f800000u) { LOG8("[RED] RegisterFastClearDepth depth is not finite: refused"); return 0; }   /* r178 (03-10) */
    if (!(d && !plat_mem_read((uint64_t)(uintptr_t)d, &o, sizeof o) && o.magic == MAGIC('D','E','V',0))) { LOG8("[RED] RegisterFastClearDepth on a device that is not live: refused"); return 0; }   /* r188 (03-3) */ return 1; }   /* r129 (03-6) */
// The size of the driver's cache for shaders it compiles from intermediate code (The Great Ace Attorney Chronicles sets 10 at startup); the host compiles nothing at run time
NVN(nvnDeviceSetIntermediateShaderCache, void, NVNdevice *d, int n) { dev_t_ o;
    /* r180 (03-9): un n negativo o un device no vivo se aceptaban
     * en silencio como el 10 valido. Sin rango inventado: solo
     * device vivo y n no negativo, dicho en rojo si no. */
    if (n < 0 || !d || plat_mem_read((uint64_t)(uintptr_t)d, &o, sizeof o) || o.magic != MAGIC('D','E','V',0)) LOG8("[RED] nvnDeviceSetIntermediateShaderCache %d on a device that is not live or with a negative size: dropped", n); }

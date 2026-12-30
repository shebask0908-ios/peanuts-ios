// nvdrv (the NVIDIA driver service): the host takes over NVN entirely and has no use for it; only the SDK movie library's hardware decoder (subsdk0's NVOMX → NvRmChannelOpen) opens /dev/nvhost-* directly.
// The original NvOsDrvOpen first connects to the nvdrv service; the host has no service process and the SDK aborts on the spot (Engage aborted when Unity created a decoder at startup).
// Takeover: opening a device always fails (fd = -1), and ioctls / mappings / event queries all return an error, so the decoder takes its own failure path
#include "hle.h"
#include <stdatomic.h>

#define NV_ERR 3   // NvError: non-zero means failure (3 = not initialized)
/* r184 (04-9): solo Open decia algo (una vez); ioctl/map/event
 * devolvian error mudos y Close era un no-op mudo tambien con un fd
 * que nunca se abrio aqui. Acotado por sitio. */
#define NV_LOG(...) do { static _Atomic unsigned said_; if (atomic_load_explicit(&said_, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_, 1, memory_order_relaxed) < 8) LOG(__VA_ARGS__); } while (0)

HLE_FORCE("NvOsDrvOpen", "nvdrv open device: the host has no nvdrv, returns −1", int, h_nvos_Open, const char *path) {
    static _Atomic int red;
    /* r158 (04-2): fetch_add por llamada para siempre envolvia el int
     * (UB) tras ~2^31 aperturas; solo la primera loguea. */
    if (!atomic_exchange(&red, 1)) {
        /* r94: path is a guest string and %s walked it in place: one
         * running off a page end crashed the host in the log line meant
         * to explain the refusal. Copy a bounded prefix out first. */
        char shown[128]; size_t done = 0; shown[0] = 0;
        /* r181 (04-3): path+done sin guarda de envoltura: una ruta a
         * menos de 127 bytes de UINT64_MAX envolvia a direcciones
         * bajas y plat_mem_read podia leer esa pagina como la ruta.
         * Ilegible sin leer. */
        int wrap = path && (uint64_t)(uintptr_t)path > UINT64_MAX - 127;
        if (path && !wrap) {
            while (done + 1 < sizeof shown) {
                size_t want = sizeof shown - 1 - done < 32 ? sizeof shown - 1 - done : 32;
                if (plat_mem_read((uint64_t)(uintptr_t)path + done, shown + done, want)) {
                    while (done + 1 < sizeof shown && !plat_mem_read((uint64_t)(uintptr_t)path + done, shown + done, 1) && shown[done]) done++;
                    break;
                }
                char *z = memchr(shown + done, 0, want);
                if (z) { done = (size_t)(z - shown); break; }
                done += want;
            }
            shown[done] = 0;
            /* r171 (04-8): una ruta de mas de 127 bytes se imprimia
             * cortada como si fuera entera. */
            /* r176 (04-3): si el byte tras lo copiado era ilegible
             * (fin de pagina) no habia marca y la ruta parecia
             * entera, como el truncado de r171. Ilegible tambien
             * marca: no consta que ahi acabe. */
            if (done == sizeof shown - 1) { char c1; if (plat_mem_read((uint64_t)(uintptr_t)path + done, &c1, 1) || c1) memcpy(shown + done - 3, "...", 4); }
            /* r121 (04-4): la ruta guest se imprimia tal cual: un \n u
             * otro control forjaba lineas [RED] propias en el log. */
            for (size_t i = 0; i < done; i++) if ((unsigned char)shown[i] < 0x20 || (unsigned char)shown[i] == 0x7f) shown[i] = '?';
        }
        { char c0; int vacia = path && !wrap && !done && !plat_mem_read((uint64_t)(uintptr_t)path, &c0, 1) && !c0;   /* r158 (04-2): la ruta vacia se decia "(unreadable)"; r181 (04-3) */
        LOG("[RED] nvdrv: cannot open %s (the host has no nvdrv; only hardware movie decoding uses it)", path ? (done ? shown : vacia ? "(empty)" : "(unreadable)") : "(null)"); }
    }
    return -1;
}
HLE_FORCE("NvOsDrvClose", "nvdrv close device; nothing to do", void, h_nvos_Close, int fd) { if (fd >= 0) NV_LOG("[RED] nvdrv: NvOsDrvClose %d: no device was ever opened on the host, nothing closed", fd); }   /* r184 (04-9) */
HLE_FORCE("NvOsDrvIoctl", "nvdrv ioctl: returns an error", int, h_nvos_Ioctl, int fd, uint32_t req, void *arg, size_t n) { (void)arg; (void)n; NV_LOG("[RED] nvdrv: NvOsDrvIoctl fd %d req %#x: the host has no nvdrv, error returned", fd, req); return NV_ERR; }   /* r184 (04-9) */
HLE_FORCE("NvOsDrvIoctl2", "nvdrv ioctl2: returns an error", int, h_nvos_Ioctl2, int fd, uint32_t req, void *arg, size_t n) { (void)arg; (void)n; NV_LOG("[RED] nvdrv: NvOsDrvIoctl2 fd %d req %#x: the host has no nvdrv, error returned", fd, req); return NV_ERR; }   /* r184 (04-9) */
HLE_FORCE("NvOsDrvIoctl3", "nvdrv ioctl3: returns an error", int, h_nvos_Ioctl3, int fd, uint32_t req, void *arg, size_t n) { (void)arg; (void)n; NV_LOG("[RED] nvdrv: NvOsDrvIoctl3 fd %d req %#x: the host has no nvdrv, error returned", fd, req); return NV_ERR; }   /* r184 (04-9) */
HLE_FORCE("NvOsDrvMapSharedMem", "nvdrv shared memory map: returns an error", int, h_nvos_MapShared, int fd) { NV_LOG("[RED] nvdrv: NvOsDrvMapSharedMem fd %d: the host has no nvdrv, error returned", fd); return NV_ERR; }   /* r184 (04-9) */
HLE_FORCE("_Z17NvOsDrvQueryEventijPN2nn2os15SystemEventTypeE", "nvdrv query event: returns an error", int, h_nvos_QueryEvent, int fd, uint32_t id, void *ev) { (void)ev; NV_LOG("[RED] nvdrv: NvOsDrvQueryEvent fd %d id %u: the host has no nvdrv, error returned", fd, id); return NV_ERR; }   /* r184 (04-9) */

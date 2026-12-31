// Vulkan → Metal layer for games that render with Vulkan (Hades: The Forge renderer). The game's vk* imports bind to the functions here through the host's import
// table (hle.h swhle); the Vulkan loader (subsdk0) and NVIDIA's driver (subsdk1) are not loaded. vkGet{Instance,Device}ProcAddr look names up in the same table
// (a name ending in KHR is also tried without it, for extensions promoted to core 1.1); every name the game asks for is logged once.
// Model:
//   · one physical device shaped like the Switch's Tegra X1: Vulkan 1.1, one queue family, 3 memory types on one heap;
//   · device memory = one shared-storage MTLBuffer, created on the first buffer bind or map (memory that only backs images never gets one); images are
//     standalone private MTLTextures and ignore their memory binding, except linear 2D images, whose texture is made over the bound buffer;
//   · command buffers are recorded into a host list and replayed at vkQueueSubmit into one MTLCommandBuffer on this layer's own queue, which then signals g_ev
//     with the next value; fences complete from the completion handler; pipeline barriers close the encoder (one serial queue, Metal tracks hazards); events are
//     set by the host or by a submit (vkCmdWaitEvents waits for nothing: see docs/reference/rendering.md, Vulkan layer); submit/present semaphores are refused (VK_ERROR_FEATURE_NOT_PRESENT) until served;
//     queries are results of their submit: timestamps its completion time, occlusion counts from a visibility buffer;
//   · shaders come from the offline library built by dm/gfx/tools/vk_shaders.py (<DM_MSL_DIR>/vk/): a module is found by the hash of its SPIR-V, and its table
//     row says which Metal slot each (set, binding) went to (an array of n descriptors: n slots from there; push constants: their own buffer slot);
//     vertex buffers sit at slot 30 - binding;
//     Compute shaders are kernels dispatched at their table row's local size on the same command buffer's compute encoder;
//   · swapchain images are registered with the NVN layer's present path (mtl_ext_tex), which shows a frame once g_ev reaches the value of the frame's last submit.
// Environment: DM_VK_LOG=1 logs object creation; DM_VK_CAPTURE=<dir> writes every SPIR-V module the game creates (sh_capture).
#define VK_NO_PROTOTYPES
#include "../../host/hle.h"
#include "../nvn/nvn_mtl.h"
#include "../nvn/nvn_dbnd.h"
#import "../nvn/host_msl.h"
#include "vk_spirv.h"
#include "../../../peanuts/host/bounded_row.h"   // r30: shader table rows are bounded, never getline-allocated whole
#include <vulkan/vulkan_core.h>
#include <vulkan/vulkan_vi.h>
#import <Metal/Metal.h>
#include <CommonCrypto/CommonDigest.h>
#include <CoreFoundation/CoreFoundation.h>
#include <math.h>
#include <stdlib.h>   /* r203 (03-4): arc4random propio, no de rebote */
#include <stdatomic.h>
#include <time.h>
#include <fcntl.h>   /* r199 (03-6/03-10): open O_NONBLOCK/O_NOFOLLOW */
#include <sys/stat.h>
#include <unistd.h>

int mtl_fps_target(void);   // nvn_mtl.m: 60, or 30 when the frame rate is halved
int mtl_link_active(void); int mtl_link_wait_tick(int vsyncs, uint64_t timeout_ns);   // nvn_mtl.m: whether the display link presents, and the wait for its ticks
void dm_vi_layer_crop(int c[4]);   // hle_vi.c: x, y, w, h the game last cropped its layer to (all 0 = none)

#define VLOG(...) LOG("[vk] " __VA_ARGS__)
/* r125 (02-5): el once de RED1 y g_log eran int pelados leidos/
 * escritos desde hilos guest distintos (carrera de datos, y el
 * aviso podia salir dos veces o ninguna); atomicos como el resto
 * de contadores. stdatomic ya esta incluido arriba. */
/* r160 (02-1): idem GL */
#define RED1(...) do { static _Atomic int once_; if (!atomic_load_explicit(&once_, memory_order_relaxed) && !atomic_exchange(&once_, 1)) { LOG("[vk] [RED] " __VA_ARGS__); } } while (0)
/* r152 (02-7): primeras 8 por sitio, para fallos que el guest puede repetir en bucle (creacion invalida, entry mala, comando desconocido reenviado por frame). */
/* r160 (02-2): fetch_add por repeticion para siempre; el int
 * envolvia tras miles de millones y el aviso resucitaba.
 * Cargar primero: pasado 8 no se toca el contador. */
#define RED8(...) do { static _Atomic int said_; if (atomic_load_explicit(&said_, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_, 1, memory_order_relaxed) < 8) { LOG("[vk] [RED] " __VA_ARGS__); } } while (0)
static _Atomic int g_log;
#define OLOG(...) do { if (atomic_load(&g_log)) VLOG(__VA_ARGS__); } while (0)

// VK: one Vulkan function, checked against its PFN_ type and registered in the host's import table under its own name
#define VK(name, ret, ...)                                                                       \
    static ret h_##name(__VA_ARGS__);                                                            \
    static const PFN_##name chk_##name __attribute__((unused)) = h_##name;                       \
    DM_REGISTER("swhle", hle_ent, e_##name, {#name, (void *)h_##name}); \
    static ret h_##name(__VA_ARGS__)
// VKB: the same, run on the thread's big host stack (hle_bigstack.c; register arguments only): for the functions that call into Metal on game threads, whose stacks can be small
#define VKB(name, ret, ...)                                                                      \
    static ret h_##name(__VA_ARGS__) __attribute__((used));                                      \
    static const PFN_##name chk_##name __attribute__((unused)) = h_##name;                       \
    extern const char h_##name##_bs[];                                                           \
    __asm__(".text\n.p2align 2\n.globl _h_" #name "_bs\n.private_extern _h_" #name "_bs\n_h_" #name "_bs:\n" \
            "    adrp x16, _h_" #name "@PAGE\n    add x16, x16, _h_" #name "@PAGEOFF\n    b _dm_bigstack_enter\n"); \
    DM_REGISTER("swhle", hle_ent, e_##name, {#name, (void *)h_##name##_bs}); \
    static ret h_##name(__VA_ARGS__)
// VK_ALIAS: register a promoted core or extension alias for an existing VK() entry point
#define VK_ALIAS(alias, target)                                                                  \
    static const PFN_##alias chk_##alias __attribute__((unused)) = h_##target;                   \
    DM_REGISTER("swhle", hle_ent, e_##alias, {#alias, (void *)h_##target})
// r208 (02-1): alias de un destino VKB: registrar h_<destino> saltaba el
// big-stack que el destino pide por llamar a Metal; el alias entra por su stub _bs
#define VK_ALIAS_BIG(alias, target)                                                              \
    static const PFN_##alias chk_##alias __attribute__((unused)) = h_##target;                   \
    DM_REGISTER("swhle", hle_ent, e_##alias, {#alias, (void *)h_##target##_bs})

static uint32_t umin(uint32_t a, uint32_t b) { return a < b ? a : b; }
static uint32_t umax(uint32_t a, uint32_t b) { return a > b ? a : b; }
static uint64_t umin64(uint64_t a, uint64_t b) { return a < b ? a : b; }
/* r132 (02): guest-en-sitio en Vulkan. Ningun puntero guest se
 * desreferencia en sitio: al entrar se copia acotado a memoria host
 * (plat_mem_read, copia por el kernel: desmapear a mitad no tumba el
 * host) y el cuerpo trabaja sobre la copia; los outs se devuelven con
 * plat_mem_write al salir (cleanup, tambien en retornos tempranos).
 * Copia ilegible o cuenta fuera de cota = error de la entrada, sin
 * tocar estado. Los handles host (device, buffer, set...) no son
 * memoria guest: son objetos del host devueltos al guest. */
typedef struct { void *guest; void *host; size_t n; int wb; void **slot; void *orig; } r132_snap_t;
static void r132_snap_done(r132_snap_t *s) {
    void *host = s->host;   /* r188 (02-7): s->host/guest/n releidos en guarda, writeback, RED y free, por copia guest */
    if (s->wb && s->guest && host && s->n && plat_mem_write((uint64_t)(uintptr_t)s->guest, host, s->n))
        RED1("guest out %p (%zu bytes) no longer writable: result not delivered", s->guest, s->n);
    if (s->slot) *s->slot = s->orig;
    free(host); s->host = NULL;
}
static int r132_snap_init(r132_snap_t *s, const void *g, size_t n, int wb, int copyin) {
    *s = (r132_snap_t){(void *)g, NULL, n, wb, NULL, NULL};
    if (!g) return 1;
    if (n > (256u << 20)) return 0;
    void *host = malloc(n ? n : 1);   /* no nulo con n=0 sigue no nulo en la copia; r188 (02-7): s->host releido en guarda, copia, memset y error */
    if (!host) return 0;
    s->host = host;
    if (copyin && n && plat_mem_read((uint64_t)(uintptr_t)g, host, n)) { free(host); s->host = NULL; return 0; }
    /* r133: con n=0 la copia de 1 byte quedaba sin inicializar en la
     * via copyin; un cuerpo que la mirara leia basura del heap. */
    if (!copyin || !n) memset(host, 0, n ? n : 1);
    return 1;
}
static int r132_snap_in(r132_snap_t *s, const void *g, size_t n) { return r132_snap_init(s, g, n, 0, 1); }
static int r132_snap_out(r132_snap_t *s, const void *g, size_t n) { return r132_snap_init(s, g, n, 1, 1); }
static int r132_snap_outz(r132_snap_t *s, const void *g, size_t n) { return r132_snap_init(s, g, n, 1, 0); }
/* Cuenta guest a bytes: -1 si pasada de la cota. */
static int64_t r132_bytes(uint64_t count, size_t elem, uint64_t max) {
    if (count > max) return -1;
    __uint128_t n = (__uint128_t)count * elem;
    return n > (256u << 20) ? -1 : (int64_t)n;
}
/* Cadena guest acotada: copia hasta el NUL o cap; sin NUL en la cota o
 * ilegible = fallo (nunca truncada en silencio para comparar). */
static int r132_snap_str(r132_snap_t *s, const char *g, size_t cap) {
    *s = (r132_snap_t){(void *)g, NULL, 0, 0, NULL, NULL};
    if (!g) return 1;
    char *host = malloc(cap);
    if (!host) return 0;
    size_t pos = 0;
    while (pos < cap) {
        size_t want = cap - pos > 64 ? 64 : cap - pos;
        if (plat_mem_read((uint64_t)(uintptr_t)g + pos, host + pos, want)) {
            size_t k = 0;
            while (k < want && !plat_mem_read((uint64_t)(uintptr_t)g + pos + k, host + pos + k, 1)) {
                if (!host[pos + k]) { s->host = host; s->n = pos + k + 1; return 1; }
                k++;
            }
            free(host); return 0;
        }
        for (size_t k = 0; k < want; k++) if (!host[pos + k]) { s->host = host; s->n = pos + k + 1; return 1; }
        pos += want;
    }
    free(host); return 0;
}
typedef struct { r132_snap_t *v; int n, cap, trunc, depth; } r132_list_t;   /* r270 (03-1): trunc/depth, ver r132_list_add_chain */
static void r132_list_done(r132_list_t *l) {
    for (int i = l->n - 1; i >= 0; i--) r132_snap_done(&l->v[i]);
    free(l->v); l->v = NULL; l->n = l->cap = l->trunc = l->depth = 0;   /* r270 (03-1) */
}
static int r132_list_push(r132_list_t *l, r132_snap_t *s) {
    int n = l->n, cap0 = l->cap; r132_snap_t *v0 = l->v;   /* r185 (02-1): l->n/cap/v releidos en guarda, realloc y alta por nodo copiado */
    if (n == cap0) {
        if (cap0 > 1073741823) { free(s->host); s->host = NULL; return 0; }   /* r189 (02-10): INT_MAX/2; 2*cap0 desbordaba int */
        int cap = cap0 ? 2 * cap0 : 8;
        r132_snap_t *v = realloc(v0, (size_t)cap * sizeof *v);
        if (!v) { free(s->host); s->host = NULL; return 0; }
        l->v = v0 = v; l->cap = cap;
    }
    v0[n] = *s; l->n = n + 1; return 1;
}
/* Copia *slot (campo puntero dentro de una copia host) y lo sustituye
 * por la copia; al salir se restaura el valor guest antes de que la
 * copia padre se devuelva, para no escribir direcciones host al guest. */
static int r132_list_add(r132_list_t *l, void **slot, size_t n, int wb) {
    if (!slot || !*slot) return 1;
    /* r133: con n=0 el slot conservaba el puntero guest y un cuerpo
     * que solo mirara no-nulo (o leyera el primer elemento pese a la
     * cuenta 0) lo desreferenciaba en sitio. Sustituir por un dummy
     * host a cero, restaurado al salir, sin writeback. */
    if (!n) wb = 0;
    r132_snap_t s;
    if (!r132_snap_init(&s, *slot, n, wb, 1)) return 0;
    s.slot = slot; s.orig = *slot;
    if (!r132_list_push(l, &s)) return 0;
    *slot = s.host; return 1;
}
static int r132_list_add_str(r132_list_t *l, const char **slot, size_t cap) {
    if (!slot || !*slot) return 1;
    r132_snap_t s;
    if (!r132_snap_str(&s, *slot, cap)) return 0;
    s.slot = (void **)slot; s.orig = (void *)*slot;
    if (!r132_list_push(l, &s)) return 0;
    *slot = s.host; return 1;
}
/* Array de nombres guest: el array y cada cadena. */
static int r132_list_add_names(r132_list_t *l, const char *const **slot, uint32_t count) {
    if (!slot || !*slot) return 1;
    if (!count) return r132_list_add(l, (void **)slot, 0, 0);   /* r133: dummy host, no el array guest */
    if (count > 4096) return 0;
    if (!r132_list_add(l, (void **)slot, (size_t)count * sizeof(char *), 0)) return 0;
    const char **names = (const char **)*slot;
    for (uint32_t i = 0; i < count; i++)
        if (!r132_list_add_str(l, &names[i], 4096)) return 0;
    return 1;
}
/* Tamano de cada struct pNext que el codigo lee o escribe; una
 * desconocida solo se mira por sType/pNext (base). */
static size_t r132_pnext_size(VkStructureType t) {
    switch (t) {
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2: return sizeof(VkPhysicalDeviceFeatures2);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES: return sizeof(VkPhysicalDeviceVulkan11Features);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES: return sizeof(VkPhysicalDeviceVulkan12Features);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES: return sizeof(VkPhysicalDeviceVulkan13Features);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MULTIVIEW_FEATURES: return sizeof(VkPhysicalDeviceMultiviewFeatures);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VARIABLE_POINTERS_FEATURES: return sizeof(VkPhysicalDeviceVariablePointersFeatures);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROTECTED_MEMORY_FEATURES: return sizeof(VkPhysicalDeviceProtectedMemoryFeatures);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SAMPLER_YCBCR_CONVERSION_FEATURES: return sizeof(VkPhysicalDeviceSamplerYcbcrConversionFeatures);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_DRAW_PARAMETERS_FEATURES: return sizeof(VkPhysicalDeviceShaderDrawParametersFeatures);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTENDED_DYNAMIC_STATE_FEATURES_EXT: return sizeof(VkPhysicalDeviceExtendedDynamicStateFeaturesEXT);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTENDED_DYNAMIC_STATE_2_FEATURES_EXT: return sizeof(VkPhysicalDeviceExtendedDynamicState2FeaturesEXT);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_4444_FORMATS_FEATURES_EXT: return sizeof(VkPhysicalDevice4444FormatsFeaturesEXT);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SYNCHRONIZATION_2_FEATURES: return sizeof(VkPhysicalDeviceSynchronization2Features);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DYNAMIC_RENDERING_FEATURES: return sizeof(VkPhysicalDeviceDynamicRenderingFeatures);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_PROPERTIES: return sizeof(VkPhysicalDeviceVulkan11Properties);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_PROPERTIES: return sizeof(VkPhysicalDeviceVulkan12Properties);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_PROPERTIES: return sizeof(VkPhysicalDeviceVulkan13Properties);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ID_PROPERTIES: return sizeof(VkPhysicalDeviceIDProperties);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MULTIVIEW_PROPERTIES: return sizeof(VkPhysicalDeviceMultiviewProperties);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MAINTENANCE_3_PROPERTIES: return sizeof(VkPhysicalDeviceMaintenance3Properties);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_POINT_CLIPPING_PROPERTIES: return sizeof(VkPhysicalDevicePointClippingProperties);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROTECTED_MEMORY_PROPERTIES: return sizeof(VkPhysicalDeviceProtectedMemoryProperties);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_PROPERTIES: return sizeof(VkPhysicalDeviceSubgroupProperties);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PUSH_DESCRIPTOR_PROPERTIES_KHR: return sizeof(VkPhysicalDevicePushDescriptorPropertiesKHR);
    case VK_STRUCTURE_TYPE_MEMORY_DEDICATED_REQUIREMENTS: return sizeof(VkMemoryDedicatedRequirements);
    case VK_STRUCTURE_TYPE_EXTERNAL_IMAGE_FORMAT_PROPERTIES: return sizeof(VkExternalImageFormatProperties);
    case VK_STRUCTURE_TYPE_FORMAT_PROPERTIES_3: return sizeof(VkFormatProperties3);
    case VK_STRUCTURE_TYPE_SHARED_PRESENT_SURFACE_CAPABILITIES_KHR: return sizeof(VkSharedPresentSurfaceCapabilitiesKHR);
    case VK_STRUCTURE_TYPE_IMAGE_FORMAT_LIST_CREATE_INFO: return sizeof(VkImageFormatListCreateInfo);
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO: return sizeof(VkPhysicalDeviceExternalImageFormatInfo);
    case VK_STRUCTURE_TYPE_EXPORT_MEMORY_ALLOCATE_INFO: return sizeof(VkExportMemoryAllocateInfo);
    case VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_FLAGS_INFO: return sizeof(VkMemoryAllocateFlagsInfo);
    case VK_STRUCTURE_TYPE_MEMORY_OPAQUE_CAPTURE_ADDRESS_ALLOCATE_INFO: return sizeof(VkMemoryOpaqueCaptureAddressAllocateInfo);
    case VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_BUFFER_CREATE_INFO: return sizeof(VkExternalMemoryBufferCreateInfo);
    case VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO: return sizeof(VkExternalMemoryImageCreateInfo);
    case VK_STRUCTURE_TYPE_SAMPLER_YCBCR_CONVERSION_INFO: return sizeof(VkSamplerYcbcrConversionInfo);
    case VK_STRUCTURE_TYPE_SAMPLER_CUSTOM_BORDER_COLOR_CREATE_INFO_EXT: return sizeof(VkSamplerCustomBorderColorCreateInfoEXT);
    case VK_STRUCTURE_TYPE_SAMPLER_REDUCTION_MODE_CREATE_INFO: return sizeof(VkSamplerReductionModeCreateInfo);
    case VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO: return sizeof(VkPipelineRenderingCreateInfo);
    case VK_STRUCTURE_TYPE_EXPORT_FENCE_CREATE_INFO: return sizeof(VkExportFenceCreateInfo);
    case VK_STRUCTURE_TYPE_EXPORT_SEMAPHORE_CREATE_INFO: return sizeof(VkExportSemaphoreCreateInfo);
    case VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO: return sizeof(VkSemaphoreTypeCreateInfo);
    case VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO: return sizeof(VkMemoryDedicatedAllocateInfo);
    case VK_STRUCTURE_TYPE_DEVICE_GROUP_DEVICE_CREATE_INFO: return sizeof(VkDeviceGroupDeviceCreateInfo);
    case VK_STRUCTURE_TYPE_VALIDATION_FEATURES_EXT: return sizeof(VkValidationFeaturesEXT);
    case VK_STRUCTURE_TYPE_VALIDATION_FLAGS_EXT: return sizeof(VkValidationFlagsEXT);
    default: return sizeof(VkBaseOutStructure);
    }
}
/* Cadena pNext guest entera a copias host enlazadas (cota 64, como los
 * bucles que la recorren); wb devuelve cada nodo conocido a su sitio. */
static int r132_list_add_chain(r132_list_t *l, void **slot, int wb) {
    if (!slot || !*slot) return 1;
    void *guest = *slot;
    void **link = slot;
    for (int i = 0; i < 64 && guest; i++) {
        VkBaseOutStructure base;
        if (plat_mem_read((uint64_t)(uintptr_t)guest, &base, sizeof base)) return 0;
        /* r270 (03-1): la recursion de Features2 de abajo volvia a
         * copiar la misma cadena que este bucle sigue: una cadena de
         * Features2 costaba copias exponenciales (2^n) y recursion
         * sin cota antes de que check_feature_chain viera nada. Un
         * nodo guest ya copiado se enlaza a su copia, no se recopia. */
        int ya = 0;
        for (int j = 0; j < l->n; j++) if (l->v[j].orig == guest && l->v[j].host) {
            *link = l->v[j].host; link = (void **)&((VkBaseOutStructure *)l->v[j].host)->pNext; ya = 1; break;
        }
        if (ya) { guest = base.pNext; continue; }
        r132_snap_t s; VkStructureType stype = base.sType;   /* r185 (02-2): base.sType y s.host releidos en cada rama de la cadena pNext */
        if (!r132_snap_init(&s, guest, r132_pnext_size(stype), wb, 1)) return 0;
        s.slot = link; s.orig = guest;
        if (!r132_list_push(l, &s)) return 0;
        void *host = s.host;   /* r185 (02-2) */
        *link = host;
        if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2) {
            if (l->depth >= 8) { l->trunc = 1; ((VkPhysicalDeviceFeatures2 *)host)->pNext = NULL; }   /* r270 (03-1) */
            else { l->depth++; int ok = r132_list_add_chain(l, (void **)&((VkPhysicalDeviceFeatures2 *)host)->pNext, wb); l->depth--; if (!ok) return 0; }
        }
        if (stype == VK_STRUCTURE_TYPE_IMAGE_FORMAT_LIST_CREATE_INFO) {
            VkImageFormatListCreateInfo *x = host;
            if (x->viewFormatCount > 4096 ||
                !r132_list_add(l, (void **)&x->pViewFormats, (size_t)x->viewFormatCount * sizeof(VkFormat), 0)) return 0;
        }
        if (stype == VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO) {
            VkPipelineRenderingCreateInfo *x = host;
            if (x->colorAttachmentCount > 64 ||
                !r132_list_add(l, (void **)&x->pColorAttachmentFormats, (size_t)x->colorAttachmentCount * sizeof(VkFormat), 0)) return 0;
        }
        /* customBorderColor es valor en el struct, no puntero */
        if (stype == VK_STRUCTURE_TYPE_DEVICE_GROUP_DEVICE_CREATE_INFO) {
            VkDeviceGroupDeviceCreateInfo *x = host;
            if (x->physicalDeviceCount > 64 ||
                !r132_list_add(l, (void **)&x->pPhysicalDevices, (size_t)x->physicalDeviceCount * sizeof(VkPhysicalDevice), 0)) return 0;
        }
        guest = base.pNext;
        link = (void **)&((VkBaseOutStructure *)host)->pNext;   /* r185 (02-2) */
    }
    /* r194 (02-1): pasada la cota de 64 se cortaba la copia en
     * silencio: una cadena legitima larga o un ciclo perdia
     * nodos sin rastro. El corte queda, dicho una vez. */
    if (guest) { *link = NULL; l->trunc = 1; RED1("pNext chain past 64 nodes: the rest is not copied"); }   /* r270 (03-1): el corte se senala; quien aprueba (vkCreateDevice) no aprueba lo no copiado */
    return 1;
}

// ---------- Formats ----------
enum { K_COLOR, K_INT, K_DEPTH, K_DS, K_STENCIL, K_BLOCK };
typedef struct { VkFormat vk; MTLPixelFormat pf; MTLVertexFormat vf; uint8_t bytes, bw, bh, kind, conv; } fmt_t;   // bytes per texel, or per block (bw x bh) for compressed formats; conv: see FX
#define FC(v, p, x, b) {VK_FORMAT_##v, MTLPixelFormat##p, MTLVertexFormat##x, b, 1, 1, K_COLOR}
#define FI(v, p, x, b) {VK_FORMAT_##v, MTLPixelFormat##p, MTLVertexFormat##x, b, 1, 1, K_INT}
#define FD(v, p, b, k) {VK_FORMAT_##v, MTLPixelFormat##p, MTLVertexFormatInvalid, b, 1, 1, k}
#define FB(v, p, b, w, h) {VK_FORMAT_##v, MTLPixelFormat##p, MTLVertexFormatInvalid, b, w, h, K_BLOCK}
#define FV(v, x, b) {VK_FORMAT_##v, MTLPixelFormatInvalid, MTLVertexFormat##x, b, 1, 1, K_COLOR}
// Packed formats Metal has no texture for: the texture is the wider format and the host unpacks the texels into it (conv_unpack for linear images the CPU fills
// through their memory, GPU compute conv_b2i / conv_i2b for buffer <-> image copies). Super Mario 3D All-Stars' Super Mario 64 keeps its N64 textures so, R4G4 among them
enum { CV_NONE, CV_R4G4, CV_B4G4R4A4, CV_B5G6R5, CV_B5G5R5A1, CV_A4R4G4B4, CV_A4B4G4R4, CV_D24 };
#define FX(v, p, b, c) {VK_FORMAT_##v, MTLPixelFormat##p, MTLVertexFormatInvalid, b, 1, 1, K_COLOR, c}
#define FDX(v, p, b, k, c) {VK_FORMAT_##v, MTLPixelFormat##p, MTLVertexFormatInvalid, b, 1, 1, k, c}
static const fmt_t g_fmts[] = {
    FC(R8_UNORM, R8Unorm, UCharNormalized, 1), FC(R8_SNORM, R8Snorm, CharNormalized, 1), FI(R8_UINT, R8Uint, UChar, 1), FI(R8_SINT, R8Sint, Char, 1),
    FC(R8G8_UNORM, RG8Unorm, UChar2Normalized, 2), FC(R8G8_SNORM, RG8Snorm, Char2Normalized, 2), FI(R8G8_UINT, RG8Uint, UChar2, 2), FI(R8G8_SINT, RG8Sint, Char2, 2),
    FC(R8G8B8A8_UNORM, RGBA8Unorm, UChar4Normalized, 4), FC(R8G8B8A8_SNORM, RGBA8Snorm, Char4Normalized, 4), FI(R8G8B8A8_UINT, RGBA8Uint, UChar4, 4),
    FI(R8G8B8A8_SINT, RGBA8Sint, Char4, 4), FC(R8G8B8A8_SRGB, RGBA8Unorm_sRGB, Invalid, 4),
    FC(B8G8R8A8_UNORM, BGRA8Unorm, UChar4Normalized_BGRA, 4), FC(B8G8R8A8_SRGB, BGRA8Unorm_sRGB, Invalid, 4),
    FC(A8B8G8R8_UNORM_PACK32, RGBA8Unorm, UChar4Normalized, 4), FC(A8B8G8R8_SRGB_PACK32, RGBA8Unorm_sRGB, Invalid, 4),
    FC(A2B10G10R10_UNORM_PACK32, RGB10A2Unorm, UInt1010102Normalized, 4), FI(A2B10G10R10_UINT_PACK32, RGB10A2Uint, Invalid, 4),
    FC(B10G11R11_UFLOAT_PACK32, RG11B10Float, FloatRG11B10, 4), FC(E5B9G9R9_UFLOAT_PACK32, RGB9E5Float, FloatRGB9E5, 4),
    FC(R5G6B5_UNORM_PACK16, B5G6R5Unorm, Invalid, 2), FC(A1R5G5B5_UNORM_PACK16, BGR5A1Unorm, Invalid, 2), FC(R5G5B5A1_UNORM_PACK16, A1BGR5Unorm, Invalid, 2),
    FC(R4G4B4A4_UNORM_PACK16, ABGR4Unorm, Invalid, 2),   // Metal names a packed format's components from the low bits, Vulkan from the high bits
    FX(R4G4_UNORM_PACK8, RG8Unorm, 1, CV_R4G4), FX(B4G4R4A4_UNORM_PACK16, RGBA8Unorm, 2, CV_B4G4R4A4), FX(B5G6R5_UNORM_PACK16, RGBA8Unorm, 2, CV_B5G6R5),
    FX(B5G5R5A1_UNORM_PACK16, RGBA8Unorm, 2, CV_B5G5R5A1),
    FC(R16_UNORM, R16Unorm, UShortNormalized, 2), FC(R16_SNORM, R16Snorm, ShortNormalized, 2), FI(R16_UINT, R16Uint, UShort, 2), FI(R16_SINT, R16Sint, Short, 2),
    FC(R16_SFLOAT, R16Float, Half, 2),
    FC(R16G16_UNORM, RG16Unorm, UShort2Normalized, 4), FC(R16G16_SNORM, RG16Snorm, Short2Normalized, 4), FI(R16G16_UINT, RG16Uint, UShort2, 4),
    FI(R16G16_SINT, RG16Sint, Short2, 4), FC(R16G16_SFLOAT, RG16Float, Half2, 4),
    FC(R16G16B16A16_UNORM, RGBA16Unorm, UShort4Normalized, 8), FC(R16G16B16A16_SNORM, RGBA16Snorm, Short4Normalized, 8),
    FI(R16G16B16A16_UINT, RGBA16Uint, UShort4, 8), FI(R16G16B16A16_SINT, RGBA16Sint, Short4, 8), FC(R16G16B16A16_SFLOAT, RGBA16Float, Half4, 8),
    FI(R32_UINT, R32Uint, UInt, 4), FI(R32_SINT, R32Sint, Int, 4), FC(R32_SFLOAT, R32Float, Float, 4),
    FI(R32G32_UINT, RG32Uint, UInt2, 8), FI(R32G32_SINT, RG32Sint, Int2, 8), FC(R32G32_SFLOAT, RG32Float, Float2, 8),
    FI(R32G32B32_UINT, Invalid, UInt3, 12), FI(R32G32B32_SINT, Invalid, Int3, 12), FC(R32G32B32_SFLOAT, Invalid, Float3, 12),
    FI(R32G32B32A32_UINT, RGBA32Uint, UInt4, 16), FI(R32G32B32A32_SINT, RGBA32Sint, Int4, 16), FC(R32G32B32A32_SFLOAT, RGBA32Float, Float4, 16),
    FD(D16_UNORM, Depth16Unorm, 2, K_DEPTH), FDX(X8_D24_UNORM_PACK32, Depth32Float, 4, K_DEPTH, CV_D24), FD(D32_SFLOAT, Depth32Float, 4, K_DEPTH),
    FD(S8_UINT, Stencil8, 1, K_STENCIL), FDX(D24_UNORM_S8_UINT, Depth32Float_Stencil8, 4, K_DS, CV_D24), FD(D32_SFLOAT_S8_UINT, Depth32Float_Stencil8, 8, K_DS),
    FB(BC1_RGB_UNORM_BLOCK, BC1_RGBA, 8, 4, 4), FB(BC1_RGB_SRGB_BLOCK, BC1_RGBA_sRGB, 8, 4, 4), FB(BC1_RGBA_UNORM_BLOCK, BC1_RGBA, 8, 4, 4),
    FB(BC1_RGBA_SRGB_BLOCK, BC1_RGBA_sRGB, 8, 4, 4), FB(BC2_UNORM_BLOCK, BC2_RGBA, 16, 4, 4), FB(BC2_SRGB_BLOCK, BC2_RGBA_sRGB, 16, 4, 4),
    FB(BC3_UNORM_BLOCK, BC3_RGBA, 16, 4, 4), FB(BC3_SRGB_BLOCK, BC3_RGBA_sRGB, 16, 4, 4), FB(BC4_UNORM_BLOCK, BC4_RUnorm, 8, 4, 4),
    FB(BC4_SNORM_BLOCK, BC4_RSnorm, 8, 4, 4), FB(BC5_UNORM_BLOCK, BC5_RGUnorm, 16, 4, 4), FB(BC5_SNORM_BLOCK, BC5_RGSnorm, 16, 4, 4),
    FB(BC6H_UFLOAT_BLOCK, BC6H_RGBUfloat, 16, 4, 4), FB(BC6H_SFLOAT_BLOCK, BC6H_RGBFloat, 16, 4, 4), FB(BC7_UNORM_BLOCK, BC7_RGBAUnorm, 16, 4, 4),
    FB(BC7_SRGB_BLOCK, BC7_RGBAUnorm_sRGB, 16, 4, 4),
    FB(ETC2_R8G8B8_UNORM_BLOCK, ETC2_RGB8, 8, 4, 4), FB(ETC2_R8G8B8_SRGB_BLOCK, ETC2_RGB8_sRGB, 8, 4, 4),
    FB(ETC2_R8G8B8A1_UNORM_BLOCK, ETC2_RGB8A1, 8, 4, 4), FB(ETC2_R8G8B8A1_SRGB_BLOCK, ETC2_RGB8A1_sRGB, 8, 4, 4),
    FB(ETC2_R8G8B8A8_UNORM_BLOCK, EAC_RGBA8, 16, 4, 4), FB(ETC2_R8G8B8A8_SRGB_BLOCK, EAC_RGBA8_sRGB, 16, 4, 4),
    FB(EAC_R11_UNORM_BLOCK, EAC_R11Unorm, 8, 4, 4), FB(EAC_R11_SNORM_BLOCK, EAC_R11Snorm, 8, 4, 4),
    FB(EAC_R11G11_UNORM_BLOCK, EAC_RG11Unorm, 16, 4, 4), FB(EAC_R11G11_SNORM_BLOCK, EAC_RG11Snorm, 16, 4, 4),
    FB(ASTC_4x4_UNORM_BLOCK, ASTC_4x4_LDR, 16, 4, 4), FB(ASTC_4x4_SRGB_BLOCK, ASTC_4x4_sRGB, 16, 4, 4),
    FB(ASTC_5x4_UNORM_BLOCK, ASTC_5x4_LDR, 16, 5, 4), FB(ASTC_5x4_SRGB_BLOCK, ASTC_5x4_sRGB, 16, 5, 4),
    FB(ASTC_5x5_UNORM_BLOCK, ASTC_5x5_LDR, 16, 5, 5), FB(ASTC_5x5_SRGB_BLOCK, ASTC_5x5_sRGB, 16, 5, 5),
    FB(ASTC_6x5_UNORM_BLOCK, ASTC_6x5_LDR, 16, 6, 5), FB(ASTC_6x5_SRGB_BLOCK, ASTC_6x5_sRGB, 16, 6, 5),
    FB(ASTC_6x6_UNORM_BLOCK, ASTC_6x6_LDR, 16, 6, 6), FB(ASTC_6x6_SRGB_BLOCK, ASTC_6x6_sRGB, 16, 6, 6),
    FB(ASTC_8x5_UNORM_BLOCK, ASTC_8x5_LDR, 16, 8, 5), FB(ASTC_8x5_SRGB_BLOCK, ASTC_8x5_sRGB, 16, 8, 5),
    FB(ASTC_8x6_UNORM_BLOCK, ASTC_8x6_LDR, 16, 8, 6), FB(ASTC_8x6_SRGB_BLOCK, ASTC_8x6_sRGB, 16, 8, 6),
    FB(ASTC_8x8_UNORM_BLOCK, ASTC_8x8_LDR, 16, 8, 8), FB(ASTC_8x8_SRGB_BLOCK, ASTC_8x8_sRGB, 16, 8, 8),
    FB(ASTC_10x5_UNORM_BLOCK, ASTC_10x5_LDR, 16, 10, 5), FB(ASTC_10x5_SRGB_BLOCK, ASTC_10x5_sRGB, 16, 10, 5),
    FB(ASTC_10x6_UNORM_BLOCK, ASTC_10x6_LDR, 16, 10, 6), FB(ASTC_10x6_SRGB_BLOCK, ASTC_10x6_sRGB, 16, 10, 6),
    FB(ASTC_10x8_UNORM_BLOCK, ASTC_10x8_LDR, 16, 10, 8), FB(ASTC_10x8_SRGB_BLOCK, ASTC_10x8_sRGB, 16, 10, 8),
    FB(ASTC_10x10_UNORM_BLOCK, ASTC_10x10_LDR, 16, 10, 10), FB(ASTC_10x10_SRGB_BLOCK, ASTC_10x10_sRGB, 16, 10, 10),
    FB(ASTC_12x10_UNORM_BLOCK, ASTC_12x10_LDR, 16, 12, 10), FB(ASTC_12x10_SRGB_BLOCK, ASTC_12x10_sRGB, 16, 12, 10),
    FB(ASTC_12x12_UNORM_BLOCK, ASTC_12x12_LDR, 16, 12, 12), FB(ASTC_12x12_SRGB_BLOCK, ASTC_12x12_sRGB, 16, 12, 12),
    // Vertex-only formats: integers read as unnormalized floats (USCALED / SSCALED, Metal converts the integer formats to the shader's float type) and three components.
    // Super Mario Galaxy's GX vertex data is mostly these (positions as R16G16B16_SSCALED, colours as R8G8B8A8_USCALED…)
    FV(R8_USCALED, UChar, 1), FV(R8_SSCALED, Char, 1), FV(R8G8_USCALED, UChar2, 2), FV(R8G8_SSCALED, Char2, 2),
    FV(R8G8B8_UNORM, UChar3Normalized, 3), FV(R8G8B8_SNORM, Char3Normalized, 3), FV(R8G8B8_USCALED, UChar3, 3), FV(R8G8B8_SSCALED, Char3, 3),
    FV(R8G8B8_UINT, UChar3, 3), FV(R8G8B8_SINT, Char3, 3), FV(R8G8B8A8_USCALED, UChar4, 4), FV(R8G8B8A8_SSCALED, Char4, 4),
    FV(R16_USCALED, UShort, 2), FV(R16_SSCALED, Short, 2), FV(R16G16_USCALED, UShort2, 4), FV(R16G16_SSCALED, Short2, 4),
    FV(R16G16B16_UNORM, UShort3Normalized, 6), FV(R16G16B16_SNORM, Short3Normalized, 6), FV(R16G16B16_USCALED, UShort3, 6), FV(R16G16B16_SSCALED, Short3, 6),
    FV(R16G16B16_UINT, UShort3, 6), FV(R16G16B16_SINT, Short3, 6), FV(R16G16B16_SFLOAT, Half3, 6),
    FV(R16G16B16A16_USCALED, UShort4, 8), FV(R16G16B16A16_SSCALED, Short4, 8),
    FV(A2B10G10R10_SNORM_PACK32, Int1010102Normalized, 4),
};
static const fmt_t *g_fmt_by[VK_FORMAT_ASTC_12x12_SRGB_BLOCK + 1];
// VK_EXT_4444_formats: enum values are 1000340000 and up, past the dense table above indexed by VkFormat.
// Metal names packed components from the low bits and Vulkan from the high bits (MTLPixelFormatABGR4Unorm reads 0x4321 as R 4, G 3, B 2, A 1), so
// R4G4B4A4 matches ABGR4Unorm while A4R4G4B4 and A4B4G4R4 (alpha high) have no Metal equivalent. Both map to RGBA8Unorm over 2-byte guest texels,
// keeping Vulkan's RGBA channel order so sampling, blending, clears and color-attachment writes all agree.
static const fmt_t g_fmts_ext[] = {
    FX(A4R4G4B4_UNORM_PACK16, RGBA8Unorm, 2, CV_A4R4G4B4),   // A 15:12, R 11:8, G 7:4, B 3:0
    FX(A4B4G4R4_UNORM_PACK16, RGBA8Unorm, 2, CV_A4B4G4R4),   // A 15:12, B 11:8, G 7:4, R 3:0
};
static void fmt_init(void) { for (size_t i = 0; i < sizeof g_fmts / sizeof *g_fmts; i++) g_fmt_by[g_fmts[i].vk] = &g_fmts[i]; }
static const fmt_t *fmt_of(VkFormat f) {
    static pthread_once_t once = PTHREAD_ONCE_INIT; pthread_once(&once, fmt_init);
    if ((unsigned)f < sizeof g_fmt_by / sizeof *g_fmt_by) return g_fmt_by[f];
    for (size_t i = 0; i < sizeof g_fmts_ext / sizeof *g_fmts_ext; i++) if (g_fmts_ext[i].vk == f) return &g_fmts_ext[i];
    return NULL;
}
static int fmt_has_depth(const fmt_t *f) { int kind = f ? f->kind : -1; return kind == K_DEPTH || kind == K_DS; }   /* r186 (02-1): f->kind dos veces por consulta */
static int fmt_has_stencil(const fmt_t *f) { int kind = f ? f->kind : -1; return kind == K_STENCIL || kind == K_DS; }
static int fmt_is_signed_int(const fmt_t *f) {
    if (!f || f->kind != K_INT) return 0;
    switch (f->vk) {
    case VK_FORMAT_R8_SINT: case VK_FORMAT_R8G8_SINT: case VK_FORMAT_R8G8B8A8_SINT: case VK_FORMAT_R16_SINT: case VK_FORMAT_R16G16_SINT: case VK_FORMAT_R16G16B16A16_SINT:
    case VK_FORMAT_R32_SINT: case VK_FORMAT_R32G32_SINT: case VK_FORMAT_R32G32B32_SINT: case VK_FORMAT_R32G32B32A32_SINT: return 1;
    default: return 0;
    }
}
// VkClearColorValue is a union whose member the cleared format names: int32 for a signed integer format, uint32 for an unsigned one, float32 for every other. Metal takes
// doubles and converts them to the attachment's type, so the member must be read as its own type (a uint32 above INT32_MAX saturates a signed attachment)
static MTLClearColor fmt_clear_color(const fmt_t *f, const VkClearColorValue *v) {
    if (fmt_is_signed_int(f)) return MTLClearColorMake(v->int32[0], v->int32[1], v->int32[2], v->int32[3]);
    if (f && f->kind == K_INT) return MTLClearColorMake(v->uint32[0], v->uint32[1], v->uint32[2], v->uint32[3]);   /* r186 (02-1): kind ya mirado en fmt_is_signed_int; sin tocar, el switch de vk manda */
    /* r190 (02-6): clear float NaN/infinito crudo a
     * MTLClearColor (la profundidad ya se acotaba, r57; el
     * clear GL sanea con fin_f). NaN a cero, infinito acotado
     * como fin_f, sin tocar valores finitos. */
    double c[4];
    /* r197 (02-10): isfinite se pliega a cierto con
     * finite-math-only y el NaN llegaba a MTLClearColor;
     * test de bits como fin_f de GL. */
    for (int i = 0; i < 4; i++) { float x = v->float32[i]; uint32_t xb; memcpy(&xb, &x, 4); c[i] = (xb & 0x7fffffffu) < 0x7f800000u ? x : (xb & 0x7fffffffu) == 0x7f800000u ? (xb >> 31 ? -1e30 : 1e30) : 0; }
    return MTLClearColorMake(c[0], c[1], c[2], c[3]);
}

static double clear_depth_of(float d) { uint32_t b; memcpy(&b, &d, 4); return (b & 0x7fffffffu) > 0x7f800000u || d > 1 ? 1 : d < 0 ? 0 : d; }   /* r57: guest clear depth raw into clearDepth; GL/NVN clamp theirs, Metal takes [0,1] and NaN is undefined; r197 (02-10): d != d se borra con finite-math-only */
/* r198 (02-5/02-6): el resto de isfinite de VK (sampler,
 * prioridad de cola, viewport, depth bias, blend, estado
 * dinamico) por bits, como el clear de r197 (02-10): con
 * finite-math-only se pliega a cierto y el NaN/infinito
 * llegaba al descriptor/setViewport/setBlendColor. El CI
 * prohibe el flag, pero la guarda no debe depender de eso. */
static int fin_fl(float x) { uint32_t b; memcpy(&b, &x, 4); return (b & 0x7fffffffu) < 0x7f800000u; }
// ---------- Device-wide state ----------
static id<MTLDevice> g_dev;
static id<MTLCommandQueue> g_q;
static id<MTLSharedEvent> g_ev;                 // signalled with ++g_ev_val at the end of every submit
static id<MTLDepthStencilState> g_dss_off;      // pipelines without depth / stencil
static MTLReadWriteTextureTier g_rw_tex_tier;
static MTLArgumentBuffersTier g_ab_tier;
static NSUInteger g_ab_sampler_limit;
static uint64_t g_ev_val;                       // under g_qmu
static _Atomic uint64_t g_done;                 // highest value whose command buffer has completed

// r24: classic-Metal device lost. NVN already stops presents and tells the
// front end on AccessRevoked; VK/GL only logged the first errors and left a
// frozen picture with fences advancing. Weak import: unit tests that link
// this layer without a front end (or nvn_mtl.m's weak default) still link.
__attribute__((weak_import)) void front_gpu_lost(void);   /* r128 (02-2): como promete el comentario de arriba */
/* r173 (02-1, sospecha): mtl_depth_bounds_hw se llamaba en pre_draw
 * sin declaracion ni definicion en todo el arbol (solo los dos usos);
 * si las cabeceras reunidas en CI tampoco lo declaran/definen, era
 * declaracion implicita y simbolo sin resolver al enlazar. Weak
 * import como front_gpu_lost: si el backend lo aporta, se usa igual;
 * si no, pre_draw cae al camino documentado en nvn_dbnd.h para una
 * GPU sin el test (dibujar como antes de aplicarlo). */
__attribute__((weak_import)) int mtl_depth_bounds_hw(void);
static _Atomic int g_vk_gpu_lost;
static int vk_gpu_err_revoked(NSError *e, int depth) {
    if (!e || depth > 3) return 0;
    if ([e.domain isEqualToString:MTLCommandBufferErrorDomain] &&
        (e.code == MTLCommandBufferErrorAccessRevoked ||
         e.code == MTLCommandBufferErrorDeviceRemoved))
        return 1;
    for (NSError *u in e.underlyingErrors)
        if (vk_gpu_err_revoked(u, depth + 1)) return 1;
    return 0;
}
static void vk_gpu_lost_check(NSError *e) {
    if (atomic_load(&g_vk_gpu_lost) || !vk_gpu_err_revoked(e, 0) || atomic_exchange(&g_vk_gpu_lost, 1)) return;   /* r162 (02-5) */
    LOG("[vk] [RED] GPU access revoked/device removed: no more GPU work will run");
    if (front_gpu_lost) front_gpu_lost();
}
static pthread_mutex_t g_qmu = PTHREAD_MUTEX_INITIALIZER, g_done_mu = PTHREAD_MUTEX_INITIALIZER, g_mem_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_pres_mu = PTHREAD_MUTEX_INITIALIZER;   /* r231 (02-2): present serializado antes de la puerta, como NVN */
static pthread_cond_t g_done_cv = PTHREAD_COND_INITIALIZER;
static _Atomic uint64_t g_n_draw, g_n_pass, g_n_submit, g_n_copy, g_n_pso, g_n_disp, g_n_skip, g_n_skip_disp, g_n_comp_enc, g_mem_bytes;   // skipped draws / dispatches, and compute encoders created
/* r43: los límites que el propio device anuncia (maxMemoryAllocationCount 4096, heap de 3 GiB,
 * maxSamplerAllocationCount 4000) no se aplicaban: vkAllocateMemory/vkCreateSampler en bucle
 * acumulaban objetos y buffers Metal hasta jetsam en vez de devolver OUT_OF_DEVICE_MEMORY como el
 * driver real. Reserva atómica al crear, liberada al destruir; el uso normal ni se acerca. */
#define VK_HEAP_BYTES (3ull << 30)
static _Atomic uint64_t g_mem_reserved;
static _Atomic uint32_t g_mem_allocs, g_samplers_live;
static _Atomic uint64_t g_desc_live, g_desc_sets_live;   /* r43: descriptores vivos totales (desc_t 32 B) */
static int vk_claim(_Atomic uint32_t *counter, uint32_t max) {
    uint32_t cur = atomic_load(counter);
    for (;;) {
        if (cur >= max) return 0;
        if (atomic_compare_exchange_weak(counter, &cur, cur + 1)) return 1;
    }
}
static int vk_claim_n(_Atomic uint64_t *counter, uint64_t max, uint64_t n) {
    uint64_t cur = atomic_load(counter);
    for (;;) {
        if (cur > max || n > max - cur) return 0;
        if (atomic_compare_exchange_weak(counter, &cur, cur + n)) return 1;
    }
}
static _Atomic uint64_t g_n_resume;   // render encoders that resumed a split pass (t_vk_fan)
static _Atomic uint32_t g_fan_pipes;   // triangle-fan pipelines created: until there is one, no command buffer is scanned for fans (fan_prepare)
static pthread_mutex_t g_ab_sampler_mu = PTHREAD_MUTEX_INITIALIZER;
static NSUInteger g_ab_sampler_count;
@interface PnVkSamplerMetal : NSObject
@property (nonatomic, strong) MTLSamplerDescriptor *descriptor;
@property (nonatomic, strong) id<MTLSamplerState> state;
@property (nonatomic, strong) id<MTLSamplerState> argumentState;
- (id<MTLSamplerState>)argumentSampler;
@end
static id<MTLSamplerState> ab_sampler_fail(void) {
    RED1("argument-buffer sampler creation failed or reached maxArgumentBufferSamplerCount device limit %lu", (unsigned long)g_ab_sampler_limit);
    return nil;
}
@implementation PnVkSamplerMetal
- (id<MTLSamplerState>)argumentSampler {
    pthread_mutex_lock(&g_ab_sampler_mu);
    if (!_argumentState) {
        if (g_ab_sampler_count >= g_ab_sampler_limit) {
            id<MTLSamplerState> failed = ab_sampler_fail(); pthread_mutex_unlock(&g_ab_sampler_mu); return failed;
        }
        MTLSamplerDescriptor *d = [_descriptor copy]; d.supportArgumentBuffers = YES;
        _argumentState = [g_dev newSamplerStateWithDescriptor:d];
        if (!_argumentState) {
            id<MTLSamplerState> failed = ab_sampler_fail(); pthread_mutex_unlock(&g_ab_sampler_mu); return failed;
        }
        g_ab_sampler_count++;
    }
    id<MTLSamplerState> result = _argumentState; pthread_mutex_unlock(&g_ab_sampler_mu); return result;
}
- (void)dealloc {
    if (_argumentState) { pthread_mutex_lock(&g_ab_sampler_mu); g_ab_sampler_count--; pthread_mutex_unlock(&g_ab_sampler_mu); }
}
@end

// Shader table (<DM_MSL_DIR>/vk/vk_shaders.tsv): resource kind u / b / t / s / c, its (set, binding) in the game's SPIR-V and the Metal slot it was moved to;
// p is the push-constant block; U / B / T / S are members of a set's argument buffer at buffer slot `slot`, with a separate Metal ID (+ element);
// o is a dynamic offset's index in q, and q is the slot of that offset buffer
typedef struct { char kind; uint8_t set, slot; uint16_t count, binding, arg_id; } shres;
/* r182 (02-3): la copia de recursos del modulo SPIR-V pasa a memcpy
 * entre vk_spirv_res y shres; mismo tamano y mismos offsets, o un
 * campo nuevo en un struct y no en el otro se perderia en silencio. */
_Static_assert(sizeof(shres) == sizeof(vk_spirv_res), "shres y vk_spirv_res difieren en tamano");
_Static_assert(offsetof(shres, kind) == offsetof(vk_spirv_res, kind) && offsetof(shres, set) == offsetof(vk_spirv_res, set) &&
               offsetof(shres, slot) == offsetof(vk_spirv_res, slot) && offsetof(shres, count) == offsetof(vk_spirv_res, count) &&
               offsetof(shres, binding) == offsetof(vk_spirv_res, binding) && offsetof(shres, arg_id) == offsetof(vk_spirv_res, arg_id),
               "shres y vk_spirv_res difieren en offsets");
typedef struct { unsigned stride; char signature[17]; } tess_layout;
typedef struct { uint32_t stride, pos_desc, loc_desc[32]; } geom_vtx_layout;
typedef struct {
    char key[17], entry[17], metal[52];
    int frag, comp, nres, geom_vp;   // geom_vp: location + 1
    uint16_t wg[3]; shres *res;     // res: owned for the loaded table's lifetime
    unsigned tess_domain, tess_points, tess_partition, tess_winding;
    tess_layout tess_input, tess_control, tess_patch;
    uint8_t geom_in, geom_out_prim, geom_inv; uint16_t geom_max_v, geom_max_p;
    geom_vtx_layout geom_vtx;
} shinfo;
enum { ST_VERT, ST_FRAG, ST_COMP, ST_TESS_VERT, ST_TESS_CTRL, ST_TESS_EVAL, ST_GEOM, ST_COUNT };
static int compute_encoder_stage(int st) { return st == ST_COMP || st == ST_TESS_VERT || st == ST_TESS_CTRL; }
static int is_arg(char k) { return k && strchr("UBTS", k); }
static shinfo *g_sh; static int g_nsh;
static id<MTLLibrary> g_lib;
static int sh_cmp(const void *a, const void *b) { return memcmp(((const shinfo *)a)->key, ((const shinfo *)b)->key, 16); }
/* r198 (03-1): la deduplicacion de abajo escaneaba hacia atras todas
 * las filas conservadas de la misma clave por cada fila: una tabla
 * artesanal con 100.000 filas de una clave y entries distintos
 * (dentro del tope de 128 MiB) era cuadratica al cargar. Ordenar por
 * la clave y luego por los campos que definen el duplicado deja los
 * duplicados adyacentes y basta comparar con la ultima conservada;
 * el orden por clave se conserva, asi que el bsearch de sh_find con
 * sh_cmp sigue valiendo. */
static int sh_cmp_full(const void *a, const void *b) {
    const shinfo *x = a, *y = b; int c = memcmp(x->key, y->key, 16);
    if (c || (c = strcmp(x->entry, y->entry))) return c;
    if (x->frag != y->frag) return x->frag < y->frag ? -1 : 1;
    if (x->comp != y->comp) return x->comp < y->comp ? -1 : 1;
    if (x->geom_vp != y->geom_vp) return x->geom_vp < y->geom_vp ? -1 : 1;
    if (x->geom_in != y->geom_in) return x->geom_in < y->geom_in ? -1 : 1;
    if (x->tess_points != y->tess_points) return x->tess_points < y->tess_points ? -1 : 1;
    if (x->tess_domain != y->tess_domain) return x->tess_domain < y->tess_domain ? -1 : 1;
    return 0;
}
static int sh_number(const char **p, unsigned *out) {
    if (**p < '0' || **p > '9') return 0;
    char *end; unsigned long value = strtoul(*p, &end, 10);
    if (value > UINT16_MAX) return 0;   // every numeric table field fits in the metadata's uint16_t
    *p = end; *out = (unsigned)value; return 1;
}
static int sh_u32(const char **p, uint32_t *out) {
    if (**p < '0' || **p > '9') return 0;
    char *end; unsigned long long value = strtoull(*p, &end, 10);
    if (value > UINT32_MAX) return 0;
    *p = end; *out = (uint32_t)value; return 1;
}
static int sh_geom_vtx(const char **p, geom_vtx_layout *g) {
    if (!sh_u32(p, &g->stride) || !g->stride || (g->stride % 4) || **p != ',') return 0;
    (*p)++;
    if (!sh_u32(p, &g->pos_desc)) return 0;
    uint32_t seen_loc = 0;
    while (**p == ',') {
        (*p)++;
        unsigned loc; uint32_t desc;
        if (!sh_number(p, &loc) || loc >= 32 || **p != '=') return 0;
        (*p)++;
        if (!sh_u32(p, &desc)) return 0;
        /* r249 (03-1): una location repetida pisaba su descriptor
         * con el ultimo en silencio (la tabla es artesanal y el
         * resto de duplicados de la fila ya se rechaza). */
        if (seen_loc >> loc & 1) return 0;
        seen_loc |= 1u << loc;
        g->loc_desc[loc] = desc;
    }
    return !**p;
}
static int sh_tess_layout(const char **p, tess_layout *layout) {
    if (!sh_number(p, &layout->stride) || **p != ',') return 0;
    (*p)++;
    if (strspn(*p, "0123456789abcdef") != 16) return 0;
    memcpy(layout->signature, *p, 16);
    *p += 16;
    return !**p || **p == ';' || *(*p)++ == ',';
}
static int sh_tess_mode(const char **p, unsigned *value, unsigned max) {
    return sh_number(p, value) && *value && *value <= max && *(*p)++ == ',';
}
static int sh_read_resources(shinfo *s, char *res) {
    size_t count = 0;
    for (const char *p = res ? res : ""; *p;) {
        p += strspn(p, " \r"); if (!*p) break;
        count++; p += strcspn(p, " \r");
    }
    /* r158 (02-1): die() por una tabla de shaders artesanal/OOM; la fila se rechaza como una invalida y el resto de la tabla sigue. */
    if (count > INT32_MAX) { LOG("[vk] [RED] shader table %s: resource table too large; shader refused", s->key); s->nres = 0; s->res = NULL; return 0; }
    s->nres = 0; s->res = NULL;
    if (!count) return 1;
    shres *entries = calloc(count, sizeof *entries);
    if (!entries) { LOG("[vk] [RED] shader table %s: out of memory for resources; shader refused", s->key); return 0; }
    char *save = NULL;
    for (char *t = res ? strtok_r(res, " \r", &save) : NULL; t; t = strtok_r(NULL, " \r", &save)) {
        char k = t[0]; const char *p = t + 1; unsigned st, b, sl, n = 1, id;
        if (!strchr("ubtscpUBTSoq", k) || *p++ != ':' || !sh_number(&p, &st) || *p++ != '.' || !sh_number(&p, &b) ||
            *p++ != '=' || !sh_number(&p, &sl)) goto invalid;
        id = b;   // older argument-buffer tables used a binding as the ID
        if (*p == '*') { p++; if (!sh_number(&p, &n)) goto invalid; }
        if (*p == '@') { p++; if (!is_arg(k) || !sh_number(&p, &id)) goto invalid; }
        unsigned limit = k == 'o' ? 32 : k == 's' || k == 'c' ? 16 : 31;
        if (*p || st >= 8 || b >= 128 || !n || n > 4096 || sl >= limit || (size_t)s->nres >= count ||
            (!is_arg(k) && n > limit - sl) || (k == 'o' && n > limit - sl) || (strchr("pq", k) && n != 1)) goto invalid;   // r104: o lleva count = elementos del array dinámico
        /* r179 (02-5): is_arg(k)/strchr de k y o->kind/is_arg(o->kind)/
         * set/slot/count/binding/arg_id se rehacian por pareja del
         * barrido de colisiones; locales de la fila y de cada entrada,
         * mismas colisiones. */
        int k_arg = is_arg(k), k_poq = strchr("poq", k) != NULL;
        const char *sp = k=='c' ? "ts" : k=='t' ? "t" : k=='s' ? "s" : "b";
        for (int i = 0; i < s->nres; i++) {   // r103: duplicados/colisiones de slot se pisaban al enlazar
            shres *o = &entries[i];
            char okind = o->kind; int o_arg = is_arg(okind);
            unsigned oset = o->set, oslot = o->slot, ocount = o->count, obind = o->binding, oargid = o->arg_id;
            if (oset == st && obind == b && !k_poq) goto invalid;
            if (k == 'o' && okind == 'o' && ((oset == st && obind == b) || (sl < oslot + ocount && oslot < sl + n))) goto invalid;   // r104: filas o duplicadas/solapadas pisaban offsets
            /* r105: p/q quedaban exentos del chequeo de duplicados: dos p
             * enlazaban el push en dos slots (uno pisaba otro buffer) y de
             * dos q ganaba la ultima en bind_args, en silencio. Uno de cada. */
            if ((k == 'p' || k == 'q') && okind == k) goto invalid;
            if (k_arg && o_arg && oset == st && oslot == sl && id < oargid + ocount && oargid < id + n) goto invalid;
            /* r125 (02-6): el mismo slot de argument buffer en dos
             * sets se fusionaba en ab_init (que indexa por slot) y
             * el segundo set se leia del layout del primero; y un
             * argument buffer y un recurso discreto/push en el
             * mismo slot Metal se pisaban al enlazar (gana el
             * ultimo put_buf). Colision de slot = tabla invalida. */
            if (k_arg && o_arg && oslot == sl && oset != st) goto invalid;
            if (k_arg != o_arg && k != 'o' && okind != 'o' &&   /* o indexa off[], no un slot Metal; q si */
                sl < oslot + (o_arg ? 1 : ocount) && oslot < sl + (k_arg ? 1 : n)) goto invalid;
            if (!k_arg && !o_arg) {
                const char *so = okind=='c' ? "ts" : okind=='t' ? "t" : okind=='s' ? "s" : "b";
                if (strpbrk(sp, so) && sl < oslot + ocount && oslot < sl + n) goto invalid;
            }
        }
        entries[s->nres++] = (shres){k, (uint8_t)st, (uint8_t)sl, (uint16_t)n, (uint16_t)b, (uint16_t)id};
        continue;
    invalid:
        LOG("[vk] [RED] shader table %s: invalid resource; shader refused", s->key);   /* r139 (03-9): el token de la tabla se ecoaba crudo */
        free(entries); s->nres = 0; return 0;
    }
    /* r105: filas o sin fila q: bind_args calculaba los offsets dinamicos
     * y nunca los enlazaba (q quedaba -1), el shader leia desde la base. */
    { int have_o = 0, have_q = 0;
      for (int i = 0; i < s->nres; i++) { have_o |= entries[i].kind == 'o'; have_q |= entries[i].kind == 'q'; }
      if (have_o && !have_q) { LOG("[vk] [RED] shader table %s: dynamic offsets with no offsets buffer (o without q); shader refused", s->key); free(entries); s->nres = 0; return 0; } }
    s->res = entries; return 1;
}
/* r249 (03-2): igualdad entera de fila para la deduplicacion de
 * abajo (ver alli). */
static int sh_row_equal(const shinfo *a, const shinfo *b) {
    if (memcmp(a->key, b->key, 16) || strcmp(a->entry, b->entry) || strcmp(a->metal, b->metal) ||
        a->frag != b->frag || a->comp != b->comp || a->nres != b->nres || a->geom_vp != b->geom_vp ||
        memcmp(a->wg, b->wg, sizeof a->wg) ||
        a->tess_domain != b->tess_domain || a->tess_points != b->tess_points ||
        a->tess_partition != b->tess_partition || a->tess_winding != b->tess_winding ||
        a->tess_input.stride != b->tess_input.stride || memcmp(a->tess_input.signature, b->tess_input.signature, sizeof a->tess_input.signature) ||
        a->tess_control.stride != b->tess_control.stride || memcmp(a->tess_control.signature, b->tess_control.signature, sizeof a->tess_control.signature) ||
        a->tess_patch.stride != b->tess_patch.stride || memcmp(a->tess_patch.signature, b->tess_patch.signature, sizeof a->tess_patch.signature) ||
        a->geom_in != b->geom_in || a->geom_out_prim != b->geom_out_prim || a->geom_inv != b->geom_inv ||
        a->geom_max_v != b->geom_max_v || a->geom_max_p != b->geom_max_p ||
        memcmp(&a->geom_vtx, &b->geom_vtx, sizeof a->geom_vtx)) return 0;
    for (int i = 0; i < a->nres; i++) {
        const shres *x = &a->res[i], *y = &b->res[i];
        if (x->kind != y->kind || x->set != y->set || x->slot != y->slot || x->count != y->count ||
            x->binding != y->binding || x->arg_id != y->arg_id) return 0;
    }
    return 1;
}
static void sh_read_table(FILE *f) {
    /* r30: getline allocated a whole newline-free table before any
     * check (the r29 class, in the one reader it missed), an embedded
     * NUL truncated a row the parsers then trusted, and there was no
     * total bound. Rows are consumed whole and stored truncated at
     * 256 KiB (a generated row is a key, a stage and its resources);
     * a long/NUL row is refused whole, later rows still parse, and
     * past 128 MiB the rest is not read. */
    enum { SH_ROW_MAX = 256 << 10, SH_TOTAL_MAX = 128 << 20 };
    char *line = malloc(SH_ROW_MAX); int cap = g_nsh;
    if (!line) { LOG("[vk] [RED] out of memory for the shader table; no shaders loaded"); return; }   /* r158 (02-1) */
    size_t total = 0;
    for (;;) {
        size_t got = 0; int bad = 0;
        int rc = pn_bounded_row(f, line, SH_ROW_MAX, &got, &bad);
        if (rc <= 0) { if (rc < 0) LOG("[vk] [RED] shader table read error, the rest was not read"); break; }   // r31: not a clean EOF
        // r31: got saturates at SIZE_MAX, so total += got wrapped under the cap
        if (got > (size_t)SH_TOTAL_MAX || total > (size_t)SH_TOTAL_MAX - got) { LOG("[vk] [RED] shader table over %d bytes, the rest was not read", SH_TOTAL_MAX); break; }
        total += got;
        if (bad) { LOG("[vk] [RED] shader table row over %d bytes or with an embedded NUL; shader refused", SH_ROW_MAX); continue; }
        size_t n = strlen(line);
        if (n && line[n - 1] == '\n') { line[--n] = 0; if (n && line[n - 1] == '\r') line[--n] = 0; }
        if (!n || line[0] == '#') continue;
        char *rest = line, *key = strsep(&rest, "\t"), *stage = strsep(&rest, "\t"), *res = strsep(&rest, "\t");   // strsep keeps the empty resource field of a shader without resources
        /* r139 (03-9): la clave son 16 hex en minuscula (el hash
         * que CreateShaderModule calcula); una con controles/ESC
         * se aceptaba, nunca casaba y se ecoaba cruda en los RED
         * de la fila. Clave no hex: fila rechazada sin eco. */
        if (!key || !stage || !res || strlen(key) != 16 || strspn(key, "0123456789abcdef") != 16) { LOG("[vk] [RED] malformed shader table row; shader refused"); continue; }
        shinfo s = {0}; memcpy(s.key, key, 16); s.frag = !strcmp(stage, "frag");
        if (rest) {
            strsep(&rest, "\t");   // source path, present in both table formats
            const char *entry = strsep(&rest, "\t"), *metal = strsep(&rest, "\t");
            /* r105: una fila con entry/metal presentes pero malformados se
             * degradaba a single-entry en silencio y shader_entry podia
             * servirla como el modulo entero con la funcion equivocada.
             * Ambos vacios/ausentes es single-entry; uno solo, o con la
             * longitud mal, es una tabla corrupta y la fila se rechaza. */
            if ((entry && entry[0]) || (metal && metal[0])) {
                /* r139 (03-9): entry es sha256(nombre)[:16] y metal
                 * "<key>[_<modelo>_<entry>]" (vk_spirv.h); con
                 * controles viajaban al nombre de funcion Metal y
                 * al log de duplicados. Solo hex y '_' .
                 * r249 (03-5): solo hex/'_' dejaba que metal
                 * apuntara a la funcion de otro shader (la clave
                 * de otra fila) y se enlazaba en silencio; y un
                 * campo extra tras metal se ignoraba. Metal es
                 * exactamente key_modelo_entry, con el modelo de
                 * la etapa de la fila, y no hay mas campos. */
                int modelo = s.frag ? 4 : !strncmp(stage, "comp:", 5) ? 5 :
                    !strncmp(stage, "tesc:", 5) ? 1 : !strncmp(stage, "tese:", 5) ? 2 :
                    !strncmp(stage, "geom", 4) ? 3 : 0;
                char metal_want[52];
                int metal_ok = entry && metal && strlen(entry) == 16 &&
                    snprintf(metal_want, sizeof metal_want, "%s_%d_%s", key, modelo, entry) < (int)sizeof metal_want &&
                    !strcmp(metal, metal_want) && !rest;
                if (!entry || !metal || strlen(entry) != 16 || strspn(entry, "0123456789abcdef") != 16 ||
                    !metal[0] || strlen(metal) >= sizeof s.metal || strspn(metal, "0123456789abcdef_") != strlen(metal) || !metal_ok) {
                    LOG("[vk] [RED] shader table %s: malformed entry/metal fields; shader refused", key); continue;
                }
                strlcpy(s.entry, entry, sizeof s.entry); strlcpy(s.metal, metal, sizeof s.metal);
            } else if (rest) {   /* r249 (03-5): campo extra tras entry/metal vacios */
                LOG("[vk] [RED] shader table %s: malformed entry/metal fields; shader refused", key); continue;
            }
        }
        if (!strncmp(stage, "comp:", 5)) {
            const char *p = stage + 5; unsigned x, y, z;
            /* r105: sin cota por eje ni de producto (sh_number admite
             * 65535): el rechazo llegaba recien al crear el pipeline,
             * tras construir el PSO. Maxwell/Metal: eje y producto <=1024,
             * como la reflexion NVN desde r104. */
            if (!sh_number(&p, &x) || *p++ != ',' || !sh_number(&p, &y) || *p++ != ',' || !sh_number(&p, &z) || *p || !x || !y || !z ||
                x > 1024 || y > 1024 || z > 1024 || (unsigned long)x * y * z > 1024) goto invalid_stage;
            s.comp = 1; s.wg[0] = (uint16_t)x; s.wg[1] = (uint16_t)y; s.wg[2] = (uint16_t)z;
        } else if (!strncmp(stage, "geomvp:", 7)) {
            const char *p = stage + 7; unsigned loc;
            if (!sh_number(&p, &loc) || *p || loc >= 32) goto invalid_stage;
            s.geom_vp = (int)loc + 1;
        } else if (!strncmp(stage, "geom:", 5)) {
            const char *p = stage + 5; unsigned in_v, out_p, max_v, max_p, inv;
            if (!sh_tess_mode(&p, &in_v, 3) || !sh_tess_mode(&p, &out_p, 3) || !sh_tess_mode(&p, &max_v, 256) ||
                !sh_tess_mode(&p, &max_p, 256) || !sh_number(&p, &inv) || !inv || inv > 255 || *p) goto invalid_stage;
            s.geom_in = (uint8_t)in_v; s.geom_out_prim = (uint8_t)out_p;
            s.geom_max_v = (uint16_t)max_v; s.geom_max_p = (uint16_t)max_p; s.geom_inv = (uint8_t)inv;
        } else if (!strncmp(stage, "vert:g:", 7)) {
            const char *p = stage + 7;
            if (!sh_geom_vtx(&p, &s.geom_vtx)) goto invalid_stage;
        } else if (!strncmp(stage, "vert:", 5)) {
            const char *p = stage + 5;
            if (!sh_tess_layout(&p, &s.tess_input) || !s.tess_input.stride) goto invalid_stage;
            if (*p) {
                if (strncmp(p, ";g:", 3)) goto invalid_stage;
                p += 3;
                if (!sh_geom_vtx(&p, &s.geom_vtx)) goto invalid_stage;
            }
        } else if (!strncmp(stage, "tesc:", 5) || !strncmp(stage, "tese:", 5)) {
            const char *p = stage + 5;
            int control = stage[3] == 'c';
            if (control && !sh_tess_mode(&p, &s.tess_points, 32)) goto invalid_stage;
            if (!sh_tess_mode(&p, &s.tess_domain, 4) || s.tess_domain < 3) goto invalid_stage;
            if (control && (!sh_tess_mode(&p, &s.tess_partition, 3) || !sh_tess_mode(&p, &s.tess_winding, 2) ||
                            !sh_tess_layout(&p, &s.tess_input) || !s.tess_input.stride)) goto invalid_stage;
            if (!sh_tess_layout(&p, &s.tess_control) || !sh_tess_layout(&p, &s.tess_patch) || *p) goto invalid_stage;
        } else if (strcmp(stage, "vert") && !s.frag) goto invalid_stage;
        if (!sh_read_resources(&s, res)) continue;
        if (g_nsh == cap) {
            int ncap = cap ? cap * 2 : 128;
            shinfo *q = cap > (1 << 24) ? NULL : realloc(g_sh, (size_t)ncap * sizeof *g_sh);
            if (!q) { LOG("[vk] [RED] shader table too large or out of memory; the rest was not read"); free(s.res); break; }   /* r158 (02-1): las filas ya leidas se ordenan y sirven */
            cap = ncap; g_sh = q;
        }
        g_sh[g_nsh++] = s;
        continue;
    invalid_stage:
        LOG("[vk] [RED] shader table %s: invalid stage; shader refused", key);   /* r139 (03-9): stage crudo fuera del log */
    }
    free(line);
    if (ferror(f)) LOG("[vk] [RED] shader table read error; the rows read so far stand");   /* r158 (02-1) */
    qsort(g_sh, g_nsh, sizeof *g_sh, sh_cmp_full);   /* r198 (03-1) */   // looked up by key (Super Mario Galaxy creates over 3,000 modules at boot)
    /* r30: a repeated key made bsearch return either row (qsort is
     * not stable): the wrong stage/resources for a module, silently.
     * File order is lost after the sort, so keep one and say so.
     * r104: eso borraba las entradas múltiples de un módulo (misma
     * clave, distinto entry/etapa, el formato multi-entry que
     * shader_entry recorre): se deduplica por (key, entry, etapa) y
     * solo la fila exactamente repetida se descarta con RED. Las
     * filas de una clave quedan contiguas tras el sort, así que el
     * duplicado, si lo hay, está en la cola conservada de esa clave. */
    /* r249 (03-2): el duplicado se decidia solo por (key, entry,
     * frag, comp, geom_vp, geom_in, tess_points, tess_domain):
     * dos filas de la misma identidad que diferian en wg, metal,
     * recursos o layouts se trataban como repetida y quedaba una
     * arbitraria (qsort inestable), como el gemelo GL cerro en
     * r105. Grupo identico entero: una fila. Grupo que difiere:
     * ninguna, con RED. */
    int kept = 0;
    for (int i = 0; i < g_nsh;) {
        int j = i + 1;
        while (j < g_nsh && !memcmp(g_sh[j].key, g_sh[i].key, 16) && !strcmp(g_sh[j].entry, g_sh[i].entry) &&
               g_sh[j].frag == g_sh[i].frag && g_sh[j].comp == g_sh[i].comp &&
               g_sh[j].geom_vp == g_sh[i].geom_vp && g_sh[j].geom_in == g_sh[i].geom_in &&
               g_sh[j].tess_points == g_sh[i].tess_points && g_sh[j].tess_domain == g_sh[i].tess_domain) j++;
        if (j == i + 1) { g_sh[kept++] = g_sh[i]; i = j; continue; }
        int same = 1;
        for (int k = i + 1; k < j && same; k++) same = sh_row_equal(&g_sh[i], &g_sh[k]);
        if (same) {
            LOG("[vk] [RED] shader table key %.16s entry %s is repeated; one row kept", g_sh[i].key, g_sh[i].entry[0] ? g_sh[i].entry : "(none)");
            for (int k = i + 1; k < j; k++) free(g_sh[k].res);
            g_sh[kept++] = g_sh[i];
        } else {
            LOG("[vk] [RED] shader table key %.16s entry %s: %d rows for one shader that differ; shader refused", g_sh[i].key, g_sh[i].entry[0] ? g_sh[i].entry : "(none)", j - i);
            for (int k = i; k < j; k++) free(g_sh[k].res);
        }
        i = j;
    }
    g_nsh = kept;
}
static void sh_load(void) {
    const char *d = getenv("DM_MSL_DIR"); char p[1024];
    /* r125 (02-3): DM_MSL_DIR="" buscaba en "/vk/..." y uno largo
     * se truncaba en p y abria otra ruta en silencio.
     * r126 (02-4): solo-espacios o con espacio final (env.txt)
     * seguia buscando en otra carpeta; recortar como el resto. */
    if (d && strnlen(d, sizeof p + 257) > sizeof p + 256) { LOG("[vk] [RED] DM_MSL_DIR too long: the Vulkan shader library cannot be found"); return; }   /* r198 (03-5): recorte/strlen escaneaban un env enorme entero para rechazarlo por largo */
    if (d) { while (*d == ' ' || *d == '\t' || *d == '\r' || *d == '\n') d++;   /* r152 (03-9) */ }
    size_t dl = d ? strlen(d) : 0;
    while (dl && (d[dl - 1] == ' ' || d[dl - 1] == '\t' || d[dl - 1] == '\r' || d[dl - 1] == '\n')) dl--;
    if (!dl) { LOG("[vk] [RED] DM_MSL_DIR not set: the Vulkan shader library cannot be found"); return; }
    if (dl + sizeof "/vk/vk_shaders.metallib" > sizeof p) { LOG("[vk] [RED] DM_MSL_DIR too long: the Vulkan shader library cannot be found"); return; }
    snprintf(p, sizeof p, "%.*s/vk/vk_shaders.tsv", (int)dl, d);
    /* r199 (03-10): fopen sobre un FIFO plantado como tabla colgaba
     * la carga (las filas ya iban acotadas, r30). Solo regular sin
     * bloquear, como las tablas del pack. */
    int tfd = open(p, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    struct stat tst; FILE *f = tfd >= 0 && !fstat(tfd, &tst) && S_ISREG(tst.st_mode) ? fdopen(tfd, "r") : NULL;
    if (!f && tfd >= 0) close(tfd);
    if (!f) { LOG("[vk] [RED] cannot open the Vulkan shader table (run dm/gfx/tools/vk_shaders.py first)"); return; }   /* r139 (03-9): ruta sin eco */
    sh_read_table(f); fclose(f);
    snprintf(p, sizeof p, "%.*s/vk/vk_shaders.metallib", (int)dl, d);   /* r126 (02-4) */
    NSError *err = nil;
    g_lib = [g_dev newLibraryWithURL:[NSURL fileURLWithPath:@(p)] error:&err];
    if (!g_lib) LOG("[vk] [RED] shader library failed to load");   /* r139 (03-9): ni ruta ni descripcion con la ruta */
}
static const shinfo *sh_find(const char *key) { shinfo k; memcpy(k.key, key, 16); return g_nsh ? bsearch(&k, g_sh, g_nsh, sizeof *g_sh, sh_cmp) : NULL; }

static id<MTLCounterSet> g_ts_set;
static id<MTLBuffer> g_ts_scratch;
static id<MTLEvent> g_ts_ev;
static uint64_t g_ts_ev_val;
static int g_ts_ok;   // 1 when classic Metal stage-boundary timestamp counter sampling is available

static void dev_init_once(void) {
    @autoreleasepool {
        g_dev = (__bridge id<MTLDevice>)mtl_device_classic();
        g_rw_tex_tier = g_dev.readWriteTextureSupport;
        g_ab_tier = g_dev.argumentBuffersSupport;
        g_ab_sampler_limit = g_dev.maxArgumentBufferSamplerCount;
        g_q = [g_dev newCommandQueueWithMaxCommandBufferCount:64]; g_q.label = @"vk";
        g_ev = [g_dev newSharedEvent];
        g_dss_off = [g_dev newDepthStencilStateWithDescriptor:[MTLDepthStencilDescriptor new]];
        if ([g_dev supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary]) {
            for (id<MTLCounterSet> cs in g_dev.counterSets) {
                if ([cs.name isEqualToString:MTLCommonCounterSetTimestamp]) { g_ts_set = cs; break; }
            }
        }
        if (g_ts_set) {
            g_ts_scratch = [g_dev newBufferWithLength:4 options:MTLResourceStorageModePrivate];
            g_ts_ev = [g_dev newEvent];
            g_ts_ok = g_ts_scratch != nil && g_ts_ev != nil;
        }
        sh_load();
        VLOG("Metal device %s; %d shader table entries", g_dev.name.UTF8String, g_nsh);
    }
}
static void dev_init(void) { static pthread_once_t once = PTHREAD_ONCE_INIT; pthread_once(&once, dev_init_once); }
enum { MAX_VIEWPORTS = 16 };
static uint32_t max_viewports(void) {
    dev_init();
    return [g_dev supportsFamily:MTLGPUFamilyApple5] ? MAX_VIEWPORTS : 1;   // the host runs on Apple Silicon
}

// ---------- Objects ----------
// Dispatchable handles: their first word is where a loader keeps its dispatch table
struct VkInstance_T { void *loader; };
struct VkPhysicalDevice_T { void *loader; };
struct VkDevice_T { void *loader; };
struct VkQueue_T { void *loader; };
static struct VkInstance_T g_inst; static struct VkPhysicalDevice_T g_pdev; static struct VkDevice_T g_device; static struct VkQueue_T g_queue;

struct VkSurfaceKHR_T { void *win; };
struct VkDeviceMemory_T { VkDeviceSize size; uint32_t type; __strong id<MTLBuffer> buf; _Atomic(void *) raw; };
struct VkBuffer_T { VkDeviceSize size; VkBufferUsageFlags usage; VkDeviceMemory mem; VkDeviceSize off; };
struct VkBufferView_T { VkBuffer buf; const fmt_t *f; VkDeviceSize off, range; __strong id<MTLTexture> tex; };
struct VkImage_T { __strong id<MTLTexture> tex; const fmt_t *f; VkFormat fmt; VkImageType type; uint32_t w, h, d, mips, layers, samples; VkDeviceSize size; uint64_t serial;
                  VkImageUsageFlags usage; uint32_t pitch;   // pitch: row pitch of a linear image (its texture is made over the bound memory), 0 otherwise
                  VkDeviceMemory cmem; VkDeviceSize coff; uint8_t *shadow; uint8_t conv_synced;   // a linear image of a converted format (fmt_t.conv): its memory, last unpacked bytes, and whether the first upload completed
                  int swap; };   // one of a swap chain's images: the swap chain owns it
struct VkImageView_T { __strong id<MTLTexture> tex; VkImage img; VkFormat fmt; };
struct VkSampler_T { __strong id<MTLSamplerState> s; __strong PnVkSamplerMetal *ref; };
typedef struct {
    shinfo info;
    __strong id<MTLLibrary> lib;        // compiled Metal library for this entry
    __strong id<MTLLibrary> dual_lib;   // lazily compiled dual-source variant library
    char *msl_dual;                     // dual-source MSL source (NULL if not applicable)
    uint64_t dual_retry_ns;             // r242 (03-5): dual compile failed, retry after this monotonic time (was tried_dual, permanent)
} rt_sh_entry;
typedef struct vk_rt_mod {
    char key[17];
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];   // r102: la clave de 16 hex (64 bits) colisionaba entre módulos; el acierto exige el sha256 entero y el tamaño
    size_t code_size;
    int nentries;
    uint64_t partial_until_ns;          // r242 (03-5): some entries failed to compile; the cached partial module is served until this monotonic time, then a recreate retries the missing entries
    rt_sh_entry *entries;
    struct vk_rt_mod *next;
} vk_rt_mod;
static pthread_mutex_t g_rt_mu = PTHREAD_MUTEX_INITIALIZER;
static vk_rt_mod *g_rt_head;
// r102: caché negativa acotada. Sin ella, cada vkCreateShaderModule con el
// mismo SPIR-V que no traduce/compila repetía traducción + compilación
// Metal entera en el hilo del juego. FIFO con tope: un fallo viejo puede
// reintentarse, pero nunca en bucle caliente sin cota de memoria.
#define RT_FAIL_MAX 256
typedef struct vk_rt_fail { uint8_t digest[CC_SHA256_DIGEST_LENGTH]; size_t code_size; char err[256]; struct vk_rt_fail *next; } vk_rt_fail;
static vk_rt_fail *g_rt_fail_head, *g_rt_fail_tail;
static int g_rt_fail_n;
static const char *rt_fail_find_locked(const uint8_t digest[CC_SHA256_DIGEST_LENGTH], size_t code_size) {
    for (vk_rt_fail *f = g_rt_fail_head; f; f = f->next)
        if (f->code_size == code_size && !memcmp(f->digest, digest, CC_SHA256_DIGEST_LENGTH)) return f->err;
    return NULL;
}
static void rt_fail_add(const uint8_t digest[CC_SHA256_DIGEST_LENGTH], size_t code_size, const char *err) {
    vk_rt_fail *f = calloc(1, sizeof *f);
    if (!f) return;
    memcpy(f->digest, digest, CC_SHA256_DIGEST_LENGTH); f->code_size = code_size;
    strlcpy(f->err, err && err[0] ? err : "runtime shader failed", sizeof f->err);
    pthread_mutex_lock(&g_rt_mu);
    if (!rt_fail_find_locked(digest, code_size)) {
        if (g_rt_fail_tail) g_rt_fail_tail->next = f; else g_rt_fail_head = f;
        g_rt_fail_tail = f;
        if (++g_rt_fail_n > RT_FAIL_MAX && g_rt_fail_head) {
            vk_rt_fail *viejo = g_rt_fail_head;
            g_rt_fail_head = viejo->next;
            if (g_rt_fail_tail == viejo) g_rt_fail_tail = NULL;
            g_rt_fail_n--; free(viejo);
        }
        f = NULL;
    }
    pthread_mutex_unlock(&g_rt_mu);
    free(f);
}

static MTLCompileOptions *rt_compile_options(void) {
    MTLCompileOptions *opts = [MTLCompileOptions new];
    opts.languageVersion = MTLLanguageVersion2_3;
    opts.preserveInvariance = YES;
    if (@available(macOS 15.0, iOS 18.0, *)) opts.mathMode = MTLMathModeRelaxed;
    else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        opts.fastMathEnabled = NO;
#pragma clang diagnostic pop
    }
    return opts;
}
static vk_rt_mod *rt_mod_find_locked(const uint8_t digest[CC_SHA256_DIGEST_LENGTH], size_t code_size) {
    /* r152 (02-8): lista sin cota escaneada entera por creacion de
     * modulo; los modulos viejos quedaban al fondo y cada
     * recreacion (el guest destruye y recrea pipelines con los
     * mismos shaders) pagaba el escaneo completo. Acierto al
     * frente, bajo el mismo lock de los llamantes. */
    vk_rt_mod **link = &g_rt_head;
    for (vk_rt_mod *r = g_rt_head; r; link = &r->next, r = r->next)
        if (r->code_size == code_size && !memcmp(r->digest, digest, CC_SHA256_DIGEST_LENGTH)) {
            if (link != &g_rt_head) { *link = r->next; r->next = g_rt_head; g_rt_head = r; }
            return r;
        }
    return NULL;
}
static void rt_mod_free(vk_rt_mod *r) {
    if (!r) return;
    rt_sh_entry *entries = r->entries; int nentries = r->nentries;   /* r185 (02-3): r->entries[i] recalculado por campo y r->nentries por vuelta al liberar */
    for (int i = 0; i < nentries; i++) {
        rt_sh_entry *e = &entries[i];
        e->lib = nil;
        e->dual_lib = nil;
        free(e->info.res);
        free(e->msl_dual);
    }
    free(entries);
    free(r);
}
static rt_sh_entry *rt_entry_of(vk_rt_mod *rt, const shinfo *s) {
    if (!rt || !s) return NULL;
    rt_sh_entry *entries = rt->entries; int nentries = rt->nentries;   /* r185 (02-3): rt->entries/nentries por vuelta de la busqueda */
    for (int i = 0; i < nentries; i++) if (&entries[i].info == s) return &entries[i];
    return NULL;
}
/* r127 (03-7): el SPIR-V guest se hasheaba en sitio con CC_SHA256(code,
 * (CC_LONG)code_size) antes de la cota de 64 MiB del traductor: un
 * codeSize exagerado o un puntero corto leia fuera de la asignacion, y
 * CC_LONG truncaba a 32 bits (colision de cache entre modulos >4 GiB).
 * Cota y copia acotada (plat_mem_read por trozos) antes de hashear, y
 * SHA por trozos sin truncar; el traductor recibe la copia host. */
static uint8_t *rt_code_snapshot(const void *code, size_t code_size) {
    if (!code || !code_size || (code_size & 3) || code_size > (64u << 20)) return NULL;
    uint8_t *copy = malloc(code_size);
    if (!copy) return NULL;
    for (size_t done = 0; done < code_size;) {
        size_t chunk = code_size - done > (64u << 10) ? (64u << 10) : code_size - done;
        if (plat_mem_read((uint64_t)(uintptr_t)code + done, copy + done, chunk)) { free(copy); return NULL; }
        done += chunk;
    }
    return copy;
}
static void rt_digest(const uint8_t *buf, size_t n, uint8_t digest[CC_SHA256_DIGEST_LENGTH]) {
    CC_SHA256_CTX ctx; CC_SHA256_Init(&ctx);
    for (size_t done = 0; done < n;) {
        size_t chunk = n - done > (1u << 20) ? (1u << 20) : n - done;
        CC_SHA256_Update(&ctx, buf + done, (CC_LONG)chunk);
        done += chunk;
    }
    CC_SHA256_Final(digest, &ctx);
}
static uint64_t rt_now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }   /* r242 (03-5) */
static vk_rt_mod *rt_shader_get(const char *key, const void *code, size_t code_size, char errbuf[256]) {
    uint8_t *snap = rt_code_snapshot(code, code_size);
    if (!snap) { strlcpy(errbuf, "SPIR-V code is not readable whole within the size cap", 256); return NULL; }
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    rt_digest(snap, code_size, digest);
    pthread_mutex_lock(&g_rt_mu);
    vk_rt_mod *hit = rt_mod_find_locked(digest, code_size);
    /* r242 (03-5): un modulo parcial (unas entradas compilaron,
     * otras no, r102) quedaba en cache para siempre: recrear el
     * modulo nunca reintentaba la entrada que fallo por un
     * transitorio y su pipeline no se construia nunca. Pasado
     * el minuto se recompila; el parcial viejo sigue sirviendo
     * a los modulos vivos y si la recompilacion falla entera se
     * conserva (con la caducidad renovada), no se envenena. */
    vk_rt_mod *stale = hit && hit->partial_until_ns && rt_now_ns() >= hit->partial_until_ns ? hit : NULL;
    const char *fallo = hit ? NULL : rt_fail_find_locked(digest, code_size);
    if (fallo) strlcpy(errbuf, fallo, 256);
    pthread_mutex_unlock(&g_rt_mu);
    if (hit && !stale) { free(snap); return hit; }
    if (fallo) { free(snap); return NULL; }

    vk_spirv_result res;
    int translated = vk_spirv_translate(snap, code_size, key, &res);
    free(snap);   /* r127 (03-7): el traductor ya copio lo que necesita */
    if (!translated) {
        strlcpy(errbuf, res.error[0] ? res.error : "runtime SPIR-V translator unavailable", 256);
        if (!stale) rt_fail_add(digest, code_size, errbuf);   /* r242 (03-5) */
        else { pthread_mutex_lock(&g_rt_mu); stale->partial_until_ns = rt_now_ns() + 60000000000ull; pthread_mutex_unlock(&g_rt_mu); }
        return stale;
    }

    vk_rt_mod *mod = calloc(1, sizeof *mod);
    if (!mod) { vk_spirv_free(&res); strlcpy(errbuf, "out of memory", 256); if (stale) { pthread_mutex_lock(&g_rt_mu); stale->partial_until_ns = rt_now_ns() + 60000000000ull; pthread_mutex_unlock(&g_rt_mu); } return stale; }   /* r242 (03-5) */
    memcpy(mod->key, key, 17);
    memcpy(mod->digest, digest, CC_SHA256_DIGEST_LENGTH);
    mod->code_size = code_size;
    mod->entries = calloc((size_t)res.count, sizeof *mod->entries);
    if (!mod->entries) { vk_spirv_free(&res); free(mod); strlcpy(errbuf, "out of memory", 256); if (stale) { pthread_mutex_lock(&g_rt_mu); stale->partial_until_ns = rt_now_ns() + 60000000000ull; pthread_mutex_unlock(&g_rt_mu); } return stale; }   /* r242 (03-5) */

    // r102: éxito parcial por entrada. Antes una entrada que no compilaba
    // descartaba el módulo entero, aunque el pipeline solo usara otra
    // válida (en Vulkan crear el módulo no compila ni falla por una
    // entrada no usada). Las que compilan quedan; shader_entry ya
    // denuncia la entrada ausente si un pipeline la pide. Solo si no
    // compila ninguna se devuelve fallo (y queda en la caché negativa).
    char primer_fallo[256] = "";
    /* r244 (03-3): parcial de traduccion SPIR-V->MSL (error no
     * vacio con exito, vk_spirv.h): mismo trato que el parcial
     * Metal de r242, caduca al minuto y se reintenta. */
    if (res.error[0]) strlcpy(primer_fallo, res.error, sizeof primer_fallo);
    @autoreleasepool {
        MTLCompileOptions *opts = rt_compile_options();
        for (int i = 0; i < res.count; i++) {
            const vk_spirv_entry *src = &res.entries[i];
            NSError *err = nil;
            NSString *msl_src = [NSString stringWithUTF8String:src->msl];
            id<MTLLibrary> lib = msl_src ? [g_dev newLibraryWithSource:msl_src options:opts error:&err] : nil;
            if (!lib) {
                const char *err_desc = err ? err.localizedDescription.UTF8String : NULL;   /* r186 (02-2): err.localizedDescription.UTF8String en primer_fallo y otra vez en el log */
                if (!primer_fallo[0])
                    strlcpy(primer_fallo, err_desc ?: "Metal compile failed", sizeof primer_fallo);
                LOG("[vk] [RED] runtime shader %s entry %d does not compile: %s", key, i,
                    err_desc ?: "unknown");
                continue;
            }
            rt_sh_entry *dst = &mod->entries[mod->nentries++];
            shinfo *info = &dst->info; int src_stage = src->stage;   /* r186 (02-2): dst->info por campo y src->stage en frag/comp, por entrada compilada */
            memcpy(info->key, key, 17);
            strlcpy(info->entry, src->entry_key, sizeof info->entry);
            strlcpy(info->metal, src->metal_key, sizeof info->metal);
            info->frag = src_stage == 1;
            info->comp = src_stage == 2;
            memcpy(info->wg, src->wg, sizeof info->wg);
            int nres = src->nres;   /* r182 (02-3): nres leido tres veces y cada recurso copiado campo a campo */
            info->nres = nres;
            if (nres > 0) {
                info->res = calloc((size_t)nres, sizeof *info->res);
                if (!info->res) { vk_spirv_free(&res); rt_mod_free(mod); strlcpy(errbuf, "out of memory", 256); if (stale) { pthread_mutex_lock(&g_rt_mu); stale->partial_until_ns = rt_now_ns() + 60000000000ull; pthread_mutex_unlock(&g_rt_mu); } return stale; }   /* r242 (03-5) */
                memcpy(info->res, src->res, (size_t)nres * sizeof *info->res);   /* r182 (02-3): layouts identicos, ver _Static_assert junto a shres */
            }
            dst->lib = lib;
            /* r159 (02-3): strdup sin comprobar: en OOM msl_dual
             * quedaba NULL y un pipeline dual-source usaba en
             * silencio la funcion no dual (blending incorrecto sin
             * aviso). Como el OOM de res de arriba: modulo no
             * creado, con error de memoria. */
            if (src->msl_dual && !(dst->msl_dual = strdup(src->msl_dual))) {
                vk_spirv_free(&res); rt_mod_free(mod); strlcpy(errbuf, "out of memory", 256); if (stale) { pthread_mutex_lock(&g_rt_mu); stale->partial_until_ns = rt_now_ns() + 60000000000ull; pthread_mutex_unlock(&g_rt_mu); } return stale;   /* r242 (03-5) */
            }
        }
    }
    vk_spirv_free(&res);
    if (!mod->nentries) {
        strlcpy(errbuf, primer_fallo[0] ? primer_fallo : "Metal compile failed", 256);
        rt_mod_free(mod);
        if (!stale) rt_fail_add(digest, code_size, errbuf);   /* r242 (03-5): con parcial viejo no hay negativa, se conserva */
        else { pthread_mutex_lock(&g_rt_mu); stale->partial_until_ns = rt_now_ns() + 60000000000ull; pthread_mutex_unlock(&g_rt_mu); }
        return stale;
    }
    if (primer_fallo[0]) { strlcpy(errbuf, primer_fallo, 256); mod->partial_until_ns = rt_now_ns() + 60000000000ull; }   /* r242 (03-5) */

    pthread_mutex_lock(&g_rt_mu);
    hit = rt_mod_find_locked(digest, code_size);
    if (hit && hit != stale) {
        pthread_mutex_unlock(&g_rt_mu);
        rt_mod_free(mod);
        return hit;
    }
    if (stale) {   /* r242 (03-5): el nuevo sustituye al parcial en la lista; el viejo no se libera, modulos vivos pueden apuntarlo (uno por reintento al minuto como mucho) */
        vk_rt_mod **link = &g_rt_head;
        while (*link && *link != stale) link = &(*link)->next;
        if (*link == stale) *link = stale->next;
    }
    mod->next = g_rt_head;
    g_rt_head = mod;
    pthread_mutex_unlock(&g_rt_mu);
    VLOG("runtime shader %s (%zu bytes of SPIR-V, %d %s)", key, code_size, mod->nentries, mod->nentries == 1 ? "entry" : "entries");
    return mod;
}
static id<MTLFunction> rt_dual_function(vk_rt_mod *rt, const shinfo *s, id<MTLLibrary> *out_lib) {
    rt_sh_entry *e = rt_entry_of(rt, s);
    if (!e || !e->msl_dual) return nil;
    pthread_mutex_lock(&g_rt_mu);
    /* r242 (03-5): tried_dual era permanente: un fallo
     * transitorio dejaba el pipeline dual-source sin funcion
     * para el proceso. Reintento al minuto, como el parcial. */
    if (!e->dual_lib && rt_now_ns() >= e->dual_retry_ns) {
        @autoreleasepool {
            NSError *err = nil;
            NSString *dual_src = [NSString stringWithUTF8String:e->msl_dual];
            e->dual_lib = dual_src ? [g_dev newLibraryWithSource:dual_src options:rt_compile_options() error:&err] : nil;
            if (!e->dual_lib) { e->dual_retry_ns = rt_now_ns() + 60000000000ull; LOG("[vk] [RED] runtime dual-source shader %s failed to compile: %s", rt->key, (err ? err.localizedDescription.UTF8String : NULL) ?: "unknown"); }
        }
    }
    id<MTLLibrary> dlib = e->dual_lib;
    pthread_mutex_unlock(&g_rt_mu);
    if (!dlib) return nil;
    if (out_lib) *out_lib = dlib;
    return [dlib newFunctionWithName:[NSString stringWithFormat:@"vk_%s_d", s->entry[0] ? s->metal : rt->key]];
}

struct VkShaderModule_T { const shinfo *si; vk_rt_mod *rt; __strong id<MTLFunction> fn, fn_d; char key[17]; int tried_d; };   // fn_d: the dual-source variant vk_<key>_d, looked up on first use
static const shinfo *shader_entry(VkShaderModule m, const VkPipelineShaderStageCreateInfo *stage) {
    const shinfo *s = m->si; const char *m_key = m->key; vk_rt_mod *m_rt = m->rt;   /* r185 (02-4): m->key/rt releidos en los barridos de grupo y de entradas por pipeline */
    if (!s) return s;
    if (!s->entry[0] && !m_rt) {
        // r104: bsearch puede dar la fila sin entry de un grupo que sí
        // tiene entradas; solo es single-entry si ninguna fila de la
        // clave trae entry.
        const shinfo *g = s;
        while (g > g_sh && !memcmp(g[-1].key, m_key, 16)) g--;
        int multi = 0;
        for (const shinfo *t = g; t < g_sh + g_nsh && !memcmp(t->key, m_key, 16); t++) multi |= t->entry[0] != 0;
        if (!multi) return s;   // single-entry libraries, and in-memory test shaders
        s = g;
    } else if (!s->entry[0]) return s;
    /* r128 (03-9): stage y stage->pName se leian guest en sitio y el
     * nombre iba a strlen/CC_SHA256/%s sin cota: un pName sin terminar,
     * corto o desmapeado leia fuera de la asignacion y tumbaba el host
     * creando un pipeline, y uno con saltos forjaba lineas de log.
     * Foto acotada del stage y copia acotada del nombre (tope de entry
     * point, por trozos con plat_mem_read) antes de hashear/loguear;
     * sin copia entera terminada en NUL, sin entry. El nombre copiado
     * se sanea para el log (no imprimibles a '?'). */
    VkPipelineShaderStageCreateInfo st_copy;
    if (!stage || plat_mem_read((uint64_t)(uintptr_t)stage, &st_copy, sizeof st_copy) || !st_copy.pName) return NULL;
    stage = &st_copy;
    enum { ENTRY_NAME_MAX = 1024 };
    char entry_name[ENTRY_NAME_MAX + 1]; size_t entry_len = 0; int entry_done = 0;
    while (entry_len < ENTRY_NAME_MAX) {
        size_t want = ENTRY_NAME_MAX - entry_len > 64 ? 64 : ENTRY_NAME_MAX - entry_len;
        if (plat_mem_read((uint64_t)(uintptr_t)stage->pName + entry_len, entry_name + entry_len, want)) break;
        for (size_t i = 0; i < want; i++) if (!entry_name[entry_len + i]) { entry_len += i; entry_done = 1; break; }
        if (entry_done) break;
        entry_len += want;
    }
    if (!entry_done) {
        static _Atomic int once; if (!atomic_load(&once) && !atomic_exchange(&once, 1)) LOG("[vk] [RED] shader" /* r161 (02-6): exchange por repeticion; r208 (02-5): idem */ " %s: entry point name is not a readable NUL-terminated string within %d bytes: no entry", m_key, ENTRY_NAME_MAX);
        return NULL;
    }
    entry_name[entry_len] = 0;
    for (size_t i = 0; i < entry_len; i++) if ((unsigned char)entry_name[i] < 0x20 || (unsigned char)entry_name[i] == 0x7f) entry_name[i] = '?';
    uint8_t hash[CC_SHA256_DIGEST_LENGTH]; char key[17];
    CC_SHA256(entry_name, (CC_LONG)entry_len, hash);
    for (int i = 0; i < 8; i++) snprintf(key + 2 * i, 3, "%02x", hash[i]);
    VkShaderStageFlagBits stage_bits = stage->stage;   /* r185 (02-4): stage->stage releido por entrada y en los RED */
    if (m_rt) {
        rt_sh_entry *entries = m_rt->entries; int nentries = m_rt->nentries;   /* r185 (02-4) */
        for (int i = 0; i < nentries; i++) {
            const shinfo *e = &entries[i].info;
            VkShaderStageFlagBits kind = e->frag ? VK_SHADER_STAGE_FRAGMENT_BIT : e->comp ? VK_SHADER_STAGE_COMPUTE_BIT : VK_SHADER_STAGE_VERTEX_BIT;
            if (kind == stage_bits && !strcmp(e->entry, key)) return e;
        }
        RED8("shader %s has no entry %s for stage %#x", m_key, entry_name, stage_bits);   /* r128 (03-9): copia saneada, no el pName guest */
        return NULL;
    }
    while (s > g_sh && !memcmp(s[-1].key, m_key, 16)) s--;
    for (; s < g_sh + g_nsh && !memcmp(s->key, m_key, 16); s++) {
        VkShaderStageFlagBits kind = s->frag ? VK_SHADER_STAGE_FRAGMENT_BIT : s->comp ? VK_SHADER_STAGE_COMPUTE_BIT :
            s->geom_vp || s->geom_in ? VK_SHADER_STAGE_GEOMETRY_BIT : s->tess_points ? VK_SHADER_STAGE_TESSELLATION_CONTROL_BIT :
            s->tess_domain ? VK_SHADER_STAGE_TESSELLATION_EVALUATION_BIT : VK_SHADER_STAGE_VERTEX_BIT;
        if (kind == stage_bits && !strcmp(s->entry, key)) return s;
    }
    RED8("shader %s has no entry %s for stage %#x", m_key, entry_name, stage_bits);   /* r128 (03-9) */
    return NULL;
}
static const char *shader_metal_key(VkShaderModule m, const shinfo *s) {
    return s && s->entry[0] ? s->metal : m->key;
}
static id<MTLLibrary> shader_lib(VkShaderModule m, const shinfo *s) {
    if (m->rt) {
        rt_sh_entry *e = rt_entry_of(m->rt, s);
        return e ? e->lib : nil;
    }
    return g_lib;
}
static id<MTLFunction> shader_function(VkShaderModule m, const shinfo *s) {
    if (s && s->entry[0]) return [shader_lib(m, s) newFunctionWithName:[NSString stringWithFormat:@"vk_%s", s->metal]];
    return m->fn;
}
struct VkPipelineCache_T { int unused; };
// A result is valid once the Metal command buffer that wrote it has completed (g_done >= ticket).
// Timestamps use that command buffer's completion time in ns (timestampPeriod 1).
struct VkQueryPool_T { VkQueryType type; uint32_t n; _Atomic uint64_t *val, *ticket; };
struct VkSemaphore_T { int unused; };
#define FENCE_NONE UINT64_MAX
struct VkFence_T { _Atomic uint64_t val; };   // 0 = signalled; FENCE_NONE = unsignalled with nothing pending; otherwise signalled once g_done reaches it
struct VkEvent_T { _Atomic uint64_t val; int device_only; };   /* r121 (02-8) */   // the same encoding: set by the host (0), reset (FENCE_NONE), or set once the submit that sets it (its value) has completed

#define MAXB 64
enum { MAX_PUSH_DESCRIPTORS = 32 };
typedef struct { uint32_t binding, count, base; VkDescriptorType type; VkShaderStageFlags stages; int dyn, imm; } lbind;   // base: first element in a set's array; dyn: first dynamic offset in the set (-1 if not dynamic)
// refs: the handle and each set allocated from it (dsl_put frees on the last): Vulkan lets sets, and pipelines made with it, outlive vkDestroyDescriptorSetLayout
struct VkDescriptorSetLayout_T { _Atomic int refs; uint32_t n, total, ndyn; VkDescriptorSetLayoutCreateFlags flags; uint64_t key; lbind b[MAXB]; int8_t idx[128]; __strong PnVkSamplerMetal **imm; };
// A descriptor holds the Metal objects it was written with (retained), as a hardware descriptor holds a copy of the object's handle: a set may still name a view, sampler
// or buffer the game has destroyed (the hardware reads it only when a draw samples it), and the replay binds every element of an array the shader takes. Descriptors
// used to point at this layer's view / sampler / buffer structs, and Super Mario Galaxy 2 crashed reading a freed view's texture from element 1 of its 8-texture array
// when the ship took off after its first galaxy (GitHub issue 68). buf / off: the buffer's memory and its offset there plus the descriptor's; tex: an image view's
// texture or a texel buffer's
typedef struct { __strong id<MTLBuffer> buf; VkDeviceSize off; __strong id<MTLTexture> tex; __strong PnVkSamplerMetal *smp; } desc_t;
struct VkDescriptorPool_T { struct VkDescriptorSet_T *sets; uint32_t max_sets, live_sets, flags;   /* r122 (02-6) */ uint64_t budget, used; uint64_t budget_type[16], used_type[16]; int typed; };   /* r43: capacidad declarada del pool; r109 (02-5): por tipo */
struct VkDescriptorSet_T { VkDescriptorSetLayout L; VkDescriptorPool pool; struct VkDescriptorSet_T *prev, *next; desc_t *d; uint64_t gen; };   // d: L->total descriptors (ARC objects: no flexible array)
static _Atomic uint64_t g_set_gen;   // a new value at allocation and after every write/copy: cached argument buffers become stale
struct VkDescriptorUpdateTemplate_T { uint32_t n; VkPipelineBindPoint bp; VkDescriptorUpdateTemplateType type; VkDescriptorSetLayout dsl; VkPipelineLayout pl; uint32_t set; VkDescriptorUpdateTemplateEntry e[]; };   /* r122 (02-5) */
struct VkPipelineLayout_T { _Atomic int refs; uint32_t nset, pc_size, npc;   /* r223: refs como el DSL, el template lo guarda */ VkDescriptorSetLayout set[8]; uint64_t compat[8]; VkPushConstantRange pc[64]; };   /* r121 (02-5): rangos por etapa */   // compat: keys for the successive prefixes of the layout

typedef struct { VkFormat fmt; VkAttachmentLoadOp load, sload; VkAttachmentStoreOp store, sstore; VkSampleCountFlagBits samples; } ratt;   /* r122 (02-8) */
struct VkRenderPass_T { uint32_t natt, ncol; ratt att[16]; int col[8], res[8], depth; };
struct VkFramebuffer_T { uint32_t n, w, h, layers; VkImageView v[16]; };
// Each stage's argument buffer is encoded from one set; keep its resources alive and resident once per encoder.
typedef struct { uint8_t slot, set; __strong id<MTLArgumentEncoder> enc; VkDescriptorSet s; uint64_t gen, enc_id, buf_serial; __strong id<MTLBuffer> buf; NSUInteger buf_off; __strong NSArray *keep;
                 __unsafe_unretained id<MTLResource> *ro, *rw; uint32_t nro, nrw, ro_cap, rw_cap; } abuf_t;
// VK_EXT_extended_dynamic_state: all twelve dynamic states of the extension, applied directly on Metal without pipeline-state variants
enum {
    EDS_CULL     = 1u << 0,
    EDS_WIND     = 1u << 1,
    EDS_PRIM     = 1u << 2,
    EDS_VP_COUNT = 1u << 3,
    EDS_SC_COUNT = 1u << 4,
    EDS_STRIDE   = 1u << 5,
    EDS_DTEST    = 1u << 6,
    EDS_DWRITE   = 1u << 7,
    EDS_DCMP     = 1u << 8,
    EDS_DB_EN    = 1u << 9,
    EDS_STEST    = 1u << 10,
    EDS_SOP      = 1u << 11,
    EDS_DISCARD  = 1u << 12,   /* r64: VK_EXT_extended_dynamic_state2 */
    EDS_BIAS_EN  = 1u << 13,
    EDS_RESTART  = 1u << 14,
    EDS_DSS_MASK = EDS_DTEST | EDS_DWRITE | EDS_DCMP | EDS_STEST | EDS_SOP,
};
typedef struct {
    uint8_t dtest, dwrite, dcmp, stest;
    uint8_t f_fail, f_pass, f_dfail, f_cmp, f_rmask, f_wmask;
    uint8_t b_fail, b_pass, b_dfail, b_cmp, b_rmask, b_wmask;
} dss_key_t;
typedef struct { uint8_t used; dss_key_t k; __strong id<MTLDepthStencilState> dss; uint64_t use; } dss_ent_t;   /* r262 (03-3): sello de uso */
static dss_ent_t g_dss_cache[256];   // replay is serial under g_qmu
struct VkPipeline_T {
    __strong id<MTLRenderPipelineState> pso; __strong id<MTLDepthStencilState> dss;
    const shinfo *vs, *fs; uint32_t vb_mask; uint8_t vb_slot[14]; uint32_t vb_stride[14];
    __strong id<MTLComputePipelineState> cpso; const shinfo *cs; MTLSize wg;
    __strong id<MTLComputePipelineState> tess_vertex[3], tess_control;
    const shinfo *tc, *te, *gs; uint32_t input_points; uint8_t geom;
    uint32_t pc_size, nset; VkDescriptorSetLayout set[8]; uint64_t compat[8];   // copied from its pipeline layout, which may be destroyed first
    MTLPrimitiveType prim; MTLCullMode cull; int cull_both; MTLWinding wind; MTLTriangleFillMode fill; MTLDepthClipMode clip;
    int fan, restart, discard;   // a triangle fan, drawn as a list (fan_arrays, fan_indexed), its primitive restart and rasterizer discard (r64)
    int bias, dyn_bias, dyn_blend; float bias_c, bias_s, bias_cl; float blend[4]; uint32_t sref_f, sref_b;
    int db_ok, db_en, dyn_db, dbk; float db[2];   // depth bounds test (nvn_dbnd.h): format/rasterizer eligibility, pipeline enable, dynamic flag, and static resolved state
    char keys[288]; int told;   /* r201 (03-6): 16 etapas x (16+1) no cabian en 64: el informe truncaba claves */   // its shaders' keys, for the report of draws skipped (told: reported)
    uint32_t nviewport, eds;
    MTLViewport vp0, *vp; VkRect2D sc0, *sc;   // static state, with heap storage only for multiple viewports
    abuf_t ab[ST_COUNT][2]; int nab[ST_COUNT];   // at most two argument buffers per stage
    // Dynamic depth/stencil state: reference is the encoder's; depth/stencil test, write, compare, ops and masks resolve a cached MTLDepthStencilState
    VkLogicOp logic; int logic_on;   /* r194 (02-2): 0 era «ninguna» y VK_LOGIC_OP_CLEAR vale 0: CLEAR habilitado nunca se registraba en pre_draw */
    uint8_t compute_pipe;   /* r119 (02-1): de que punto de enlace es; un pipeline fallido no tiene ni pso ni cpso que lo diga */
    int has_depth, has_stencil, dtest, dwrite; MTLCompareFunction dcmp;
    int dyn_sref, dyn_smask, stencil; VkStencilOpState sf, sb; __strong id<MTLDepthStencilState> dss_dyn;
};
static int ab_init(VkPipeline p, int st, id<MTLFunction> fn, const shinfo *si) {
    if (!fn || !si) return 1;
    int nab = p->nab[st]; abuf_t *ab = p->ab[st];   /* r186 (02-3): p->nab[st]/p->ab[st][k] y r->slot/set releidos por recurso */
    for (int i = 0; i < si->nres; i++) {
        const shres *r = &si->res[i]; int k;
        if (!is_arg(r->kind)) continue;
        unsigned slot = r->slot, set = r->set;   /* r186 (02-3) */
        for (k = 0; k < nab && ab[k].slot != slot; k++) {}
        /* r125 (02-6): defensa para las filas runtime (vk_spirv),
         * que no pasan por sh_read_resources: mismo slot, otro set. */
        if (k < nab && ab[k].set != set) { RED1("shader %s: argument buffer slot %u serves two sets", si->key, slot); return 0; }
        if (k < nab) continue;
        if (k == 2) { RED1("shader %s: more than 2 argument buffers", si->key); return 0; }
        abuf_t *a = &ab[k]; a->slot = slot; a->set = set; a->enc = [fn newArgumentEncoderWithBufferIndex:slot];
        if (!a->enc) { RED1("shader %s: no argument encoder for buffer %u", si->key, slot); return 0; }
        p->nab[st] = ++nab;   /* r186 (02-3): escrito como antes, por alta */
    }
    return 1;
}
static void ab_free(VkPipeline p) {
    for (int st = 0; st < ST_COUNT; st++)
        for (int k = 0; k < 2; k++) {
            abuf_t *a = &p->ab[st][k]; a->enc = nil; a->buf = nil; a->keep = nil;
            free(a->ro); free(a->rw); a->ro = a->rw = NULL; a->ro_cap = a->rw_cap = a->nro = a->nrw = 0; a->buf_off = 0; a->buf_serial = 0;
        }
}
static int argbuf_ok(const shinfo *si) {
    if (!si) return 1;
    const shres *res = si->res; int nres = si->nres;   /* r186 (02-4): si->res[i]/nres por recurso y el ternario de tier muerto dentro de != Tier2 */
    for (int i = 0; i < nres; i++) if (is_arg(res[i].kind)) {
        if (g_ab_tier != MTLArgumentBuffersTier2) {
            RED1("shader %s: argument buffers require Metal Tier2 (device %s)", si->key, "Tier1");
            return 0;
        }
        return 1;
    }
    return 1;
}
struct VkCommandPool_T { struct VkCommandBuffer_T *cbs; };
typedef struct push_set { struct push_set *next; struct VkDescriptorSet_T set; } push_set;
typedef struct { uint64_t compat; VkDescriptorSet pushed; } recorded_set;
struct VkCommandBuffer_T {
    void *loader; VkCommandPool pool; struct VkCommandBuffer_T *prev, *next; uint8_t *buf; size_t n, cap;
    VkCommandBufferLevel level;   /* r116 (02-5): el nivel se comprobaba al asignar y se tiraba */
    push_set *pushes;
    recorded_set sets[2][8];
};
struct VkSwapchainKHR_T { uint32_t n, next; VkImage img[4]; uint64_t ticket[4]; uint8_t held[4]; pthread_mutex_t mu; pthread_cond_t cv; int retired; };   /* r116 (02-10): retirado al recrear con el como oldSwapchain */

static void *zalloc(size_t n) { void *p = calloc(1, n); if (!p) die("[vk] out of memory %zu", n); return p; }
/* r155 (02-1 a 02-5): solo sets y command buffers tenian registro
 * de vivos (r110/r111); el resto de handles se liberaba directo
 * en su destroy, asi que destruir dos veces el mismo (el patron
 * de salida que r110 ya vio en un juego real con sets e imagenes
 * de swapchain) era doble liberacion, y en memoria/sampler
 * ademas los contadores de cota bajaban dos veces. Registro
 * unico: cada handle entregado al guest se anota al crear y su
 * destroy lo reclama antes de tocarlo; sin reclamo no se toca
 * nada (tambien cubre un puntero artesanal y la conversion
 * YCbCr, que nunca nace).
 * r221 (02-1): el registro era un conjunto de punteros sin tipo:
 * un handle vivo de un tipo pasado al destroy de otro se
 * reclamaba y se liberaba como si fuera de ese tipo (campos
 * ajenos, contadores que no tocan, objeto liberado con el guest
 * creyendolo vivo), y vkDestroySamplerYcbcrConversion reclamaba
 * cualquier handle vivo sin liberarlo. Y el parcial que r155
 * declaraba seguia abierto: usar un handle destruido o
 * artesanal en cualquier otra funcion lo desreferenciaba sin
 * validar. El registro guarda ahora el tipo de cada handle y
 * cada entrada que desreferencia un handle guest exige antes
 * vivo-y-de-su-tipo (handle_kind_is), sin leer a traves del
 * puntero para probarlo. Las imagenes de swapchain se anotan
 * con tipo propio: validas como imagen (vista, copia), pero su
 * destroy sigue siendo no-op sin desreferenciarlas, y se
 * retiran del registro al destruir el swapchain. Parcial que
 * queda: una direccion liberada y reusada por un handle nuevo
 * del mismo tipo es indistinguible del viejo (ABA), como en
 * los registros de sets y command buffers.
 * r222 (02-2 a 02-7): el parcial del handle grabado y destruido
 * antes del submit se cierra revalidando en el replay (y en el
 * handler de completado) contra este registro: lo destruido se
 * salta como lo forjado al grabar, sin desreferenciarlo. Y la
 * liberacion de cada handle (sets y command buffers incluidos)
 * pasa por una cuarentena acotada como la de GL r221, para que
 * su direccion no se reuse enseguida y el handle viejo no
 * aliase el nuevo del mismo tipo (ABA residual tras agotar la
 * cuarentena, sin generacion en la representacion). */
enum { HK_SURFACE = 1, HK_MEMORY, HK_BUFFER, HK_BUFFERVIEW, HK_IMAGE, HK_SWAPIMAGE,
       HK_IMAGEVIEW, HK_SAMPLER, HK_DSL, HK_DPOOL, HK_DTEMPLATE, HK_PIPELAYOUT,
       HK_RENDERPASS, HK_FRAMEBUFFER, HK_SHADER, HK_PCACHE, HK_PIPELINE, HK_CPOOL,
       HK_EVENT, HK_FENCE, HK_QUERY, HK_SEMAPHORE, HK_SWAPCHAIN, HK_YCBCR };
static pthread_mutex_t g_handles_mu = PTHREAD_MUTEX_INITIALIZER; static CFMutableDictionaryRef g_handles;
static void *handle_live(void *p, int kind) {
    if (!p) return p;
    pthread_mutex_lock(&g_handles_mu);
    if (!g_handles) g_handles = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
    CFDictionarySetValue(g_handles, p, (void *)(uintptr_t)kind);
    pthread_mutex_unlock(&g_handles_mu);
    return p;
}
static int handle_kind_is(const void *p, int kind) {
    if (!p) return 0;
    pthread_mutex_lock(&g_handles_mu);
    int ok = g_handles && (int)(uintptr_t)CFDictionaryGetValue(g_handles, p) == kind;
    pthread_mutex_unlock(&g_handles_mu);
    return ok;
}
static int handle_is_image(const void *p) {   /* r221 (02-2): imagen propia o de swapchain */
    return handle_kind_is(p, HK_IMAGE) || handle_kind_is(p, HK_SWAPIMAGE);
}
static int handle_claim(void *p, int kind) {
    if (!p) return 0;
    pthread_mutex_lock(&g_handles_mu);
    int ok = g_handles && (int)(uintptr_t)CFDictionaryGetValue(g_handles, p) == kind;
    if (ok) CFDictionaryRemoveValue(g_handles, p);
    pthread_mutex_unlock(&g_handles_mu);
    return ok;
}
static void handle_forget(void *p) {   /* r221 (02-8): imagenes de swapchain al morir el swapchain */
    if (!p) return;
    pthread_mutex_lock(&g_handles_mu);
    if (g_handles) CFDictionaryRemoveValue(g_handles, p);
    pthread_mutex_unlock(&g_handles_mu);
}
/* r222 (02-7): cuarentena acotada de proceso (2048 bloques) para
 * el bloque de cada handle liberado, como la de sync/EGLImage en
 * GL (r221 02-9): sin ella el siguiente handle del mismo tipo
 * podia reusar la direccion y el handle viejo, ya destruido,
 * volvia a pasar handle_kind_is aliasando el nuevo. 2048 y no
 * 8192 porque un VkPipeline es ~1,5 KB: el retenido maximo si
 * todo fueran pipelines queda en unos 3 MB. */
static void handle_quarantine(void *p) {
    if (!p) return;
    static void *quar[2048]; static unsigned quar_next;
    static pthread_mutex_t quar_mu = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&quar_mu);
    void *old = quar[quar_next]; quar[quar_next] = p; quar_next = (quar_next + 1) & 2047;
    pthread_mutex_unlock(&quar_mu);
    free(old);
}

// ---------- Instance and physical device ----------
/* r61: specVersion era 1 en todas (menor r60); un guest que exija revisión >=2 de maintenance1/properties2 o >=3 de
 * dedicated_allocation no la veía y desactivaba la ruta. Valores reales de las cabeceras Vulkan. */
typedef struct { const char *name; uint32_t spec; } ext_t;
static VkResult fill_names(const ext_t *exts, uint32_t n, uint32_t *count, VkExtensionProperties *p) {
    if (!count) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-1) */
    if (!p) { *count = n; return VK_SUCCESS; }
    uint32_t k = umin(*count, n);
    for (uint32_t i = 0; i < k; i++) { memset(&p[i], 0, sizeof p[i]); strlcpy(p[i].extensionName, exts[i].name, sizeof p[i].extensionName); p[i].specVersion = exts[i].spec; }
    *count = k; return k < n ? VK_INCOMPLETE : VK_SUCCESS;
}
static const ext_t g_inst_ext[] = {{"VK_KHR_surface", VK_KHR_SURFACE_SPEC_VERSION}, {"VK_NN_vi_surface", VK_NN_VI_SURFACE_SPEC_VERSION},
                                   {"VK_EXT_debug_report", VK_EXT_DEBUG_REPORT_SPEC_VERSION},   /* r109 (02-3): implementada, no se anunciaba */
                                   {"VK_KHR_get_physical_device_properties2", VK_KHR_GET_PHYSICAL_DEVICE_PROPERTIES_2_SPEC_VERSION},
                                   {"VK_KHR_get_surface_capabilities2", VK_KHR_GET_SURFACE_CAPABILITIES_2_SPEC_VERSION}};
static const ext_t g_dev_ext[] = {{"VK_KHR_swapchain", VK_KHR_SWAPCHAIN_SPEC_VERSION},
                                  {"VK_KHR_descriptor_update_template", VK_KHR_DESCRIPTOR_UPDATE_TEMPLATE_SPEC_VERSION},
                                  {"VK_KHR_maintenance1", VK_KHR_MAINTENANCE1_SPEC_VERSION},
                                  {"VK_KHR_get_memory_requirements2", VK_KHR_GET_MEMORY_REQUIREMENTS_2_SPEC_VERSION},
                                  {"VK_KHR_dedicated_allocation", VK_KHR_DEDICATED_ALLOCATION_SPEC_VERSION},
                                  {"VK_KHR_bind_memory2", VK_KHR_BIND_MEMORY_2_SPEC_VERSION},
                                  {"VK_EXT_extended_dynamic_state", VK_EXT_EXTENDED_DYNAMIC_STATE_SPEC_VERSION},
                                  {"VK_EXT_extended_dynamic_state2", VK_EXT_EXTENDED_DYNAMIC_STATE_2_SPEC_VERSION},   /* r64 */
                                  {"VK_EXT_4444_formats", VK_EXT_4444_FORMATS_SPEC_VERSION},
                                  /* r60: dynamic rendering y synchronization2 ya estaban implementados y sus features
                                   * se anunciaban true, pero la extensión no salía en la lista: el guest conforme
                                   * que comprueba la lista nunca los habilitaba. */
                                  {"VK_KHR_dynamic_rendering", VK_KHR_DYNAMIC_RENDERING_SPEC_VERSION},
                                  {"VK_KHR_synchronization2", VK_KHR_SYNCHRONIZATION_2_SPEC_VERSION},
                                  {VK_KHR_IMAGE_FORMAT_LIST_EXTENSION_NAME, VK_KHR_IMAGE_FORMAT_LIST_SPEC_VERSION},
                                  {VK_KHR_PUSH_DESCRIPTOR_EXTENSION_NAME, VK_KHR_PUSH_DESCRIPTOR_SPEC_VERSION}};
/* r125 (02-9): nombres guest (extensiones, aplicacion, motor,
 * capa) iban crudos y sin cota al log: un ESC/salto inyectaba
 * lineas y un nombre enorme lo inundaba. Copia saneada/acotada
 * solo para registrar; la comparacion sigue con el original. */
static const char *vk_name_log(const char *s) {
    static _Thread_local char bufs[2][96]; static _Thread_local int turno;
    char *buf = bufs[turno ^= 1];
    if (!s) s = "(null)";
    size_t i = 0;
    for (; i + 1 < 96; i++) {   /* r132: ni el log desreferencia guest en sitio */
        unsigned char c;
        if (plat_mem_read((uint64_t)(uintptr_t)s + i, &c, 1) || !c) break;
        buf[i] = c < 0x20 || c == 0x7f || c >= 0x80 ? '?' : (char)c;
    }
    buf[i] = 0;
    return buf;
}
static void join_names(char *out, size_t n, const char *const *names, uint32_t count) {
    if (!out || !n) return;   /* r201 (03-7): out[0] con n=0 escribia fuera; o sin clamp pasaba de n al truncar */
    out[0] = 0; size_t o = 0;
    for (uint32_t i = 0; i < count && i < 256 && o + 2 < n; i++) { int w = snprintf(out + o, n - o, "%s%s", i ? " " : "", vk_name_log(names ? names[i] : NULL)); if (w > 0) o += (size_t)w < n - o ? (size_t)w : n - o - 1; }  /* r42: count guest sin cota leía el array fuera; r125 (02-9); r201 (03-7) */
    if (!count) strlcpy(out, "none", n);
}

static const char k_vi_swapchain_layer[] = "VK_LAYER_NN_vi_swapchain";

VK(vkEnumerateInstanceVersion, VkResult, uint32_t *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *v); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, v, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 v = (__typeof__(v))r132_s0.host;
 if (!v) return VK_ERROR_INITIALIZATION_FAILED; *v = VK_API_VERSION_1_1; return VK_SUCCESS; }   /* r106 (02-1) */
VK(vkEnumerateInstanceLayerProperties, VkResult, uint32_t *n, VkLayerProperties *p) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *n); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, n, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 n = (__typeof__(n))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(n?r132_bytes(*n,sizeof *p,1<<20):0); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, p, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 p = (__typeof__(p))r132_s1.host;

    if (!n) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-1) */
    if (!p) { *n = 1; return VK_SUCCESS; }
    if (!*n) return VK_INCOMPLETE;
    memset(&p[0], 0, sizeof p[0]);
    strlcpy(p[0].layerName, k_vi_swapchain_layer, sizeof p[0].layerName);
    p[0].specVersion = VK_API_VERSION_1_1;
    p[0].implementationVersion = 1;
    strlcpy(p[0].description, "Nintendo VI swapchain layer", sizeof p[0].description);
    *n = 1;
    return VK_SUCCESS;
}
VK(vkEnumerateInstanceExtensionProperties, VkResult, const char *layer, uint32_t *n, VkExtensionProperties *p) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s2 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 if (!r132_snap_str(&r132_s0, layer, 4096)) return VK_ERROR_INITIALIZATION_FAILED;
 layer = (__typeof__(layer))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *n); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, n, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 n = (__typeof__(n))r132_s1.host;
 { int64_t r132_n2 = (int64_t)(n?r132_bytes(*n,sizeof *p,1<<20):0); if (r132_n2 < 0 || !r132_snap_outz(&r132_s2, p, (size_t)r132_n2)) return VK_ERROR_INITIALIZATION_FAILED; }
 p = (__typeof__(p))r132_s2.host;

    if (!n) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-1) */
    if (layer) {
        *n = 0;
        return !strcmp(layer, k_vi_swapchain_layer) ? VK_SUCCESS : VK_ERROR_LAYER_NOT_PRESENT;
    }
    return fill_names(g_inst_ext, sizeof g_inst_ext / sizeof *g_inst_ext, n, p);
}
/* r109 (02-3): habilitar lo no anunciado devolvia SUCCESS y el guest
 * luego saltaba a una funcion nula de vk_lookup; el original devuelve
 * el error y el guest cae a su ruta sin la extension/capa/feature. */
static int ext_known(const ext_t *exts, uint32_t n, const char *name) {
    if (!name) return 0;
    for (uint32_t i = 0; i < n; i++) if (!strcmp(exts[i].name, name)) return 1;
    return 0;
}
static VkResult check_enabled(const ext_t *exts, uint32_t n, const char *const *names, uint32_t count) {
    if (count && !names) return VK_ERROR_EXTENSION_NOT_PRESENT;
    for (uint32_t i = 0; i < count && i < 256; i++)
        if (!ext_known(exts, n, names[i])) { RED8("extension %s not present", vk_name_log(names[i])); return VK_ERROR_EXTENSION_NOT_PRESENT; }   /* r125 (02-9) */   /* r153 (02-1): logs de creacion/bind repetibles por el guest sin cota; primeras 8 por sitio, como r152 (02-7) */
    return count > 256 ? VK_ERROR_EXTENSION_NOT_PRESENT : VK_SUCCESS;
}
VK(vkCreateInstance, VkResult, const VkInstanceCreateInfo *ci, const VkAllocationCallbacks *a, VkInstance *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!ci||(r132_list_add(&r132_l,(void**)&(ci->pApplicationInfo),sizeof(VkApplicationInfo),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!ci||(!ci->pApplicationInfo||(r132_list_add_str(&r132_l,&(ci->pApplicationInfo->pApplicationName),4096)&&r132_list_add_str(&r132_l,&(ci->pApplicationInfo->pEngineName),4096))))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!ci||(r132_list_add_names(&r132_l,&(ci->ppEnabledLayerNames),ci->enabledLayerCount)&&r132_list_add_names(&r132_l,&(ci->ppEnabledExtensionNames),ci->enabledExtensionCount)))) return VK_ERROR_INITIALIZATION_FAILED;

    (void)a; if (!ci || !out) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-1) */
    /* r125 (02-7): flags reservados/ajenos (enumerar portabilidad
     * incluido: no se anuncia) se aceptaban en silencio, como los
     * de buffer/imagen ya rechazados. */
    if (ci->flags) return VK_ERROR_INITIALIZATION_FAILED;
    { VkResult er = check_enabled(g_inst_ext, sizeof g_inst_ext / sizeof *g_inst_ext, ci->ppEnabledExtensionNames, ci->enabledExtensionCount);
      if (er) return er; }
    uint32_t nlayers = ci->enabledLayerCount; const char *const *layer_names = ci->ppEnabledLayerNames;   /* r185 (02-5): enabledLayerCount/ppEnabledLayerNames releidos en guarda, bucle y cota */
    if (nlayers && !layer_names) return VK_ERROR_LAYER_NOT_PRESENT;
    for (uint32_t i = 0; i < nlayers && i < 256; i++) {
        const char *layer_name = layer_names[i];   /* r185 (02-5) */
        if (!layer_name || strcmp(layer_name, k_vi_swapchain_layer)) return VK_ERROR_LAYER_NOT_PRESENT;
    }
    if (nlayers > 256) return VK_ERROR_LAYER_NOT_PRESENT;
    {   /* r125 (02-2): DM_VK_LOG=0 encendia el log por presencia,
         * contra su propio nombre (DM_VK_LOG=1 en la cabecera) y
         * contra los lectores 0/1 del front; solo el "1" exacto
         * (con espacios de env.txt), lo demas apagado y registrado
         * si no es "0"/vacio. */
        const char *e = getenv("DM_VK_LOG");
        int on = 0;
        if (e && strnlen(e, 257) > 256) e = "largo";   /* r198 (03-6): recorte/strlen escaneaban un env enorme entero por un 0/1; cae al [RED] como la basura */
        if (e) {
            while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;   /* r152 (03-9): CRLF de cabeza, como la cola */
            size_t n = strlen(e);
            while (n && (e[n - 1] == ' ' || e[n - 1] == '\t' || e[n - 1] == '\r' || e[n - 1] == '\n')) n--;
            if (n == 1 && e[0] == '1') on = 1;
            else if (n && !(n == 1 && e[0] == '0'))
                LOG("[vk] [RED] DM_VK_LOG is not 0/1; logging stays off");
        }
        atomic_store(&g_log, on);
    }
    const VkApplicationInfo *ai = ci->pApplicationInfo; char ext[512];
    join_names(ext, sizeof ext, ci->ppEnabledExtensionNames, ci->enabledExtensionCount);
    VLOG("CreateInstance: application %s, engine %s, API %u.%u; extensions %s; %u layers", vk_name_log(ai ? ai->pApplicationName : NULL),
         vk_name_log(ai ? ai->pEngineName : NULL), ai ? VK_API_VERSION_MAJOR(ai->apiVersion) : 0, ai ? VK_API_VERSION_MINOR(ai->apiVersion) : 0, ext, ci->enabledLayerCount);   /* r125 (02-9) */
    *out = &g_inst; return VK_SUCCESS;
}
VK(vkDestroyInstance, void, VkInstance i, const VkAllocationCallbacks *a) { (void)i; (void)a; }
// VK_EXT_debug_report: a game that enabled it calls its functions without checking the lookup (Super Mario 3D All-Stars' Super Mario 64 called the null pointer).
// The layer reports nothing, so the callback object is a token that is never called
VK(vkCreateDebugReportCallbackEXT, VkResult, VkInstance i, const VkDebugReportCallbackCreateInfoEXT *ci, const VkAllocationCallbacks *a, VkDebugReportCallbackEXT *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    (void)i; (void)a; if (!ci || !out || !ci->pfnCallback || (ci->flags & ~0x1fu)) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-1); r113 (02-10): ci/callback nulos o flags ajenos creaban el token igual */
    static _Atomic uint64_t next;   /* r126 (02-5): contador pelado entre hilos guest, tokens repetidos */
    *out = (VkDebugReportCallbackEXT)(uintptr_t)(0x1000 + atomic_fetch_add(&next, 1) + 1); return VK_SUCCESS;
}
VK(vkDestroyDebugReportCallbackEXT, void, VkInstance i, VkDebugReportCallbackEXT cb, const VkAllocationCallbacks *a) { (void)i; (void)cb; (void)a; }
VK(vkDebugReportMessageEXT, void, VkInstance i, VkDebugReportFlagsEXT f, VkDebugReportObjectTypeEXT t, uint64_t o, size_t loc, int32_t code, const char *layer, const char *msg) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 if (!r132_snap_str(&r132_s0, layer, 4096)) return;
 layer = (__typeof__(layer))r132_s0.host;
 if (!r132_snap_str(&r132_s1, msg, 8192)) return;
 msg = (__typeof__(msg))r132_s1.host;

    /* r126 (02-5): layer/msg del guest iban crudos y sin cota al
     * log, residual de vk_name_log r125 (02-9). */
    (void)i; (void)f; (void)t; (void)o; (void)loc; (void)code; VLOG("debug report from the game: %s: %s", vk_name_log(layer), vk_name_log(msg));
}
VK(vkEnumeratePhysicalDevices, VkResult, VkInstance i, uint32_t *n, VkPhysicalDevice *p) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *n); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, n, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 n = (__typeof__(n))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(n?r132_bytes(*n,sizeof *p,1<<20):0); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, p, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 p = (__typeof__(p))r132_s1.host;

    (void)i; if (!n) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-1) */
    if (!p) { *n = 1; return VK_SUCCESS; }
    if (!*n) return VK_INCOMPLETE;
    *n = 1; p[0] = &g_pdev; return VK_SUCCESS;
}
// Properties and limits: a Tegra X1 under NVIDIA's Switch driver, except where Metal is stricter
static void pdev_props(VkPhysicalDeviceProperties *p) {
    memset(p, 0, sizeof *p);
    p->apiVersion = VK_API_VERSION_1_1; p->driverVersion = VK_MAKE_API_VERSION(0, 1, 0, 0); p->vendorID = 0x10de; p->deviceID = 0x92ba;
    p->deviceType = VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU; strlcpy(p->deviceName, "NVIDIA Tegra X1 (nvgpu)", sizeof p->deviceName);
    VkPhysicalDeviceLimits *l = &p->limits;
    l->maxImageDimension1D = l->maxImageDimension2D = l->maxImageDimensionCube = 16384; l->maxImageDimension3D = 2048; l->maxImageArrayLayers = 2048;
    l->maxTexelBufferElements = 1u << 27; l->maxUniformBufferRange = 65536; l->maxStorageBufferRange = 1u << 30; l->maxPushConstantsSize = 256;
    l->maxMemoryAllocationCount = 4096; l->maxSamplerAllocationCount = 4000; l->bufferImageGranularity = 1024; l->maxBoundDescriptorSets = 8;
    l->maxPerStageDescriptorSamplers = 16; l->maxPerStageDescriptorUniformBuffers = 15; l->maxPerStageDescriptorStorageBuffers = 16;
    l->maxPerStageDescriptorSampledImages = 31; l->maxPerStageDescriptorStorageImages = 8; l->maxPerStageDescriptorInputAttachments = 8; l->maxPerStageResources = 128;
    l->maxDescriptorSetSamplers = 4000; l->maxDescriptorSetUniformBuffers = 90; l->maxDescriptorSetUniformBuffersDynamic = 15;
    l->maxDescriptorSetStorageBuffers = 96; l->maxDescriptorSetStorageBuffersDynamic = 16; l->maxDescriptorSetSampledImages = 4096;
    l->maxDescriptorSetStorageImages = 4096; l->maxDescriptorSetInputAttachments = 8;
    l->maxVertexInputAttributes = 31; l->maxVertexInputBindings = 14; l->maxVertexInputAttributeOffset = 2047; l->maxVertexInputBindingStride = 2048; l->maxVertexOutputComponents = 128;
    l->maxFragmentInputComponents = 128; l->maxFragmentOutputAttachments = 8; l->maxFragmentDualSrcAttachments = 1; l->maxFragmentCombinedOutputResources = 16;
    l->maxComputeSharedMemorySize = 32768; l->maxComputeWorkGroupCount[0] = l->maxComputeWorkGroupCount[1] = l->maxComputeWorkGroupCount[2] = 65535;
    l->maxComputeWorkGroupInvocations = 1024; l->maxComputeWorkGroupSize[0] = l->maxComputeWorkGroupSize[1] = 1024; l->maxComputeWorkGroupSize[2] = 64;
    l->subPixelPrecisionBits = 8; l->subTexelPrecisionBits = 8; l->mipmapPrecisionBits = 8; l->maxDrawIndexedIndexValue = 0xffffffffu; l->maxDrawIndirectCount = 0xffffffffu;
    l->maxSamplerLodBias = 15; l->maxSamplerAnisotropy = 16; l->maxViewports = max_viewports(); l->maxViewportDimensions[0] = l->maxViewportDimensions[1] = 16384;
    l->viewportBoundsRange[0] = -32768; l->viewportBoundsRange[1] = 32767; l->viewportSubPixelBits = 8;
    l->minMemoryMapAlignment = 64; l->minTexelBufferOffsetAlignment = 256; l->minUniformBufferOffsetAlignment = 256; l->minStorageBufferOffsetAlignment = 256;
    l->minTexelOffset = -8; l->maxTexelOffset = 7; l->minTexelGatherOffset = -32; l->maxTexelGatherOffset = 31;
    l->minInterpolationOffset = -0.5f; l->maxInterpolationOffset = 0.4375f; l->subPixelInterpolationOffsetBits = 4;
    l->maxFramebufferWidth = l->maxFramebufferHeight = 16384; l->maxFramebufferLayers = 2048;
    l->framebufferColorSampleCounts = l->framebufferDepthSampleCounts = l->framebufferStencilSampleCounts = l->framebufferNoAttachmentsSampleCounts = 0x7;
    l->maxColorAttachments = 8; l->sampledImageColorSampleCounts = l->sampledImageIntegerSampleCounts = l->sampledImageDepthSampleCounts = l->sampledImageStencilSampleCounts = 0x7;
    l->storageImageSampleCounts = 1; l->maxSampleMaskWords = 1; l->timestampComputeAndGraphics = g_ts_ok ? 1 : 0; l->timestampPeriod = 1;
    l->maxClipDistances = 8; l->maxCullDistances = 0; l->maxCombinedClipAndCullDistances = 8; l->discreteQueuePriorities = 2;
    l->pointSizeRange[0] = 1; l->pointSizeRange[1] = 511; l->lineWidthRange[0] = l->lineWidthRange[1] = 1; l->pointSizeGranularity = 0.0625f; l->lineWidthGranularity = 0;
    l->strictLines = 1; l->standardSampleLocations = 1; l->optimalBufferCopyOffsetAlignment = 256; l->nonCoherentAtomSize = 64;
    // Metal blits accept texel-aligned pitches. REI pads staging rows to this optional hint but leaves bufferRowLength zero, which requests tight packing.
    l->optimalBufferCopyRowPitchAlignment = 1;
}
static void pdev_feats(VkPhysicalDeviceFeatures *f) {
    memset(f, 0, sizeof *f);
    f->robustBufferAccess = f->fullDrawIndexUint32 = f->imageCubeArray = f->independentBlend = f->sampleRateShading = f->dualSrcBlend = 1;
    f->multiDrawIndirect = f->drawIndirectFirstInstance = f->depthClamp = f->depthBiasClamp = f->fillModeNonSolid = f->largePoints = f->samplerAnisotropy = 1;
    f->textureCompressionETC2 = f->textureCompressionBC = f->textureCompressionASTC_LDR = f->occlusionQueryPrecise = f->fragmentStoresAndAtomics = 1;
    f->shaderImageGatherExtended = f->shaderClipDistance = f->shaderResourceMinLod = 1;
    /* r60: geometría, teselación y depth-bounds están implementados (captura
     * tess/geom y nvn_dbnd) y el Tegra original los anuncia, pero salían a 0:
     * el guest conforme desactivaba esas rutas o se negaba a arrancar. */
    f->geometryShader = f->tessellationShader = f->depthBounds = f->alphaToOne = 1;   /* r63: alphaToOne servido en el PSO (abajo), no se anunciaba */
    f->multiViewport = max_viewports() > 1;
}
static void pdev_mem(VkPhysicalDeviceMemoryProperties *m) {
    memset(m, 0, sizeof *m);
    const VkMemoryPropertyFlags dl = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, hv = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    m->memoryTypeCount = 3;
    m->memoryTypes[0] = (VkMemoryType){dl, 0}; m->memoryTypes[1] = (VkMemoryType){dl | hv, 0}; m->memoryTypes[2] = (VkMemoryType){dl | hv | VK_MEMORY_PROPERTY_HOST_CACHED_BIT, 0};
    m->memoryHeapCount = 1; m->memoryHeaps[0] = (VkMemoryHeap){VK_HEAP_BYTES, VK_MEMORY_HEAP_DEVICE_LOCAL_BIT};
}
static void dedicated_req(void *pn) {
    int pn_n = 0;
    for (VkBaseOutStructure *s = pn; s && pn_n++ < 64; s = s->pNext)   /* pNext cíclico colgaba */
        if (s->sType == VK_STRUCTURE_TYPE_MEMORY_DEDICATED_REQUIREMENTS) { VkMemoryDedicatedRequirements *d = (void *)s; d->prefersDedicatedAllocation = d->requiresDedicatedAllocation = VK_FALSE; }
}
VK(vkGetPhysicalDeviceProperties, void, VkPhysicalDevice pd, VkPhysicalDeviceProperties *p) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *p); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, p, (size_t)r132_n0)) return; }
 p = (__typeof__(p))r132_s0.host;
 (void)pd; if (p) pdev_props(p); }   /* r106 (02-2) */
/* r109 (02-4): el cuerpo de cada struct pNext conocida se pone a cero
 * antes de escribir lo soportado; si no, lo no soportado quedaba con
 * lo que el guest hubiera dejado en la struct. */
static void zero_pnext_body(void *s, size_t size) {
    if (size > sizeof(VkBaseOutStructure)) memset((char *)s + sizeof(VkBaseOutStructure), 0, size - sizeof(VkBaseOutStructure));
}
VK(vkGetPhysicalDeviceProperties2, void, VkPhysicalDevice pd, VkPhysicalDeviceProperties2 *p) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *p); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, p, (size_t)r132_n0)) return; }
 p = (__typeof__(p))r132_s0.host;
 if (!(!p||(r132_list_add_chain(&r132_l,(void**)&(p->pNext),1)))) return;

    (void)pd; if (!p) return; pdev_props(&p->properties);   /* r106 (02-2) */
    int pn_n = 0;
    for (VkBaseOutStructure *s = p->pNext; s && pn_n++ < 64; s = s->pNext) {
        __auto_type stype = s->sType;   /* r180 (02-7): s->sType releido en cada rama de la cadena pNext */
        if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PUSH_DESCRIPTOR_PROPERTIES_KHR) {
            zero_pnext_body(s, sizeof(VkPhysicalDevicePushDescriptorPropertiesKHR));
            ((VkPhysicalDevicePushDescriptorPropertiesKHR *)(void *)s)->maxPushDescriptors = MAX_PUSH_DESCRIPTORS;
        } else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_PROPERTIES) zero_pnext_body(s, sizeof(VkPhysicalDeviceVulkan11Properties));
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_PROPERTIES) zero_pnext_body(s, sizeof(VkPhysicalDeviceVulkan12Properties));
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_PROPERTIES) zero_pnext_body(s, sizeof(VkPhysicalDeviceVulkan13Properties));
        /* r111 (02-1): las structs 1.1 sueltas (no la agregada) no se
         * rellenaban: el guest leia su propia basura como respuesta. */
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ID_PROPERTIES) zero_pnext_body(s, sizeof(VkPhysicalDeviceIDProperties));
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MULTIVIEW_PROPERTIES) zero_pnext_body(s, sizeof(VkPhysicalDeviceMultiviewProperties));
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MAINTENANCE_3_PROPERTIES) zero_pnext_body(s, sizeof(VkPhysicalDeviceMaintenance3Properties));
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_POINT_CLIPPING_PROPERTIES) zero_pnext_body(s, sizeof(VkPhysicalDevicePointClippingProperties));
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROTECTED_MEMORY_PROPERTIES) zero_pnext_body(s, sizeof(VkPhysicalDeviceProtectedMemoryProperties));
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_PROPERTIES) {
            zero_pnext_body(s, sizeof(VkPhysicalDeviceSubgroupProperties));
            ((VkPhysicalDeviceSubgroupProperties *)(void *)s)->subgroupSize = 32;   // el warp del Tegra; etapas/operaciones a 0, no anunciadas
        }
    }
}
VK(vkGetPhysicalDeviceFeatures, void, VkPhysicalDevice pd, VkPhysicalDeviceFeatures *f) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *f); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, f, (size_t)r132_n0)) return; }
 f = (__typeof__(f))r132_s0.host;
 (void)pd; if (f) pdev_feats(f); }   /* r106 (02-2) */
static void pdev_feats_ext(void *pn) {
    int pn_n = 0;
    for (VkBaseOutStructure *s = pn; s && pn_n++ < 64; s = s->pNext) {
        __auto_type stype = s->sType;   /* r180 (02-7): idem en features */
        /* r109 (02-4): cero primero, lo soportado despues */
        if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTENDED_DYNAMIC_STATE_FEATURES_EXT) zero_pnext_body(s, sizeof(VkPhysicalDeviceExtendedDynamicStateFeaturesEXT));
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTENDED_DYNAMIC_STATE_2_FEATURES_EXT) zero_pnext_body(s, sizeof(VkPhysicalDeviceExtendedDynamicState2FeaturesEXT));
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_4444_FORMATS_FEATURES_EXT) zero_pnext_body(s, sizeof(VkPhysicalDevice4444FormatsFeaturesEXT));
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SYNCHRONIZATION_2_FEATURES) zero_pnext_body(s, sizeof(VkPhysicalDeviceSynchronization2Features));
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DYNAMIC_RENDERING_FEATURES) zero_pnext_body(s, sizeof(VkPhysicalDeviceDynamicRenderingFeatures));
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES) zero_pnext_body(s, sizeof(VkPhysicalDeviceVulkan11Features));
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES) zero_pnext_body(s, sizeof(VkPhysicalDeviceVulkan12Features));
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES) zero_pnext_body(s, sizeof(VkPhysicalDeviceVulkan13Features));
        /* r111 (02-1): features 1.1 sueltas, todas a 0 (no
         * implementadas: multiview ya sale RED en BeginRendering) */
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MULTIVIEW_FEATURES) zero_pnext_body(s, sizeof(VkPhysicalDeviceMultiviewFeatures));
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VARIABLE_POINTERS_FEATURES) zero_pnext_body(s, sizeof(VkPhysicalDeviceVariablePointersFeatures));
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROTECTED_MEMORY_FEATURES) zero_pnext_body(s, sizeof(VkPhysicalDeviceProtectedMemoryFeatures));
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SAMPLER_YCBCR_CONVERSION_FEATURES) zero_pnext_body(s, sizeof(VkPhysicalDeviceSamplerYcbcrConversionFeatures));
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_DRAW_PARAMETERS_FEATURES) zero_pnext_body(s, sizeof(VkPhysicalDeviceShaderDrawParametersFeatures));
        if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTENDED_DYNAMIC_STATE_FEATURES_EXT)
            ((VkPhysicalDeviceExtendedDynamicStateFeaturesEXT *)(void *)s)->extendedDynamicState = VK_TRUE;
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTENDED_DYNAMIC_STATE_2_FEATURES_EXT)
            ((VkPhysicalDeviceExtendedDynamicState2FeaturesEXT *)(void *)s)->extendedDynamicState2 = VK_TRUE;   /* r64: discard/bias-enable/restart dinámicos; logicOp y patchControlPoints quedan a 0 */
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_4444_FORMATS_FEATURES_EXT) {
            VkPhysicalDevice4444FormatsFeaturesEXT *x = (void *)s; x->formatA4R4G4B4 = x->formatA4B4G4R4 = VK_TRUE;
        } else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SYNCHRONIZATION_2_FEATURES)
            ((VkPhysicalDeviceSynchronization2Features *)(void *)s)->synchronization2 = VK_TRUE;
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DYNAMIC_RENDERING_FEATURES)
            ((VkPhysicalDeviceDynamicRenderingFeatures *)(void *)s)->dynamicRendering = VK_TRUE;
        else if (stype == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES) {
            VkPhysicalDeviceVulkan13Features *x = (void *)s;
            x->synchronization2 = VK_TRUE; x->dynamicRendering = VK_TRUE;
        }
    }
}
VK(vkGetPhysicalDeviceFeatures2, void, VkPhysicalDevice pd, VkPhysicalDeviceFeatures2 *f) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *f); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, f, (size_t)r132_n0)) return; }
 f = (__typeof__(f))r132_s0.host;
 if (!(!f||(r132_list_add_chain(&r132_l,(void**)&(f->pNext),1)))) return;
 (void)pd; if (!f) return; pdev_feats(&f->features); pdev_feats_ext(f->pNext); }   /* r106 (02-2) */
/* r110 (02-1): las features en cadena pNext de vkCreateDevice no se
 * validaban (residual de r109 (02-3)): habilitar lo que la query
 * anuncia a 0 devolvia SUCCESS y el guest usaba la ruta no
 * implementada. Cada struct conocida se compara con la plantilla que
 * pdev_feats_ext anuncia; Features2 ademas contra el core y su cadena. */
static VkResult check_feature_chain(const void *pn, int depth) {
    /* r269 (03-1): pasado el tope de anidamiento se devolvia
     * SUCCESS sin mirar: cinco Features2 anidadas escondian una
     * feature no presente tras la quinta y el guest la usaba.
     * Lo que no se puede verificar no se aprueba. */
    if (depth > 4) { RED8("feature chain nested past 4 Features2: not verified, refused"); return VK_ERROR_FEATURE_NOT_PRESENT; }
    int pn_n = 0;
    const VkBaseInStructure *x = pn;
    for (; x && pn_n++ < 64; x = x->pNext) {
        if (x->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2) {
            const VkPhysicalDeviceFeatures2 *f2 = (const void *)x;
            VkPhysicalDeviceFeatures have; pdev_feats(&have);
            const VkBool32 *want = (const VkBool32 *)&f2->features, *got = (const VkBool32 *)&have;
            for (size_t i = 0; i < sizeof have / sizeof(VkBool32); i++)
                if (want[i] && !got[i]) { RED8("enabled feature %zu not present (Features2)", i); return VK_ERROR_FEATURE_NOT_PRESENT; }
            VkResult r = check_feature_chain(f2->pNext, depth + 1);
            if (r) return r;
            continue;
        }
        size_t size = 0;
        switch (x->sType) {
            case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTENDED_DYNAMIC_STATE_FEATURES_EXT: size = sizeof(VkPhysicalDeviceExtendedDynamicStateFeaturesEXT); break;
            case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTENDED_DYNAMIC_STATE_2_FEATURES_EXT: size = sizeof(VkPhysicalDeviceExtendedDynamicState2FeaturesEXT); break;
            case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_4444_FORMATS_FEATURES_EXT: size = sizeof(VkPhysicalDevice4444FormatsFeaturesEXT); break;
            case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SYNCHRONIZATION_2_FEATURES: size = sizeof(VkPhysicalDeviceSynchronization2Features); break;
            case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DYNAMIC_RENDERING_FEATURES: size = sizeof(VkPhysicalDeviceDynamicRenderingFeatures); break;
            case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES: size = sizeof(VkPhysicalDeviceVulkan11Features); break;
            case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES: size = sizeof(VkPhysicalDeviceVulkan12Features); break;
            case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES: size = sizeof(VkPhysicalDeviceVulkan13Features); break;
            /* r111 (02-1): habilitar una feature 1.1 suelta a 0 tambien es FEATURE_NOT_PRESENT */
            case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MULTIVIEW_FEATURES: size = sizeof(VkPhysicalDeviceMultiviewFeatures); break;
            case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VARIABLE_POINTERS_FEATURES: size = sizeof(VkPhysicalDeviceVariablePointersFeatures); break;
            case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROTECTED_MEMORY_FEATURES: size = sizeof(VkPhysicalDeviceProtectedMemoryFeatures); break;
            case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SAMPLER_YCBCR_CONVERSION_FEATURES: size = sizeof(VkPhysicalDeviceSamplerYcbcrConversionFeatures); break;
            case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_DRAW_PARAMETERS_FEATURES: size = sizeof(VkPhysicalDeviceShaderDrawParametersFeatures); break;
            default: break;
        }
        if (!size) continue;   /* otra struct de creacion, no de features */
        unsigned char tmpl[512]; memset(tmpl, 0, sizeof tmpl);
        *(VkStructureType *)tmpl = x->sType;
        pdev_feats_ext(tmpl);
        const VkBool32 *want = (const VkBool32 *)((const char *)x + sizeof(VkBaseInStructure));
        const VkBool32 *got = (const VkBool32 *)(tmpl + sizeof(VkBaseInStructure));
        for (size_t i = 0; i < (size - sizeof(VkBaseInStructure)) / sizeof(VkBool32); i++)
            if (want[i] && !got[i]) { RED8("enabled pNext feature (sType %d, campo %zu) not present", x->sType, i); return VK_ERROR_FEATURE_NOT_PRESENT; }
    }
    if (x) { RED8("feature chain past 64 nodes: not verified, refused"); return VK_ERROR_FEATURE_NOT_PRESENT; }   /* r270 (03-1): idem anidamiento r269, por longitud */
    return VK_SUCCESS;
}
VK(vkGetPhysicalDeviceMemoryProperties, void, VkPhysicalDevice pd, VkPhysicalDeviceMemoryProperties *m) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *m); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, m, (size_t)r132_n0)) return; }
 m = (__typeof__(m))r132_s0.host;
 (void)pd; if (m) pdev_mem(m); }   /* r106 (02-2) */
VK(vkGetPhysicalDeviceMemoryProperties2, void, VkPhysicalDevice pd, VkPhysicalDeviceMemoryProperties2 *m) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *m); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, m, (size_t)r132_n0)) return; }
 m = (__typeof__(m))r132_s0.host;
 if (!(!m||(r132_list_add_chain(&r132_l,(void**)&(m->pNext),1)))) return;
 (void)pd; if (m) pdev_mem(&m->memoryProperties); }   /* r106 (02-2) */
VK(vkGetPhysicalDeviceQueueFamilyProperties, void, VkPhysicalDevice pd, uint32_t *n, VkQueueFamilyProperties *p) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *n); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, n, (size_t)r132_n0)) return; }
 n = (__typeof__(n))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(n?r132_bytes(*n,sizeof *p,1<<20):0); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, p, (size_t)r132_n1)) return; }
 p = (__typeof__(p))r132_s1.host;

    (void)pd; if (!n) return;   /* r106 (02-2) */
    if (!p) { *n = 1; return; }
    if (!*n) return;
    dev_init();
    *n = 1; p[0] = (VkQueueFamilyProperties){VK_QUEUE_GRAPHICS_BIT | VK_QUEUE_COMPUTE_BIT | VK_QUEUE_TRANSFER_BIT, 16, g_ts_ok ? 64u : 0u, {1, 1, 1}};   // every VkQueue is the same serial Metal queue
}
// Apple Metal's read-write texture format tiers: tier 1 supports R32 float/uint/sint, and tier 2 adds the formats below.
// https://developer.apple.com/documentation/metal/mtlreadwritetexturetier/tier1
// https://developer.apple.com/documentation/metal/mtlreadwritetexturetier/tier2
static int storage_image_supported(VkFormat f) {
    switch (f) {
        case VK_FORMAT_R32_SFLOAT: case VK_FORMAT_R32_UINT: case VK_FORMAT_R32_SINT:
            return g_rw_tex_tier == MTLReadWriteTextureTier1 || g_rw_tex_tier == MTLReadWriteTextureTier2;
        default: break;
    }
    if (g_rw_tex_tier != MTLReadWriteTextureTier2) return 0;
    switch (f) {
        case VK_FORMAT_R32G32B32A32_SFLOAT: case VK_FORMAT_R32G32B32A32_UINT: case VK_FORMAT_R32G32B32A32_SINT:
        case VK_FORMAT_R16G16B16A16_SFLOAT: case VK_FORMAT_R16G16B16A16_UINT: case VK_FORMAT_R16G16B16A16_SINT:
        case VK_FORMAT_R8G8B8A8_UNORM: case VK_FORMAT_R8G8B8A8_UINT: case VK_FORMAT_R8G8B8A8_SINT:
        case VK_FORMAT_R16_SFLOAT: case VK_FORMAT_R16_UINT: case VK_FORMAT_R16_SINT:
        case VK_FORMAT_R8_UNORM: case VK_FORMAT_R8_UINT: case VK_FORMAT_R8_SINT:
            return 1;
        default: return 0;
    }
}
VK(vkGetPhysicalDeviceFormatProperties, void, VkPhysicalDevice pd, VkFormat format, VkFormatProperties *p) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *p); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, p, (size_t)r132_n0)) return; }
 p = (__typeof__(p))r132_s0.host;

    (void)pd; if (!p) return; dev_init(); memset(p, 0, sizeof *p);   /* r106 (02-2) */
    const fmt_t *f = fmt_of(format); if (!f) return;
    if (f->vf != MTLVertexFormatInvalid) p->bufferFeatures |= VK_FORMAT_FEATURE_VERTEX_BUFFER_BIT;
    if (f->pf == MTLPixelFormatInvalid) return;
    VkFormatFeatureFlags t = VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT | VK_FORMAT_FEATURE_TRANSFER_SRC_BIT | VK_FORMAT_FEATURE_TRANSFER_DST_BIT | VK_FORMAT_FEATURE_BLIT_SRC_BIT;
    __auto_type fkind = f->kind; int storage_ok = storage_image_supported(format);   /* r180 (02-8): f->kind releido en cada rama y storage_image_supported pedido dos veces por consulta */
    if (fkind != K_INT && fkind != K_STENCIL) t |= VK_FORMAT_FEATURE_SAMPLED_IMAGE_FILTER_LINEAR_BIT;   /* r180 (02-8) */
    if (storage_ok) t |= VK_FORMAT_FEATURE_STORAGE_IMAGE_BIT;   /* r180 (02-8) */
    if (fkind == K_COLOR || fkind == K_INT) {   /* r180 (02-8) */
        t |= VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT | VK_FORMAT_FEATURE_BLIT_DST_BIT;
        if (fkind == K_COLOR) t |= VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BLEND_BIT;   /* r180 (02-8) */
        if (!f->conv) {
            p->bufferFeatures |= VK_FORMAT_FEATURE_UNIFORM_TEXEL_BUFFER_BIT;
            /* r60: el storage texel buffer se servía con una textura solo
             * ShaderRead y no se anunciaba; ahora se anuncia donde el tier
             * read-write lo permite y bview_tex pide ShaderWrite. */
            if (storage_ok) p->bufferFeatures |= VK_FORMAT_FEATURE_STORAGE_TEXEL_BUFFER_BIT;   /* r180 (02-8) */
        }
    }
    if (fkind == K_DEPTH || fkind == K_DS || fkind == K_STENCIL) t |= VK_FORMAT_FEATURE_DEPTH_STENCIL_ATTACHMENT_BIT;   /* r180 (02-8) */
    p->optimalTilingFeatures = t;
    p->linearTilingFeatures = fkind == K_COLOR || fkind == K_INT ? t : 0;   /* r180 (02-8) */
}
VK(vkGetPhysicalDeviceImageFormatProperties, VkResult, VkPhysicalDevice pd, VkFormat format, VkImageType type, VkImageTiling tiling, VkImageUsageFlags usage,
   VkImageCreateFlags flags, VkImageFormatProperties *p) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *p); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, p, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 p = (__typeof__(p))r132_s0.host;

    (void)pd; if (!p) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-2) */
    dev_init(); const fmt_t *f = fmt_of(format);
    if (!f || f->pf == MTLPixelFormatInvalid) return VK_ERROR_FORMAT_NOT_SUPPORTED;
    /* r60: la query ignoraba usage/tiling/flags y devolvía éxito para todo
     * (p. ej. un BC como color attachment o un depth como storage): el guest
     * que pregunta antes de crear —para eso es la query— elegía ese formato
     * y el PSO/la escritura fallaban después. Ahora se cruza el usage con
     * las features del formato, como hace el driver; el guest que no
     * pregunta no cambia. Lineal solo se aliasa en 2D de un nivel/capa
     * (vkCreateImage); sparse/protected no están anunciados. */
    {
        VkFormatProperties fp; h_vkGetPhysicalDeviceFormatProperties(pd, format, &fp);
        VkFormatFeatureFlags feat = tiling == VK_IMAGE_TILING_LINEAR ? fp.linearTilingFeatures : fp.optimalTilingFeatures;
        VkFormatFeatureFlags need = 0;
        if (usage & VK_IMAGE_USAGE_SAMPLED_BIT) need |= VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT;
        if (usage & VK_IMAGE_USAGE_STORAGE_BIT) need |= VK_FORMAT_FEATURE_STORAGE_IMAGE_BIT;
        if (usage & VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT) need |= VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT;
        if (usage & VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT) need |= VK_FORMAT_FEATURE_DEPTH_STENCIL_ATTACHMENT_BIT;
        if (usage & VK_IMAGE_USAGE_TRANSFER_SRC_BIT) need |= VK_FORMAT_FEATURE_TRANSFER_SRC_BIT;
        if (usage & VK_IMAGE_USAGE_TRANSFER_DST_BIT) need |= VK_FORMAT_FEATURE_TRANSFER_DST_BIT;
        if (usage & VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT)
            need |= f->kind == K_COLOR || f->kind == K_INT ? VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT : VK_FORMAT_FEATURE_DEPTH_STENCIL_ATTACHMENT_BIT;
        if ((need & ~feat) || type < VK_IMAGE_TYPE_1D || type > VK_IMAGE_TYPE_3D || tiling < VK_IMAGE_TILING_OPTIMAL || tiling > VK_IMAGE_TILING_LINEAR ||   /* r124 (02-4): negativo se leia como 2D/optimal */
            (tiling == VK_IMAGE_TILING_LINEAR && type != VK_IMAGE_TYPE_2D) ||
            ((flags & VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT) && type != VK_IMAGE_TYPE_2D) ||
            (flags & (VK_IMAGE_CREATE_SPARSE_BINDING_BIT | VK_IMAGE_CREATE_SPARSE_RESIDENCY_BIT |
                      VK_IMAGE_CREATE_SPARSE_ALIASED_BIT | VK_IMAGE_CREATE_PROTECTED_BIT)))
            return VK_ERROR_FORMAT_NOT_SUPPORTED;
    }
    memset(p, 0, sizeof *p);
    p->maxExtent = type == VK_IMAGE_TYPE_3D ? (VkExtent3D){2048, 2048, 2048} : (VkExtent3D){16384, type == VK_IMAGE_TYPE_1D ? 1 : 16384, 1};
    p->maxMipLevels = 15; p->maxArrayLayers = type == VK_IMAGE_TYPE_3D ? 1 : 2048;
    p->sampleCounts = type == VK_IMAGE_TYPE_2D && tiling == VK_IMAGE_TILING_OPTIMAL && !(flags & VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT) &&
                      (usage & (VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT)) ? 0x7 : 1;
    p->maxResourceSize = 1ull << 32;
    return VK_SUCCESS;
}
// An image format list restricts the possible views. Mutable images already request Metal's pixel format view usage.
// A supported base format is insufficient when a format in the list cannot be represented by a texture view.
static int image_view_formats_supported(const void *next) {
    int pn_n = 0;
    for (const VkBaseInStructure *s = next; s && pn_n++ < 64; s = s->pNext) if (s->sType == VK_STRUCTURE_TYPE_IMAGE_FORMAT_LIST_CREATE_INFO) {
        const VkImageFormatListCreateInfo *list = (const VkImageFormatListCreateInfo *)(const void *)s;
        if (list->viewFormatCount && !list->pViewFormats) return 0;   /* r106 (02-2) */
        for (uint32_t i = 0; i < list->viewFormatCount && i < 64; i++) {
            const fmt_t *f = fmt_of(list->pViewFormats[i]);
            if (!f || f->pf == MTLPixelFormatInvalid) return 0;
        }
    }
    return 1;
}
VK(vkGetPhysicalDeviceImageFormatProperties2, VkResult, VkPhysicalDevice pd, const VkPhysicalDeviceImageFormatInfo2 *i, VkImageFormatProperties2 *p) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *i); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, i, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 i = (__typeof__(i))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *p); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, p, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 p = (__typeof__(p))r132_s1.host;
 if (!(!i||(r132_list_add_chain(&r132_l,(void**)&(i->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!p||(r132_list_add_chain(&r132_l,(void**)&(p->pNext),1)))) return VK_ERROR_INITIALIZATION_FAILED;

    if (!i || !p) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-2) */
    memset(&p->imageFormatProperties, 0, sizeof p->imageFormatProperties);
    if (!image_view_formats_supported(i->pNext)) return VK_ERROR_FORMAT_NOT_SUPPORTED;
    int pn_n = 0;
    for (const VkBaseInStructure *x = i->pNext; x && pn_n++ < 64; x = x->pNext)
        if (x->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO && ((const VkPhysicalDeviceExternalImageFormatInfo *)x)->handleType)
            return VK_ERROR_FORMAT_NOT_SUPPORTED;
    pn_n = 0;
    for (VkBaseOutStructure *x = p->pNext; x && pn_n++ < 64; x = x->pNext)
        if (x->sType == VK_STRUCTURE_TYPE_EXTERNAL_IMAGE_FORMAT_PROPERTIES)
            ((VkExternalImageFormatProperties *)x)->externalMemoryProperties = (VkExternalMemoryProperties){0};
    return h_vkGetPhysicalDeviceImageFormatProperties(pd, i->format, i->type, i->tiling, i->usage, i->flags, &p->imageFormatProperties);
}
VK(vkGetImageSparseMemoryRequirements, void, VkDevice d, VkImage i, uint32_t *n, VkSparseImageMemoryRequirements *r) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *n); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, n, (size_t)r132_n0)) return; }
 n = (__typeof__(n))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(n?r132_bytes(*n,sizeof *r,1<<20):0); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, r, (size_t)r132_n1)) return; }
 r = (__typeof__(r))r132_s1.host;
 (void)d; (void)i; (void)r; if (n) *n = 0; }   /* r106 (02-2) */
/* r65: VK_KHR_get_physical_device_properties2 se anuncia pero tres de
 * sus funciones no existían, y los sufijos KHR de las extensiones
 * anunciadas (properties2, memory_requirements2, bind_memory2,
 * descriptor_update_template, synchronization2, dynamic_rendering)
 * devolvían nulo: el guest que habilita la extensión los pide por su
 * nombre KHR y salta a 0. Gemelos GL: alias EXT de gl_aliases. */
VK(vkGetPhysicalDeviceFormatProperties2, void, VkPhysicalDevice pd, VkFormat format, VkFormatProperties2 *p) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *p); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, p, (size_t)r132_n0)) return; }
 p = (__typeof__(p))r132_s0.host;
 if (!(!p||(r132_list_add_chain(&r132_l,(void**)&(p->pNext),1)))) return;

    if (!p) return;   /* r106 (02-2) */
    VkFormatProperties *fp = &p->formatProperties;   /* r187 (02-4): &p->formatProperties recalculado en la llamada y por campo al copiar a FormatProperties3 */
    h_vkGetPhysicalDeviceFormatProperties(pd, format, fp);
    int pn_n = 0;   /* r111 (02-1): FormatProperties3 quedaba con basura del guest */
    for (VkBaseOutStructure *s = p->pNext; s && pn_n++ < 64; s = s->pNext)
        if (s->sType == VK_STRUCTURE_TYPE_FORMAT_PROPERTIES_3) {
            zero_pnext_body(s, sizeof(VkFormatProperties3));
            VkFormatProperties3 *x = (void *)s;
            x->linearTilingFeatures = fp->linearTilingFeatures;
            x->optimalTilingFeatures = fp->optimalTilingFeatures;
            x->bufferFeatures = fp->bufferFeatures;
        }
}
VK(vkGetPhysicalDeviceQueueFamilyProperties2, void, VkPhysicalDevice pd, uint32_t *n, VkQueueFamilyProperties2 *p) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *n); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, n, (size_t)r132_n0)) return; }
 n = (__typeof__(n))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(n?r132_bytes(*n,sizeof *p,1<<20):0); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, p, (size_t)r132_n1)) return; }
 p = (__typeof__(p))r132_s1.host;
 for (uint32_t r132_i=0;p&&n&&r132_i<*n;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(p[r132_i].pNext),1)) return;

    if (!n) return;   /* r106 (02-2) */
    if (!p) { *n = 1; return; }
    if (!*n) return;
    uint32_t one = 1;
    h_vkGetPhysicalDeviceQueueFamilyProperties(pd, &one, &p[0].queueFamilyProperties);
    *n = 1;
}
VK(vkGetPhysicalDeviceSparseImageFormatProperties2, void, VkPhysicalDevice pd, const VkPhysicalDeviceSparseImageFormatInfo2 *i,
                                                   uint32_t *n, VkSparseImageFormatProperties2 *p) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s2 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *i); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, i, (size_t)r132_n0)) return; }
 i = (__typeof__(i))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *n); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, n, (size_t)r132_n1)) return; }
 n = (__typeof__(n))r132_s1.host;
 { int64_t r132_n2 = (int64_t)(n?r132_bytes(*n,sizeof *p,1<<20):0); if (r132_n2 < 0 || !r132_snap_outz(&r132_s2, p, (size_t)r132_n2)) return; }
 p = (__typeof__(p))r132_s2.host;
 if (!(!i||(r132_list_add_chain(&r132_l,(void**)&(i->pNext),0)))) return;
 for (uint32_t r132_i=0;p&&n&&r132_i<*n;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(p[r132_i].pNext),1)) return;

    (void)pd; (void)i; (void)p; if (n) *n = 0;   // sin sparse anunciado: cero propiedades, como el singular; r106 (02-2)
}
VK(vkGetImageSparseMemoryRequirements2, void, VkDevice d, const VkImageSparseMemoryRequirementsInfo2 *i,
                                      uint32_t *n, VkSparseImageMemoryRequirements2 *r) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s2 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *i); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, i, (size_t)r132_n0)) return; }
 i = (__typeof__(i))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *n); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, n, (size_t)r132_n1)) return; }
 n = (__typeof__(n))r132_s1.host;
 { int64_t r132_n2 = (int64_t)(n?r132_bytes(*n,sizeof *r,1<<20):0); if (r132_n2 < 0 || !r132_snap_outz(&r132_s2, r, (size_t)r132_n2)) return; }
 r = (__typeof__(r))r132_s2.host;
 if (!(!i||(r132_list_add_chain(&r132_l,(void**)&(i->pNext),0)))) return;
 for (uint32_t r132_i=0;r&&n&&r132_i<*n;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(r[r132_i].pNext),1)) return;

    (void)d; (void)i; (void)r; if (n) *n = 0;   /* r106 (02-2) */
}
VK(vkTrimCommandPool, void, VkDevice d, VkCommandPool pool, VkCommandPoolTrimFlags flags) {
    (void)d; if (!handle_kind_is(pool, HK_CPOOL) || flags) RED1("vkTrimCommandPool with no live pool or flags %#x", flags);   /* r221 (02-6) */   /* r113 (02-9) */
    // maintenance1/core 1.1: no hay memoria de pool que devolver
}

// ---------- Surface ----------
static VkExtent2D surf_ext(void) {
    // Match Switch 2 VI: 1080p handheld, the selected TV tier when docked.
    // A smaller Vulkan surface clips content drawn in the VI coordinates.
    int w, h;
    /* r126 (02-6): una resolucion docked cero/negativa se convertia
     * a un extent enorme al pasar a uint32_t. */
    if (dm_sdk_ounce() && dm_vi_docked_res(&w, &h) && w > 0 && h > 0) return (VkExtent2D){(uint32_t)w, (uint32_t)h};
    return (dm_opmode() || dm_sdk_ounce()) ? (VkExtent2D){1920, 1080} : (VkExtent2D){1280, 720};
}
VK(vkCreateViSurfaceNN, VkResult, VkInstance i, const VkViSurfaceCreateInfoNN *ci, const VkAllocationCallbacks *a, VkSurfaceKHR *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;

    (void)i; (void)a; if (!ci || !out || ci->flags || !ci->window) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-3); r114 (02-1): flags/ventana nula creaban la superficie igual */
    VkSurfaceKHR s = zalloc(sizeof *s); s->win = ci->window; *out = handle_live(s, HK_SURFACE);
    VLOG("CreateViSurfaceNN window %p", ci->window); return VK_SUCCESS;
}
VK(vkDestroySurfaceKHR, void, VkInstance i, VkSurfaceKHR s, const VkAllocationCallbacks *a) { (void)i; (void)a; if (handle_claim(s, HK_SURFACE)) handle_quarantine(s); }   /* r155 (02-2) */
VK(vkGetPhysicalDeviceSurfaceSupportKHR, VkResult, VkPhysicalDevice pd, uint32_t fam, VkSurfaceKHR s, VkBool32 *ok) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ok); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, ok, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ok = (__typeof__(ok))r132_s0.host;
 (void)pd; if (!ok || !handle_kind_is(s, HK_SURFACE)) return VK_ERROR_INITIALIZATION_FAILED; *ok = fam == 0;   /* r221 (02-8) */ return VK_SUCCESS; }   /* r114 (02-2): sin superficie contestaba que si */   /* r106 (02-3) */
VK(vkGetPhysicalDeviceSurfaceCapabilitiesKHR, VkResult, VkPhysicalDevice pd, VkSurfaceKHR s, VkSurfaceCapabilitiesKHR *c) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *c); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, c, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 c = (__typeof__(c))r132_s0.host;

    (void)pd; if (!c || !handle_kind_is(s, HK_SURFACE)) return VK_ERROR_INITIALIZATION_FAILED; memset(c, 0, sizeof *c);   /* r221 (02-8) */   /* r106 (02-3); r125 (02-8): sin superficie contestaba igual, como support tras r114 (02-2) */
    c->minImageCount = 2; c->maxImageCount = 4; c->currentExtent = surf_ext(); c->minImageExtent = (VkExtent2D){1, 1}; c->maxImageExtent = (VkExtent2D){umax(1920, c->currentExtent.width), umax(1080, c->currentExtent.height)};
    // INHERIT as well: Super Mario Galaxy creates its swapchain with preTransform INHERIT and asserts when the surface does not list it (transforms are ignored here)
    c->maxImageArrayLayers = 1; c->currentTransform = VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR; c->supportedCompositeAlpha = VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR;
    c->supportedTransforms = VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR | VK_SURFACE_TRANSFORM_INHERIT_BIT_KHR;
    c->supportedUsageFlags = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT;
    return VK_SUCCESS;
}
VK(vkGetPhysicalDeviceSurfaceCapabilities2KHR, VkResult, VkPhysicalDevice pd, const VkPhysicalDeviceSurfaceInfo2KHR *s, VkSurfaceCapabilities2KHR *c) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *s); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, s, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 s = (__typeof__(s))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *c); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, c, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 c = (__typeof__(c))r132_s1.host;
 if (!(!s||(r132_list_add_chain(&r132_l,(void**)&(s->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!c||(r132_list_add_chain(&r132_l,(void**)&(c->pNext),1)))) return VK_ERROR_INITIALIZATION_FAILED;

    if (!s || !c) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-3) */
    VkResult r = h_vkGetPhysicalDeviceSurfaceCapabilitiesKHR(pd, s->surface, &c->surfaceCapabilities);
    int pn_n = 0;   /* r111 (02-1): shared-present quedaba con basura del guest; no se anuncia */
    for (VkBaseOutStructure *x = c->pNext; x && pn_n++ < 64; x = x->pNext)
        if (x->sType == VK_STRUCTURE_TYPE_SHARED_PRESENT_SURFACE_CAPABILITIES_KHR)
            zero_pnext_body(x, sizeof(VkSharedPresentSurfaceCapabilitiesKHR));
    return r;
}
static const VkSurfaceFormatKHR surface_formats[] = {
    {VK_FORMAT_B8G8R8A8_UNORM, VK_COLOR_SPACE_SRGB_NONLINEAR_KHR}, {VK_FORMAT_R8G8B8A8_UNORM, VK_COLOR_SPACE_SRGB_NONLINEAR_KHR},
    {VK_FORMAT_B8G8R8A8_SRGB, VK_COLOR_SPACE_SRGB_NONLINEAR_KHR}, {VK_FORMAT_R8G8B8A8_SRGB, VK_COLOR_SPACE_SRGB_NONLINEAR_KHR}
};
VK(vkGetPhysicalDeviceSurfaceFormatsKHR, VkResult, VkPhysicalDevice pd, VkSurfaceKHR s, uint32_t *n, VkSurfaceFormatKHR *f) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *n); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, n, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 n = (__typeof__(n))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(n?r132_bytes(*n,sizeof *f,1<<20):0); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, f, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 f = (__typeof__(f))r132_s1.host;

    (void)pd; if (!n || !handle_kind_is(s, HK_SURFACE)) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-3); r125 (02-8); r221 (02-8) */
    const uint32_t k = sizeof surface_formats / sizeof *surface_formats;
    if (!f) { *n = k; return VK_SUCCESS; }
    uint32_t m = umin(*n, k); memcpy(f, surface_formats, m * sizeof *f); *n = m; return m < k ? VK_INCOMPLETE : VK_SUCCESS;
}
VK(vkGetPhysicalDeviceSurfaceFormats2KHR, VkResult, VkPhysicalDevice pd, const VkPhysicalDeviceSurfaceInfo2KHR *s, uint32_t *n, VkSurfaceFormat2KHR *f) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s2 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *s); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, s, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 s = (__typeof__(s))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *n); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, n, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 n = (__typeof__(n))r132_s1.host;
 { int64_t r132_n2 = (int64_t)(n?r132_bytes(*n,sizeof *f,1<<20):0); if (r132_n2 < 0 || !r132_snap_outz(&r132_s2, f, (size_t)r132_n2)) return VK_ERROR_INITIALIZATION_FAILED; }
 f = (__typeof__(f))r132_s2.host;
 if (!(!s||(r132_list_add_chain(&r132_l,(void**)&(s->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 for (uint32_t r132_i=0;f&&n&&r132_i<*n;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(f[r132_i].pNext),1)) return VK_ERROR_INITIALIZATION_FAILED;

    if (!s || !n) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-3) */
    VkSurfaceFormatKHR formats[sizeof surface_formats / sizeof *surface_formats];
    VkResult result = h_vkGetPhysicalDeviceSurfaceFormatsKHR(pd, s->surface, n, f ? formats : NULL);
    /* r126 (02-1): con superficie nula la llamada interior da error
     * sin tocar *n (r125 02-8) y el bucle copiaba *n formatos del
     * guest desde un array de 4: escritura fuera de f[] y lectura
     * fuera de formats[]. Solo se copia si la consulta acerto, y
     * nunca mas de los que hay. */
    if (f && (result == VK_SUCCESS || result == VK_INCOMPLETE))
        for (uint32_t i = 0; i < *n && i < sizeof formats / sizeof *formats; i++) f[i].surfaceFormat = formats[i];
    return result;
}
static const VkPresentModeKHR surface_present_modes[] = {
    VK_PRESENT_MODE_FIFO_KHR,
    VK_PRESENT_MODE_MAILBOX_KHR,
};
VK(vkGetPhysicalDeviceSurfacePresentModesKHR, VkResult, VkPhysicalDevice pd, VkSurfaceKHR s, uint32_t *n, VkPresentModeKHR *m) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *n); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, n, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 n = (__typeof__(n))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(n?r132_bytes(*n,sizeof *m,1<<20):0); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, m, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 m = (__typeof__(m))r132_s1.host;

    (void)pd; if (!n || !handle_kind_is(s, HK_SURFACE)) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-3); r125 (02-8); r221 (02-8) */
    const uint32_t k = sizeof surface_present_modes / sizeof *surface_present_modes;
    if (!m) { *n = k; return VK_SUCCESS; }
    uint32_t c = umin(*n, k); memcpy(m, surface_present_modes, c * sizeof *m); *n = c; return c < k ? VK_INCOMPLETE : VK_SUCCESS;
}

// ---------- Device and queue ----------
VK(vkEnumerateDeviceLayerProperties, VkResult, VkPhysicalDevice pd, uint32_t *n, VkLayerProperties *p) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *n); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, n, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 n = (__typeof__(n))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(n?r132_bytes(*n,sizeof *p,1<<20):0); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, p, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 p = (__typeof__(p))r132_s1.host;
 (void)pd; (void)p; if (!n) return VK_ERROR_INITIALIZATION_FAILED; *n = 0; return VK_SUCCESS; }   /* r106 (02-1) */
VK(vkEnumerateDeviceExtensionProperties, VkResult, VkPhysicalDevice pd, const char *layer, uint32_t *n, VkExtensionProperties *p) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s2 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 if (!r132_snap_str(&r132_s0, layer, 4096)) return VK_ERROR_INITIALIZATION_FAILED;
 layer = (__typeof__(layer))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *n); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, n, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 n = (__typeof__(n))r132_s1.host;
 { int64_t r132_n2 = (int64_t)(n?r132_bytes(*n,sizeof *p,1<<20):0); if (r132_n2 < 0 || !r132_snap_outz(&r132_s2, p, (size_t)r132_n2)) return VK_ERROR_INITIALIZATION_FAILED; }
 p = (__typeof__(p))r132_s2.host;

    (void)pd; if (!n) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-1) */
    if (layer) {
        *n = 0;
        return !strcmp(layer, k_vi_swapchain_layer) ? VK_SUCCESS : VK_ERROR_LAYER_NOT_PRESENT;
    }
    return fill_names(g_dev_ext, sizeof g_dev_ext / sizeof *g_dev_ext, n, p);   /* r61: specVersion por extensión en la tabla */
}
static _Atomic uint32_t g_queue_count;   /* r111 (02-2): colas pedidas al crear el device; r125 (02-5): atomico, se lee en vkGetDeviceQueue desde hilos guest */
VKB(vkCreateDevice, VkResult, VkPhysicalDevice pd, const VkDeviceCreateInfo *ci, const VkAllocationCallbacks *a, VkDevice *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!ci||(((ci->queueCreateInfoCount)<=64)&&r132_list_add(&r132_l,(void**)&(ci->pQueueCreateInfos),(size_t)(ci->queueCreateInfoCount)*sizeof(VkDeviceQueueCreateInfo),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 for (uint32_t r132_i=0;ci&&ci->pQueueCreateInfos&&r132_i<ci->queueCreateInfoCount;r132_i++) if (!(r132_list_add_chain(&r132_l,(void**)&(ci->pQueueCreateInfos[r132_i].pNext),0)&&(ci->pQueueCreateInfos[r132_i].queueCount<=64)&&r132_list_add(&r132_l,(void**)&(ci->pQueueCreateInfos[r132_i].pQueuePriorities),(size_t)ci->pQueueCreateInfos[r132_i].queueCount*sizeof(float),0))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!ci||(r132_list_add_names(&r132_l,&(ci->ppEnabledLayerNames),ci->enabledLayerCount)&&r132_list_add_names(&r132_l,&(ci->ppEnabledExtensionNames),ci->enabledExtensionCount)))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!ci||(r132_list_add(&r132_l,(void**)&(ci->pEnabledFeatures),sizeof(VkPhysicalDeviceFeatures),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    (void)pd; (void)a;
    if (!ci || !out || (ci->queueCreateInfoCount && !ci->pQueueCreateInfos)) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-1) */
    { VkResult er = check_enabled(g_dev_ext, sizeof g_dev_ext / sizeof *g_dev_ext, ci->ppEnabledExtensionNames, ci->enabledExtensionCount);   /* r109 (02-3) */
      if (er) return er; }
    if (ci->pEnabledFeatures) {   /* r109 (02-3): feature core no soportada */
        VkPhysicalDeviceFeatures have; pdev_feats(&have);
        const VkBool32 *want = (const VkBool32 *)ci->pEnabledFeatures, *got = (const VkBool32 *)&have;
        for (size_t i = 0; i < sizeof have / sizeof(VkBool32); i++)
            if (want[i] && !got[i]) { RED8("enabled feature %zu not present", i); return VK_ERROR_FEATURE_NOT_PRESENT; }
    }
    { VkResult fr = check_feature_chain(ci->pNext, 0);   /* r110 (02-1) */
      if (fr) return fr; }
    if (r132_l.trunc) { RED8("feature chain truncated in the snapshot: not verified, refused"); return VK_ERROR_FEATURE_NOT_PRESENT; }   /* r270 (03-1): una feature tras el nodo 64 quedaba aprobada sin mirar */
    /* r110 (02-2): colas fuera de lo anunciado (una familia, 16 colas)
     * se aceptaban y vkGetDeviceQueue entregaba la unica para todo. */
    uint32_t qcount = ci->queueCreateInfoCount; const VkDeviceQueueCreateInfo *qinfos = ci->pQueueCreateInfos;   /* r187 (02-1): queueCreateInfoCount/pQueueCreateInfos releidos en guarda, bucle y cota por device creado */
    if (!qcount || ci->flags) return VK_ERROR_INITIALIZATION_FAILED;   /* r125 (02-7): flags de device reservados */
    uint32_t nq = 0;   /* r181 (02-2): acumulado al validar, sin segundo barrido */
    for (uint32_t i = 0; i < qcount && i < 64; i++) {
        const VkDeviceQueueCreateInfo *q = &qinfos[i];
        /* r125 (02-7): una cola protegida se creaba como normal
         * (vkGetDeviceQueue2 si rechazaba sus flags). */
        uint32_t queue_count = q->queueCount; const float *prios = q->pQueuePriorities;   /* r187 (02-1): queueCount/pQueuePriorities releidos en guarda, bucle de prioridades y acumulado */
        if (q->flags || q->queueFamilyIndex != 0 || !queue_count || queue_count > 16 || !prios)
            return VK_ERROR_INITIALIZATION_FAILED;
        /* r181 (02-2): toda entrada ya exigio familia 0, asi que una
         * segunda siempre duplicaba la primera; rechazo explicito
         * equivalente en vez del bucle de duplicadas inalcanzable */
        if (i > 0) return VK_ERROR_INITIALIZATION_FAILED;
        for (uint32_t j = 0; j < queue_count; j++) { float prio = prios[j];   /* r187 (02-1): la prioridad releida en las tres comparaciones */
            if (!fin_fl(prio) || prio < 0 || prio > 1)
                return VK_ERROR_INITIALIZATION_FAILED; }
        nq += queue_count;   /* r181 (02-2) */
    }
    if (qcount > 64) return VK_ERROR_INITIALIZATION_FAILED;   /* r187 (02-1) */
    dev_init();
    char ext[512]; join_names(ext, sizeof ext, ci->ppEnabledExtensionNames, ci->enabledExtensionCount);
    atomic_store(&g_queue_count, nq);   /* r111 (02-2): las creadas, no las 16 anunciadas */
    VLOG("CreateDevice: %u queues; extensions %s", nq, ext);
    *out = &g_device; return VK_SUCCESS;
}
VK(vkDestroyDevice, void, VkDevice d, const VkAllocationCallbacks *a) { (void)d; (void)a; }
VK(vkGetDeviceQueue, void, VkDevice d, uint32_t fam, uint32_t idx, VkQueue *q) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *q); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, q, (size_t)r132_n0)) return; }
 q = (__typeof__(q))r132_s0.host;
   /* r106 (02-1); r110 (02-2): fuera de lo anunciado, nula */
    /* r111 (02-2): un device creado con 1 cola entregaba tambien la
     * 15, que el guest no habia creado. */
    (void)d; if (q) *q = fam == 0 && idx < atomic_load(&g_queue_count) ? &g_queue : VK_NULL_HANDLE;
}

VK(vkGetDeviceQueue2, void, VkDevice d, const VkDeviceQueueInfo2 *i, VkQueue *q) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *i); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, i, (size_t)r132_n0)) return; }
 i = (__typeof__(i))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *q); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, q, (size_t)r132_n1)) return; }
 q = (__typeof__(q))r132_s1.host;
 if (!(!i||(r132_list_add_chain(&r132_l,(void**)&(i->pNext),0)))) return;

    if (!i || !q) return;   /* r106 (02-1) */
    if (i->flags) { RED1("vkGetDeviceQueue2 flags %#x: no protected queues", i->flags); *q = VK_NULL_HANDLE; return; }   /* r199 (02-10): cola nula en silencio */
    h_vkGetDeviceQueue(d, i->queueFamilyIndex, i->queueIndex, q);
}

// ---------- Memory and buffers ----------
static id<MTLBuffer> mem_buf(VkDeviceMemory m) {
    /* r222 (02-6): la memoria guardada dentro de un buffer/imagen
     * vivo (b->mem, im->cmem) podia estar liberada ya: todos los
     * llamantes desreferenciaban m->raw/m->buf sin revalidar.
     * Sin memoria viva no hay MTLBuffer, como el nulo de r47. */
    if (!handle_kind_is(m, HK_MEMORY)) return nil;   /* r47: vkBindBufferMemory con memoria NULL desreferenciaba aquí; su gemela de imagen sí guardaba */
    void *r = atomic_load_explicit(&m->raw, memory_order_acquire);
    if (r) return (__bridge id<MTLBuffer>)r;
    pthread_mutex_lock(&g_mem_mu);
    id<MTLBuffer> buf = m->buf;   /* r187 (02-3): m->buf/m->size releidos en guarda, creacion, log, raw, cuenta y retorno bajo el lock */
    if (!buf) {
        VkDeviceSize size = m->size;
        buf = [g_dev newBufferWithLength:size ? size : 16 options:MTLResourceStorageModeShared];
        m->buf = buf;
        if (!buf) RED8("cannot create an MTLBuffer of %llu bytes", (unsigned long long)size);
        else { atomic_store_explicit(&m->raw, (__bridge void *)buf, memory_order_release); g_mem_bytes += size; }
    }
    pthread_mutex_unlock(&g_mem_mu);
    return buf;
}
VK(vkAllocateMemory, VkResult, VkDevice d, const VkMemoryAllocateInfo *ai, const VkAllocationCallbacks *a, VkDeviceMemory *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ai); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ai, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ai = (__typeof__(ai))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ai||(r132_list_add_chain(&r132_l,(void**)&(ai->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    (void)d; (void)a; if (!ai || !out) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-4) */
    VkDeviceSize alloc_size = ai->allocationSize; uint32_t mem_type = ai->memoryTypeIndex;   /* r187 (02-2): allocationSize/memoryTypeIndex releidos en guarda, bucle CAS y alta por memoria pedida */
    if (mem_type >= 3 || !alloc_size) return VK_ERROR_OUT_OF_DEVICE_MEMORY;   /* r110 (02-3): tamano 0 */
    /* r122 (02-9): el pNext se descartaba: exportar la memoria, flags
     * de device-address/mask u opaque-capture nacian como memoria
     * normal, gemelo de fence/semaphore. La dedicada si se sirve
     * como normal (dedicated_req ya dice que no se exige). */
    { int pn_n = 0;
      for (const VkBaseInStructure *x = ai->pNext; x && pn_n++ < 64; x = x->pNext) {
          VkStructureType stype = x->sType;   /* r187 (02-2): sType comparado tres veces por nodo pNext */
          if (stype == VK_STRUCTURE_TYPE_EXPORT_MEMORY_ALLOCATE_INFO &&
              ((const VkExportMemoryAllocateInfo *)x)->handleTypes) return VK_ERROR_FEATURE_NOT_PRESENT;
          if (stype == VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_FLAGS_INFO &&
              ((const VkMemoryAllocateFlagsInfo *)x)->flags) return VK_ERROR_FEATURE_NOT_PRESENT;
          if (stype == VK_STRUCTURE_TYPE_MEMORY_OPAQUE_CAPTURE_ADDRESS_ALLOCATE_INFO &&
              ((const VkMemoryOpaqueCaptureAddressAllocateInfo *)x)->opaqueCaptureAddress) return VK_ERROR_FEATURE_NOT_PRESENT;
      } }
    if (!vk_claim(&g_mem_allocs, 4096)) { RED1("vkAllocateMemory past maxMemoryAllocationCount 4096"); return VK_ERROR_OUT_OF_DEVICE_MEMORY; }
    uint64_t reserved = atomic_load(&g_mem_reserved);
    for (;;) {
        if (alloc_size > VK_HEAP_BYTES - reserved) { atomic_fetch_sub(&g_mem_allocs, 1); RED1("vkAllocateMemory past the 3 GiB heap"); return VK_ERROR_OUT_OF_DEVICE_MEMORY; }   /* r187 (02-2) */
        if (atomic_compare_exchange_weak(&g_mem_reserved, &reserved, reserved + alloc_size)) break;
    }
    VkDeviceMemory m = zalloc(sizeof *m); m->size = alloc_size; m->type = mem_type;   /* r187 (02-2) */
    OLOG("AllocateMemory %p %llu bytes type %u", (void *)m, (unsigned long long)m->size, m->type);
    *out = handle_live(m, HK_MEMORY); return VK_SUCCESS;
}
VKB(vkFreeMemory, void, VkDevice d, VkDeviceMemory m, const VkAllocationCallbacks *a) {
    (void)d; (void)a; if (!handle_claim(m, HK_MEMORY)) return;   /* r155 (02-1) */
    atomic_fetch_sub(&g_mem_allocs, 1);
    atomic_fetch_sub(&g_mem_reserved, m->size);
    if (m->buf) g_mem_bytes -= m->size;
    m->buf = nil; handle_quarantine(m);
}
VKB(vkMapMemory, VkResult, VkDevice d, VkDeviceMemory m, VkDeviceSize off, VkDeviceSize size, VkMemoryMapFlags fl, void **pp) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *pp); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, pp, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 pp = (__typeof__(pp))r132_s0.host;

    (void)d;
    if (!handle_kind_is(m, HK_MEMORY) || !pp || !size || off >= m->size   /* r221 (02-2) */ || (size != VK_WHOLE_SIZE && size > m->size - off)) return VK_ERROR_MEMORY_MAP_FAILED;   /* devolvía puntero fuera de la asignación; r110 (02-3): size 0 u offset al final */
    /* r115 (02-10): el tipo 0 se anuncia solo DEVICE_LOCAL, sin
     * HOST_VISIBLE, pero mapearlo devolvia puntero y fl se ignoraba:
     * el guest escribia por CPU memoria no mapeable en el original. */
    if (m->type == 0 || fl) { RED1("vkMapMemory of %s memory (type %u, flags %#x)", m->type == 0 ? "host-invisible" : "host-visible", m->type, fl); return VK_ERROR_MEMORY_MAP_FAILED; }
    // @autoreleasepool: MTLBuffer.contents is NS_RETURNS_INNER_POINTER, so ARC emits objc_retainAutorelease(b);
    // guest pthreads have no enclosing pool, so transient per-frame allocations (e.g. bgfx) would leak until thread exit.
    @autoreleasepool {
        id<MTLBuffer> b = mem_buf(m); if (!b) return VK_ERROR_MEMORY_MAP_FAILED;
        *pp = (uint8_t *)b.contents + off;
    }
    return VK_SUCCESS;
}
VK(vkUnmapMemory, void, VkDevice d, VkDeviceMemory m) { (void)d; (void)m; }
/* r112 (02-10): flush/invalidate daban SUCCESS con array nulo, memoria
 * nula o rango fuera de la asignacion; el almacenamiento compartido es
 * coherente (no hay nada que vaciar), pero el rango se valida como al
 * mapear (r110 (02-3)). */
static VkResult mapped_ranges_ok(uint32_t n, const VkMappedMemoryRange *r) {
    if (!n) return VK_ERROR_INITIALIZATION_FAILED;   /* r199 (02-7): memoryRangeCount 0 daba SUCCESS */
    if (n && !r) return VK_ERROR_INITIALIZATION_FAILED;
    if (n > 65536) return VK_ERROR_INITIALIZATION_FAILED;
    for (uint32_t i = 0; i < n; i++) {
        const VkMappedMemoryRange *ri = &r[i]; VkDeviceMemory mem = ri->memory;   /* r171 (02-6): r[i].memory/size/offset recalculados por rango */
        if (!handle_kind_is(mem, HK_MEMORY) || !ri->size || ri->offset >= mem->size ||   /* r221 (02-2) */   /* r171 (02-6) */
            (ri->size != VK_WHOLE_SIZE && ri->size > mem->size - ri->offset))   /* r171 (02-6) */
            return VK_ERROR_INITIALIZATION_FAILED;
    }
    return VK_SUCCESS;
}
VK(vkFlushMappedMemoryRanges, VkResult, VkDevice d, uint32_t n, const VkMappedMemoryRange *r) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *r,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, r, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 r = (__typeof__(r))r132_s0.host;
 for (uint32_t r132_i=0;r&&r132_i<n;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(r[r132_i].pNext),0)) return VK_ERROR_INITIALIZATION_FAILED;
 (void)d; return mapped_ranges_ok(n, r); }   // shared storage is coherent
VK(vkInvalidateMappedMemoryRanges, VkResult, VkDevice d, uint32_t n, const VkMappedMemoryRange *r) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *r,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, r, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 r = (__typeof__(r))r132_s0.host;
 for (uint32_t r132_i=0;r&&r132_i<n;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(r[r132_i].pNext),0)) return VK_ERROR_INITIALIZATION_FAILED;
 (void)d; return mapped_ranges_ok(n, r); }

VK(vkCreateBuffer, VkResult, VkDevice d, const VkBufferCreateInfo *ci, const VkAllocationCallbacks *a, VkBuffer *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!ci||(((ci->queueFamilyIndexCount)<=64)&&r132_list_add(&r132_l,(void**)&(ci->pQueueFamilyIndices),(size_t)(ci->queueFamilyIndexCount)*sizeof(uint32_t),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    /* r125 (02-10): el pNext se descartaba: un buffer de memoria
     * externa (handleTypes) nacia como normal, gemelo de
     * vkAllocateMemory tras r122 (02-9). */
    if (ci) { int pn_n = 0;
        for (const VkBaseInStructure *x = ci->pNext; x && pn_n++ < 64; x = x->pNext)
            if (x->sType == VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_BUFFER_CREATE_INFO &&
                ((const VkExternalMemoryBufferCreateInfo *)x)->handleTypes) return VK_ERROR_FEATURE_NOT_PRESENT;
    }
    (void)d; (void)a; if (!ci || !out) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-4) */
    /* r183 (02-1): usage/sharing/flags/size/familias releidos en la
     * validacion, el RED, el barrido de familias y el relleno; locales
     * al entrar, como vkCreateImage r182 (02-1). */
    VkBufferUsageFlags ci_usage = ci->usage; VkSharingMode ci_sharing = ci->sharingMode;
    VkBufferCreateFlags ci_flags = ci->flags; VkDeviceSize ci_size = ci->size;
    uint32_t ci_qcount = ci->queueFamilyIndexCount; const uint32_t *ci_qidx = ci->pQueueFamilyIndices;
    if (!ci_size) return VK_ERROR_OUT_OF_DEVICE_MEMORY;   /* r110 (02-3): tamano 0 */
    /* r112 (02-2): usage 0, sharing concurrente sin familias (o con
     * otra que la unica anunciada) y flags sparse/protected se
     * aceptaban y el buffer era otra cosa de la pedida. */
    /* r119 (02-8): bits de uso ajenos (device address, video,
     * aceleracion: nada de eso se anuncia) se aceptaban y el buffer
     * era otra cosa de la pedida, como los flags sparse de r112. */
    if (!ci_usage || (ci_usage & ~(VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT |
            VK_BUFFER_USAGE_UNIFORM_TEXEL_BUFFER_BIT | VK_BUFFER_USAGE_STORAGE_TEXEL_BUFFER_BIT | VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT |
            VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_INDEX_BUFFER_BIT | VK_BUFFER_USAGE_VERTEX_BUFFER_BIT |
            VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT)) || ci_sharing < VK_SHARING_MODE_EXCLUSIVE || ci_sharing > VK_SHARING_MODE_CONCURRENT ||   /* r124 (02-5): sharing negativo como exclusivo en silencio; r183 (02-1) */
        /* r120 (02-7): solo sparse/protected se rechazaban; el resto
         * de flags (capture replay de device address/descriptor
         * buffer...) se aceptaba como un buffer normal, gemelo del
         * uso ajeno de r119 (02-8). Ningun flag de buffer se sirve. */
        ci_flags ||
        (ci_sharing == VK_SHARING_MODE_CONCURRENT &&
         (!ci_qcount || ci_qcount > 64 || !ci_qidx))) {   /* r183 (02-1) */
        RED8("buffer usage %#x sharing %d flags %#x not served", ci_usage, ci_sharing, ci_flags);
        return VK_ERROR_INITIALIZATION_FAILED;
    }
    if (ci_sharing == VK_SHARING_MODE_CONCURRENT)   /* r183 (02-1) */
        for (uint32_t i = 0; i < ci_qcount; i++)
            if (ci_qidx[i] != 0) return VK_ERROR_INITIALIZATION_FAILED;
    VkBuffer b = zalloc(sizeof *b); b->size = ci_size; b->usage = ci_usage; *out = handle_live(b, HK_BUFFER); return VK_SUCCESS;
}
VK(vkDestroyBuffer, void, VkDevice d, VkBuffer b, const VkAllocationCallbacks *a) { (void)d; (void)a; if (handle_claim(b, HK_BUFFER)) handle_quarantine(b); }   /* r155 (02-2) */
VK(vkGetBufferMemoryRequirements, void, VkDevice d, VkBuffer b, VkMemoryRequirements *r) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *r); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, r, (size_t)r132_n0)) return; }
 r = (__typeof__(r))r132_s0.host;

    (void)d; if (!handle_kind_is(b, HK_BUFFER) || !r) return;   /* r106 (02-4); r221 (02-2) */
    r->alignment = 256;
    /* r106 (02-4): size cerca de 2^64 envolvia a un requisito pequeno. */
    r->size = b->size > UINT64_MAX - 255 ? UINT64_MAX & ~255ull : (b->size + 255) & ~255ull;
    r->memoryTypeBits = 7;   // 256: Metal's constant-buffer offset alignment on the Mac
}
VK(vkGetBufferMemoryRequirements2, void, VkDevice d, const VkBufferMemoryRequirementsInfo2 *i, VkMemoryRequirements2 *r) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *i); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, i, (size_t)r132_n0)) return; }
 i = (__typeof__(i))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *r); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, r, (size_t)r132_n1)) return; }
 r = (__typeof__(r))r132_s1.host;
 if (!(!i||(r132_list_add_chain(&r132_l,(void**)&(i->pNext),0)))) return;
 if (!(!r||(r132_list_add_chain(&r132_l,(void**)&(r->pNext),1)))) return;

    if (!i || !r) return;   /* r106 (02-4) */
    h_vkGetBufferMemoryRequirements(d, i->buffer, &r->memoryRequirements); dedicated_req(r->pNext);
}
VKB(vkBindBufferMemory, VkResult, VkDevice d, VkBuffer b, VkDeviceMemory m, VkDeviceSize off) {
    (void)d; if (!handle_kind_is(b, HK_BUFFER)) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-4); r221 (02-2) */
    /* r109 (02-2): validar antes de mutar; un bind fallido dejaba el
     * buffer desbindeado y uno fuera de rango se aceptaba. */
    /* r126 (02-9): el offset no se miraba contra la alineacion que
     * vkGetBufferMemoryRequirements anuncia (256): un bind a 16
     * dejaba los descriptores uniform desalineados para Metal. */
    if (!handle_kind_is(m, HK_MEMORY) || off % 256 || off > m->size || b->size > m->size - off) { RED1("vkBindBufferMemory outside its memory or unaligned"); return VK_ERROR_OUT_OF_DEVICE_MEMORY; }
    if (!mem_buf(m)) return VK_ERROR_OUT_OF_DEVICE_MEMORY;
    b->mem = m; b->off = off; return VK_SUCCESS;
}
VKB(vkBindBufferMemory2, VkResult, VkDevice d, uint32_t n, const VkBindBufferMemoryInfo *bi) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *bi,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, bi, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 bi = (__typeof__(bi))r132_s0.host;
 for (uint32_t r132_i=0;bi&&r132_i<n;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(bi[r132_i].pNext),0)) return VK_ERROR_INITIALIZATION_FAILED;

    if (!n || n > 65536 || !bi) { RED1("vkBindBufferMemory2 with %u binds", n); return VK_ERROR_OUT_OF_HOST_MEMORY; }  /* r42; r106 (02-4) array nulo; r201 (02-7): bindInfoCount 0 daba SUCCESS */
    for (uint32_t i = 0; i < n; i++) { VkResult r = h_vkBindBufferMemory(d, bi[i].buffer, bi[i].memory, bi[i].memoryOffset); if (r) return r; }
    return VK_SUCCESS;
}
VK(vkCreateBufferView, VkResult, VkDevice d, const VkBufferViewCreateInfo *ci, const VkAllocationCallbacks *a, VkBufferView *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    (void)d; (void)a; if (!ci || !out) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-4) */
    /* r111 (02-3): buffer nulo, formato sin texel y offset/range
     * fuera del buffer creaban la vista con SUCCESS y se recortaban
     * en silencio al primer uso (bview_tex). */
    const fmt_t *bf = fmt_of(ci->format);
    /* r182 (02-2): buffer/offset/range y el size del buffer releidos
     * en alineacion, cotas, RED y relleno; locales una vez (bsize con
     * el mismo cortocircuito si buf es nulo). */
    __auto_type buf = ci->buffer; VkDeviceSize off = ci->offset, range = ci->range, bsize = handle_kind_is(buf, HK_BUFFER) ? buf->size : 0;   /* r221 (02-2) */
    /* r122 (02-10): flags, uso texel del buffer y alineacion de
     * offset/range al texel no se miraban: la vista truncaba en
     * silencio al primer uso (bview_tex). */
    if (!handle_kind_is(buf, HK_BUFFER) || !bf || bf->pf == MTLPixelFormatInvalid || bf->conv || ci->flags ||
        !(buf->usage & (VK_BUFFER_USAGE_UNIFORM_TEXEL_BUFFER_BIT | VK_BUFFER_USAGE_STORAGE_TEXEL_BUFFER_BIT)) ||
        (bf->bytes && off % bf->bytes) ||
        (range != VK_WHOLE_SIZE && bf->bytes && range % bf->bytes) ||
        off >= bsize || !range ||
        (range != VK_WHOLE_SIZE && range > bsize - off)) {
        RED8("buffer view format %d offset %llu range %llu of buffer %llu not served", ci->format,
            (unsigned long long)off, (unsigned long long)range,
            (unsigned long long)bsize);
        return VK_ERROR_FORMAT_NOT_SUPPORTED;
    }
    VkBufferView v = zalloc(sizeof *v); v->buf = buf; v->f = bf; v->off = off; v->range = range;   /* r182 (02-2) */
    *out = handle_live(v, HK_BUFFERVIEW); return VK_SUCCESS;
}
VK(vkDestroyBufferView, void, VkDevice d, VkBufferView v, const VkAllocationCallbacks *a) { (void)d; (void)a; if (handle_claim(v, HK_BUFFERVIEW)) { v->tex = nil; handle_quarantine(v); } }   /* r155 (02-2) */
static id<MTLTexture> bview_tex(VkBufferView v) {   // texel buffer as a linear texture over the buffer's storage, made at first use
    /* r106 (02-5): v->buf->mem se leia antes de comprobar v->buf
     * (buffer view con buffer nulo = crash, no descriptor vacio). */
    if (!v) return nil;
    __auto_type buf = v->buf; const fmt_t *f = v->f; id<MTLTexture> tex = v->tex;   /* r169 (02-9): v->buf/v->f/v->tex releidos en cada cota de la vista */
    if (tex) return tex;   /* la textura ya hecha esta retenida por la vista */
    /* r222 (02-6): la vista validada guardaba buf/mem sin revalidar:
     * buffer o memoria destruidos tras crearla se desreferenciaban
     * al primer uso (desc_write). Descriptor vacio, como el no escrito. */
    if (!handle_kind_is(buf, HK_BUFFER) || !f || f->pf == MTLPixelFormatInvalid || f->conv || !handle_kind_is(buf->mem, HK_MEMORY)) return nil;
    __auto_type mem = buf->mem;   /* r169 (02-9): buf->mem y su size releidos en cada cota */
    VkDeviceSize voff = v->off, bsize = buf->size, boff = buf->off, msize = mem->size;   /* r169 (02-9) */
    if (voff > bsize) { RED1("buffer view offset %llu past buffer %llu", (unsigned long long)voff, (unsigned long long)bsize); return nil; }   /* range subdesbordaba */
    VkDeviceSize range = v->range == VK_WHOLE_SIZE ? bsize - voff : v->range;
    if (range > bsize - voff) range = bsize - voff;
    /* r47: clampaba contra el buffer, no contra la memoria actual (re-bindeado
     * a una menor, o bind con offset fuera): la textura lineal nacía fuera
     * del MTLBuffer. Como el descriptor de r46. */
    if (boff > msize || voff > msize - boff) { RED1("buffer view outside its memory"); return nil; }   /* r169 (02-9) */
    if (range > msize - boff - voff) range = msize - boff - voff;
    VkDeviceSize n = range / f->bytes;
    if (!n || boff > UINT64_MAX - voff) return nil;
    if (n > (1u << 27)) n = 1u << 27;   /* r58: maxTexelBufferElements anunciado; GL capa el ancho igual */
    /* r58: Metal exige offset y bytesPerRow múltiplos de su alineación de
     * texture-buffer (NVN alinea la fila y desplaza la vista; GL alinea el
     * pitch): un texel buffer de 1 elemento iba con bytesPerRow=1 y un offset
     * desalineado leía desde la frontera inferior. Sin bias de shader aquí,
     * el desalineado se rechaza y la fila se alinea hacia arriba. */
    NSUInteger al = [g_dev minimumTextureBufferAlignmentForPixelFormat:f->pf];   /* r169 (02-9) */
    NSUInteger la = [g_dev minimumLinearTextureAlignmentForPixelFormat:f->pf];
    if (la > al) al = la;
    if (!al) al = 16;
    VkDeviceSize off = boff + voff;
    NSUInteger row = (NSUInteger)(((n * f->bytes) + al - 1) / al * al);
    id<MTLBuffer> mb = mem_buf(mem);
    NSUInteger mblen = mb ? mb.length : 0;   /* r169 (02-9): mb.length dos veces en la cota */
    if (!mb || off % al || off > mblen || row > mblen - off) { RED1("texel buffer offset %llu / row %lu not %lu-aligned within its buffer", (unsigned long long)off, (unsigned long)row, (unsigned long)al); return nil; }
    /* r60: sin ShaderWrite, un storage texel buffer escribía sobre una
     * textura de solo lectura (validación/aborto o escritura perdida). */
    MTLTextureUsage tu = MTLTextureUsageShaderRead | (storage_image_supported(f->vk) ? MTLTextureUsageShaderWrite : 0);   /* r169 (02-9) */
    MTLTextureDescriptor *td = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:f->pf width:n resourceOptions:MTLResourceStorageModeShared usage:tu];
    tex = [mb newTextureWithDescriptor:td offset:off bytesPerRow:row];
    v->tex = tex;
    if (!tex) RED1("cannot create the texel buffer (offset %llu)", (unsigned long long)off);
    return tex;
}

// ---------- Images, views, samplers ----------
static VkDeviceSize img_bytes(const fmt_t *f, uint32_t w, uint32_t h, uint32_t d, uint32_t mips, uint32_t layers, uint32_t samples) {
    VkDeviceSize s = 0;
    for (uint32_t m = 0; m < mips && m < 15; m++) {   /* shift >=32 UB con mips guest */
        uint32_t mw = umax(1, w >> m), mh = umax(1, h >> m), md = umax(1, d >> m);
        s += (VkDeviceSize)((mw + f->bw - 1) / f->bw) * ((mh + f->bh - 1) / f->bh) * md * f->bytes;
    }
    return s * layers * samples;
}
// ---------- Converted formats (fmt_t.conv) ----------
static VkImage *g_conv; static size_t g_nconv, g_capconv; static pthread_mutex_t g_convmu = PTHREAD_MUTEX_INITIALIZER;
/* r157 (02-4): die() por OOM al registrar una imagen convertida
 * guest y al crecer el tmp de conv_sync; el bind puede contestar
 * OOM y el sync puede saltar esa imagen este submit. */
static int conv_add(VkImage im) {
    pthread_mutex_lock(&g_convmu);
    if (g_nconv == g_capconv) {
        size_t cap = g_capconv ? g_capconv * 2 : 256; VkImage *n = realloc(g_conv, cap * sizeof *n);
        if (!n) { pthread_mutex_unlock(&g_convmu); RED1("out of memory registering a converted image"); return 0; }
        g_conv = n; g_capconv = cap;
    }
    g_conv[g_nconv++] = im; pthread_mutex_unlock(&g_convmu);
    return 1;
}
static void conv_remove(VkImage im) {
    pthread_mutex_lock(&g_convmu);
    for (size_t i = 0; i < g_nconv; i++) if (g_conv[i] == im) { g_conv[i] = g_conv[--g_nconv]; break; }
    pthread_mutex_unlock(&g_convmu);
}
static uint32_t x4(uint32_t v) { return v * 17; } static uint32_t x5(uint32_t v) { return (v << 3) | (v >> 2); } static uint32_t x6(uint32_t v) { return (v << 2) | (v >> 4); }
static uint32_t conv_ob(int conv) { return conv == CV_R4G4 ? 2 : 4; }   // expanded texture bytes per texel
static void conv_row(int conv, const uint8_t *r, uint8_t *o, uint32_t n) {
    uint32_t ob = conv_ob(conv);
    for (uint32_t x = 0; x < n; x++, o += ob) {
        if (conv == CV_R4G4) { o[0] = (uint8_t)x4(r[x] >> 4); o[1] = (uint8_t)x4(r[x] & 15); continue; }
        uint32_t v = r[2 * x] | (uint32_t)r[2 * x + 1] << 8;
        switch (conv) {
            case CV_B4G4R4A4: o[0] = (uint8_t)x4(v >> 4 & 15); o[1] = (uint8_t)x4(v >> 8 & 15); o[2] = (uint8_t)x4(v >> 12); o[3] = (uint8_t)x4(v & 15); break;
            case CV_A4R4G4B4: o[0] = (uint8_t)x4(v >> 8 & 15); o[1] = (uint8_t)x4(v >> 4 & 15); o[2] = (uint8_t)x4(v & 15); o[3] = (uint8_t)x4(v >> 12); break;
            case CV_A4B4G4R4: o[0] = (uint8_t)x4(v & 15); o[1] = (uint8_t)x4(v >> 4 & 15); o[2] = (uint8_t)x4(v >> 8 & 15); o[3] = (uint8_t)x4(v >> 12); break;
            case CV_B5G6R5: o[0] = (uint8_t)x5(v & 31); o[1] = (uint8_t)x6(v >> 5 & 63); o[2] = (uint8_t)x5(v >> 11); o[3] = 255; break;
            case CV_B5G5R5A1: o[0] = (uint8_t)x5(v >> 1 & 31); o[1] = (uint8_t)x5(v >> 6 & 31); o[2] = (uint8_t)x5(v >> 11); o[3] = v & 1 ? 255 : 0; break;
        }
    }
}
static void conv_unpack(VkImage im, const uint8_t *src, uint8_t *dst) {   // one row after another; dst rows are tightly packed
    uint32_t ob = conv_ob(im->f->conv);
    for (uint32_t y = 0; y < im->h; y++) conv_row(im->f->conv, src + (size_t)y * im->pitch, dst + (size_t)y * im->w * ob, im->w);
}
// Before a submit: every converted linear image whose memory changed since it was last unpacked is unpacked again (the textures are small: N64 textures)
static void conv_sync(void) {
    static uint8_t *tmp; static size_t tcap;
    pthread_mutex_lock(&g_convmu);
    for (size_t i = 0; i < g_nconv; i++) {
        VkImage im = g_conv[i]; id<MTLBuffer> b = mem_buf(im->cmem); if (!b || !im->tex) continue;
        const uint8_t *src = (const uint8_t *)b.contents + im->coff;
        if (im->conv_synced && !memcmp(src, im->shadow, im->size)) continue;
        uint32_t ob = conv_ob(im->f->conv); size_t need = (size_t)im->w * im->h * ob;
        if (!need) continue;
        /* r157 (02-4): realloc antes de copiar la sombra: si falla
         * se salta la imagen sin marcarla sincronizada y el
         * siguiente submit lo reintenta. */
        if (need > tcap) { uint8_t *n = realloc(tmp, need); if (!n) { RED1("out of memory unpacking a converted image (%zu bytes)", need); continue; } tmp = n; tcap = need; }
        memcpy(im->shadow, src, im->size);
        conv_unpack(im, im->shadow, tmp);
        [im->tex replaceRegion:MTLRegionMake2D(0, 0, im->w, im->h) mipmapLevel:0 withBytes:tmp bytesPerRow:(NSUInteger)im->w * ob];
        im->conv_synced = 1;
    }
    pthread_mutex_unlock(&g_convmu);
}
VKB(vkCreateImage, VkResult, VkDevice d, const VkImageCreateInfo *ci, const VkAllocationCallbacks *a, VkImage *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!ci||(((ci->queueFamilyIndexCount)<=64)&&r132_list_add(&r132_l,(void**)&(ci->pQueueFamilyIndices),(size_t)(ci->queueFamilyIndexCount)*sizeof(uint32_t),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    (void)d; (void)a; if (!ci || !out) return VK_ERROR_INITIALIZATION_FAILED;   /* r107 (02-1) */
    /* r125 (02-10): idem buffer: imagen de memoria externa en el
     * pNext nacia como normal (solo se miraba view-formats). */
    { int pn_n = 0;
      for (const VkBaseInStructure *x = ci->pNext; x && pn_n++ < 64; x = x->pNext)
          if (x->sType == VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO &&
              ((const VkExternalMemoryImageCreateInfo *)x)->handleTypes) return VK_ERROR_FEATURE_NOT_PRESENT;
    }
    dev_init();
    if (!image_view_formats_supported(ci->pNext)) return VK_ERROR_FORMAT_NOT_SUPPORTED;
    const fmt_t *f = fmt_of(ci->format);
    if (!f || f->pf == MTLPixelFormatInvalid) { RED8("image format %d not mapped", ci->format); return VK_ERROR_FORMAT_NOT_SUPPORTED; }
    /* r181 (02-4) + r182 (02-1): la estructura guest se releia entre
     * tres y ocho veces por campo en validacion, RED, via lineal y
     * descriptor; locales al entrar, para que el descriptor sea el
     * validado aunque el guest mute el struct entre lecturas. */
    uint32_t ci_samples = ci->samples, ci_w = ci->extent.width, ci_h = ci->extent.height, ci_d = ci->extent.depth;
    uint32_t ci_mips = ci->mipLevels, ci_layers = ci->arrayLayers, ci_qcount = ci->queueFamilyIndexCount;
    __auto_type ci_type = ci->imageType; __auto_type ci_tiling = ci->tiling;
    __auto_type ci_sharing = ci->sharingMode; __auto_type ci_layout = ci->initialLayout;
    __auto_type ci_flags = ci->flags; __auto_type ci_usage = ci->usage;
    __auto_type ci_format = ci->format; __auto_type ci_qindices = ci->pQueueFamilyIndices;
    {   /* extents/mips/layers/samples guest sin cota llegaban al descriptor Metal (excepción) */
        uint32_t emax = ci_type == VK_IMAGE_TYPE_3D ? 2048 : 16384;
        /* r110 (02-4): cero en height/depth/mips/capas se convertia en
         * 1 en silencio y tipo/tiling invalidos caian en la ruta 2D. */
        if (!ci_w || ci_w > emax || !ci_h || ci_h > emax ||
            !ci_d || ci_d > 2048 ||
            !ci_mips || ci_mips > 15 || !ci_layers || ci_layers > 2048 ||
            ci_type < VK_IMAGE_TYPE_1D || ci_type > VK_IMAGE_TYPE_3D || ci_tiling < VK_IMAGE_TILING_OPTIMAL || ci_tiling > VK_IMAGE_TILING_LINEAR ||   /* r124 (02-4) */
            /* r111 (02-4): invariantes por tipo y flags no anunciados
             * se alteraban en silencio (1D con alto, 2D con depth, 3D
             * con capas, cubo no multiplo de 6, sparse/protected) */
            (ci_type == VK_IMAGE_TYPE_1D && (ci_h != 1 || ci_d != 1)) ||
            (ci_type == VK_IMAGE_TYPE_2D && ci_d != 1) ||
            (ci_type == VK_IMAGE_TYPE_3D && ci_layers != 1) ||
            ((ci_flags & VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT) && (ci_type != VK_IMAGE_TYPE_2D || ci_layers % 6)) ||
            /* r112 (02-1): cubo no cuadrado se alteraba a cuadrado
             * (td.height = width) y multisample con mips se recortaba
             * a 1 nivel, todo con SUCCESS. */
            ((ci_flags & VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT) && ci_w != ci_h) ||
            (ci_samples > 1 && ci_mips != 1) ||
            /* r120 (02-7): idem imagen: solo mutable-format y cube se
             * sirven; alias/disjoint/extended-usage/etc. se aceptaban. */
            (ci_flags & ~(VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT | VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT)) ||
            /* r112 (02-3): usage 0, sharing concurrente sin familias
             * e initialLayout que no es UNDEFINED/PREINITIALIZED. */
            /* r119 (02-8): idem uso de imagen (fragment density
             * map, shading rate... no anunciados). */
            !ci_usage || (ci_usage & ~(VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT |
                VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT |
                VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSIENT_ATTACHMENT_BIT |
                VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT)) || ci_sharing < VK_SHARING_MODE_EXCLUSIVE || ci_sharing > VK_SHARING_MODE_CONCURRENT ||   /* r124 (02-4) */
            (ci_sharing == VK_SHARING_MODE_CONCURRENT &&
             (!ci_qcount || ci_qcount > 64 || !ci_qindices)) ||
            (ci_layout != VK_IMAGE_LAYOUT_UNDEFINED && ci_layout != VK_IMAGE_LAYOUT_PREINITIALIZED) ||
            /* r126 (02-8): 8 muestras se aceptaba y luego se bajaba
             * en silencio a las que la GPU tuviera, aunque la query
             * anuncia sampleCounts 0x7 (1/2/4): el guest creia
             * tener 8. Fuera de lo anunciado, error como el resto. */
            (ci_samples != 1 && ci_samples != 2 && ci_samples != 4)) {
            RED8("image %ux%ux%u levels %u layers %u samples %u over limits", ci_w, ci_h, ci_d, ci_mips, ci_layers, ci_samples);
            return VK_ERROR_OUT_OF_DEVICE_MEMORY;
        }
    }
    if (ci_sharing == VK_SHARING_MODE_CONCURRENT)   /* r112 (02-3): solo existe la familia 0 */
        for (uint32_t i = 0; i < ci_qcount; i++)
            if (ci_qindices[i] != 0) return VK_ERROR_INITIALIZATION_FAILED;
    // Linear 2D images with one level and layer alias their memory, as on the Switch: the texture is made over the bound buffer at vkBindImageMemory, with rows at
    // Metal's linear-texture alignment (which vkGetImageSubresourceLayout reports). Super Mario Galaxy fills staging images from the CPU this way and samples a 4x4 one
    if (ci_tiling == VK_IMAGE_TILING_LINEAR && ci_type == VK_IMAGE_TYPE_2D && ci_mips <= 1 && ci_layers <= 1 && ci_samples <= 1 && f->kind != K_BLOCK && !fmt_has_depth(f) && !fmt_has_stencil(f)) {
        NSUInteger al = [g_dev minimumLinearTextureAlignmentForPixelFormat:f->pf]; if (!al) al = 256;
        VkImage im = zalloc(sizeof *im);
        im->f = f; im->fmt = ci_format; im->type = ci_type; im->w = ci_w; im->h = umax(1, ci_h); im->d = im->mips = im->layers = im->samples = 1;
        im->usage = ci_usage; im->pitch = (uint32_t)(((NSUInteger)im->w * f->bytes + al - 1) / al * al); im->size = (VkDeviceSize)im->pitch * im->h;
        OLOG("CreateImage %p %ux%u format %d linear (pitch %u) usage %#x", (void *)im, im->w, im->h, ci_format, im->pitch, ci_usage);
        *out = handle_live(im, HK_IMAGE); return VK_SUCCESS;
    }
    // Optimal-tiled converted images keep the wider Metal texture (f->pf) while image memory requirements and subresource layouts follow f->bytes;
    // buffer <-> image copies unpack/pack on the GPU (conv_b2i / conv_i2b).
    if (ci_tiling == VK_IMAGE_TILING_LINEAR) RED1("linear image %ux%u format %d levels %u layers %u: content does not follow the bound memory", ci_w, ci_h, ci_format, ci_mips, ci_layers);
    @autoreleasepool {
        uint32_t layers = umax(1, ci_layers), samples = umax(1, ci_samples);
        while (samples > 1 && ![g_dev supportsTextureSampleCount:samples]) samples /= 2;   /* r58: NVN baja al máximo que la GPU tiene */
        /* r194 (02-5): la bajada era en silencio; el guest creia
         * tener las muestras pedidas. */
        if (samples != umax(1, ci_samples)) RED1("image samples %u not supported by this GPU: made with %u", ci_samples, samples);
        int cube = (ci_flags & VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT) && layers % 6 == 0;
        MTLTextureDescriptor *td = [MTLTextureDescriptor new];
        /* r58: invariantes del descriptor que NVN/GL ya fuerzan y Metal aborta
         * al validar: depth solo en 3D, arrayLength 1 en 3D, cubo cuadrado,
         * mips que caben en el tamaño y 1 nivel en multisample. */
        td.pixelFormat = f->pf; td.width = ci_w;
        td.height = cube ? ci_w : umax(1, ci_h);
        td.depth = ci_type == VK_IMAGE_TYPE_3D ? umax(1, ci_d) : 1;
        uint32_t big = umax((uint32_t)td.width, (uint32_t)td.height), fit = 1;
        if (ci_type == VK_IMAGE_TYPE_3D) big = umax(big, (uint32_t)td.depth);
        while (big >> fit) fit++;
        /* r111 (02-4): mas niveles de los que caben se recortaban a
         * fit y el guest creia tenerlos (la query anuncia 15 como
         * maximo generico, no los de esta imagen). */
        if (ci_mips > fit) { RED8("image %ux%ux%u with %u mip levels, %u fit", ci_w, ci_h, ci_d, ci_mips, fit); return VK_ERROR_OUT_OF_DEVICE_MEMORY; }
        td.mipmapLevelCount = samples > 1 ? 1 : umin(umax(1, ci_mips), fit);
        td.sampleCount = samples;
        // A 1D image is a one-row 2D (array) texture, as in the NVN layer and in MoltenVK: Metal's 1D texture is no render target, has one level and no depth format, all of which
        // Vulkan's 1D image allows (Hades draws into a 512x1 colour target), and vk_shaders.py translates 1D images as texture2d (spirv-cross --msl-texture-1d-as-2d)
        if (ci_type == VK_IMAGE_TYPE_3D) td.textureType = MTLTextureType3D;
        else if (samples > 1) td.textureType = layers > 1 ? MTLTextureType2DMultisampleArray : MTLTextureType2DMultisample;
        else if (cube) td.textureType = layers > 6 ? MTLTextureTypeCubeArray : MTLTextureTypeCube;
        else td.textureType = layers > 1 ? MTLTextureType2DArray : MTLTextureType2D;
        td.arrayLength = ci_type == VK_IMAGE_TYPE_3D ? 1 : cube ? layers / 6 : layers;   /* r58 */
        MTLTextureUsage u = MTLTextureUsageShaderRead;
        /* r58: un formato bloque no puede ser render target ni shader-write, y
         * depth/stencil/multisample no toman ShaderWrite (NVN img_usage y GL
         * ya lo excluían; aquí el usage guest llegaba crudo al descriptor). */
        if (f->kind != K_BLOCK && (ci_usage & (VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT | VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT))) u |= MTLTextureUsageRenderTarget;   // a transfer destination may be cleared (C_CLEARI: a clearing pass)
        if (samples > 1 && (ci_usage & VK_IMAGE_USAGE_TRANSFER_SRC_BIT) && f->kind == K_COLOR) u |= MTLTextureUsageRenderTarget;
        if (samples == 1 && f->kind != K_BLOCK && !fmt_has_depth(f) && !fmt_has_stencil(f) && (ci_usage & VK_IMAGE_USAGE_STORAGE_BIT)) u |= MTLTextureUsageShaderWrite;
        // A stencil-aspect view of a depth-stencil image is an X32_Stencil8 view, which Metal allows only with the format-view usage (Vulkan needs no mutable-format flag for it;
        // the API validation layer aborts without it). As in the NVN layer, it costs nothing measured on a depth-stencil texture
        if ((ci_flags & VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT) || f->pf == MTLPixelFormatDepth32Float_Stencil8) u |= MTLTextureUsagePixelFormatView;
        td.usage = u; td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> t = [g_dev newTextureWithDescriptor:td];
        if (!t) { RED8("cannot create image %ux%ux%u format %d levels %u layers %u", ci_w, ci_h, ci_d, ci_format, ci_mips, layers); return VK_ERROR_OUT_OF_DEVICE_MEMORY; }
        VkImage im = zalloc(sizeof *im);
        im->tex = t; im->f = f; im->fmt = ci_format; im->type = ci_type; im->w = (uint32_t)td.width; im->h = (uint32_t)td.height; im->d = (uint32_t)td.depth;
        im->usage = ci_usage;
        im->mips = (uint32_t)td.mipmapLevelCount; im->layers = layers; im->samples = samples; im->size = img_bytes(f, im->w, im->h, im->d, im->mips, layers, samples);
        OLOG("CreateImage %p %ux%ux%u format %d levels %u layers %u usage %#x", (void *)im, im->w, im->h, im->d, ci_format, im->mips, layers, ci_usage);
        *out = handle_live(im, HK_IMAGE);
    }
    return VK_SUCCESS;
}
// A swap chain's image is not the game's to destroy, but Super Mario 3D All-Stars' Super Mario 64 destroys the images vkGetSwapchainImagesKHR gave it as it tears down (main+0x9500) and keeps the
// swap chain, as the console's driver lets it: ignored, or the swap chain would go on using freed memory
VKB(vkDestroyImage, void, VkDevice d, VkImage im, const VkAllocationCallbacks *a) { (void)d; (void)a; if (!handle_claim(im, HK_IMAGE)) return; if (im->shadow) conv_remove(im); im->tex = nil; free(im->shadow); handle_quarantine(im); }   /* r155 (02-2): sin reclamo (swapchain o ya destruida) ni se desreferencia */
VK(vkGetImageMemoryRequirements, void, VkDevice d, VkImage im, VkMemoryRequirements *r) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *r); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, r, (size_t)r132_n0)) return; }
 r = (__typeof__(r))r132_s0.host;

    (void)d; if (!handle_is_image(im) || !r) return;   /* r107 (02-3); r221 (02-2) */
    r->alignment = 4096; r->size = (im->size + 4095) & ~4095ull; r->memoryTypeBits = 7;
}
VK(vkGetImageMemoryRequirements2, void, VkDevice d, const VkImageMemoryRequirementsInfo2 *i, VkMemoryRequirements2 *r) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *i); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, i, (size_t)r132_n0)) return; }
 i = (__typeof__(i))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *r); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, r, (size_t)r132_n1)) return; }
 r = (__typeof__(r))r132_s1.host;
 if (!(!i||(r132_list_add_chain(&r132_l,(void**)&(i->pNext),0)))) return;
 if (!(!r||(r132_list_add_chain(&r132_l,(void**)&(r->pNext),1)))) return;

    if (!i || !r) return;   /* r107 (02-3) */
    h_vkGetImageMemoryRequirements(d, i->image, &r->memoryRequirements); dedicated_req(r->pNext);
}
VK(vkGetImageSubresourceLayout, void, VkDevice d, VkImage im, const VkImageSubresource *sr, VkSubresourceLayout *l) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *sr); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, sr, (size_t)r132_n0)) return; }
 sr = (__typeof__(sr))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *l); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, l, (size_t)r132_n1)) return; }
 l = (__typeof__(l))r132_s1.host;
   // a linear image's own pitch; others tightly packed, mip levels then layers
    (void)d; if (!handle_is_image(im) || !sr || !l || !im->f) return;   /* r107 (02-3); r221 (02-2) */
    const fmt_t *f = im->f; VkDeviceSize off = 0;
    uint32_t mip = sr->mipLevel, alayer = sr->arrayLayer, imips = im->mips, ilayers = im->layers;   /* r169 (02-10): mipLevel leido cinco veces y mips/layers/w/h/d/samples por vuelta del bucle */
    if (mip >= imips || alayer >= ilayers) { memset(l, 0, sizeof *l); return; }   /* shift >=32 UB */
    if (im->pitch) { l->offset = 0; l->rowPitch = im->pitch; l->depthPitch = l->arrayPitch = l->size = im->size; return; }
    uint32_t iw = im->w, ih = im->h, idp = im->d, isamples = im->samples;   /* r169 (02-10) */
    for (uint32_t m = 0; m < mip && m < imips; m++) off += img_bytes(f, umax(1, iw >> m), umax(1, ih >> m), umax(1, idp >> m), 1, ilayers, isamples);
    uint32_t w = umax(1, iw >> mip), h = umax(1, ih >> mip), dd = umax(1, idp >> mip);
    l->rowPitch = (VkDeviceSize)((w + f->bw - 1) / f->bw) * f->bytes; l->depthPitch = l->rowPitch * ((h + f->bh - 1) / f->bh);
    l->arrayPitch = l->depthPitch * dd; l->size = l->arrayPitch; l->offset = off + l->arrayPitch * alayer;
}
VKB(vkBindImageMemory, VkResult, VkDevice d, VkImage im, VkDeviceMemory m, VkDeviceSize off) {   // other images keep their own storage
    (void)d; if (!handle_kind_is(im, HK_IMAGE)) return VK_ERROR_INITIALIZATION_FAILED;   /* r107 (02-4); r221 (02-2): la de swapchain no se bindea */
    if (!handle_kind_is(m, HK_MEMORY)) return VK_ERROR_OUT_OF_DEVICE_MEMORY;   /* r109 (02-2): la optima aceptaba memoria nula */
    __auto_type msize = m->size; __auto_type imsize = im->size;   /* r180 (02-9): m->size/im->size releidos en las dos vias y en los RED */
    /* r110 (02-5): la optima aceptaba cualquier offset/tamano porque
     * la textura tiene almacenamiento propio; el guest creia el bind. */
    if (!im->pitch) {
        /* r126 (02-9): idem buffer: la alineacion anunciada es 4096. */
        if (off % 4096 || off > msize || imsize > msize - off) { RED8("image bind at %llu+%llu past memory %llu or unaligned", (unsigned long long)off, (unsigned long long)imsize, (unsigned long long)msize); return VK_ERROR_OUT_OF_DEVICE_MEMORY; }   /* r180 (02-9) */
        return VK_SUCCESS;
    }
    /* r45: off/im->size guardados sin validar contra la memoria: la vía
     * convertida los desreferencia en CPU en conv_sync (memcmp/memcpy
     * desde contents+coff) en cada submit, fuera de la asignación. */
    if (off % 4096 || off > msize || imsize > msize - off) { RED8("linear image bind at %llu+%llu past memory %llu or unaligned", (unsigned long long)off, (unsigned long long)imsize, (unsigned long long)msize); return VK_ERROR_OUT_OF_DEVICE_MEMORY; }   /* r126 (02-9); r180 (02-9): !m ya retorno arriba, la guarda y el ternario sobraban */
    id<MTLBuffer> b = mem_buf(m); if (!b) return VK_ERROR_OUT_OF_DEVICE_MEMORY;
    if (im->f->conv) {   // a texture of its own, unpacked from the memory before each submit that follows a change (conv_sync)
        @autoreleasepool {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:im->f->pf width:im->w height:im->h mipmapped:NO];
            td.storageMode = MTLStorageModeShared; td.usage = MTLTextureUsageShaderRead; im->tex = [g_dev newTextureWithDescriptor:td];
        }
        if (!im->tex) return VK_ERROR_OUT_OF_DEVICE_MEMORY;
        /* r45: un segundo bind duplicaba la entrada en g_conv y
         * vkDestroyImage solo quitaba una: conv_sync desreferenciaba la
         * imagen liberada. La referencia guardada se sustituye. */
        if (im->shadow) { conv_remove(im); free(im->shadow); }
        im->cmem = m; im->coff = off; im->shadow = zalloc(im->size); im->conv_synced = 0;
        if (!conv_add(im)) { free(im->shadow); im->shadow = NULL; im->cmem = NULL; return VK_ERROR_OUT_OF_DEVICE_MEMORY; }   /* r157 (02-4) */
        return VK_SUCCESS;
    }
    /* r59: el pitch ya iba alineado (r58 en el texel buffer) pero el offset
     * del bind llegaba crudo a newTextureWithDescriptor:offset: Metal exige
     * múltiplo de minimumLinearTextureAlignment y la validación aborta; el
     * guest conforme al alignment 4096 anunciado no lo nota. */
    { NSUInteger al = [g_dev minimumLinearTextureAlignmentForPixelFormat:im->f->pf]; if (!al) al = 256;
      if (off % al) { RED8("linear image bind offset %llu not %lu-aligned", (unsigned long long)off, (unsigned long)al); return VK_ERROR_OUT_OF_DEVICE_MEMORY; } }
    @autoreleasepool {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:im->f->pf width:im->w height:im->h mipmapped:NO];
        td.storageMode = MTLStorageModeShared; td.resourceOptions = MTLResourceStorageModeShared;
        /* r60: un blit/clear a una lineal solo-transfer-dst la usaba como
         * render target sin ese usage (la vía optimal ya lo añadía, r58), y
         * ShaderWrite iba sin mirar el tier read-write del formato. */
        td.usage = MTLTextureUsageShaderRead |
                   (im->usage & (VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT) ? MTLTextureUsageRenderTarget : 0) |
                   ((im->usage & VK_IMAGE_USAGE_STORAGE_BIT) && storage_image_supported(im->fmt) ? MTLTextureUsageShaderWrite : 0);
        im->tex = [b newTextureWithDescriptor:td offset:off bytesPerRow:im->pitch];
    }
    if (!im->tex) { RED8("cannot create linear image %ux%u format %d (offset %llu pitch %u)", im->w, im->h, im->fmt, (unsigned long long)off, im->pitch); return VK_ERROR_OUT_OF_DEVICE_MEMORY; }
    /* r258 (03-1): la lineal no convertida no guardaba su memoria:
     * dos VkImage lineales distintas sobre la misma asignacion
     * tienen MTLTexture distintos sobre el mismo MTLBuffer y el
     * staging de r252/r255 (a->tex == b->tex) no las veia. */
    im->cmem = m; im->coff = off;
    return VK_SUCCESS;
}
VKB(vkBindImageMemory2, VkResult, VkDevice d, uint32_t n, const VkBindImageMemoryInfo *bi) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *bi,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, bi, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 bi = (__typeof__(bi))r132_s0.host;
 for (uint32_t r132_i=0;bi&&r132_i<n;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(bi[r132_i].pNext),0)) return VK_ERROR_INITIALIZATION_FAILED;

    if (!n || !bi) return VK_ERROR_OUT_OF_HOST_MEMORY;   /* r107 (02-4), como BindBufferMemory2; r201 (02-7): conteo 0 */
    if (n > 65536) { RED1("vkBindImageMemory2 with %u binds", n); return VK_ERROR_OUT_OF_HOST_MEMORY; }  /* r42 */
    for (uint32_t i = 0; i < n; i++) { VkResult r = h_vkBindImageMemory(d, bi[i].image, bi[i].memory, bi[i].memoryOffset); if (r) return r; }
    return VK_SUCCESS;
}

static MTLTextureSwizzle swz(VkComponentSwizzle s, MTLTextureSwizzle own) {
    switch (s) {
        case VK_COMPONENT_SWIZZLE_ZERO: return MTLTextureSwizzleZero;
        case VK_COMPONENT_SWIZZLE_ONE: return MTLTextureSwizzleOne;
        case VK_COMPONENT_SWIZZLE_R: return MTLTextureSwizzleRed;
        case VK_COMPONENT_SWIZZLE_G: return MTLTextureSwizzleGreen;
        case VK_COMPONENT_SWIZZLE_B: return MTLTextureSwizzleBlue;
        case VK_COMPONENT_SWIZZLE_A: return MTLTextureSwizzleAlpha;
        default: return own;
    }
}
VKB(vkCreateImageView, VkResult, VkDevice d, const VkImageViewCreateInfo *ci, const VkAllocationCallbacks *a, VkImageView *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    (void)d; (void)a; if (!ci || !out || !handle_is_image(ci->image)) return VK_ERROR_INITIALIZATION_FAILED;   /* r107 (02-2); r221 (02-2) */
    /* r183 (02-2): viewType/format/aspect y los campos de la imagen
     * releidos en validacion, RED, tipo de vista y relleno; locales. */
    VkImage im = ci->image; const fmt_t *f = fmt_of(ci->format);
    VkImageViewType ci_vtype = ci->viewType; VkFormat ci_format = ci->format;
    VkImageAspectFlags ci_aspect = ci->subresourceRange.aspectMask;
    /* r111 (02-5): viewType fuera de rango caia en 2D, aspectMask 0
     * o con bits ajenos se aceptaba y un formato sin mapear caia en
     * el de la imagen, todo con SUCCESS. */
    if (ci_vtype < VK_IMAGE_VIEW_TYPE_1D || ci_vtype > VK_IMAGE_VIEW_TYPE_CUBE_ARRAY ||   /* r124 (02-6): negativo caia en la vista 2D por defecto */ !ci_aspect ||
        (ci_aspect & ~(VK_IMAGE_ASPECT_COLOR_BIT | VK_IMAGE_ASPECT_DEPTH_BIT |
                                            VK_IMAGE_ASPECT_STENCIL_BIT | VK_IMAGE_ASPECT_METADATA_BIT)) ||
        !f || f->pf == MTLPixelFormatInvalid) {   /* r183 (02-2) */
        RED8("image view type %d aspect %#x format %d not served", ci_vtype, ci_aspect, ci_format);
        return VK_ERROR_FORMAT_NOT_SUPPORTED;
    }
    MTLPixelFormat pf = f->pf;   /* r183 (02-2): la guarda de arriba ya rechazo !f y pf invalido; el ternario era una rama muerta */
    const VkImageSubresourceRange *r = &ci->subresourceRange;
    if (r->aspectMask == VK_IMAGE_ASPECT_STENCIL_BIT && pf == MTLPixelFormatDepth32Float_Stencil8) pf = MTLPixelFormatX32_Stencil8;
    uint32_t base_mip = r->baseMipLevel, base_layer = r->baseArrayLayer, im_mips = im->mips, im_layers = im->layers;   /* r188 (02-9): residual de r183 (02-2), base/mips/layers releidos en guarda, RED, cortes y vista */
    if (!im->tex || base_mip >= im_mips || base_layer >= im_layers) { RED8("image view base level %u layer %u past image %u/%u", base_mip, base_layer, im_mips, im_layers); return VK_ERROR_OUT_OF_DEVICE_MEMORY; }   /* lv/ly subdesbordaban a NSMakeRange enorme */
    uint32_t lv = r->levelCount == VK_REMAINING_MIP_LEVELS ? im_mips - base_mip : r->levelCount;
    uint32_t ly = r->layerCount == VK_REMAINING_ARRAY_LAYERS ? im_layers - base_layer : r->layerCount;
    if (lv > im_mips - base_mip) lv = im_mips - base_mip;
    if (ly > im_layers - base_layer) ly = im_layers - base_layer;
    if (!lv || !ly) return VK_ERROR_OUT_OF_DEVICE_MEMORY;
    MTLTextureType tt;
    switch (ci_vtype) {   /* r183 (02-2) */
        case VK_IMAGE_VIEW_TYPE_1D_ARRAY: tt = MTLTextureType2DArray; break;   // a 1D image is a one-row 2D texture (vkCreateImage); a 1D view takes the 2D default below
        case VK_IMAGE_VIEW_TYPE_3D: tt = MTLTextureType3D; break;
        case VK_IMAGE_VIEW_TYPE_CUBE: tt = MTLTextureTypeCube; break;
        case VK_IMAGE_VIEW_TYPE_CUBE_ARRAY: tt = MTLTextureTypeCubeArray; break;
        case VK_IMAGE_VIEW_TYPE_2D_ARRAY: tt = im->samples > 1 ? MTLTextureType2DMultisampleArray : MTLTextureType2DArray; break;
        default: tt = im->samples > 1 ? MTLTextureType2DMultisample : MTLTextureType2D; break;
    }
    /* r59: el tipo de vista y las capas iban crudos a newTextureView (NVN
     * fit_layers corta a múltiplo de 6, capa el cubo a 6 y exige cuadrado):
     * cubo de 4 capas, cubo-array de 7, 2D de 3 capas, 3D sobre una 2D o
     * cubo multisample/no cuadrado abortaban en la validación de Metal, y
     * un formato de otro tamaño de bloque no tiene vista ni con
     * PixelFormatView. Lo válido no cambia; lo imposible se rechaza o se
     * corta a la primera capa, como el nivel/capa de r57. */
    if (pf != MTLPixelFormatX32_Stencil8 &&   /* r183 (02-2): idem, f ya validado */
        (f->bytes != im->f->bytes || f->bw != im->f->bw || f->bh != im->f->bh)) {
        const fmt_t *im_f = im->f;   /* r188 (02-9): im->f desreferenciado por campo en el RED */
        RED8("image view format %d (%u B %ux%u) over image format %d (%u B %ux%u): no Metal view", ci_format, f->bytes, f->bw, f->bh, im->fmt, im_f->bytes, im_f->bw, im_f->bh);
        return VK_ERROR_FORMAT_NOT_SUPPORTED;
    }
    if (tt == MTLTextureTypeCube || tt == MTLTextureTypeCubeArray) {
        if (im->samples > 1 || im->w != im->h || ly < 6) { RED8("cube image view %ux%u layers %u samples %u", im->w, im->h, ly, im->samples); return VK_ERROR_FORMAT_NOT_SUPPORTED; }
        ly = tt == MTLTextureTypeCube ? 6 : ly - ly % 6;
    } else if (tt == MTLTextureType3D) {
        if (im->type != VK_IMAGE_TYPE_3D) { RED8("3D image view of a type %d image", im->type); return VK_ERROR_FORMAT_NOT_SUPPORTED; }
    } else if (tt == MTLTextureType2D || tt == MTLTextureType2DMultisample) ly = 1;
    int bc1rgb = im->fmt == VK_FORMAT_BC1_RGB_UNORM_BLOCK || im->fmt == VK_FORMAT_BC1_RGB_SRGB_BLOCK;   // Metal decodes BC1 with punch-through alpha; Vulkan's RGB variant has none
    MTLTextureSwizzleChannels sw = MTLTextureSwizzleChannelsMake(swz(ci->components.r, MTLTextureSwizzleRed), swz(ci->components.g, MTLTextureSwizzleGreen),
                                                                 swz(ci->components.b, MTLTextureSwizzleBlue), bc1rgb ? MTLTextureSwizzleOne : swz(ci->components.a, MTLTextureSwizzleAlpha));
    int ident = sw.red == MTLTextureSwizzleRed && sw.green == MTLTextureSwizzleGreen && sw.blue == MTLTextureSwizzleBlue && sw.alpha == MTLTextureSwizzleAlpha;
    VkImageView v = zalloc(sizeof *v); v->img = im; v->fmt = ci_format;   /* r183 (02-2): idem */
    if (pf == im->tex.pixelFormat && tt == im->tex.textureType && !base_mip && lv == im_mips && !base_layer && ly == im_layers && ident) v->tex = im->tex;   /* r188 (02-9) */
    else @autoreleasepool {
        v->tex = [im->tex newTextureViewWithPixelFormat:pf textureType:tt levels:NSMakeRange(base_mip, lv)
                                                  slices:NSMakeRange(tt == MTLTextureType3D ? 0 : base_layer, tt == MTLTextureType3D ? 1 : ly) swizzle:sw];
        if (!v->tex) RED8("cannot create image view: format %d → %lu type %lu levels %u+%u layers %u+%u", im->fmt, (unsigned long)pf, (unsigned long)tt, base_mip, lv, base_layer, ly);
    }
    /* r107 (02-2): vista sin textura con SUCCESS, como el sampler r106. */
    if (!v->tex) { free(v); return VK_ERROR_OUT_OF_DEVICE_MEMORY; }
    *out = handle_live(v, HK_IMAGEVIEW); return VK_SUCCESS;
}
VKB(vkDestroyImageView, void, VkDevice d, VkImageView v, const VkAllocationCallbacks *a) { (void)d; (void)a; if (handle_claim(v, HK_IMAGEVIEW)) { v->tex = nil; handle_quarantine(v); } }   /* r155 (02-2) */

static MTLSamplerAddressMode addr_mode(VkSamplerAddressMode m) {
    switch (m) {
        case VK_SAMPLER_ADDRESS_MODE_REPEAT: return MTLSamplerAddressModeRepeat;
        case VK_SAMPLER_ADDRESS_MODE_MIRRORED_REPEAT: return MTLSamplerAddressModeMirrorRepeat;
        case VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_BORDER: return MTLSamplerAddressModeClampToBorderColor;
        case VK_SAMPLER_ADDRESS_MODE_MIRROR_CLAMP_TO_EDGE: return MTLSamplerAddressModeMirrorClampToEdge;
        default: return MTLSamplerAddressModeClampToEdge;
    }
}
VKB(vkCreateSampler, VkResult, VkDevice d, const VkSamplerCreateInfo *ci, const VkAllocationCallbacks *a, VkSampler *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    (void)d; (void)a; if (!ci || !out || ci->flags) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-6); r125 (02-7): flags reservados del sampler */
    /* r126 (02-7): el pNext se descartaba: conversion YCbCr, color
     * de borde a medida o modo de reduccion min/max nacian como un
     * sampler normal, gemelo de la memoria externa r125 (02-10).
     * El modo de reduccion por defecto (media ponderada) si se sirve. */
    { int pn_n = 0;
      for (const VkBaseInStructure *x = ci->pNext; x && pn_n++ < 64; x = x->pNext) {
          if (x->sType == VK_STRUCTURE_TYPE_SAMPLER_YCBCR_CONVERSION_INFO &&
              ((const VkSamplerYcbcrConversionInfo *)x)->conversion) return VK_ERROR_FEATURE_NOT_PRESENT;
          if (x->sType == VK_STRUCTURE_TYPE_SAMPLER_CUSTOM_BORDER_COLOR_CREATE_INFO_EXT)
              return VK_ERROR_FEATURE_NOT_PRESENT;
          if (x->sType == VK_STRUCTURE_TYPE_SAMPLER_REDUCTION_MODE_CREATE_INFO &&
              ((const VkSamplerReductionModeCreateInfo *)x)->reductionMode != VK_SAMPLER_REDUCTION_MODE_WEIGHTED_AVERAGE)
              return VK_ERROR_FEATURE_NOT_PRESENT;
      } }
    /* r112 (02-4): enums fuera de rango caian en nearest/clamp/blanco,
     * anisotropia sobre el maximo anunciado (16) se recortaba y un
     * mipLodBias NaN/inf o fuera de +-15 llegaba al descriptor. */
    /* r124 (02-3): las cotas eran solo superiores (r112): un enum
     * negativo caia en nearest/clamp/transparente en silencio. */
    float max_aniso = ci->maxAnisotropy, mip_bias = ci->mipLodBias, min_lod = ci->minLod, max_lod = ci->maxLod;   /* r181 (02-3): releidos en validacion, RED y descriptor; el descriptor podia diferir de lo validado */
    /* r183 (02-3): residual de r181 (02-3): los enums y enables seguian
     * releyendose en validacion, RED y descriptor; locales al entrar. */
    VkFilter ci_minf = ci->minFilter, ci_magf = ci->magFilter; VkSamplerMipmapMode ci_mipm = ci->mipmapMode;
    VkSamplerAddressMode ci_au = ci->addressModeU, ci_av = ci->addressModeV, ci_aw = ci->addressModeW;
    VkBorderColor ci_border = ci->borderColor; VkCompareOp ci_cmpop = ci->compareOp;
    VkBool32 ci_cmp = ci->compareEnable, ci_aniso = ci->anisotropyEnable, ci_unnorm = ci->unnormalizedCoordinates;
    if (ci_minf < VK_FILTER_NEAREST || ci_minf > VK_FILTER_LINEAR ||
        ci_magf < VK_FILTER_NEAREST || ci_magf > VK_FILTER_LINEAR ||
        ci_mipm < VK_SAMPLER_MIPMAP_MODE_NEAREST || ci_mipm > VK_SAMPLER_MIPMAP_MODE_LINEAR ||
        ci_au < VK_SAMPLER_ADDRESS_MODE_REPEAT || ci_au > VK_SAMPLER_ADDRESS_MODE_MIRROR_CLAMP_TO_EDGE ||
        ci_av < VK_SAMPLER_ADDRESS_MODE_REPEAT || ci_av > VK_SAMPLER_ADDRESS_MODE_MIRROR_CLAMP_TO_EDGE ||
        ci_aw < VK_SAMPLER_ADDRESS_MODE_REPEAT || ci_aw > VK_SAMPLER_ADDRESS_MODE_MIRROR_CLAMP_TO_EDGE ||
        ci_border < VK_BORDER_COLOR_FLOAT_TRANSPARENT_BLACK || ci_border > VK_BORDER_COLOR_INT_OPAQUE_WHITE ||
        (ci_cmp && (ci_cmpop < VK_COMPARE_OP_NEVER || ci_cmpop > VK_COMPARE_OP_ALWAYS)) ||
        (ci_aniso && (!fin_fl(max_aniso) || max_aniso < 1 || max_aniso > 16)) ||
        !fin_fl(mip_bias) || mip_bias < -15 || mip_bias > 15 ||
        !fin_fl(min_lod) || min_lod < 0 || !fin_fl(max_lod) || max_lod < min_lod ||
        (ci_unnorm && (ci_minf != ci_magf ||
         ci_mipm != VK_SAMPLER_MIPMAP_MODE_NEAREST || ci_aniso || ci_cmp ||
         /* r199 (02-8): sin normalizar, Vulkan solo admite
          * CLAMP_TO_EDGE/CLAMP_TO_BORDER; REPEAT/MIRROR se
          * aceptaban y Metal repetia lo que no debe. */
         (ci_au != VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE && ci_au != VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_BORDER) ||
         (ci_av != VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE && ci_av != VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_BORDER) ||
         (ci_aw != VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE && ci_aw != VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_BORDER)))) {   /* r183 (02-3) */
        RED8("sampler filters %d/%d/%d address %d/%d/%d border %d aniso %g bias %g lod %g..%g not served",
            ci_minf, ci_magf, ci_mipm, ci_au, ci_av, ci_aw,
            ci_border, max_aniso, mip_bias, min_lod, max_lod);
        return VK_ERROR_INITIALIZATION_FAILED;
    }
    if (!vk_claim(&g_samplers_live, 4000)) { RED1("vkCreateSampler past maxSamplerAllocationCount 4000"); return VK_ERROR_OUT_OF_DEVICE_MEMORY; }
    dev_init();
    @autoreleasepool {
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.minFilter = ci_minf == VK_FILTER_LINEAR ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;   /* r183 (02-3) */
        sd.magFilter = ci_magf == VK_FILTER_LINEAR ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
        sd.mipFilter = ci_mipm == VK_SAMPLER_MIPMAP_MODE_LINEAR ? MTLSamplerMipFilterLinear : MTLSamplerMipFilterNearest;
        sd.sAddressMode = addr_mode(ci_au); sd.tAddressMode = addr_mode(ci_av); sd.rAddressMode = addr_mode(ci_aw);
        /* r194 (02-10): 1.5/15.9 se truncaban a 1/15 en silencio;
         * Metal solo tiene entero: el mas cercano. */
        sd.maxAnisotropy = ci_aniso ? (NSUInteger)lroundf(fminf(fmaxf(max_aniso, 1), 16)) : 1;   /* r181 (02-3) */
        if (ci_cmp) sd.compareFunction = (MTLCompareFunction)(ci_cmpop >= VK_COMPARE_OP_NEVER && ci_cmpop <= VK_COMPARE_OP_ALWAYS ? ci_cmpop : VK_COMPARE_OP_ALWAYS);   /* r123 (02-10): negativo pasaba la cota superior */   /* r47: enum guest sin validar al descriptor; VkCompareOp y MTLCompareFunction comparten valores */
        /* r240 (03-1): el enum no es un umbral: INT_TRANSPARENT_BLACK
         * (3) e INT_OPAQUE_BLACK (4) son >= FLOAT_OPAQUE_WHITE (2) y
         * salian blanco opaco. Por valor exacto, float e int igual. */
        sd.borderColor = ci_border == VK_BORDER_COLOR_FLOAT_OPAQUE_WHITE || ci_border == VK_BORDER_COLOR_INT_OPAQUE_WHITE ? MTLSamplerBorderColorOpaqueWhite :
                         ci_border == VK_BORDER_COLOR_FLOAT_OPAQUE_BLACK || ci_border == VK_BORDER_COLOR_INT_OPAQUE_BLACK ? MTLSamplerBorderColorOpaqueBlack : MTLSamplerBorderColorTransparentBlack;
        sd.lodMinClamp = fin_fl(min_lod) ? fminf(fmaxf(min_lod, 0), 15) : 0;   /* r181 (02-3) */   /* r47: NaN/inf/negativo al descriptor */
        sd.lodMaxClamp = fin_fl(max_lod) ? fminf(fmaxf(max_lod, sd.lodMinClamp), 15) : 15;   /* r181 (02-3) */
        sd.normalizedCoordinates = !ci_unnorm;   /* r183 (02-3) */
        sd.lodBias = fin_fl(mip_bias) ? fminf(fmaxf(mip_bias, -15), 15) : mip_bias > 0 ? 15 : mip_bias < 0 ? -15 : 0;   /* r181 (02-3); r189 (02-9): NaN salia como -15, el extremo opuesto al de GL; infinito sigue acotado */   // Metal 26's sampler bias; the device reports maxSamplerLodBias 15
        VkSampler s = zalloc(sizeof *s); s->ref = [PnVkSamplerMetal new]; s->ref.descriptor = [sd copy];
        s->s = [g_dev newSamplerStateWithDescriptor:sd]; s->ref.state = s->s;
        if (!s->s) {   /* r106 (02-6): sampler nulo con VK_SUCCESS, como el swapchain de r105 (02-7) */
            RED8("cannot create the sampler");
            s->ref = nil; free(s); atomic_fetch_sub(&g_samplers_live, 1);
            return VK_ERROR_OUT_OF_DEVICE_MEMORY;
        }
        *out = handle_live(s, HK_SAMPLER);
    }
    return VK_SUCCESS;
}
VKB(vkDestroySampler, void, VkDevice d, VkSampler s, const VkAllocationCallbacks *a) {
    (void)d; (void)a;
    if (handle_claim(s, HK_SAMPLER)) { atomic_fetch_sub(&g_samplers_live, 1); s->s = nil; s->ref = nil; handle_quarantine(s); }   /* r155 (02-1) */
}

// ---------- Descriptor sets ----------
static uint64_t layout_hash(uint64_t h, uint64_t word) {
    // Fold fixed-width fields and finish each word before using the key as a prefix for the next set.
    h ^= word + 0x9e3779b97f4a7c15ull + (h << 6) + (h >> 2);
    return h ? h : 1;   // zero means no layout has been bound
}
static int is_dyn(VkDescriptorType t) { return t == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC || t == VK_DESCRIPTOR_TYPE_STORAGE_BUFFER_DYNAMIC; }
VK(vkCreateDescriptorSetLayout, VkResult, VkDevice d, const VkDescriptorSetLayoutCreateInfo *ci, const VkAllocationCallbacks *a, VkDescriptorSetLayout *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!ci||(((ci->bindingCount)<=4096)&&r132_list_add(&r132_l,(void**)&(ci->pBindings),(size_t)(ci->bindingCount)*sizeof(VkDescriptorSetLayoutBinding),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 for (uint32_t r132_i=0;ci&&ci->pBindings&&r132_i<ci->bindingCount;r132_i++) if (!((ci->pBindings[r132_i].descriptorCount<=(1u<<20))&&r132_list_add(&r132_l,(void**)&(ci->pBindings[r132_i].pImmutableSamplers),(size_t)ci->pBindings[r132_i].descriptorCount*sizeof(VkSampler),0))) /* r134: el parentesis invertido nunca copiaba con count en cota (guest en sitio) y solo copiaba para rechazar fuera de ella; cota del cuerpo (total 1<<20), no 4096 */ return VK_ERROR_INITIALIZATION_FAILED;

    (void)d; (void)a;
    if (!ci || !out) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-7) */
    /* r184 (02-1): bindingCount/pBindings/flags releidos en guarda,
     * RED, ordenacion y bucle principal, como vkCreateBuffer r183. */
    uint32_t ci_nbind = ci->bindingCount; const VkDescriptorSetLayoutBinding *ci_bindings = ci->pBindings;
    VkDescriptorSetLayoutCreateFlags ci_flags = ci->flags;
    if (ci_nbind && !ci_bindings) return VK_ERROR_INITIALIZATION_FAILED;
    if (ci_flags & ~VK_DESCRIPTOR_SET_LAYOUT_CREATE_PUSH_DESCRIPTOR_BIT_KHR) return VK_ERROR_INITIALIZATION_FAILED;   /* r121 (02-10): flags ajenos (variable count...) como normales */
    if (ci_nbind > MAXB) { RED8("descriptor set layout with %u bindings, over %d", ci_nbind, MAXB); return VK_ERROR_OUT_OF_HOST_MEMORY; }
    VkDescriptorSetLayout L = zalloc(sizeof *L); memset(L->idx, -1, sizeof L->idx); L->refs = 1; L->flags = ci_flags;
    const VkDescriptorSetLayoutBinding *src[MAXB], *acc[MAXB];
    for (uint32_t i = 0; i < ci_nbind; i++) {   // sorted by binding number: the order dynamic offsets are consumed in
        uint32_t j = i; src[i] = &ci_bindings[i];
        while (j && src[j - 1]->binding > src[j]->binding) { const VkDescriptorSetLayoutBinding *t = src[j]; src[j] = src[j - 1]; src[j - 1] = t; j--; }
    }
    int nimm = 0;
    for (uint32_t i = 0; i < ci_nbind; i++) {   /* r184 (02-1) */
        const VkDescriptorSetLayoutBinding *b = src[i]; lbind *o = &L->b[L->n];
        uint32_t b_binding = b->binding, b_count = b->descriptorCount;   /* r184 (02-1): campos del binding releidos en cada guarda, RED y relleno */
        VkDescriptorType b_type = b->descriptorType; VkShaderStageFlags b_stages = b->stageFlags;
        const VkSampler *b_imm = b->pImmutableSamplers;
        if (b_binding >= 128) { RED8("binding number %u over 127", b_binding); continue; }
        if (L->idx[b_binding] >= 0) { RED8("duplicate binding %u", b_binding); continue; }
        /* r110 (02-6): count 0 escribia en el binding siguiente via
         * set_elem; tipo fuera de 0..10 no lo sirve nadie. Se saltan
         * como duplicados. */
        if (!b_count || b_type < VK_DESCRIPTOR_TYPE_SAMPLER || b_type > VK_DESCRIPTOR_TYPE_INPUT_ATTACHMENT) { RED8("binding %u count %u type %d not served"   /* r124 (02-2): tipo negativo guardado indexaba used_type/need_type[-1] al asignar/liberar */, b_binding, b_count, b_type); continue; }   /* r184 (02-1) */
        /* r122 (02-7): stageFlags con bits ajenos (ray tracing...)
         * y samplers inmutables en un binding que no es sampler (o
         * nulos en uno que si) se guardaban tal cual. */
        if (b_stages != VK_SHADER_STAGE_ALL &&
            (b_stages & ~(VK_SHADER_STAGE_ALL_GRAPHICS | VK_SHADER_STAGE_COMPUTE_BIT))) {
            RED8("binding %u stageFlags %#x not served", b_binding, b_stages); continue; }   /* r184 (02-1) */
        if (b_imm && b_type != VK_DESCRIPTOR_TYPE_SAMPLER &&
            b_type != VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER) {
            RED8("binding %u immutable samplers on a non-sampler type %d", b_binding, b_type); continue; }   /* r184 (02-1) */
        /* r126 (02-2): la cota del total iba despues de recorrer
         * pImmutableSamplers[descriptorCount]: un count enorme con
         * un array corto leia fuera antes de rechazar (support ya
         * miraba la cota antes, r125 02-1). */
        if (b_count > (1u << 20) - L->total) { RED8("descriptor total over %u", 1u << 20); free(L); return VK_ERROR_OUT_OF_HOST_MEMORY; }   /* total envolvía: zalloc corto y escritura fuera; r184 (02-1) */
        if (b_imm) { int null_imm = 0;
            for (uint32_t j = 0; j < b_count; j++) null_imm |= !handle_kind_is(b_imm[j], HK_SAMPLER);   /* r221 (02-3) */
            if (null_imm) { RED8("binding %u with a null or forged immutable sampler", b_binding); continue; } }   /* r184 (02-1) */
        o->binding = b_binding; o->count = b_count; o->type = b_type; o->stages = b_stages; o->base = L->total; o->dyn = -1;
        if (is_dyn(b_type)) { o->dyn = (int)L->ndyn; L->ndyn += b_count; }
        o->imm = b_imm && (b_type == VK_DESCRIPTOR_TYPE_SAMPLER || b_type == VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER);
        nimm += o->imm;
        acc[L->n] = b;   /* r44: la 2ª pasada debe ver solo aceptados; un duplicado desalineaba k y escribía fuera de imm */
        L->idx[b_binding] = (int8_t)L->n++; L->total += b_count;   /* r184 (02-1) */
    }
    if ((L->flags & VK_DESCRIPTOR_SET_LAYOUT_CREATE_PUSH_DESCRIPTOR_BIT_KHR) && (L->total > MAX_PUSH_DESCRIPTORS || L->ndyn)) {
        free(L); return VK_ERROR_FEATURE_NOT_PRESENT;
    }
    if (nimm) {
        L->imm = (__strong PnVkSamplerMetal **)zalloc(umax(1, L->total) * sizeof *L->imm);
        for (uint32_t k = 0; k < L->n; k++) {
            const VkDescriptorSetLayoutBinding *b = acc[k];
            if (L->b[k].imm) for (uint32_t j = 0; j < b->descriptorCount; j++)
                L->imm[L->b[k].base + j] = b->pImmutableSamplers[j] ? b->pImmutableSamplers[j]->ref : nil;
        }
    }
    L->key = layout_hash(L->flags, L->n);
    for (uint32_t i = 0; i < L->n; i++) {
        const lbind *b = &L->b[i];
        L->key = layout_hash(L->key, b->binding);
        L->key = layout_hash(L->key, b->count);
        L->key = layout_hash(L->key, b->type);
        L->key = layout_hash(L->key, b->stages);
        L->key = layout_hash(L->key, b->imm);
        if (b->imm) for (uint32_t j = 0; j < b->count; j++)
            L->key = layout_hash(L->key, (uintptr_t)(__bridge void *)L->imm[b->base + j]);
    }
    if (L->ndyn > 16) RED8("%u dynamic offsets in one set, over 16", L->ndyn);
    *out = handle_live(L, HK_DSL); return VK_SUCCESS;
}
static void dsl_put(VkDescriptorSetLayout L) {
    if (!L || atomic_fetch_sub(&L->refs, 1) != 1) return;
    if (L->imm) for (uint32_t i = 0; i < L->total; i++) L->imm[i] = nil;
    free(L->imm); handle_quarantine(L);   /* r222 (02-7): tambien al caer la ultima ref interna */
}
VK(vkDestroyDescriptorSetLayout, void, VkDevice d, VkDescriptorSetLayout L, const VkAllocationCallbacks *a) { (void)d; (void)a; if (handle_claim(L, HK_DSL)) dsl_put(L); }   /* r155 (02-4): el segundo destroy robaba la ref de un set vivo */   // sets allocated from it keep it (refs)
VK(vkCreateDescriptorPool, VkResult, VkDevice d, const VkDescriptorPoolCreateInfo *ci, const VkAllocationCallbacks *a, VkDescriptorPool *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!ci||(((ci->poolSizeCount)<=4096)&&r132_list_add(&r132_l,(void**)&(ci->pPoolSizes),(size_t)(ci->poolSizeCount)*sizeof(VkDescriptorPoolSize),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    (void)d; (void)a;
    /* r43: ci se ignoraba: un pool declarado para N sets servía infinitos, cada uno con su array de
     * descriptores (layout total hasta 2^20, desc_t 32 B: 32 MiB por set). Capacidad declarada
     * aplicada como el driver real (OUT_OF_POOL_MEMORY), con clamps muy por encima de lo real;
     * declarar 0 se trata como sin declarar (lenidad previa) pero con el clamp global. */
    if (!ci || !out) return VK_ERROR_INITIALIZATION_FAILED;
    /* r184 (02-2): poolSizeCount/pPoolSizes/flags/maxSets y cada
     * entrada type/count releidos en guarda, validacion y presupuesto;
     * y quedaban guardas muertas (i < 1024 y rango de tipo) tras la
     * validacion que ya las imponia. */
    uint32_t ci_nsize = ci->poolSizeCount; const VkDescriptorPoolSize *ci_sizes = ci->pPoolSizes;
    if ((ci_nsize && !ci_sizes) || ci_nsize > 1024 ||
        (ci->flags & ~VK_DESCRIPTOR_POOL_CREATE_FREE_DESCRIPTOR_SET_BIT)) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-7); r113 (02-1): ci/sizes nulos, tipos/flags no anunciados */
    for (uint32_t i = 0; i < ci_nsize; i++)
        if (ci_sizes[i].type < VK_DESCRIPTOR_TYPE_SAMPLER || ci_sizes[i].type > VK_DESCRIPTOR_TYPE_INPUT_ATTACHMENT) return VK_ERROR_INITIALIZATION_FAILED;   /* r113 (02-1); r124 (02-1): un tipo negativo pasaba la cota superior y budget_type[-1] escribia fuera del array */
    VkDescriptorPool p = zalloc(sizeof *p); p->flags = ci->flags;   /* r122 (02-6) */
    uint32_t ci_max_sets = ci->maxSets; p->max_sets = ci_max_sets ? umin(ci_max_sets, 1u << 20) : 1u << 20;   /* r184 (02-2) */
    uint64_t budget = 0;
    for (uint32_t i = 0; i < ci_nsize; i++) {   /* r184 (02-2): ci_sizes nulo solo con ci_nsize 0, ya rechazado arriba si no */
        VkDescriptorType sz_type = ci_sizes[i].type; uint32_t sz_count = ci_sizes[i].descriptorCount;
        budget += sz_count;
        /* r109 (02-5): presupuesto por tipo, como el driver original; tipo ya validado 0..10 < 16 */
        p->budget_type[sz_type] += sz_count; p->typed = 1;
    }
    p->budget = budget && budget < (16ull << 20) ? budget : 16ull << 20;
    *out = handle_live(p, HK_DPOOL); return VK_SUCCESS;
}
// The sets that exist: a set freed with its pool (reset or destroyed) may still be named to vkFreeDescriptorSets, against the Vulkan rules: Super Mario 3D All-Stars' Super Mario 64 does so
// as it tears down on the way back to the launcher, and freeing the set again read freed memory (a crash in set_free). The console's driver lets it pass, and a free of a set that is gone is ignored here
static pthread_mutex_t g_sets_mu = PTHREAD_MUTEX_INITIALIZER; static CFMutableSetRef g_sets;
static void set_live(VkDescriptorSet s, int on) {
    pthread_mutex_lock(&g_sets_mu);
    if (!g_sets) g_sets = CFSetCreateMutable(NULL, 0, NULL);
    if (on) CFSetAddValue(g_sets, s); else CFSetRemoveValue(g_sets, s);
    pthread_mutex_unlock(&g_sets_mu);
}
static int set_is_live(VkDescriptorSet s) { pthread_mutex_lock(&g_sets_mu); int r = g_sets && CFSetContainsValue(g_sets, s); pthread_mutex_unlock(&g_sets_mu); return r; }
static void set_release_contents(VkDescriptorSet s) {
    VkDescriptorSetLayout L = s->L; desc_t *d = s->d; uint32_t total = L->total;   /* r186 (02-5): s->L->total y s->d por descriptor liberado */
    for (uint32_t k = 0; k < total; k++) d[k] = (desc_t){0};
    dsl_put(L); free(d);
}
static void set_free(VkDescriptorSet s) {
    VkDescriptorPool p = s->pool; set_live(s, 0);
    VkDescriptorSetLayout L = s->L;   /* r170 (02-9): s->L->total/n y s->L->b[i].type/count recalculados por binding al liberar */
    if (p->live_sets) p->live_sets--;
    p->used -= umin64(p->used, L->total);
    if (p->typed) for (uint32_t i = 0; i < L->n; i++) {   /* r109 (02-5) */
        const lbind *b = &L->b[i]; int type = b->type;   /* r170 (02-9) */
        if (type >= 0 && type < 16) p->used_type[type] -= umin64(p->used_type[type], b->count);   /* r124 (02-2) */
    }
    atomic_fetch_sub(&g_desc_sets_live, 1);
    atomic_fetch_sub(&g_desc_live, L->total);   /* r170 (02-9) */
    VkDescriptorSet prev = s->prev, next = s->next;   /* r186 (02-5): s->prev/next releidos al desenlazar */
    if (prev) prev->next = next; else p->sets = next;
    if (next) next->prev = prev;
    set_release_contents(s); handle_quarantine(s);   /* r222 (02-7): set grabado y liberado antes del submit */
}
VK(vkResetDescriptorPool, VkResult, VkDevice d, VkDescriptorPool p, VkDescriptorPoolResetFlags f) { (void)d; if (!handle_kind_is(p, HK_DPOOL) || f) return VK_ERROR_INITIALIZATION_FAILED;   /* r221 (02-3) */   /* r106 (02-7); r122 (02-6): flags reservados se ignoraban */ while (p->sets) set_free(p->sets); return VK_SUCCESS; }
VK(vkDestroyDescriptorPool, void, VkDevice d, VkDescriptorPool p, const VkAllocationCallbacks *a) { (void)d; (void)a; if (handle_claim(p, HK_DPOOL)) { while (p->sets) set_free(p->sets); handle_quarantine(p); } }   /* r155 (02-3); r221 (02-3): el reset interno no pasa por la entrada que valida el pool ya reclamado */
VK(vkAllocateDescriptorSets, VkResult, VkDevice d, const VkDescriptorSetAllocateInfo *ai, VkDescriptorSet *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ai); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ai, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ai = (__typeof__(ai))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(ai?r132_bytes(ai->descriptorSetCount,sizeof *out,1<<20):0); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ai||(r132_list_add_chain(&r132_l,(void**)&(ai->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!ai||(((ai->descriptorSetCount)<=1048576)&&r132_list_add(&r132_l,(void**)&(ai->pSetLayouts),(size_t)(ai->descriptorSetCount)*sizeof(VkDescriptorSetLayout),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    (void)d;
    if (!ai || !out) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-7) */
    /* r42: descriptorSetCount guest dimensionaba allocs host y escribía out[] sin cota (zalloc muere/jetsam) */
    uint32_t nsets = ai->descriptorSetCount; const VkDescriptorSetLayout *layouts = ai->pSetLayouts;   /* r172 (02-8): descriptorSetCount/pSetLayouts releidos en cada bucle y cota */
    if (!nsets || nsets > 65536 || !layouts || !handle_kind_is(ai->descriptorPool, HK_DPOOL))   /* r221 (02-3) */ { RED8("allocate %u descriptor sets", nsets); return VK_ERROR_OUT_OF_HOST_MEMORY; }   /* r113 (02-2): count 0 daba SUCCESS */
    for (uint32_t i = 0; i < nsets; i++)
        if (!handle_kind_is(layouts[i], HK_DSL) || (layouts[i]->flags & VK_DESCRIPTOR_SET_LAYOUT_CREATE_PUSH_DESCRIPTOR_BIT_KHR)) return VK_ERROR_OUT_OF_HOST_MEMORY;   /* r113 (02-2): un layout push no se asigna de un pool */
    if (nsets) {
        VkDescriptorPool p = ai->descriptorPool;
        uint64_t need = 0;
        for (uint32_t i = 0; i < nsets; i++) need += layouts[i]->total;
        if (nsets > p->max_sets - umin(p->live_sets, p->max_sets) || need > p->budget - umin64(p->used, p->budget)) {
            RED1("vkAllocateDescriptorSets past the pool capacity (%u sets, %llu descriptors)", p->max_sets, (unsigned long long)p->budget);
            return VK_ERROR_OUT_OF_POOL_MEMORY;
        }
        if (p->typed) {   /* r109 (02-5): por tipo, no solo por total */
            uint64_t need_type[16] = {0};
            for (uint32_t i = 0; i < nsets; i++) { VkDescriptorSetLayout li = layouts[i];   /* r172 (02-8): pSetLayouts[i] y b[j] recalculados por binding */
                for (uint32_t j = 0; j < li->n; j++) { int bt = li->b[j].type;
                    if (bt >= 0 && bt < 16) need_type[bt] += li->b[j].count; } }
            for (int t = 0; t < 16; t++)
                if (need_type[t] > p->budget_type[t] - umin64(p->used_type[t], p->budget_type[t])) {
                    RED1("vkAllocateDescriptorSets past the pool capacity for descriptor type %d", t);
                    return VK_ERROR_OUT_OF_POOL_MEMORY;
                }
            for (int t = 0; t < 16; t++) p->used_type[t] += need_type[t];
        }
        int claimed_sets = vk_claim_n(&g_desc_sets_live, 1ull << 18, nsets);
        if (!claimed_sets || !vk_claim_n(&g_desc_live, 8ull << 20, need)) {
            if (claimed_sets) atomic_fetch_sub(&g_desc_sets_live, nsets);
            /* r109 (02-5): deshacer el uso por tipo si el global rechaza */
            if (p->typed) for (uint32_t i = 0; i < nsets; i++) { VkDescriptorSetLayout li = layouts[i];   /* r172 (02-8) */
                for (uint32_t j = 0; j < li->n; j++) { int bt = li->b[j].type;
                    if (bt >= 0 && bt < 16)
                        p->used_type[bt] -= umin64(p->used_type[bt], li->b[j].count); } }
            RED1("vkAllocateDescriptorSets past the global descriptor cap");
            return VK_ERROR_OUT_OF_POOL_MEMORY;
        }
        p->live_sets += nsets;   /* r172 (02-8) */
        p->used += need;
    }
    for (uint32_t i = 0; i < nsets; i++) {
        VkDescriptorSetLayout L = layouts[i];   /* r172 (02-8) */
        VkDescriptorSet s = zalloc(sizeof *s); s->d = zalloc(umax(1, L->total) * sizeof(desc_t));
        atomic_fetch_add(&L->refs, 1); s->L = L; s->pool = ai->descriptorPool; s->next = s->pool->sets; if (s->next) s->next->prev = s; s->pool->sets = s; set_live(s, 1); s->gen = ++g_set_gen;
        if (L->imm) for (uint32_t k = 0; k < L->total; k++) s->d[k].smp = L->imm[k];
        out[i] = s;
    }
    return VK_SUCCESS;
}
VK(vkFreeDescriptorSets, VkResult, VkDevice d, VkDescriptorPool p, uint32_t n, const VkDescriptorSet *s) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *s,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, s, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 s = (__typeof__(s))r132_s0.host;

    (void)d; if (!n || (n && !s)) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-7); r199 (02-7): conteo 0 */
    if (n > (1u << 20)) { RED1("vkFreeDescriptorSets with %u sets", n); n = 1u << 20; }  /* r42 */
    /* r122 (02-6): el pool se ignoraba: liberar por otro pool, o de
     * un pool sin FREE_DESCRIPTOR_SET, liberaba igual en silencio.
     * Un set ya ido se sigue ignorando (teardown de SM64, arriba). */
    VkResult r = VK_SUCCESS;
    for (uint32_t i = 0; i < n; i++) if (s[i] && set_is_live(s[i])) {
        if (!handle_kind_is(p, HK_DPOOL) || s[i]->pool != p || !(p->flags & VK_DESCRIPTOR_POOL_CREATE_FREE_DESCRIPTOR_SET_BIT))   /* r221 (02-3) */ {
            RED1("vkFreeDescriptorSets of a set from another pool, or a pool without FREE_DESCRIPTOR_SET");
            r = VK_ERROR_INITIALIZATION_FAILED; continue;
        }
        set_free(s[i]);
    }
    return r;
}
// Element `elem` of `binding`; an index past the binding's count continues into the next bindings (Vulkan's consecutive-binding updates)
static desc_t *set_elem(VkDescriptorSet s, uint32_t binding, uint32_t elem, const lbind **lb) {
    const VkDescriptorSetLayout L = s->L; int i = binding < 128 ? L->idx[binding] : -1;
    if (i < 0) { RED1("write descriptor: binding %u not in the layout", binding); return NULL; }
    while (elem >= L->b[i].count) { elem -= L->b[i].count; if (++i >= (int)L->n) { RED1("write descriptor past the end of the layout (binding %u)", binding); return NULL; } }
    *lb = &L->b[i]; return &s->d[L->b[i].base + elem];
}
/* r190 (02-8): set_elem recorria los bindings desde el
 * principio por descriptor: una actualizacion de array que
 * cruza bindings era cuadratica (conteo x bindings, hasta
 * 4096 x 64 por escritura y 65536 escrituras). Cursor: el
 * siguiente descriptor es el siguiente hueco salvo al cruzar
 * de binding, donde set_elem decide como antes. */
typedef struct { desc_t *e; const lbind *lb; } desc_cursor;
static desc_t *desc_next(VkDescriptorSet s, uint32_t binding, uint32_t elem, const lbind **lb, desc_cursor *cur) {
    if (cur->e && cur->lb && (uint32_t)(cur->e - s->d) + 1 < cur->lb->base + cur->lb->count) {
        cur->e++; *lb = cur->lb; return cur->e;
    }
    desc_t *e = set_elem(s, binding, elem, lb);
    cur->e = e; cur->lb = e ? *lb : NULL;
    return e;
}
static void desc_write(desc_t *e, const lbind *lb, VkDescriptorType t, const VkDescriptorImageInfo *ii, const VkDescriptorBufferInfo *bi, const VkBufferView *bv, uint32_t i) {
    if ((t == VK_DESCRIPTOR_TYPE_SAMPLER || t == VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER || t == VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE ||
         t == VK_DESCRIPTOR_TYPE_STORAGE_IMAGE || t == VK_DESCRIPTOR_TYPE_INPUT_ATTACHMENT) && !ii) return;   /* r47: arrays guest nulos */
    if ((t == VK_DESCRIPTOR_TYPE_UNIFORM_TEXEL_BUFFER || t == VK_DESCRIPTOR_TYPE_STORAGE_TEXEL_BUFFER) && !bv) return;
    if ((t == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER || t == VK_DESCRIPTOR_TYPE_STORAGE_BUFFER ||
         t == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC || t == VK_DESCRIPTOR_TYPE_STORAGE_BUFFER_DYNAMIC) && !bi) return;
    switch (t) {
        case VK_DESCRIPTOR_TYPE_SAMPLER: { VkSampler smp = ii[i].sampler; if (!lb->imm) e->smp = handle_kind_is(smp, HK_SAMPLER) ? smp->ref : nil   /* r221 (02-4) */; break; }   /* r171 (02-7): ii[i].sampler/imageView leidos en la condicion y al usar */
        case VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER: { VkImageView iv = ii[i].imageView; e->tex = handle_kind_is(iv, HK_IMAGEVIEW) ? iv->tex : nil   /* r221 (02-4) */; if (!lb->imm) { VkSampler smp = ii[i].sampler; e->smp = handle_kind_is(smp, HK_SAMPLER) ? smp->ref : nil   /* r221 (02-4) */; } break; }   /* r171 (02-7) */
        case VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE: case VK_DESCRIPTOR_TYPE_STORAGE_IMAGE: case VK_DESCRIPTOR_TYPE_INPUT_ATTACHMENT: { VkImageView iv = ii[i].imageView; e->tex = handle_kind_is(iv, HK_IMAGEVIEW) ? iv->tex : nil   /* r221 (02-4) */; break; }   /* r171 (02-7) */
        case VK_DESCRIPTOR_TYPE_UNIFORM_TEXEL_BUFFER: case VK_DESCRIPTOR_TYPE_STORAGE_TEXEL_BUFFER: e->tex = handle_kind_is(bv[i], HK_BUFFERVIEW) ? bview_tex(bv[i]) : nil   /* r221 (02-4) */; break;
        case VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER: case VK_DESCRIPTOR_TYPE_STORAGE_BUFFER: case VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC: case VK_DESCRIPTOR_TYPE_STORAGE_BUFFER_DYNAMIC: {
            VkBuffer b = bi[i].buffer;
            /* r46: offset guardado en el descriptor sin validar: llegaba
             * a setBuffer/argument encoder tal cual (excepción Metal).
             * Fuera del buffer/memoria, descriptor vacío como el no
             * escrito (bind_res ya lo nombra y lo salta). */
            /* r111 (02-8): range se ignoraba: 0 o pasado del buffer
             * dejaba el descriptor apuntando a toda la asignacion. */
            uint64_t boff = bi[i].offset, brange = bi[i].range;   /* r171 (02-7): bi[i].offset/range releidos en cada cota y al fijar off */
            int ok = handle_kind_is(b, HK_BUFFER) && b->mem && handle_kind_is(b->mem, HK_MEMORY) && boff < b->size   /* r221 (02-4) */ && b->off < b->mem->size && boff < b->mem->size - b->off &&   /* r171 (02-7) */
                     brange && (brange == VK_WHOLE_SIZE || brange <= b->size - boff);   /* r171 (02-7) */
            e->buf = ok ? mem_buf(b->mem) : nil; e->off = ok ? b->off + boff : 0; break;   /* r171 (02-7) */   // bound before the descriptor is written
        }
        default: RED1("descriptor type %d not implemented", t); break;
    }
}
// A copy takes the source descriptor whole, but a destination binding with immutable samplers keeps its own sampler, as a write does: Vulkan's updates (copies too)
// change only the image of a combined image sampler there, and a sampler-only copy into one is not allowed. A source's immutable sampler is part of what it copies
static void desc_copy(desc_t *e, const lbind *lb, const desc_t *s) {
    PnVkSamplerMetal *keep = e->smp;
    *e = *s;
    if (lb->imm) e->smp = keep;
}
static void write_descriptors(VkDescriptorSet s, const VkWriteDescriptorSet *w) {
    /* r111 (02-7): un set ya liberado (el registro de vivos existe
     * desde el teardown de SM64) se desreferenciaba aqui: UAF. Los
     * push snapshots se registran como vivos al crearlos. */
    if (!s || !set_is_live(s)) { RED1("descriptor write with no live destination set"); return; }
    /* r184 (02-3): campos de w y s->L releidos por descriptor escrito */
    VkDescriptorSetLayout w_layout = s->L;
    uint32_t w_count = w->descriptorCount, w_elem = w->dstArrayElement, w_binding = w->dstBinding;
    VkDescriptorType w_type = w->descriptorType;
    uint32_t lim = w_count < w_layout->total + 1 ? w_count : w_layout->total + 1;   /* dstArrayElement+j envolvía tras 2^32 vueltas */
    desc_cursor cur = {0};   /* r190 (02-8) */
    for (uint32_t j = 0; j < lim; j++) {
        /* r102: dstArrayElement cerca de 2^32 envolvía con j y escribía
         * el descriptor 0 en silencio; fuera de rango, parar como set_elem. */
        if (j > UINT32_MAX - w_elem) { RED1("write descriptor: dstArrayElement %u + %u wraps", w_elem, j); break; }
        const lbind *lb; desc_t *e = desc_next(s, w_binding, w_elem + j, &lb, &cur); if (!e) break;   /* r190 (02-8) */
        /* r121 (02-9): tipo de escritura distinto del binding
         * rellenaba el campo equivocado del descriptor. */
        if (lb->type != w_type) { RED1("write descriptor: type %d into a binding of type %d", w_type, lb->type); break; }
        if (lb->imm) e->smp = w_layout->imm[e - s->d];
        desc_write(e, lb, w_type, w->pImageInfo, w->pBufferInfo, w->pTexelBufferView, j);
    }
}
VK(vkUpdateDescriptorSets, void, VkDevice d, uint32_t nw, const VkWriteDescriptorSet *w, uint32_t nc, const VkCopyDescriptorSet *c) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(nw,sizeof *w,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, w, (size_t)r132_n0)) return; }
 w = (__typeof__(w))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(r132_bytes(nc,sizeof *c,1<<20)); if (r132_n1 < 0 || !r132_snap_in(&r132_s1, c, (size_t)r132_n1)) return; }
 c = (__typeof__(c))r132_s1.host;
 for (uint32_t r132_i=0;w&&r132_i<nw;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(w[r132_i].pNext),0)) return;
 for (uint32_t r132_i=0;c&&r132_i<nc;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(c[r132_i].pNext),0)) return;
 for (uint32_t r132_i=0;w&&r132_i<nw;r132_i++) { VkWriteDescriptorSet *r132_w=&w[r132_i]; if (!((r132_w->descriptorCount<=4096)&&r132_list_add(&r132_l,(void**)&(r132_w->pImageInfo),(size_t)r132_w->descriptorCount*sizeof(VkDescriptorImageInfo),0)&&(r132_w->descriptorCount<=4096)&&r132_list_add(&r132_l,(void**)&(r132_w->pBufferInfo),(size_t)r132_w->descriptorCount*sizeof(VkDescriptorBufferInfo),0)&&(r132_w->descriptorCount<=4096)&&r132_list_add(&r132_l,(void**)&(r132_w->pTexelBufferView),(size_t)r132_w->descriptorCount*sizeof(VkBufferView),0))) return; }

    (void)d;
    if ((!nw && !nc) || (nw && !w) || (nc && !c)) { RED1("vkUpdateDescriptorSets with no writes or copies"); return; }   /* r105 (02-4); r199 (02-7) */
    if (nw > 65536 || nc > 65536) { RED1("vkUpdateDescriptorSets with %u writes, %u copies", nw, nc); nw = umin(nw, 65536); nc = umin(nc, 65536); }  /* r42 */
    for (uint32_t i = 0; i < nw; i++) write_descriptors(w[i].dstSet, &w[i]);
    for (uint32_t i = 0; i < nc; i++) {
        /* r184 (02-4): campos de c[i] releidos por descriptor copiado */
        VkDescriptorSet c_src = c[i].srcSet, c_dst = c[i].dstSet;
        if (!c_src || !set_is_live(c_src) || !c_dst || !set_is_live(c_dst)) { RED1("descriptor copy with no live source or destination set"); continue; }   /* r47; r111 (02-7) */
        uint32_t c_count = c[i].descriptorCount, c_selem = c[i].srcArrayElement, c_delem = c[i].dstArrayElement;
        uint32_t c_sbind = c[i].srcBinding, c_dbind = c[i].dstBinding, c_total = c_dst->L->total;
        desc_cursor cur_s = {0}, cur_t = {0};   /* r190 (02-8): idem en la copia */
        /* r263 (03-1): copia dentro del mismo set con rangos solapados
         * y destino desplazado hacia adelante: el bucle directo leia
         * descriptores ya sobrescritos y embarraba el primero sobre
         * todos. Foto cruda del array fuente (memcpy sin retener: se
         * libera sin tocar los __strong duplicados) y a leer de ella;
         * sin memoria se salta la copia antes que embarrarla. */
        desc_t *snap = NULL;
        if (c_src == c_dst && c_count && c_total) {
            snap = malloc((size_t)c_total * sizeof *snap);
            if (!snap) { RED1("descriptor copy within one set: no memory for the source snapshot"); continue; }
            memcpy(snap, c_src->d, (size_t)c_total * sizeof *snap);
        }
        for (uint32_t j = 0; j < c_count && j <= c_total; j++) {
            /* r102: src/dstArrayElement cerca de 2^32 envolvían con j y
             * copiaban desde/hacia el descriptor 0 en silencio. */
            if (j > UINT32_MAX - c_selem || j > UINT32_MAX - c_delem) { RED1("copy descriptor: array element + %u wraps", j); break; }
            const lbind *la, *lb; desc_t *s = desc_next(c_src, c_sbind, c_selem + j, &la, &cur_s), *t = desc_next(c_dst, c_dbind, c_delem + j, &lb, &cur_t);   /* r190 (02-8) */
            if (snap && s) s = snap + (s - c_src->d);   /* r263 (03-1) */
            /* r126 (02-3): pasado el fin del layout set_elem da NULL
             * y el bucle seguia llamandolo hasta agotar el total del
             * destino: la escritura y el template ya paraban, la
             * copia no. */
            if (!s || !t) break;
            if (la->type != lb->type) { RED1("copy descriptor: type %d into a binding of type %d", la->type, lb->type); break; }   /* r121 (02-9) */
            desc_copy(t, lb, s);
        }
        free(snap);   /* r263 (03-1): foto cruda, sin liberar los __strong duplicados */
    }
    for (uint32_t i = 0; i < nw; i++) { VkDescriptorSet dst = w[i].dstSet; if (dst && set_is_live(dst)) dst->gen = ++g_set_gen; }   /* r111 (02-7); r184 (02-4): dstSet releido tres veces por escritura/copia */
    for (uint32_t i = 0; i < nc; i++) { VkDescriptorSet dst = c[i].dstSet; if (dst && set_is_live(dst)) dst->gen = ++g_set_gen; }
}
VK(vkCreateDescriptorUpdateTemplate, VkResult, VkDevice d, const VkDescriptorUpdateTemplateCreateInfo *ci, const VkAllocationCallbacks *a, VkDescriptorUpdateTemplate *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!ci||(((ci->descriptorUpdateEntryCount)<=4096)&&r132_list_add(&r132_l,(void**)&(ci->pDescriptorUpdateEntries),(size_t)(ci->descriptorUpdateEntryCount)*sizeof(VkDescriptorUpdateTemplateEntry),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    (void)d; (void)a;
    /* r104 (02-8): ci/out/entries nulos. */
    if (!ci || !out) return VK_ERROR_INITIALIZATION_FAILED;
    /* r184 (02-5): campos de ci releidos en guardas, validacion y relleno */
    uint32_t ci_nentry = ci->descriptorUpdateEntryCount;
    const VkDescriptorUpdateTemplateEntry *ci_entries = ci->pDescriptorUpdateEntries;
    VkDescriptorUpdateTemplateType ci_ttype = ci->templateType;
    if ((ci_nentry && !ci_entries)) return VK_ERROR_INITIALIZATION_FAILED;
    if (ci_nentry > 4096) return VK_ERROR_OUT_OF_HOST_MEMORY;   /* zalloc enorme/die */
    /* r113 (02-6): tipo/bindpoint/layout y entradas invalidas se guardaban tal cual. */
    /* r124 (02-7): tipo/bindpoint negativos pasaban la cota superior
     * y el template se guardaba como si fuera el otro tipo. */
    if (ci_ttype < VK_DESCRIPTOR_UPDATE_TEMPLATE_TYPE_DESCRIPTOR_SET ||
        ci_ttype > VK_DESCRIPTOR_UPDATE_TEMPLATE_TYPE_PUSH_DESCRIPTORS_KHR ||
        (ci_ttype == VK_DESCRIPTOR_UPDATE_TEMPLATE_TYPE_DESCRIPTOR_SET && !handle_kind_is(ci->descriptorSetLayout, HK_DSL)) ||   /* r221 (02-3) */
        (ci_ttype == VK_DESCRIPTOR_UPDATE_TEMPLATE_TYPE_PUSH_DESCRIPTORS_KHR &&
         (!handle_kind_is(ci->pipelineLayout, HK_PIPELAYOUT) || ci->pipelineBindPoint < VK_PIPELINE_BIND_POINT_GRAPHICS ||
          ci->pipelineBindPoint > VK_PIPELINE_BIND_POINT_COMPUTE || ci->set >= ci->pipelineLayout->nset)))
        return VK_ERROR_INITIALIZATION_FAILED;   /* r184 (02-5) */
    for (uint32_t i = 0; i < ci_nentry; i++)
        if (!ci_entries[i].descriptorCount ||
            ci_entries[i].descriptorType < VK_DESCRIPTOR_TYPE_SAMPLER ||
            ci_entries[i].descriptorType > VK_DESCRIPTOR_TYPE_INPUT_ATTACHMENT)   /* r124 (02-7) */
            return VK_ERROR_INITIALIZATION_FAILED;
    VkDescriptorUpdateTemplate t = zalloc(sizeof *t + ci_nentry * sizeof(VkDescriptorUpdateTemplateEntry));
    t->n = ci_nentry;   /* r184 (02-5) */
    /* r122 (02-5): el layout del template no se guardaba: usarlo con
     * otro set/layout escribia por binding sin casar con el creado. */
    t->type = ci_ttype; t->dsl = handle_kind_is(ci->descriptorSetLayout, HK_DSL) ? ci->descriptorSetLayout : NULL;   /* r184 (02-5); r221 (02-3): el layout que no toca a este tipo no se guarda artesanal */
    t->pl = handle_kind_is(ci->pipelineLayout, HK_PIPELAYOUT) ? ci->pipelineLayout : NULL; t->set = ci->set;
    /* r223: el template desreferencia dsl/pl al usarse (t->dsl->key,
     * t->pl->set[t->set]->key): sin ref, destruir el layout antes
     * dejaba el template apuntando a memoria en cuarentena/liberada
     * (sospecha anterior, sin recountar). Retener como sets/pipelines. */
    if (t->dsl) atomic_fetch_add(&t->dsl->refs, 1);
    if (t->pl) atomic_fetch_add(&t->pl->refs, 1);
    if (ci_ttype == VK_DESCRIPTOR_UPDATE_TEMPLATE_TYPE_PUSH_DESCRIPTORS_KHR) t->bp = ci->pipelineBindPoint;
    if (t->n) memcpy(t->e, ci_entries, t->n * sizeof *t->e);   /* r109 (02-6): memcpy(NULL,0) es UB; r184 (02-5) */
    *out = handle_live(t, HK_DTEMPLATE); return VK_SUCCESS;
}
static void pl_put(VkPipelineLayout l);   /* r223: definido con vkDestroyPipelineLayout */
VK(vkDestroyDescriptorUpdateTemplate, void, VkDevice d, VkDescriptorUpdateTemplate t, const VkAllocationCallbacks *a) { (void)d; (void)a; if (handle_claim(t, HK_DTEMPLATE)) { dsl_put(t->dsl); pl_put(t->pl); handle_quarantine(t); } }   /* r155 (02-4); r223: soltar las refs del template */
static void write_template(VkDescriptorSet s, VkDescriptorUpdateTemplate t, const void *data) {
    if (!s || !s->L || !t || !data) { RED1("descriptor template update with no set, template or data"); return; }   /* r47 */
    /* r132: data guest copiado acotado segun las entradas del template
     * host (misma cota 16 MiB del bucle); ilegible = no se escribe. */
    uint64_t extent = 0;
    for (uint32_t i = 0; i < t->n; i++) {
        const VkDescriptorUpdateTemplateEntry *en = &t->e[i];
        uint32_t cnt = en->descriptorCount;
        if (cnt > s->L->total + 1) cnt = s->L->total + 1;
        uint64_t ultimo = cnt ? (uint64_t)en->offset + (uint64_t)(cnt - 1) * en->stride : en->offset;
        if (en->offset > (16u << 20) || en->stride > (1u << 20) || ultimo + 32 > (16u << 20)) continue;
        if (ultimo + 32 > extent) extent = ultimo + 32;
    }
    r132_snap_t r132_data __attribute__((cleanup(r132_snap_done))) = {0};
    if (!r132_snap_in(&r132_data, data, (size_t)extent)) { RED1("descriptor template data unreadable"); return; }
    data = r132_data.host;
    for (uint32_t i = 0; i < t->n; i++) {
        const VkDescriptorUpdateTemplateEntry *en = &t->e[i];
        /* r47: offset/stride guest sin cota: stride ~2^32 con count>=2 leía
         * el segundo descriptor a 4 GiB del data guest. Sin dataSize en la
         * API, cota muy por encima de lo real (entradas <=4096, infos <=32 B). */
        /* r103 (02-3): acotar también el producto offset+(count-1)*stride. */
        uint32_t cnt = en->descriptorCount;
        if (cnt > s->L->total + 1) cnt = s->L->total + 1;
        uint64_t ultimo = cnt ? (uint64_t)en->offset + (uint64_t)(cnt - 1) * en->stride : en->offset;
        if (en->offset > (16u << 20) || en->stride > (1u << 20) || ultimo + 32 > (16u << 20))   /* r104 (02-3): +struct info completa */ { RED1("descriptor template entry offset %u stride %u count %u out of range", en->offset, en->stride, en->descriptorCount); continue; }
        desc_cursor cur = {0};   /* r190 (02-8): idem en el template */
        for (uint32_t j = 0; j < en->descriptorCount && j <= s->L->total; j++) {
            /* r102: dstArrayElement cerca de 2^32 envolvía con j y
             * escribía el descriptor 0 en silencio. */
            if (j > UINT32_MAX - en->dstArrayElement) { RED1("descriptor template: dstArrayElement %u + %u wraps", en->dstArrayElement, j); break; }
            const uint8_t *p = (const uint8_t *)data + en->offset + (size_t)j * en->stride;
            const lbind *lb; desc_t *e = desc_next(s, en->dstBinding, en->dstArrayElement + j, &lb, &cur); if (!e) break;   /* r190 (02-8) */
            if (lb->type != en->descriptorType) { RED1("descriptor template: type %d into a binding of type %d", en->descriptorType, lb->type); break; }   /* r121 (02-9) */
            if (lb->imm) e->smp = s->L->imm[e - s->d];
            desc_write(e, lb, en->descriptorType, (const VkDescriptorImageInfo *)p, (const VkDescriptorBufferInfo *)p, (const VkBufferView *)p, 0);
        }
    }
}
VK(vkUpdateDescriptorSetWithTemplate, void, VkDevice d, VkDescriptorSet s, VkDescriptorUpdateTemplate t, const void *data) {
    (void)d;
    if (!s || !set_is_live(s)) { RED1("descriptor template update with no live set"); return; }   /* r111 (02-7) */
    if (!handle_kind_is(t, HK_DTEMPLATE) || t->type != VK_DESCRIPTOR_UPDATE_TEMPLATE_TYPE_DESCRIPTOR_SET || !t->dsl || t->dsl->key != s->L->key)   /* r221 (02-3) */ {   /* r122 (02-5): layout identico, no mismo handle */
        RED1("descriptor template update with a template of another layout"); return; }
    write_template(s, t, data); s->gen = ++g_set_gen;   /* r47 */
}
VK(vkCreatePipelineLayout, VkResult, VkDevice d, const VkPipelineLayoutCreateInfo *ci, const VkAllocationCallbacks *a, VkPipelineLayout *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!ci||(((ci->setLayoutCount)<=64)&&r132_list_add(&r132_l,(void**)&(ci->pSetLayouts),(size_t)(ci->setLayoutCount)*sizeof(VkDescriptorSetLayout),0)&&((ci->pushConstantRangeCount)<=64)&&r132_list_add(&r132_l,(void**)&(ci->pPushConstantRanges),(size_t)(ci->pushConstantRangeCount)*sizeof(VkPushConstantRange),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    (void)d; (void)a;
    /* r105 (02-5): ci/out y arrays nulos con count>0. */
    if (!ci || !out) return VK_ERROR_INITIALIZATION_FAILED;
    uint32_t nset = ci->setLayoutCount, npc = ci->pushConstantRangeCount;   /* r172 (02-9): setLayoutCount/pushConstantRangeCount releidos en cada cota y bucle */
    if (ci->flags || (nset && !ci->pSetLayouts) ||   /* r121 (02-10) */
        (npc && !ci->pPushConstantRanges)) return VK_ERROR_INITIALIZATION_FAILED;
    /* r111 (02-9): mas de 8 sets (maxBoundDescriptorSets) se
     * truncaban en silencio y un push range desalineado, vacio o
     * pasado de 256 se recortaba; el guest creia tener otro layout. */
    if (nset > 8 || npc > 64) {
        RED8("pipeline layout with %u sets, %u push ranges", nset, npc);
        return VK_ERROR_OUT_OF_HOST_MEMORY;
    }
    const VkDescriptorSetLayout *set_layouts = ci->pSetLayouts; const VkPushConstantRange *pc_ranges = ci->pPushConstantRanges;   /* r186 (02-6): ci->pSetLayouts/pPushConstantRanges y r->stageFlags/offset/size releidos en cotas, copias y hash */
    for (uint32_t i = 0; i < nset; i++) if (!handle_kind_is(set_layouts[i], HK_DSL)) return VK_ERROR_INITIALIZATION_FAILED;   /* r221 (02-3) */   /* r113 (02-7): set nulo en el layout */
    for (uint32_t i = 0; i < npc; i++) {
        const VkPushConstantRange *r = &pc_ranges[i];
        uint32_t stage_flags = r->stageFlags, r_off = r->offset, r_size = r->size;   /* r186 (02-6) */
        if (!stage_flags || (stage_flags != VK_SHADER_STAGE_ALL && (stage_flags & ~(VK_SHADER_STAGE_ALL_GRAPHICS | VK_SHADER_STAGE_COMPUTE_BIT))) ||
            !r_size || r_off % 4 || r_size % 4 || r_off > 256 || r_size > 256 - r_off) {   /* r113 (02-7): stageFlags 0/ajenos */
            RED8("push constant range offset %u size %u not served", r_off, r_size);
            return VK_ERROR_OUT_OF_HOST_MEMORY;
        }
    }
    VkPipelineLayout l = zalloc(sizeof *l); l->refs = 1;   /* r223 */
    l->npc = npc;   /* r121 (02-5) */
    if (npc) memcpy(l->pc, pc_ranges, npc * sizeof *l->pc);
    l->nset = nset; if (nset) memcpy(l->set, set_layouts, nset * sizeof *l->set);   /* r109 (02-6) */
    uint64_t ranges = 0;
    for (uint32_t i = 0; i < npc && i < 64; i++) {
        const VkPushConstantRange *r = &pc_ranges[i];
        uint32_t r_off = r->offset, r_size = r->size;   /* r186 (02-6) */
        l->pc_size = umax(l->pc_size, (r_off > 256 || r_size > 256) ? 256 : r_off + r_size);   /* offset+size envolvía en 32 bits */
        ranges ^= layout_hash(layout_hash(r->stageFlags, r_off), r_size);
    }
    uint64_t key = layout_hash(layout_hash(ci->flags, npc), ranges);   /* r172 (02-9) */
    for (uint32_t i = 0; i < l->nset; i++) {
        VkDescriptorSetLayout set = l->set[i];
        if (set) atomic_fetch_add(&set->refs, 1);
        l->compat[i] = key = layout_hash(key, set ? set->key : 0);
    }
    if (l->pc_size > 256) { RED8("push constant range %u bytes, over 256", l->pc_size); l->pc_size = 256; }
    *out = handle_live(l, HK_PIPELAYOUT); return VK_SUCCESS;
}
static void pl_put(VkPipelineLayout l) {   /* r223: la ultima ref (handle o template) lo libera */
    if (!l || atomic_fetch_sub(&l->refs, 1) != 1) return;
    for (uint32_t i = 0; i < l->nset; i++) dsl_put(l->set[i]);
    handle_quarantine(l);
}
VK(vkDestroyPipelineLayout, void, VkDevice d, VkPipelineLayout l, const VkAllocationCallbacks *a) {
    (void)d; (void)a;
    if (handle_claim(l, HK_PIPELAYOUT)) pl_put(l);   /* r155 (02-4); r223 */
}

// ---------- Render passes, framebuffers ----------
VK(vkCreateRenderPass, VkResult, VkDevice d, const VkRenderPassCreateInfo *ci, const VkAllocationCallbacks *a, VkRenderPass *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!ci||(((ci->attachmentCount)<=64)&&r132_list_add(&r132_l,(void**)&(ci->pAttachments),(size_t)(ci->attachmentCount)*sizeof(VkAttachmentDescription),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!ci||(((ci->subpassCount)<=64)&&r132_list_add(&r132_l,(void**)&(ci->pSubpasses),(size_t)(ci->subpassCount)*sizeof(VkSubpassDescription),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!ci||(((ci->dependencyCount)<=4096)&&r132_list_add(&r132_l,(void**)&(ci->pDependencies),(size_t)(ci->dependencyCount)*sizeof(VkSubpassDependency),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 for (uint32_t r132_i=0;ci&&ci->pSubpasses&&r132_i<ci->subpassCount;r132_i++) { VkSubpassDescription *r132_sp=&ci->pSubpasses[r132_i]; if (!((r132_sp->inputAttachmentCount<=64)&&r132_list_add(&r132_l,(void**)&(r132_sp->pInputAttachments),(size_t)r132_sp->inputAttachmentCount*sizeof(VkAttachmentReference),0)&&(r132_sp->colorAttachmentCount<=64)&&r132_list_add(&r132_l,(void**)&(r132_sp->pColorAttachments),(size_t)r132_sp->colorAttachmentCount*sizeof(VkAttachmentReference),0)&&(r132_sp->colorAttachmentCount<=64)&&r132_list_add(&r132_l,(void**)&(r132_sp->pResolveAttachments),(size_t)r132_sp->colorAttachmentCount*sizeof(VkAttachmentReference),0)&&r132_list_add(&r132_l,(void**)&(r132_sp->pDepthStencilAttachment),sizeof(VkAttachmentReference),0)&&(r132_sp->preserveAttachmentCount<=64)&&r132_list_add(&r132_l,(void**)&(r132_sp->pPreserveAttachments),(size_t)r132_sp->preserveAttachmentCount*sizeof(uint32_t),0))) return VK_ERROR_INITIALIZATION_FAILED; }

    (void)d; (void)a;
    uint32_t ci_natt = ci ? ci->attachmentCount : 0, ci_nsub = ci ? ci->subpassCount : 0;   /* r188 (02-10): attachment/subpassCount y pSubpasses[0] releidos en guardas, RED, bucles y alta */
    const VkSubpassDescription *sp0 = ci && ci->pSubpasses ? &ci->pSubpasses[0] : NULL;   /* r188 (02-10) */
    if (!ci || !out || ci->flags || (ci_natt && !ci->pAttachments) || !sp0) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-8); r121 (02-10) */
    if (ci_natt > 16 || !ci_nsub) { RED8("render pass: %u attachments, %u subpasses", ci_natt, ci_nsub); return VK_ERROR_OUT_OF_HOST_MEMORY; }
    if (ci_nsub > 1) RED1("render pass has %u subpasses: only the first is used", ci_nsub);
    /* r112 (02-5): mas de 8 colores (maxColorAttachments) se truncaban
     * a 8, y samples/load/store fuera de rango se guardaban tal cual. */
    uint32_t sp_ncol = sp0->colorAttachmentCount;   /* r188 (02-10) */
    if (sp0->pipelineBindPoint != VK_PIPELINE_BIND_POINT_GRAPHICS ||
        sp_ncol > 8) {
        RED8("render pass bind point %d with %u color attachments not served",
            sp0->pipelineBindPoint, sp_ncol);
        return VK_ERROR_INITIALIZATION_FAILED;
    }
    /* r123 (02-4): flags de attachment/subpass y conteos de
     * dependencias/preservados sin array se descartaban, y los
     * layouts de referencia del subpass no se miraban (gemelo de
     * BeginRendering r122 (02-3)): un layout que no es de attachment
     * se grababa y el replay abria el pase igual. */
    if ((ci->dependencyCount && !ci->pDependencies) ||
        (sp0->flags & ~1u)   /* PER_VIEW_ATTRIBUTES_NVX, el unico bit definido */ ||
        (sp0->preserveAttachmentCount && !sp0->pPreserveAttachments)) {   /* r188 (02-10) */
        RED8("render pass dependencies, subpass flags or preserve attachments not served");
        return VK_ERROR_INITIALIZATION_FAILED;
    }
    for (uint32_t i = 0; i < ci_natt; i++) {   /* r188 (02-10) */
        const VkAttachmentDescription *at = &ci->pAttachments[i];
        const fmt_t *af = fmt_of(at->format);   /* r113 (02-8): formato sin mapear/solo-vertice como attachment */
        VkSampleCountFlagBits samples = at->samples;   /* r172 (02-10): samples/load/store releidos en cada cota y en el RED */
        VkAttachmentLoadOp loadOp = at->loadOp, stencilLoadOp = at->stencilLoadOp;
        VkAttachmentStoreOp storeOp = at->storeOp, stencilStoreOp = at->stencilStoreOp;
        if (!af || af->pf == MTLPixelFormatInvalid || at->flags ||
            (samples != 1 && samples != 2 && samples != 4 && samples != 8) ||
            loadOp < VK_ATTACHMENT_LOAD_OP_LOAD || loadOp > VK_ATTACHMENT_LOAD_OP_DONT_CARE ||
            stencilLoadOp < VK_ATTACHMENT_LOAD_OP_LOAD || stencilLoadOp > VK_ATTACHMENT_LOAD_OP_DONT_CARE ||
            storeOp < VK_ATTACHMENT_STORE_OP_STORE || storeOp > VK_ATTACHMENT_STORE_OP_DONT_CARE ||
            stencilStoreOp < VK_ATTACHMENT_STORE_OP_STORE || stencilStoreOp > VK_ATTACHMENT_STORE_OP_DONT_CARE) {   /* r124 (02-8): load/store negativos se guardaban y el replay los leia como load/store */
            RED8("render pass attachment %u samples %u load/store %d/%d not served", i, samples, loadOp, storeOp);
            return VK_ERROR_INITIALIZATION_FAILED;
        }
    }
    VkRenderPass rp = zalloc(sizeof *rp); rp->natt = ci_natt;   /* r188 (02-10) */
    for (uint32_t i = 0; i < ci_natt; i++) {
        const VkAttachmentDescription *at = &ci->pAttachments[i];
        rp->att[i] = (ratt){at->format, at->loadOp, at->stencilLoadOp, at->storeOp, at->stencilStoreOp, at->samples};   /* r122 (02-8) */
    }
    const VkSubpassDescription *sp = sp0;   /* r188 (02-10) */
    if (sp_ncol && !sp->pColorAttachments) { free(rp); return VK_ERROR_INITIALIZATION_FAILED; }   /* r106 (02-8) */
    rp->ncol = sp_ncol;   /* r112 (02-5): >8 ya rechazado arriba */
    for (uint32_t i = 0; i < sp_ncol; i++) {
        uint32_t c = sp->pColorAttachments[i].attachment, r = sp->pResolveAttachments ? sp->pResolveAttachments[i].attachment : VK_ATTACHMENT_UNUSED;
        /* r44: índices guardados sin validar contra natt se desreferenciaban luego en att[16] (pipeline/begin_rp) */
        rp->col[i] = c == VK_ATTACHMENT_UNUSED || c >= ci_natt ? -1 : (int)c;   /* r188 (02-10): rp->natt releido por color/resolve */
        rp->res[i] = r == VK_ATTACHMENT_UNUSED || r >= ci_natt ? -1 : (int)r;
    }
    rp->depth = sp->pDepthStencilAttachment && sp->pDepthStencilAttachment->attachment != VK_ATTACHMENT_UNUSED &&
                sp->pDepthStencilAttachment->attachment < ci_natt ? (int)sp->pDepthStencilAttachment->attachment : -1;   /* r188 (02-10) */
    {   /* r123 (02-4): layouts de referencia del subpass */
        int lay_ok = 1;
        for (uint32_t i = 0; i < sp_ncol && lay_ok; i++) {   /* r188 (02-10) */
            VkImageLayout cl = sp->pColorAttachments[i].layout;
            lay_ok = rp->col[i] < 0 || cl == VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL ||
                     cl == VK_IMAGE_LAYOUT_GENERAL || cl == VK_IMAGE_LAYOUT_ATTACHMENT_OPTIMAL_KHR ||
                     cl == VK_IMAGE_LAYOUT_SHARED_PRESENT_KHR;
            if (lay_ok && sp->pResolveAttachments && rp->res[i] >= 0) {
                VkImageLayout rl = sp->pResolveAttachments[i].layout;
                lay_ok = rl == VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL || rl == VK_IMAGE_LAYOUT_GENERAL ||
                         rl == VK_IMAGE_LAYOUT_ATTACHMENT_OPTIMAL_KHR || rl == VK_IMAGE_LAYOUT_SHARED_PRESENT_KHR;
            }
        }
        if (lay_ok && rp->depth >= 0) {
            VkImageLayout dl = sp->pDepthStencilAttachment->layout;
            lay_ok = dl == VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL ||
                     dl == VK_IMAGE_LAYOUT_DEPTH_ATTACHMENT_OPTIMAL ||
                     dl == VK_IMAGE_LAYOUT_STENCIL_ATTACHMENT_OPTIMAL ||
                     dl == VK_IMAGE_LAYOUT_DEPTH_READ_ONLY_OPTIMAL ||
                     dl == VK_IMAGE_LAYOUT_STENCIL_READ_ONLY_OPTIMAL ||
                     dl == VK_IMAGE_LAYOUT_DEPTH_STENCIL_READ_ONLY_OPTIMAL ||
                     dl == VK_IMAGE_LAYOUT_ATTACHMENT_OPTIMAL_KHR || dl == VK_IMAGE_LAYOUT_GENERAL;
        }
        if (!lay_ok) { free(rp); RED8("render pass subpass attachment layout not served"); return VK_ERROR_INITIALIZATION_FAILED; }
    }
    if (sp->inputAttachmentCount) RED1("input attachments not implemented");
    *out = handle_live(rp, HK_RENDERPASS); return VK_SUCCESS;
}
// Commands are replayed at vkQueueSubmit and pipelines copy the formats, so nothing reads a render pass after its destroy: a command buffer that recorded it may not be submitted again (Vulkan), as for framebuffers
VK(vkDestroyRenderPass, void, VkDevice d, VkRenderPass rp, const VkAllocationCallbacks *a) { (void)d; (void)a; if (handle_claim(rp, HK_RENDERPASS)) handle_quarantine(rp); }   /* r155 (02-4) */
VK(vkCreateFramebuffer, VkResult, VkDevice d, const VkFramebufferCreateInfo *ci, const VkAllocationCallbacks *a, VkFramebuffer *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!ci||(((ci->attachmentCount)<=64)&&r132_list_add(&r132_l,(void**)&(ci->pAttachments),(size_t)(ci->attachmentCount)*sizeof(VkImageView),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    (void)d; (void)a;
    if (!ci || !out || (ci->attachmentCount && !ci->pAttachments)) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-8) */
    if (ci->attachmentCount > 16) { RED8("framebuffer with %u attachments", ci->attachmentCount); return VK_ERROR_OUT_OF_HOST_MEMORY; }
    /* r112 (02-6): dims 0 o sobre lo anunciado se recortaban en
     * silencio, un renderPass nulo o con otro numero de attachments
     * y vistas nulas se guardaban para fallar al dibujar. */
    if (!handle_kind_is(ci->renderPass, HK_RENDERPASS) || ci->flags ||   /* r221 (02-5) */   /* r121 (02-10): ningun flag servido, imageless incluido */
        ci->attachmentCount != ci->renderPass->natt ||
        !ci->width || ci->width > 16384 || !ci->height || ci->height > 16384 ||
        !ci->layers || ci->layers > 2048) {
        RED8("framebuffer %ux%ux%u with %u attachments not served", ci->width, ci->height, ci->layers, ci->attachmentCount);
        return VK_ERROR_INITIALIZATION_FAILED;
    }
    /* r170 (02-10): ci->attachmentCount/width/height/layers y
     * v->tex/renderPass->att[i] releidos por attachment y en el RED. */
    uint32_t natt = ci->attachmentCount, cw = ci->width, ch = ci->height, clayers = ci->layers;
    for (uint32_t i = 0; i < natt; i++) {
        if (!handle_kind_is(ci->pAttachments[i], HK_IMAGEVIEW)) return VK_ERROR_INITIALIZATION_FAILED;   /* r221 (02-5) */
        /* r122 (02-8): la vista no casaba con el attachment del render
         * pass (formato) ni cubria el framebuffer: el replay
         * abria el pase sobre otra textura o mas pequena. */
        VkImageView v = ci->pAttachments[i];
        id<MTLTexture> tex = v->tex; __auto_type att = &ci->renderPass->att[i];   /* r170 (02-10) */
        if (v->fmt != att->fmt || !v->img ||
            !tex || tex.width < cw || tex.height < ch ||
            tex.arrayLength < clayers ||   /* r123 (02-3): capas del framebuffer pasadas de las de la vista, gemelo de ancho/alto r122 (02-8) */
            tex.sampleCount > (NSUInteger)att->samples) {   /* r122 (02-8): menos muestras puede ser el recorte del host al crear la imagen */
            RED8("framebuffer attachment %u view format %d size %lux%lu against render pass format %d, framebuffer %ux%u",
                i, v->fmt,
                (unsigned long)(tex ? tex.width : 0), (unsigned long)(tex ? tex.height : 0),
                att->fmt, cw, ch);   /* r170 (02-10) */
            return VK_ERROR_INITIALIZATION_FAILED;
        }
    }
    VkFramebuffer fb = zalloc(sizeof *fb); fb->n = natt;
    fb->w = cw; fb->h = ch; fb->layers = clayers;   /* r112 (02-6); r170 (02-10) */
    if (fb->n) memcpy(fb->v, ci->pAttachments, fb->n * sizeof *fb->v);   /* r109 (02-6) */
    *out = handle_live(fb, HK_FRAMEBUFFER); return VK_SUCCESS;
}
VK(vkDestroyFramebuffer, void, VkDevice d, VkFramebuffer fb, const VkAllocationCallbacks *a) { (void)d; (void)a; if (handle_claim(fb, HK_FRAMEBUFFER)) handle_quarantine(fb); }   /* r155 (02-4) */

// ---------- Shaders and pipelines ----------
// DM_VK_CAPTURE=<dir> (Mac): every SPIR-V module the game creates is written to <dir>/<key>.spv. Super Mario Galaxy generates its GX shaders as SPIR-V at run time
// (over 3,000 at boot, from the pipeline database), so no game file holds them; vk_shaders.py translates a capture folder like a RomFS
static int sh_capture(const char *key, const void *code, size_t n) {
    /* r125 (02-3/02-5): DM_VK_CAPTURE="" escribia en "/<key>.spv"
     * (y un dir largo se truncaba a otra ruta); y el init/dir
     * estatico se leia/escribia desde hilos guest sin sincronizar.
     * Vacio o demasiado largo es no puesto, registrado una vez. */
    static const char *dir; static dispatch_once_t once;   /* r213 (03-1): pthread_once pide void (*)(void), no un bloque: no compilaba; dispatch_once es la forma Darwin que acepta el bloque tal cual */
    dispatch_once(&once, ^{
        const char *e = getenv("DM_VK_CAPTURE");
        if (e && strnlen(e, 1281) > 1280) { LOG("[vk] [RED] DM_VK_CAPTURE too long; shader capture stays off"); e = NULL; }   /* r198 (03-7): recorte/strlen escaneaban un env enorme entero para rechazarlo por largo (dir < 1024 y margen) */
        /* r126 (02-4): solo-espacios/con espacio final escribia en
         * otra carpeta, y dir apuntaba a la cadena de getenv: un
         * setenv posterior (DM_CTL env) la liberaba y dir colgaba.
         * Recortar y copiar (una sola vez, vive lo que el proceso). */
        if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;   /* r152 (03-9): CRLF de cabeza, como la cola */ }
        size_t el = e ? strlen(e) : 0;
        while (el && (e[el - 1] == ' ' || e[el - 1] == '\t' || e[el - 1] == '\r' || e[el - 1] == '\n')) el--;
        if (el && el + 32 < 1024) { char *copia = malloc(el + 1); if (copia) { memcpy(copia, e, el); copia[el] = 0; dir = copia; } }
        else if (el) LOG("[vk] [RED] DM_VK_CAPTURE too long; shader capture stays off");
        if (dir) VLOG("shader capture on (DM_VK_CAPTURE)");   /* r139 (03-9): dir sin eco */
    });
    if (!dir) return 0;
    char p[1024]; snprintf(p, sizeof p, "%s/%s.spv", dir, key);
    { struct stat pst; if (stat(p, &pst) == 0) { if (S_ISREG(pst.st_mode)) return 1; RED1("shader capture destination exists and is not a regular file; not captured"); return 1; } }   /* r227 (03-2): access F_OK daba por capturado un directorio/FIFO plantado, en silencio */
    /* r126 (02-4): el tmp era por proceso: dos hilos capturando el
     * mismo modulo se truncaban el tmp entre si. Por hilo tambien. */
    char t[1100]; snprintf(t, sizeof t, "%s.%d.%lu.tmp", p, getpid(), (unsigned long)(uintptr_t)pthread_self());
    /* r199 (03-6): fopen("wb") seguia un symlink plantado en el tmp
     * predecible (truncaba su destino) y un FIFO colgaba la captura
     * sin lector. Sin seguir enlaces ni bloquear. */
    unlink(t);
    int cfd = open(t, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0644);
    FILE *f = cfd >= 0 ? fdopen(cfd, "wb") : NULL;
    if (!f) { if (cfd >= 0) close(cfd); RED1("shader capture cannot write to DM_VK_CAPTURE"); return 1; }   /* r139 (03-9) */
    int ok = fwrite(code, 1, n, f) == n; ok &= fclose(f) == 0;
    /* r200 (03-1): rename sin comprobar dejaba el .tmp y la captura
     * no existia en silencio (el gemelo GL lo dice desde r138). */
    if (ok && rename(t, p)) { unlink(t); RED1("shader capture cannot rename"); }
    else if (!ok) unlink(t);   // whole files only: a capture run may be killed at any time
    return 1;
}
VKB(vkCreateShaderModule, VkResult, VkDevice d, const VkShaderModuleCreateInfo *ci, const VkAllocationCallbacks *a, VkShaderModule *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    (void)d; (void)a; if (!ci || !out) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-8) */
    dev_init();
    if (!ci->pCode || ci->codeSize > (64ull << 20)) return VK_ERROR_OUT_OF_HOST_MEMORY;   /* codeSize guest leía fuera del buffer */
    /* r127 (03-7): magic/hash/capture/traductor leian el pCode guest en
     * sitio; todo sale de una copia acotada. */
    uint8_t *snap = rt_code_snapshot(ci->pCode, ci->codeSize);
    if (!snap) return VK_ERROR_INITIALIZATION_FAILED;
    /* r110 (02-9): 0, no multiplo de 4 o sin magic SPIR-V creaba un
     * modulo inutil con SUCCESS y el pipeline no se construia. */
    uint32_t magic; memcpy(&magic, snap, sizeof magic);
    if (magic != 0x07230203u && magic != 0x03022307u) { free(snap); return VK_ERROR_INITIALIZATION_FAILED; }
    uint8_t h[CC_SHA256_DIGEST_LENGTH]; rt_digest(snap, ci->codeSize, h);
    VkShaderModule m = zalloc(sizeof *m);
    for (int i = 0; i < 8; i++) snprintf(m->key + 2 * i, 3, "%02x", h[i]);
    int capturing = sh_capture(m->key, snap, ci->codeSize);
    m->si = sh_find(m->key);
    int multi_entry = 0;   // r104: como en shader_entry, la fila sin entry no manda si el grupo tiene entradas
    if (m->si) {
        const shinfo *g = m->si;
        while (g > g_sh && !memcmp(g[-1].key, m->key, 16)) g--;
        for (const shinfo *t = g; t < g_sh + g_nsh && !memcmp(t->key, m->key, 16); t++) multi_entry |= t->entry[0] != 0;
    }
    @autoreleasepool {
        if (m->si && !multi_entry && !m->si->entry[0] && !m->si->geom_vp && (!m->si->tess_domain || m->si->tess_points) && g_lib) {
            m->fn = [g_lib newFunctionWithName:[NSString stringWithFormat:@"vk_%s", m->key]];
        }
    }
    char rterr[256] = "";
    // Pure offline capture runs (DM_VK_CAPTURE without a prebuilt library) only collect SPIR-V to disk, avoiding
    // compiling thousands of boot-captured modules twice (e.g., Super Mario Galaxy's 3,089 GX shaders).
    /* r246 (03-3): con fila en la tabla pero sin funcion (metallib
     * no cargada o funcion ausente en ella) no se intentaba el
     * traductor runtime, que si sirve modulos sin fila: el modulo
     * salia VK_SUCCESS inutilizable y el RED decia «not in the
     * library» de un shader que si estaba en la tabla. Las vias
     * multi-entry/geom/tess resuelven su funcion en el pipeline y
     * no pasan por aqui. */
    int r246_need_rt = !m->si || (!m->fn && !multi_entry && !m->si->entry[0] && !m->si->geom_vp && !m->si->tess_domain);
    if (r246_need_rt && !(capturing && !g_lib)) {
        m->rt = rt_shader_get(m->key, snap, ci->codeSize, rterr);   /* r127 (03-7) */
        if (m->rt) {
            m->si = &m->rt->entries[0].info;
            @autoreleasepool {
                if (!m->si->entry[0]) m->fn = [m->rt->entries[0].lib newFunctionWithName:[NSString stringWithFormat:@"vk_%s", m->key]];
            }
        }
    }
    if (!m->fn && !(m->si && (multi_entry || m->si->geom_vp || m->si->entry[0] || m->si->tess_domain))) {
        if (rterr[0]) RED8("shader %s (%zu bytes of SPIR-V) is not in the library (runtime compile failed: %s)", m->key, ci->codeSize, rterr);
        else RED8("shader %s (%zu bytes of SPIR-V) is not in the library", m->key, ci->codeSize);
    } else OLOG("CreateShaderModule %s", m->key);
    free(snap);   /* r127 (03-7) */
    *out = handle_live(m, HK_SHADER); return VK_SUCCESS;
}
VKB(vkDestroyShaderModule, void, VkDevice d, VkShaderModule m, const VkAllocationCallbacks *a) { (void)d; (void)a; if (handle_claim(m, HK_SHADER)) { m->fn = m->fn_d = nil; handle_quarantine(m); } }   /* r155 (02-4) */
// Pipeline caches hold nothing: the game's initial data is NVIDIA's binary cache (Super Mario Galaxy's data/database/vulkan/*.cache), and Metal keeps its own
VK(vkCreatePipelineCache, VkResult, VkDevice d, const VkPipelineCacheCreateInfo *ci, const VkAllocationCallbacks *a, VkPipelineCache *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!ci||((ci->initialDataSize<=(256u<<20))&&r132_list_add(&r132_l,(void**)&(ci->pInitialData),ci->initialDataSize,0)))) return VK_ERROR_INITIALIZATION_FAILED;

    /* r113 (02-3): ci nulo, datos iniciales sin puntero o flags ajenos se aceptaban. */
    (void)d; (void)a; if (!ci || !out || (ci->initialDataSize && !ci->pInitialData) || (ci->flags & ~1u)) return VK_ERROR_INITIALIZATION_FAILED; *out = handle_live(zalloc(sizeof **out), HK_PCACHE); return VK_SUCCESS;   /* r106 (02-8) */
}
VK(vkDestroyPipelineCache, void, VkDevice d, VkPipelineCache c, const VkAllocationCallbacks *a) { (void)d; (void)a; if (handle_claim(c, HK_PCACHE)) handle_quarantine(c); }   /* r155 (02-4) */
VK(vkGetPipelineCacheData, VkResult, VkDevice d, VkPipelineCache c, size_t *n, void *data) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *n); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, n, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 n = (__typeof__(n))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(n?r132_bytes(*n,1,1<<28):0); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, data, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 data = (__typeof__(data))r132_s1.host;
 (void)d; (void)data; if (!handle_kind_is(c, HK_PCACHE) || !n) return VK_ERROR_INITIALIZATION_FAILED; *n = 0;   /* r221 (02-5) */ return VK_SUCCESS; }   /* r106 (02-8); r113 (02-3) */
VK(vkMergePipelineCaches, VkResult, VkDevice d, VkPipelineCache dst, uint32_t n, const VkPipelineCache *src) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *src,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, src, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 src = (__typeof__(src))r132_s0.host;
 /* r200 (02-2): srcCacheCount 0 (Vulkan exige > 0)
  * devolvia VK_SUCCESS en silencio, como los conteos cero
  * host de r199. */
 (void)d; if (!handle_kind_is(dst, HK_PCACHE) || !n || !src) return VK_ERROR_INITIALIZATION_FAILED; for (uint32_t i = 0; i < n; i++) if (!handle_kind_is(src[i], HK_PCACHE)) return VK_ERROR_INITIALIZATION_FAILED;   /* r221 (02-5) */ return VK_SUCCESS; }   /* r113 (02-3) */

static MTLBlendFactor blend_f(VkBlendFactor f) {
    static const MTLBlendFactor t[] = {MTLBlendFactorZero, MTLBlendFactorOne, MTLBlendFactorSourceColor, MTLBlendFactorOneMinusSourceColor, MTLBlendFactorDestinationColor,
        MTLBlendFactorOneMinusDestinationColor, MTLBlendFactorSourceAlpha, MTLBlendFactorOneMinusSourceAlpha, MTLBlendFactorDestinationAlpha, MTLBlendFactorOneMinusDestinationAlpha,
        MTLBlendFactorBlendColor, MTLBlendFactorOneMinusBlendColor, MTLBlendFactorBlendAlpha, MTLBlendFactorOneMinusBlendAlpha, MTLBlendFactorSourceAlphaSaturated,
        MTLBlendFactorSource1Color, MTLBlendFactorOneMinusSource1Color, MTLBlendFactorSource1Alpha, MTLBlendFactorOneMinusSource1Alpha};
    return (unsigned)f < sizeof t / sizeof *t ? t[f] : MTLBlendFactorOne;
}
static MTLColorWriteMask write_mask(VkColorComponentFlags m) {   // the bit order is reversed: Vulkan R = 1 … A = 8, Metal R = 8 … A = 1
    return (m & VK_COLOR_COMPONENT_R_BIT ? MTLColorWriteMaskRed : 0) | (m & VK_COLOR_COMPONENT_G_BIT ? MTLColorWriteMaskGreen : 0) |
           (m & VK_COLOR_COMPONENT_B_BIT ? MTLColorWriteMaskBlue : 0) | (m & VK_COLOR_COMPONENT_A_BIT ? MTLColorWriteMaskAlpha : 0);
}
static MTLStencilDescriptor *stencil_d(const VkStencilOpState *s) {   // VkStencilOp / VkCompareOp share their values with Metal's
    MTLStencilDescriptor *d = [MTLStencilDescriptor new];
    /* r47: enums guest sin validar (la vía EDS_SOP sí los acotaba): un valor
     * fuera de rango llegaba al descriptor Metal. Fuera de rango = Keep/Always. */
    /* r123 (02-10): la cota era solo superior; un enum negativo
     * llegaba tal cual al descriptor Metal. */
    __auto_type cmp = s->compareOp; __auto_type fail = s->failOp; __auto_type dfail = s->depthFailOp; __auto_type pass = s->passOp;   /* r178 (02-8): cada op guest leida tres veces al acotarla */
    /* r193 (02-3): el fallback Keep/Always era en silencio; la via
     * dinamica ya rechaza estos enums con RED (r114). */
    if (cmp < VK_COMPARE_OP_NEVER || cmp > VK_COMPARE_OP_ALWAYS || fail < VK_STENCIL_OP_KEEP || fail > VK_STENCIL_OP_DECREMENT_AND_WRAP || dfail < VK_STENCIL_OP_KEEP || dfail > VK_STENCIL_OP_DECREMENT_AND_WRAP || pass < VK_STENCIL_OP_KEEP || pass > VK_STENCIL_OP_DECREMENT_AND_WRAP)
        RED1("pipeline stencil ops %d/%d/%d cmp %d invalid (drawn keep/always)", fail, pass, dfail, cmp);
    d.stencilCompareFunction = (MTLCompareFunction)(cmp >= VK_COMPARE_OP_NEVER && cmp <= VK_COMPARE_OP_ALWAYS ? cmp : VK_COMPARE_OP_ALWAYS);
    d.stencilFailureOperation = (MTLStencilOperation)(fail >= VK_STENCIL_OP_KEEP && fail <= VK_STENCIL_OP_DECREMENT_AND_WRAP ? fail : VK_STENCIL_OP_KEEP);
    d.depthFailureOperation = (MTLStencilOperation)(dfail >= VK_STENCIL_OP_KEEP && dfail <= VK_STENCIL_OP_DECREMENT_AND_WRAP ? dfail : VK_STENCIL_OP_KEEP);   /* r178 (02-8) */
    d.depthStencilPassOperation = (MTLStencilOperation)(pass >= VK_STENCIL_OP_KEEP && pass <= VK_STENCIL_OP_DECREMENT_AND_WRAP ? pass : VK_STENCIL_OP_KEEP);   /* r178 (02-8) */
    d.readMask = s->compareMask; d.writeMask = s->writeMask;
    return d;
}
static double vp_fin(float x, double dflt) { return fin_fl(x) ? x : dflt; }   /* r46: NaN/inf guardados llegaban a setViewport */
static int viewport_ok(const VkViewport *v, uint32_t n);   /* r189 (02-1): definidos junto a los comandos dinamicos, usados tambien al crear el pipeline */
static int scissor_ok(const VkRect2D *r, uint32_t n);
static MTLViewport vp_of(const VkViewport *v) { return (MTLViewport){vp_fin(v->x, 0), vp_fin(v->y, 0), vp_fin(v->width, 0), vp_fin(v->height, 0), vp_fin(v->minDepth, 0), vp_fin(v->maxDepth, 1)}; }   // the shaders flip y, so the viewport stays as given
static int src1_factor(VkBlendFactor f) { return f >= VK_BLEND_FACTOR_SRC1_COLOR && f <= VK_BLEND_FACTOR_ONE_MINUS_SRC1_ALPHA; }
static int dual_source(const VkPipelineColorBlendStateCreateInfo *cb) {   // a blend factor reads the second source
    /* r42: attachmentCount guest sin cota leía pAttachments fuera; Metal tiene <=8 attachments de color y ncol<=8, el resto no se usa */
    for (uint32_t i = 0; cb && cb->pAttachments && i < cb->attachmentCount && i < 8; i++) {
        const VkPipelineColorBlendAttachmentState *b = &cb->pAttachments[i];
        if (b->blendEnable && (src1_factor(b->srcColorBlendFactor) || src1_factor(b->dstColorBlendFactor) || src1_factor(b->srcAlphaBlendFactor) || src1_factor(b->dstAlphaBlendFactor))) return 1;
    }
    return 0;
}
// Specialization constants: SPIRV-Cross keeps each SpecId as a Metal function constant of the same index, and Metal builds no pipeline from a function that has constants
// until they are given (Super Mario 3D All-Stars' Super Mario 64). The values the pipeline gives are set; the others keep the defaults the translation wrote
static id<MTLFunction> spec_fn(id<MTLLibrary> lib, id<MTLFunction> fn, const VkSpecializationInfo *si) {
    NSDictionary<NSString *, MTLFunctionConstant *> *consts = fn ? fn.functionConstantsDictionary : nil;   /* r165 (02-10): el diccionario dos veces (count y allValues) */
    if (!consts.count) return fn;
    if (!lib) lib = g_lib;
    MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
    for (MTLFunctionConstant *c in consts.allValues) { NSUInteger cidx = c.index; MTLDataType ctype = c.type;   /* r165 (02-10): index/type por entrada del bucle interior */
        for (uint32_t i = 0; si && si->pMapEntries && si->pData && i < si->mapEntryCount && i < 4096; i++) {  /* r42: mapEntryCount guest, bucle anidado sin cota */
            const VkSpecializationMapEntry *e = &si->pMapEntries[i];
            if (e->constantID != cidx || e->offset > si->dataSize || e->size > si->dataSize - e->offset) continue;   /* offset+size envolvía en uint32; r165 (02-10) */
            const uint8_t *v = (const uint8_t *)si->pData + e->offset;   // r103: 64 bits se truncaban / tipos no 32 quedaban sin poner
            unsigned want = ctype == MTLDataTypeBool ? 4 : ctype == MTLDataTypeChar || ctype == MTLDataTypeUChar ? 1 :
                ctype == MTLDataTypeShort || ctype == MTLDataTypeUShort || ctype == MTLDataTypeHalf ? 2 :
                ctype == MTLDataTypeInt || ctype == MTLDataTypeUInt || ctype == MTLDataTypeFloat ? 4 :
                ctype == MTLDataTypeLong || ctype == MTLDataTypeULong || ctype == MTLDataTypeDouble ? 8 : 0;   /* r165 (02-10) */
            if (!want || e->size != want) { RED1("specialization constant %lu: Metal type %lu with %u bytes, pipeline not built", (unsigned long)cidx, (unsigned long)ctype, e->size); return nil; }
            uint64_t w = 0; memcpy(&w, v, want);
            if (ctype == MTLDataTypeBool) { bool b = w != 0; [cv setConstantValue:&b type:MTLDataTypeBool atIndex:cidx]; }
            else [cv setConstantValue:&w type:ctype atIndex:cidx];
        } }   /* r165 (02-10): cierra el for de constantes */
    NSError *err = nil;
    id<MTLFunction> f = [lib newFunctionWithName:fn.name constantValues:cv error:&err];
    if (!f) RED8("shader %s with its specialization constants: %s", fn.name.UTF8String ?: "?", err.localizedDescription.UTF8String ?: "no error given");   /* r201 (03-3) */
    return f;
}
static void pipe_layout_hold(VkPipeline p, VkPipelineLayout layout) {
    if (!layout) return;
    p->pc_size = layout->pc_size; p->nset = layout->nset;
    memcpy(p->compat, layout->compat, sizeof p->compat);
    for (uint32_t i = 0; i < p->nset; i++) if ((p->set[i] = layout->set[i])) atomic_fetch_add(&p->set[i]->refs, 1);
}
static MTLCullMode cull_mtl(VkCullModeFlags m) {
    return m == VK_CULL_MODE_FRONT_BIT ? MTLCullModeFront : m == VK_CULL_MODE_BACK_BIT ? MTLCullModeBack : MTLCullModeNone;
}
static MTLPrimitiveType prim_of(VkPrimitiveTopology t, int *fan) {
    *fan = 0;
    switch (t) {
        case VK_PRIMITIVE_TOPOLOGY_POINT_LIST: return MTLPrimitiveTypePoint;
        case VK_PRIMITIVE_TOPOLOGY_LINE_LIST: return MTLPrimitiveTypeLine;
        case VK_PRIMITIVE_TOPOLOGY_LINE_STRIP: return MTLPrimitiveTypeLineStrip;
        case VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP: return MTLPrimitiveTypeTriangleStrip;
        case VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST: return MTLPrimitiveTypeTriangle;
        case VK_PRIMITIVE_TOPOLOGY_TRIANGLE_FAN: *fan = 1; return MTLPrimitiveTypeTriangle;
        default: RED1("primitive topology %d not implemented", t); return MTLPrimitiveTypeTriangle;
    }
}
static id<MTLDepthStencilState> dss_get(const dss_key_t *k) {
    if (!k->dtest && !k->stest) return g_dss_off;
    /* r203 (03-4): hash determinista y sondeo de 8: claves DSS
     * guest precalculadas con los mismos bits bajos se expulsaban
     * entre si y el estado se recreaba en cada draw. Semilla por
     * proceso, como nvn_hmap/dir_index (replay serial, g_qmu). */
    static uint32_t seed; if (!seed) { seed = arc4random(); if (!seed) seed = 1; }
    uint32_t h = 2166136261u ^ seed; const uint8_t *p = (const uint8_t *)k;
    for (size_t i = 0; i < sizeof *k; i++) h = (h ^ p[i]) * 16777619u;
    uint32_t base = h & 255u, slot = base;
    /* r262 (03-3): con los 8 sondeados ocupados se expulsaba siempre
     * la ranura base, aunque fuera la caliente de cada draw, y el
     * estado se recreaba al volver. Sello de uso (replay serial) y
     * cae el menos usado de los 8 sondeados. */
    static uint64_t tick;
    for (uint32_t i = 0; i < 8; i++) {
        uint32_t idx = (base + i) & 255u;
        if (!g_dss_cache[idx].used) { slot = idx; break; }
        if (!memcmp(&g_dss_cache[idx].k, k, sizeof *k)) { g_dss_cache[idx].use = ++tick; return g_dss_cache[idx].dss; }
        if (g_dss_cache[idx].use < g_dss_cache[slot].use) slot = idx;
    }
    MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
    if (k->dtest) { dd.depthCompareFunction = (MTLCompareFunction)k->dcmp; dd.depthWriteEnabled = k->dwrite != 0; }
    if (k->stest) {
        VkStencilOpState f = {k->f_fail, k->f_pass, k->f_dfail, k->f_cmp, k->f_rmask, k->f_wmask, 0};
        VkStencilOpState b = {k->b_fail, k->b_pass, k->b_dfail, k->b_cmp, k->b_rmask, k->b_wmask, 0};
        dd.frontFaceStencil = stencil_d(&f); dd.backFaceStencil = stencil_d(&b);
    }
    id<MTLDepthStencilState> dss = [g_dev newDepthStencilStateWithDescriptor:dd];
    /* r230 (02-6): el nil se cacheaba como usado y esa clave
     * dibujaba sin depth/stencil en silencio todo el proceso;
     * sin cachear se reintenta y este draw cae a g_dss_off. */
    if (!dss) { RED1("cannot make a depth / stencil state; retrying on next draw"); return g_dss_off; }
    g_dss_cache[slot].used = 1; g_dss_cache[slot].k = *k; g_dss_cache[slot].dss = dss; g_dss_cache[slot].use = ++tick;   /* r262 (03-3) */
    return dss;
}
static int tess_layout_matches(const tess_layout *a, const tess_layout *b) {
    return a->stride == b->stride && !strcmp(a->signature, b->signature);
}
static int capture_vertex_build(VkPipeline p, MTLVertexDescriptor *vd, id<MTLFunction> vertex, const char *label) {
    NSError *err = nil;
    MTLComputePipelineDescriptor *cd = [MTLComputePipelineDescriptor new];
    cd.computeFunction = vertex;
    MTLStageInputOutputDescriptor *input = [MTLStageInputOutputDescriptor stageInputOutputDescriptor];
    input.indexBufferIndex = 30;
    for (uint32_t i = 0; i < 31; i++) {
        MTLVertexAttributeDescriptor *a = vd.attributes[i];
        if (a.format == MTLVertexFormatInvalid) continue;
        // Metal uses the same format numbers for vertex attributes and compute stage inputs, except for formats exclusive to one encoder.
        if (a.format > MTLVertexFormatFloatRGB9E5) return 0;
        input.attributes[i].format = (MTLAttributeFormat)a.format;
        input.attributes[i].offset = a.offset;
        input.attributes[i].bufferIndex = a.bufferIndex;
    }
    for (uint32_t i = 0; i < 14; i++) if (p->vb_mask >> i & 1) {
        unsigned slot = p->vb_slot[i];
        MTLVertexBufferLayoutDescriptor *old = vd.layouts[slot];
        input.layouts[slot].stride = old.stride;
        input.layouts[slot].stepRate = old.stepRate;
        input.layouts[slot].stepFunction = old.stepFunction == MTLVertexStepFunctionConstant ? MTLStepFunctionConstant :
                                           old.stepFunction == MTLVertexStepFunctionPerInstance ? MTLStepFunctionThreadPositionInGridY : MTLStepFunctionThreadPositionInGridX;
    }
    for (int i = 0; i < 3; i++) {
        if (i) {
            input.indexType = i == 1 ? MTLIndexTypeUInt16 : MTLIndexTypeUInt32;
            for (unsigned j = 0; j < 14; j++) if (p->vb_mask >> j & 1) {
                MTLBufferLayoutDescriptor *layout = input.layouts[p->vb_slot[j]];
                if (layout.stepFunction == MTLStepFunctionThreadPositionInGridX) layout.stepFunction = MTLStepFunctionThreadPositionInGridXIndexed;
            }
        }
        cd.stageInputDescriptor = input;
        p->tess_vertex[i] = [g_dev newComputePipelineStateWithDescriptor:cd options:MTLPipelineOptionNone reflection:NULL error:&err];
        if (!p->tess_vertex[i]) {
            RED8("%s vertex pipeline %s: %s", label, p->vs->key, err.localizedDescription.UTF8String ?: "no error given");   /* r201 (03-3) */
            return 0;
        }
    }
    return 1;
}
static int tess_build(VkPipeline p, MTLRenderPipelineDescriptor *pd, MTLVertexDescriptor *vd,
                      const VkPipelineShaderStageCreateInfo *vs, const VkPipelineShaderStageCreateInfo *cs,
                      const VkPipelineShaderStageCreateInfo *es, uint32_t points) {
    if (!vs || !cs || !es || !points || points > 32 || (p->eds & EDS_PRIM)) return 0;
    p->tc = shader_entry(cs->module, cs); p->te = shader_entry(es->module, es);
    if (!p->vs || !p->tc || !p->te || !p->vs->tess_input.stride || !p->tc->tess_points || p->te->tess_points ||
        p->tc->tess_domain != p->te->tess_domain || !tess_layout_matches(&p->vs->tess_input, &p->tc->tess_input) ||
        !tess_layout_matches(&p->tc->tess_control, &p->te->tess_control) || !tess_layout_matches(&p->tc->tess_patch, &p->te->tess_patch)) return 0;
    id<MTLFunction> vertex = [g_lib newFunctionWithName:[NSString stringWithFormat:@"vk_%s_tv", shader_metal_key(vs->module, p->vs)]];
    id<MTLFunction> control = shader_function(cs->module, p->tc);
    id<MTLFunction> eval = [g_lib newFunctionWithName:[NSString stringWithFormat:@"vk_%s_te%u", shader_metal_key(es->module, p->te), p->tc->tess_points]];
    vertex = spec_fn(shader_lib(vs->module, p->vs), vertex, vs->pSpecializationInfo);
    control = spec_fn(shader_lib(cs->module, p->tc), control, cs->pSpecializationInfo);
    eval = spec_fn(shader_lib(es->module, p->te), eval, es->pSpecializationInfo);
    if (!vertex || !control || !eval || !argbuf_ok(p->tc) || !argbuf_ok(p->te)) return 0;
    NSError *err = nil;
    p->tess_control = [g_dev newComputePipelineStateWithFunction:control error:&err];
    if (!p->tess_control) {
        RED8("tessellation control pipeline %s: %s", p->tc->key, err.localizedDescription.UTF8String ?: "no error given");   /* r201 (03-3) */
        return 0;
    }
    if (!capture_vertex_build(p, vd, vertex, "tessellation")) return 0;
    pd.vertexFunction = eval;
    pd.tessellationPartitionMode = (MTLTessellationPartitionMode)p->tc->tess_partition;
    // The evaluation shader flips clip-space Y. Reverse the generated patch order so normal Vulkan culling still applies.
    pd.tessellationOutputWindingOrder = p->tc->tess_winding == 1 ? MTLWindingCounterClockwise : MTLWindingClockwise;
    pd.maxTessellationFactor = 64;
    pd.tessellationFactorStepFunction = MTLTessellationFactorStepFunctionPerPatch;
    p->input_points = points;
    return ab_init(p, ST_TESS_VERT, vertex, p->vs) && ab_init(p, ST_TESS_CTRL, control, p->tc) && ab_init(p, ST_TESS_EVAL, eval, p->te);
}
static VkPipeline pipe_make(const VkGraphicsPipelineCreateInfo *ci) {
    VkPipeline p = zalloc(sizeof *p);
    /* r221 (02-5): layout/renderPass/modulos artesanos o destruidos
     * se desreferenciaban al construir; pipeline sin construir,
     * como el que Metal rechaza. */
    if (ci->layout && !handle_kind_is(ci->layout, HK_PIPELAYOUT)) { RED8("graphics pipeline with a forged or destroyed layout"); return p; }
    if (ci->renderPass && !handle_kind_is(ci->renderPass, HK_RENDERPASS)) { RED8("graphics pipeline with a forged or destroyed render pass"); return p; }
    pipe_layout_hold(p, ci->layout);
    /* r42: stageCount guest sin cota leía pStages fuera (y m->key de un módulo nulo tumbaba el host);
     * etapas reales <=8 bits distintos. Pipeline entregado sin construir, como el que Metal rechaza. */
    uint32_t nstage = ci->stageCount;   /* r179 (02-7): stageCount leido en la cota, el log y los tres barridos de etapas */
    if (nstage > 16 || (nstage && !ci->pStages)) { RED8("pipeline with %u shader stages", nstage); return p; }
    for (uint32_t s = 0; s < nstage; s++) if (!handle_kind_is(ci->pStages[s].module, HK_SHADER)) { RED8("pipeline stage %u with no live module", s); return p; }   /* r221 (02-5) */
    @autoreleasepool {
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        char keys[288] = "";   /* r201 (03-6) */ int dual = dual_source(ci->pColorBlendState), lacking = 0;   // lacking: the pipeline requests a fragment stage whose Metal function is missing from the library
        int geom_vp = 0, geom = 0;
        const VkPipelineShaderStageCreateInfo *vs_stage = NULL, *tc_stage = NULL, *te_stage = NULL, *gs_stage = NULL;
        for (uint32_t s = 0; s < nstage; s++) {   /* r179 (02-7) */
            const VkPipelineShaderStageCreateInfo *st = &ci->pStages[s];
            if (st->stage == VK_SHADER_STAGE_GEOMETRY_BIT) {
                const shinfo *si = shader_entry(st->module, st);
                if (si && si->geom_vp) geom_vp = si->geom_vp;
                else if (si && si->geom_in) { geom = 1; gs_stage = st; }
            }
        }
        VkPrimitiveTopology topology = ci->pInputAssemblyState ? ci->pInputAssemblyState->topology : VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;
        int tess = topology == VK_PRIMITIVE_TOPOLOGY_PATCH_LIST;
        if (tess && geom) { geom = 0; gs_stage = NULL; }   // combined tessellation + geometry not implemented
        for (uint32_t s = 0; s < nstage; s++) {   /* r179 (02-7) */
            const VkPipelineShaderStageCreateInfo *st = &ci->pStages[s]; VkShaderModule m = st->module;
            if (st->stage == VK_SHADER_STAGE_VERTEX_BIT) {
                vs_stage = st;
                const shinfo *si = shader_entry(m, st);
                id<MTLFunction> fn = shader_function(m, si);
                if (geom_vp) {
                    fn = fn && topology == VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST && max_viewports() > 1
                        ? [g_lib newFunctionWithName:[NSString stringWithFormat:@"vk_%s_vp%d", shader_metal_key(m, si), geom_vp - 1]] : nil;
                    if (!fn) RED8("geometry viewport lowering unavailable for vertex shader %s at location %d (topology %d)", m->key, geom_vp - 1, topology);
                }
                pd.vertexFunction = spec_fn(shader_lib(m, si), fn, st->pSpecializationInfo); p->vs = si;
            }
            else if (st->stage == VK_SHADER_STAGE_FRAGMENT_BIT) {
                const shinfo *si = shader_entry(m, st);
                id<MTLFunction> fn = shader_function(m, si), variant = nil;
                id<MTLLibrary> flib = shader_lib(m, si);
                if (dual && m->rt) {
                    id<MTLLibrary> dlib = nil;
                    variant = rt_dual_function(m->rt, si, &dlib);
                    if (variant && dlib) flib = dlib;
                } else if (dual && si && si->entry[0])
                    variant = [g_lib newFunctionWithName:[NSString stringWithFormat:@"vk_%s_d", si->metal]];
                else if (dual && fn) {   // pipelines may be built on several threads
                    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER; pthread_mutex_lock(&mu);
                    if (!m->tried_d) { m->tried_d = 1; m->fn_d = [g_lib newFunctionWithName:[NSString stringWithFormat:@"vk_%s_d", m->key]]; }
                    variant = m->fn_d;
                    pthread_mutex_unlock(&mu);
                }
                pd.fragmentFunction = spec_fn(flib, variant ?: fn, st->pSpecializationInfo); p->fs = si;
                lacking |= !pd.fragmentFunction;
            }
            else if (tess && st->stage == VK_SHADER_STAGE_TESSELLATION_CONTROL_BIT) tc_stage = st;
            else if (tess && st->stage == VK_SHADER_STAGE_TESSELLATION_EVALUATION_BIT) te_stage = st;
            else if (st->stage == VK_SHADER_STAGE_GEOMETRY_BIT && geom) p->gs = shader_entry(m, st);
            else if (st->stage != VK_SHADER_STAGE_GEOMETRY_BIT || !geom_vp) {
                RED1("shader stage %#x not implemented", st->stage);
                if (tess) lacking = 1;
            }
            strlcat(keys, s ? " " : "", sizeof keys); strlcat(keys, m->key, sizeof keys);
        }
        strlcpy(p->keys, keys, sizeof p->keys);
        if (!pd.vertexFunction) { RED8("pipeline has no usable vertex shader (%s)", keys); return p; }
        // A fragment stage the pipeline requests and the library has no function for refuses the pipeline: built without it, Metal makes a depth-only pipeline whose draws write no colour
        // and say nothing (Re:ZERO's 2D batches). A pipeline that requests no fragment stage at all (depth-only) is built, and so is one with a stage Metal has none of (reported above)
        if (lacking) { OLOG("pipeline %s not built: a stage is missing", keys); return p; }
        if (!argbuf_ok(p->vs) || !argbuf_ok(p->fs)) return p;
        const VkPipelineDynamicStateCreateInfo *dy = ci->pDynamicState;
        int dyn_vp = 0, dyn_sc = 0, dyn_line = 0;   /* r192 (02-5) */
        for (uint32_t i = 0; dy && dy->pDynamicStates && i < dy->dynamicStateCount && i < 256; i++) {  /* r42: dynamicStateCount guest sin cota */
            VkDynamicState s = dy->pDynamicStates[i];
            if (s == VK_DYNAMIC_STATE_VIEWPORT) dyn_vp = 1;
            else if (s == VK_DYNAMIC_STATE_SCISSOR) dyn_sc = 1;
            else if (s == VK_DYNAMIC_STATE_VIEWPORT_WITH_COUNT) { dyn_vp = 1; p->eds |= EDS_VP_COUNT; }
            else if (s == VK_DYNAMIC_STATE_SCISSOR_WITH_COUNT) { dyn_sc = 1; p->eds |= EDS_SC_COUNT; }
            else if (s == VK_DYNAMIC_STATE_VERTEX_INPUT_BINDING_STRIDE) p->eds |= EDS_STRIDE;
            else if (s == VK_DYNAMIC_STATE_CULL_MODE) p->eds |= EDS_CULL;
            else if (s == VK_DYNAMIC_STATE_FRONT_FACE) p->eds |= EDS_WIND;
            else if (s == VK_DYNAMIC_STATE_PRIMITIVE_TOPOLOGY) p->eds |= EDS_PRIM;
            else if (s == VK_DYNAMIC_STATE_DEPTH_TEST_ENABLE) p->eds |= EDS_DTEST;
            else if (s == VK_DYNAMIC_STATE_DEPTH_WRITE_ENABLE) p->eds |= EDS_DWRITE;
            else if (s == VK_DYNAMIC_STATE_DEPTH_COMPARE_OP) p->eds |= EDS_DCMP;
            else if (s == VK_DYNAMIC_STATE_DEPTH_BOUNDS_TEST_ENABLE) p->eds |= EDS_DB_EN;
            else if (s == VK_DYNAMIC_STATE_STENCIL_TEST_ENABLE) p->eds |= EDS_STEST;
            else if (s == VK_DYNAMIC_STATE_STENCIL_OP) p->eds |= EDS_SOP;
            else if (s == VK_DYNAMIC_STATE_RASTERIZER_DISCARD_ENABLE) p->eds |= EDS_DISCARD;   /* r64 */
            else if (s == VK_DYNAMIC_STATE_DEPTH_BIAS_ENABLE) p->eds |= EDS_BIAS_EN;
            else if (s == VK_DYNAMIC_STATE_PRIMITIVE_RESTART_ENABLE) p->eds |= EDS_RESTART;
            else if (s == VK_DYNAMIC_STATE_STENCIL_REFERENCE) p->dyn_sref = 1;
            else if (s == VK_DYNAMIC_STATE_LINE_WIDTH) dyn_line = 1;   /* r192 (02-5): era continue y el ancho estatico no se podia juzgar */   // Metal draws lines one pixel wide whatever the width (Super Mario 64 sets 1)
            else if (s == VK_DYNAMIC_STATE_DEPTH_BIAS) p->dyn_bias = 1;
            else if (s == VK_DYNAMIC_STATE_BLEND_CONSTANTS) p->dyn_blend = 1;
            else if (s == VK_DYNAMIC_STATE_DEPTH_BOUNDS) p->dyn_db = 1;
            else if (s == VK_DYNAMIC_STATE_STENCIL_COMPARE_MASK || s == VK_DYNAMIC_STATE_STENCIL_WRITE_MASK) p->dyn_smask |= s == VK_DYNAMIC_STATE_STENCIL_COMPARE_MASK ? 1 : 2;
            else RED1("dynamic state %d not implemented (the imports have no matching set function)", s);
        }
        const VkPipelineVertexInputStateCreateInfo *vi = ci->pVertexInputState;
        MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
        uint32_t buffer_used = (tess || geom) ? (1u << 28) | (1u << 30) : 0, used = 0;   // vertex capture writes at 28 and indexes at 30
        if (p->vs) for (int i = 0; i < p->vs->nres; i++) {
            const shres *r = &p->vs->res[i];
            if (r->slot >= 31) continue;
            if (strchr("UBTS", r->kind) || r->kind == 'p' || r->kind == 'q') buffer_used |= 1u << r->slot;
            else if (strchr("ub", r->kind)) for (uint32_t k = 0; k < r->count && r->slot + k < 31; k++) buffer_used |= 1u << (r->slot + k);
        }
        uint32_t loc_seen = 0;   /* r193 (02-8) */
        for (uint32_t i = 0; vi && vi->pVertexAttributeDescriptions && i < vi->vertexAttributeDescriptionCount && i < 128; i++) {  /* r42: cuentas guest sin cota; locations <31 */
            const VkVertexInputAttributeDescription *at = &vi->pVertexAttributeDescriptions[i]; const fmt_t *f = fmt_of(at->format);
            if (!f || f->vf == MTLVertexFormatInvalid || at->location >= 31 || at->binding >= 14 || at->offset > 2047) { RED8("vertex attribute %u format %d offset %u not mapped", at->location, at->format, at->offset); continue; }   /* r58: maxVertexInputAttributeOffset anunciado; el offset guest iba crudo al descriptor */
            /* r193 (02-8): una location repetida pisaba la anterior
             * en silencio (y el segundo bucle le ponia el binding
             * de la ultima a las dos). La primera gana, dicho. */
            if (loc_seen >> at->location & 1) { RED8("vertex attribute location %u repeated: the first one is drawn", at->location); continue; }
            loc_seen |= 1u << at->location;
            vd.attributes[at->location].format = f->vf; vd.attributes[at->location].offset = at->offset; used |= 1u << at->binding;
        }
        for (uint32_t i = 0; vi && vi->pVertexBindingDescriptions && i < vi->vertexBindingDescriptionCount && i < 64; i++) {  /* r42: bindings <14 */
            const VkVertexInputBindingDescription *b = &vi->pVertexBindingDescriptions[i];
            if (b->binding >= 14) { RED8("vertex binding %u over 13", b->binding); continue; }
            if (!(used >> b->binding & 1)) continue;
            /* r193 (02-8): un binding repetido reservaba otro slot
             * y pisaba vb_slot/stride en silencio; un inputRate
             * invalido caia a per-vertex sin decirlo. */
            if (p->vb_mask >> b->binding & 1) { RED8("vertex binding %u repeated: the first one is drawn", b->binding); continue; }
            if ((uint32_t)b->inputRate > VK_VERTEX_INPUT_RATE_INSTANCE) RED8("vertex binding %u inputRate %d invalid (drawn per-vertex)", b->binding, b->inputRate);
            if (b->stride > 2048) { RED8("vertex binding %u stride %u over the advertised 2048", b->binding, b->stride); return p; }   /* r58: stride guest crudo al layout Metal */
            int slot = 30; while (slot >= 0 && (buffer_used >> slot & 1)) slot--;
            if (slot < 0) { RED8("pipeline %s has no free Metal buffer slot for vertex input %u", keys, b->binding); return p; }
            buffer_used |= 1u << slot; p->vb_slot[b->binding] = (uint8_t)slot; p->vb_stride[b->binding] = b->stride;
            MTLVertexBufferLayoutDescriptor *l = vd.layouts[slot];
            if (p->eds & EDS_STRIDE) {
                l.stride = MTLBufferLayoutStrideDynamic;
                l.stepFunction = b->inputRate == VK_VERTEX_INPUT_RATE_INSTANCE ? MTLVertexStepFunctionPerInstance : MTLVertexStepFunctionPerVertex;
                l.stepRate = 1;
            }
            else if (b->stride) { l.stride = b->stride; l.stepFunction = b->inputRate == VK_VERTEX_INPUT_RATE_INSTANCE ? MTLVertexStepFunctionPerInstance : MTLVertexStepFunctionPerVertex; l.stepRate = 1; }
            else { l.stride = 16; l.stepFunction = MTLVertexStepFunctionConstant; l.stepRate = 0; }
            p->vb_mask |= 1u << b->binding;
        }
        { uint32_t loc_done = 0;   /* r193 (02-8): la primera location manda tambien en el binding */
        for (uint32_t i = 0; vi && vi->pVertexAttributeDescriptions && i < vi->vertexAttributeDescriptionCount && i < 128; i++) {
            const VkVertexInputAttributeDescription *at = &vi->pVertexAttributeDescriptions[i];
            if (at->location < 31 && at->binding < 14 && (loc_seen >> at->location & 1) && !(loc_done >> at->location & 1)) { loc_done |= 1u << at->location; vd.attributes[at->location].bufferIndex = p->vb_slot[at->binding]; }
        } }
        id<MTLFunction> geom_vtx_fn = nil, geom_mesh_fn = nil;
        if (tess) {
            uint32_t points = ci->pTessellationState ? ci->pTessellationState->patchControlPoints : 0;
            if (!tess_build(p, pd, vd, vs_stage, tc_stage, te_stage, points)) {
                RED8("tessellation pipeline %s: stages or patch layouts not supported", keys);
                return p;
            }
            p->prim = MTLPrimitiveTypeTriangle;
        } else if (geom) {
            if (!vs_stage || !gs_stage || !p->vs || !p->gs || !p->vs->geom_vtx.stride || !p->gs->geom_in || !argbuf_ok(p->gs)) {
                RED8("geometry pipeline %s: vertex capture or geometry mesh shader unavailable", keys);
                return p;
            }
            geom_vtx_fn = [g_lib newFunctionWithName:[NSString stringWithFormat:@"vk_%s_tv", shader_metal_key(vs_stage->module, p->vs)]];
            geom_vtx_fn = spec_fn(shader_lib(vs_stage->module, p->vs), geom_vtx_fn, vs_stage->pSpecializationInfo);
            geom_mesh_fn = spec_fn(shader_lib(gs_stage->module, p->gs), shader_function(gs_stage->module, p->gs), gs_stage->pSpecializationInfo);
            if (!geom_vtx_fn || !geom_mesh_fn || !capture_vertex_build(p, vd, geom_vtx_fn, "geometry")) {
                RED8("geometry pipeline %s: capture or mesh function unavailable", keys);
                return p;
            }
            p->prim = prim_of(topology, &p->fan);
            p->geom = 1;
        } else {
            pd.vertexDescriptor = vd;
            p->prim = prim_of(topology, &p->fan);
        }
        if (topology == VK_PRIMITIVE_TOPOLOGY_POINT_LIST) pd.inputPrimitiveTopology = MTLPrimitiveTopologyClassPoint;
        else if (topology == VK_PRIMITIVE_TOPOLOGY_LINE_LIST || topology == VK_PRIMITIVE_TOPOLOGY_LINE_STRIP) pd.inputPrimitiveTopology = MTLPrimitiveTopologyClassLine;
        p->restart = ci->pInputAssemblyState ? ci->pInputAssemblyState->primitiveRestartEnable != 0 : 0;
        if (p->fan) g_fan_pipes++;
        const VkPipelineRasterizationStateCreateInfo *rs = ci->pRasterizationState;
        VkCullModeFlags cm = rs ? rs->cullMode : VK_CULL_MODE_NONE;
        /* r192 (02-9): cullMode/frontFace/polygonMode estaticos
         * invalidos caian a None/CCW/Fill en silencio; los
         * dinamicos ya se rechazan con RED (r114). Solo se
         * juzga lo que se usa: con estado dinamico Vulkan
         * ignora el valor estatico de cull/frontFace. */
        if (rs && !(p->eds & EDS_CULL) && (cm & ~3u)) RED1("pipeline cullMode %#x invalid (drawn uncullled)", cm);
        if (rs && !(p->eds & EDS_WIND) && (uint32_t)rs->frontFace > 1) RED1("pipeline frontFace %d invalid (drawn counter-clockwise)", rs->frontFace);
        if (rs && (uint32_t)rs->polygonMode > VK_POLYGON_MODE_POINT) RED1("pipeline polygonMode %d invalid (drawn filled)", rs->polygonMode);
        /* r192 (02-5): lineWidth estatico distinto de 1 se
         * ignoraba en silencio; vkCmdSetLineWidth ya lo dice
         * en RED (r116). Con estado dinamico manda el comando. */
        if (rs && !dyn_line && rs->lineWidth != 1.0f) RED1("pipeline lineWidth %g not implemented: lines are one pixel wide", (double)rs->lineWidth);
        p->cull = cull_mtl(cm); p->cull_both = cm == VK_CULL_MODE_FRONT_AND_BACK;
        p->wind = rs && rs->frontFace == VK_FRONT_FACE_CLOCKWISE ? MTLWindingClockwise : MTLWindingCounterClockwise;   // framebuffer winding is the same once the shaders flip y
        if (rs && rs->polygonMode == VK_POLYGON_MODE_POINT) RED1("polygonMode POINT not implemented (filled)");   /* r60: GL ya lo decía; aquí se rellenaba en silencio */
        p->fill = rs && rs->polygonMode == VK_POLYGON_MODE_LINE ? MTLTriangleFillModeLines : MTLTriangleFillModeFill;
        p->clip = rs && rs->depthClampEnable ? MTLDepthClipModeClamp : MTLDepthClipModeClip;
        /* r190 (02-2): el bias estatico NaN/infinito llegaba
         * crudo a setDepthBias; el dinamico ya se rechazaba
         * (r117 (02-8)). No finito a cero, como el blend de abajo. */
        if (rs) { p->bias = rs->depthBiasEnable != 0;
            p->bias_c = fin_fl(rs->depthBiasConstantFactor) ? rs->depthBiasConstantFactor : 0;
            p->bias_s = fin_fl(rs->depthBiasSlopeFactor) ? rs->depthBiasSlopeFactor : 0;
            p->bias_cl = fin_fl(rs->depthBiasClamp) && rs->depthBiasClamp > 0 ? rs->depthBiasClamp : 0; }   /* r191 (02-9): clamp negativo crudo a setDepthBias; Vulkan exige >= 0 y 0 es sin clamp */   /* r64: factores aunque el enable sea dinámico */
        if (rs && rs->rasterizerDiscardEnable && !(p->eds & EDS_DISCARD)) pd.rasterizationEnabled = NO;   /* r64: dinámico se salta en pre_draw */
        p->discard = rs && rs->rasterizerDiscardEnable != 0;
        const VkPipelineMultisampleStateCreateInfo *ms = ci->pMultisampleState;
        /* r179 (02-6): pd.rasterSampleCount (propiedad) se leia y
         * escribia en el while de soporte y en cada guarda de
         * multisample; muestras en local y al descriptor una vez. */
        /* r192 (02-4): 8 muestras se aceptaban en el pipeline
         * aunque lo anunciado es 1/2/4 (sampleCounts 0x7) y
         * vkCreateImage rechaza 8 desde r126: un PSO de 8 con
         * attachment de 4 podia fallar la validacion Metal al
         * dibujar. Fuera de 1/2/4 se dice y se baja a 4 (o a 1
         * si ni potencia de dos es). */
        NSUInteger samples = 1;
        if (ms && ms->rasterizationSamples != 1) {
            if (ms->rasterizationSamples == 2 || ms->rasterizationSamples == 4) samples = ms->rasterizationSamples;
            else { RED1("pipeline rasterizationSamples %u not advertised (1/2/4); drawn with %u", ms->rasterizationSamples, ms->rasterizationSamples > 4 ? 4 : 1);
                   samples = ms->rasterizationSamples > 4 ? 4 : 1; }
        }
        { NSUInteger want_samples = samples;
          while (samples > 1 && ![g_dev supportsTextureSampleCount:samples]) samples /= 2;   /* r58 */
          /* r194 (02-5): idem en pipeline, tras el RED de r193
           * (02-10) que solo cubria alphaToCoverage/One. */
          if (samples != want_samples) RED1("pipeline rasterizationSamples %u not supported by this GPU: drawn with %u", (unsigned)want_samples, (unsigned)samples); }
        pd.rasterSampleCount = samples;
        pd.alphaToCoverageEnabled = ms && ms->alphaToCoverageEnable && samples > 1;   /* r58: a2c sin multisample no es válido en Metal */
        pd.alphaToOneEnabled = ms && ms->alphaToOneEnable && samples > 1;   /* r63: alphaToOneEnable no se leía; Metal sí tiene alphaToOneEnabled (el gemelo mesh ya lo copiaba) */
        /* r193 (02-10): pedidos con 1 muestra se apagaban en silencio. */
        if (ms && samples == 1 && (ms->alphaToCoverageEnable || ms->alphaToOneEnable))
            RED1("alphaToCoverage/alphaToOne with 1 sample: drawn without either");
        /* r61: sampleRateShading se anuncia (el Tegra original también) pero sampleShadingEnable/minSampleShading no se
         * leían: el guest que lo pide sombreaba por píxel en silencio. Metal no tiene minSampleShading en el PSO; se
         * dice en RED una vez. Igual pSampleMask distinto de todo-unos (sin máscara de muestras en el PSO Metal). */
        /* r193 (02-4): un minSampleShading NaN (o > 1) no cumplia
         * > 0 y el sombreado por pixel quedaba en silencio. */
        if (ms && ms->sampleShadingEnable && samples > 1 && !(ms->minSampleShading >= 0 && ms->minSampleShading <= 1))   /* r179 (02-6) */
            RED1("sampleRateShading minSampleShading %g invalid: fragments are shaded per pixel", (double)ms->minSampleShading);
        else if (ms && ms->sampleShadingEnable && ms->minSampleShading > 0 && samples > 1)
            RED1("sampleRateShading minSampleShading %g: fragments are shaded per pixel", (double)ms->minSampleShading);
        if (ms && ms->pSampleMask && samples > 1 && (ms->pSampleMask[0] & ((1u << samples) - 1)) != (1u << samples) - 1)   /* r179 (02-6) */
            RED1("pSampleMask %#x: sample mask not implemented", ms->pSampleMask[0]);
        VkRenderPass rp = ci->renderPass;
        if (ci->subpass) RED1("pipeline uses subpass %u", ci->subpass);
        const VkPipelineColorBlendStateCreateInfo *cb = ci->pColorBlendState;
        if (cb && cb->logicOpEnable && cb->logicOp != VK_LOGIC_OP_COPY) { p->logic = cb->logicOp; p->logic_on = 1; }   /* r194 (02-2) */   // reported when it draws (pre_draw): Hagi creates every pipeline of its database at boot
        uint32_t ncol = 0; VkFormat col_fmt[8] = {0}; const fmt_t *df = NULL, *sf = NULL;
        if (rp) {
            ncol = rp->ncol;
            for (uint32_t i = 0; i < ncol; i++) { int at = rp->col[i]; col_fmt[i] = at >= 0 ? rp->att[at].fmt : VK_FORMAT_UNDEFINED; }
            df = sf = rp->depth >= 0 ? fmt_of(rp->att[rp->depth].fmt) : NULL;
        } else {
            const VkPipelineRenderingCreateInfo *ri = NULL;
            int pn_n = 0;
            for (const VkBaseInStructure *s = ci->pNext; s && pn_n++ < 64; s = s->pNext)
                if (s->sType == VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO) { ri = (const void *)s; break; }
            if (ri) {
                if (ri->viewMask) RED1("dynamic rendering multiview (viewMask %#x) not implemented", ri->viewMask);
                if (ri->colorAttachmentCount > 8) RED1("dynamic rendering pipeline with %u color attachments (limit 8)", ri->colorAttachmentCount);
                ncol = umin(ri->colorAttachmentCount, 8);
                for (uint32_t i = 0; i < ncol; i++) col_fmt[i] = ri->pColorAttachmentFormats ? ri->pColorAttachmentFormats[i] : VK_FORMAT_UNDEFINED;
                if (ri->depthAttachmentFormat) df = fmt_of(ri->depthAttachmentFormat);
                if (ri->stencilAttachmentFormat) sf = fmt_of(ri->stencilAttachmentFormat);
            }
        }
        for (uint32_t i = 0; i < ncol; i++) {
            if (col_fmt[i] == VK_FORMAT_UNDEFINED) continue;
            const fmt_t *f = fmt_of(col_fmt[i]); MTLRenderPipelineColorAttachmentDescriptor *ca = pd.colorAttachments[i];
            ca.pixelFormat = f ? f->pf : MTLPixelFormatInvalid;
            if (cb && cb->pAttachments && i < cb->attachmentCount) {
                const VkPipelineColorBlendAttachmentState *b = &cb->pAttachments[cb->attachmentCount > 1 ? i : 0];
                ca.writeMask = write_mask(b->colorWriteMask);
                /* r193 (02-3): bits/factores/ops invalidos caian a
                 * One/Add y los bits de mascara se tiraban, en silencio. */
                if ((b->colorWriteMask & ~0xfu) || (unsigned)b->srcColorBlendFactor > 18 || (unsigned)b->dstColorBlendFactor > 18 || (unsigned)b->srcAlphaBlendFactor > 18 || (unsigned)b->dstAlphaBlendFactor > 18 || b->colorBlendOp < VK_BLEND_OP_ADD || b->colorBlendOp > VK_BLEND_OP_MAX || b->alphaBlendOp < VK_BLEND_OP_ADD || b->alphaBlendOp > VK_BLEND_OP_MAX)
                    RED1("pipeline blend state mask %#x factors %d/%d/%d/%d ops %d/%d invalid (drawn one/add)", b->colorWriteMask, b->srcColorBlendFactor, b->dstColorBlendFactor, b->srcAlphaBlendFactor, b->dstAlphaBlendFactor, b->colorBlendOp, b->alphaBlendOp);
                if (b->blendEnable && !(cb->logicOpEnable) && f && f->kind == K_COLOR) {   /* r63: con logicOpEnable Vulkan ignora el blending; se mezclaba además de no aplicar la lógica */
                    ca.blendingEnabled = YES;
                    ca.sourceRGBBlendFactor = blend_f(b->srcColorBlendFactor); ca.destinationRGBBlendFactor = blend_f(b->dstColorBlendFactor);
                    ca.rgbBlendOperation = (MTLBlendOperation)(b->colorBlendOp >= VK_BLEND_OP_ADD && b->colorBlendOp <= VK_BLEND_OP_MAX ? b->colorBlendOp : VK_BLEND_OP_ADD);   /* r123 (02-10) */   /* r47: blend_f acotaba el factor, no la operación */
                    ca.sourceAlphaBlendFactor = blend_f(b->srcAlphaBlendFactor); ca.destinationAlphaBlendFactor = blend_f(b->dstAlphaBlendFactor);
                    ca.alphaBlendOperation = (MTLBlendOperation)(b->alphaBlendOp >= VK_BLEND_OP_ADD && b->alphaBlendOp <= VK_BLEND_OP_MAX ? b->alphaBlendOp : VK_BLEND_OP_ADD);   /* r123 (02-10) */
                }
            }
        }
        /* r190 (02-2): blendConstants estaticas NaN/infinitas
         * llegaban crudas a setBlendColor. r194 (02-4): el
         * recorte a [0,1] es de GL, no de Vulkan: con attachment
         * float no hay clamp (spec 33.1) y una constante 2 o
         * negativa se servia como 1/0 en silencio. Finito tal
         * cual; NaN/infinito a 0, como antes. */
        if (cb) for (int i = 0; i < 4; i++) p->blend[i] = fin_fl(cb->blendConstants[i]) ? cb->blendConstants[i] : 0;
        p->has_depth = fmt_has_depth(df); p->has_stencil = fmt_has_stencil(sf);
        if (p->has_depth) pd.depthAttachmentPixelFormat = df->pf;
        if (p->has_stencil) pd.stencilAttachmentPixelFormat = sf->pf;
        p->db_ok = p->has_depth && !(rs && rs->rasterizerDiscardEnable);
        if (p->dyn_db) { p->dbk = DBND_OFF; p->db[0] = 0; p->db[1] = 1; }   // Vulkan ignores static min/maxDepthBounds when dynamic
        const VkPipelineDepthStencilStateCreateInfo *ds = ci->pDepthStencilState;
        if ((p->has_depth || p->has_stencil) && ds) {
            p->dtest = ds->depthTestEnable != 0; p->dwrite = ds->depthWriteEnable != 0;
            if (ds->depthCompareOp < VK_COMPARE_OP_NEVER || ds->depthCompareOp > VK_COMPARE_OP_ALWAYS) RED1("pipeline depthCompareOp %d invalid (drawn always)", ds->depthCompareOp);   /* r193 (02-3) */
            p->dcmp = (MTLCompareFunction)(ds->depthCompareOp >= VK_COMPARE_OP_NEVER && ds->depthCompareOp <= VK_COMPARE_OP_ALWAYS ? ds->depthCompareOp : VK_COMPARE_OP_ALWAYS);   /* r123 (02-10) */   /* r47 */
            p->stencil = ds->stencilTestEnable != 0; p->sf = ds->front; p->sb = ds->back; p->sref_f = ds->front.reference; p->sref_b = ds->back.reference;
            MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
            /* r63: depthWriteEnable es independiente de depthTestEnable en Vulkan (sin test se escribe con compare ALWAYS, p. ej. prepass de profundidad); se exigía dtest y no se escribía nada. GL sí exige el test, por eso su gemelo no cambia. */
            if (p->has_depth && (p->dtest || p->dwrite)) { dd.depthCompareFunction = p->dtest ? p->dcmp : MTLCompareFunctionAlways; dd.depthWriteEnabled = p->dwrite != 0; }
            if (p->has_stencil && p->stencil) { dd.frontFaceStencil = stencil_d(&ds->front); dd.backFaceStencil = stencil_d(&ds->back); }
            // Depth bounds test (nvn_dbnd.h): static bounds are resolved here; dynamic bounds (VK_DYNAMIC_STATE_DEPTH_BOUNDS) are resolved in pre_draw from vkCmdSetDepthBounds.
            // Without a depth format, or with rasterization off, it has nothing to test
            if (p->db_ok) {
                if (ds->depthBoundsTestEnable) p->db_en = 1;
                if (!p->dyn_db && (ds->depthBoundsTestEnable || (p->eds & EDS_DB_EN)))
                    p->dbk = dbnd_resolve(1, ds->minDepthBounds, ds->maxDepthBounds, p->db);
            }
            p->dss = [g_dev newDepthStencilStateWithDescriptor:dd];
            /* r230 (02-7): nil caia a g_dss_off en el draw:
             * pipeline «creado» sin depth/stencil en silencio.
             * Se rechaza como el ab_init fallido de abajo. */
            if (!p->dss) RED8("graphics pipeline %s refused: no depth / stencil state", keys);
        } else p->dss = g_dss_off;
        const VkPipelineViewportStateCreateInfo *vs = ci->pViewportState;
        uint32_t vp_cnt = (p->eds & EDS_VP_COUNT) ? 0 : (vs && vs->viewportCount ? vs->viewportCount : 0);
        uint32_t sc_cnt = (p->eds & EDS_SC_COUNT) ? 0 : (vs && vs->scissorCount ? vs->scissorCount : 0);
        uint32_t max_vp = max_viewports();
        if (vp_cnt > max_vp || sc_cnt > max_vp || (vp_cnt && sc_cnt && vp_cnt != sc_cnt)) {
            RED8("pipeline %s has unsupported viewport/scissor counts %u/%u", keys, vp_cnt, sc_cnt);
            return p;
        }
        /* r189 (02-1): el viewport/scissor estatico se copiaba sin
         * validar (vp_of solo sanea NaN/inf) y llegaba crudo a
         * setViewport/setScissorRect, mientras el camino dinamico
         * ya lo rechazaba (r119-r122). Solo se valida lo que se usa:
         * con estado dinamico Vulkan ignora estos punteros. */
        if (!dyn_vp && vs && vs->pViewports && vp_cnt && !viewport_ok(vs->pViewports, vp_cnt)) {
            RED8("pipeline %s has unsupported static viewport values", keys);
            return p;
        }
        if (!dyn_sc && vs && vs->pScissors && sc_cnt && !scissor_ok(vs->pScissors, sc_cnt)) {
            RED8("pipeline %s has unsupported static scissor values", keys);
            return p;
        }
        p->nviewport = vp_cnt ? vp_cnt : sc_cnt ? sc_cnt : 1;
        if (!dyn_vp && vs && vs->pViewports && vp_cnt) {
            p->vp = p->nviewport == 1 ? &p->vp0 : zalloc(p->nviewport * sizeof *p->vp);
            for (uint32_t i = 0; i < p->nviewport; i++) p->vp[i] = vp_of(&vs->pViewports[i]);
        }
        if (!dyn_sc && vs && vs->pScissors && sc_cnt) {
            p->sc = p->nviewport == 1 ? &p->sc0 : zalloc(p->nviewport * sizeof *p->sc);
            memcpy(p->sc, vs->pScissors, p->nviewport * sizeof *p->sc);
        }
        NSError *err = nil;
        if (geom) {
            MTLMeshRenderPipelineDescriptor *mpd = [MTLMeshRenderPipelineDescriptor new];
            mpd.meshFunction = geom_mesh_fn;
            mpd.fragmentFunction = pd.rasterizationEnabled ? pd.fragmentFunction : nil;
            mpd.rasterSampleCount = samples;   /* r179 (02-6) */
            mpd.alphaToCoverageEnabled = pd.alphaToCoverageEnabled;
            mpd.alphaToOneEnabled = pd.alphaToOneEnabled;
            for (int i = 0; i < 8; i++) mpd.colorAttachments[i] = pd.colorAttachments[i];
            mpd.depthAttachmentPixelFormat = pd.depthAttachmentPixelFormat;
            mpd.stencilAttachmentPixelFormat = pd.stencilAttachmentPixelFormat;
            p->pso = [g_dev newRenderPipelineStateWithMeshDescriptor:mpd options:MTLPipelineOptionNone reflection:NULL error:&err];
        } else {
            p->pso = [g_dev newRenderPipelineStateWithDescriptor:pd error:&err];
        }
        if (!p->pso) { static _Atomic int n; if (atomic_load(&n) < 20 && atomic_fetch_add(&n, 1) < 20)   /* r162 (02-4): contador plano sin cota por fallo (envolvia y resucitaba el log; idem copia/handler) */ LOG("[vk] [RED] cannot build the pipeline (%s): %s", keys, err.localizedDescription.UTF8String ?: "no error given");   /* r201 (03-3) */ }
        else if (!p->dss || (geom && (!ab_init(p, ST_TESS_VERT, geom_vtx_fn, p->vs) || !ab_init(p, ST_GEOM, geom_mesh_fn, p->gs))) ||
                 (!tess && !geom && !ab_init(p, ST_VERT, pd.vertexFunction, p->vs)) || !ab_init(p, ST_FRAG, pd.fragmentFunction, p->fs)) {
            p->pso = nil; ab_free(p); RED8("graphics pipeline %s refused: %s", keys, p->dss ? "argument-buffer initialization failed" : "no depth / stencil state");   /* r230 (02-7) */
        } else {
            g_n_pso++;
            if (geom_vp) OLOG("geometry viewport pipeline %s uses location %d and %u viewport(s)", keys, geom_vp - 1, p->nviewport);
        }
    }
    return p;
}
VKB(vkCreateGraphicsPipelines, VkResult, VkDevice d, VkPipelineCache c, uint32_t n, const VkGraphicsPipelineCreateInfo *ci, const VkAllocationCallbacks *a, VkPipeline *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *ci,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(r132_bytes(n,sizeof *out,1<<20)); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 for (uint32_t r132_i=0;ci&&r132_i<n;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(ci[r132_i].pNext),0)) return VK_ERROR_INITIALIZATION_FAILED;
 for (uint32_t r132_i=0;ci&&r132_i<n;r132_i++) { VkPipelineShaderStageCreateInfo *r132_st=NULL; uint32_t r132_ns=0;
  r132_st=(VkPipelineShaderStageCreateInfo*)ci[r132_i].pStages; r132_ns=ci[r132_i].stageCount;
  if (!(r132_list_add(&r132_l,(void**)&(ci[r132_i].pVertexInputState),sizeof(VkPipelineVertexInputStateCreateInfo),0)&&r132_list_add(&r132_l,(void**)&(ci[r132_i].pInputAssemblyState),sizeof(VkPipelineInputAssemblyStateCreateInfo),0)&&r132_list_add(&r132_l,(void**)&(ci[r132_i].pTessellationState),sizeof(VkPipelineTessellationStateCreateInfo),0)&&r132_list_add(&r132_l,(void**)&(ci[r132_i].pViewportState),sizeof(VkPipelineViewportStateCreateInfo),0)&&r132_list_add(&r132_l,(void**)&(ci[r132_i].pRasterizationState),sizeof(VkPipelineRasterizationStateCreateInfo),0)&&r132_list_add(&r132_l,(void**)&(ci[r132_i].pMultisampleState),sizeof(VkPipelineMultisampleStateCreateInfo),0)&&r132_list_add(&r132_l,(void**)&(ci[r132_i].pDepthStencilState),sizeof(VkPipelineDepthStencilStateCreateInfo),0)&&r132_list_add(&r132_l,(void**)&(ci[r132_i].pColorBlendState),sizeof(VkPipelineColorBlendStateCreateInfo),0)&&r132_list_add(&r132_l,(void**)&(ci[r132_i].pDynamicState),sizeof(VkPipelineDynamicStateCreateInfo),0))) return VK_ERROR_INITIALIZATION_FAILED;
  if (ci[r132_i].pVertexInputState&&!(r132_list_add_chain(&r132_l,(void**)&(ci[r132_i].pVertexInputState->pNext),0)&&(ci[r132_i].pVertexInputState->vertexBindingDescriptionCount<=64)&&r132_list_add(&r132_l,(void**)&(ci[r132_i].pVertexInputState->pVertexBindingDescriptions),(size_t)ci[r132_i].pVertexInputState->vertexBindingDescriptionCount*sizeof(VkVertexInputBindingDescription),0)&&(ci[r132_i].pVertexInputState->vertexAttributeDescriptionCount<=64)&&r132_list_add(&r132_l,(void**)&(ci[r132_i].pVertexInputState->pVertexAttributeDescriptions),(size_t)ci[r132_i].pVertexInputState->vertexAttributeDescriptionCount*sizeof(VkVertexInputAttributeDescription),0))) return VK_ERROR_INITIALIZATION_FAILED;
  if (ci[r132_i].pViewportState&&!(r132_list_add_chain(&r132_l,(void**)&(ci[r132_i].pViewportState->pNext),0)&&(ci[r132_i].pViewportState->viewportCount<=64)&&r132_list_add(&r132_l,(void**)&(ci[r132_i].pViewportState->pViewports),(size_t)ci[r132_i].pViewportState->viewportCount*sizeof(VkViewport),0)&&(ci[r132_i].pViewportState->scissorCount<=64)&&r132_list_add(&r132_l,(void**)&(ci[r132_i].pViewportState->pScissors),(size_t)ci[r132_i].pViewportState->scissorCount*sizeof(VkRect2D),0))) return VK_ERROR_INITIALIZATION_FAILED;
  if (ci[r132_i].pMultisampleState&&!(r132_list_add_chain(&r132_l,(void**)&(ci[r132_i].pMultisampleState->pNext),0)&&r132_list_add(&r132_l,(void**)&(ci[r132_i].pMultisampleState->pSampleMask),sizeof(VkSampleMask),0))) return VK_ERROR_INITIALIZATION_FAILED;
  if (ci[r132_i].pColorBlendState&&!(r132_list_add_chain(&r132_l,(void**)&(ci[r132_i].pColorBlendState->pNext),0)&&(ci[r132_i].pColorBlendState->attachmentCount<=64)&&r132_list_add(&r132_l,(void**)&(ci[r132_i].pColorBlendState->pAttachments),(size_t)ci[r132_i].pColorBlendState->attachmentCount*sizeof(VkPipelineColorBlendAttachmentState),0))) return VK_ERROR_INITIALIZATION_FAILED;
  if (ci[r132_i].pDynamicState&&!(r132_list_add_chain(&r132_l,(void**)&(ci[r132_i].pDynamicState->pNext),0)&&(ci[r132_i].pDynamicState->dynamicStateCount<=64)&&r132_list_add(&r132_l,(void**)&(ci[r132_i].pDynamicState->pDynamicStates),(size_t)ci[r132_i].pDynamicState->dynamicStateCount*sizeof(VkDynamicState),0))) return VK_ERROR_INITIALIZATION_FAILED;
  if (ci[r132_i].pInputAssemblyState&&!r132_list_add_chain(&r132_l,(void**)&(ci[r132_i].pInputAssemblyState->pNext),0)) return VK_ERROR_INITIALIZATION_FAILED;
  if (ci[r132_i].pTessellationState&&!r132_list_add_chain(&r132_l,(void**)&(ci[r132_i].pTessellationState->pNext),0)) return VK_ERROR_INITIALIZATION_FAILED;
  if (ci[r132_i].pRasterizationState&&!r132_list_add_chain(&r132_l,(void**)&(ci[r132_i].pRasterizationState->pNext),0)) return VK_ERROR_INITIALIZATION_FAILED;
  if (ci[r132_i].pDepthStencilState&&!r132_list_add_chain(&r132_l,(void**)&(ci[r132_i].pDepthStencilState->pNext),0)) return VK_ERROR_INITIALIZATION_FAILED;
  if (r132_ns>64||!r132_list_add(&r132_l,(void**)&(ci[r132_i].pStages),(size_t)r132_ns*sizeof(VkPipelineShaderStageCreateInfo),0)) return VK_ERROR_INITIALIZATION_FAILED;
  r132_st=(VkPipelineShaderStageCreateInfo*)ci[r132_i].pStages;
  for (uint32_t r132_j=0;r132_st&&r132_j<r132_ns;r132_j++) { VkPipelineShaderStageCreateInfo *r132_sg=&r132_st[r132_j]; if (!(r132_list_add_chain(&r132_l,(void**)&(r132_sg->pNext),0)&&r132_list_add_str(&r132_l,&(r132_sg->pName),4096)&&r132_list_add(&r132_l,(void**)&(r132_sg->pSpecializationInfo),sizeof(VkSpecializationInfo),0))) return VK_ERROR_INITIALIZATION_FAILED;
   if (r132_sg->pSpecializationInfo&&!((r132_sg->pSpecializationInfo->mapEntryCount<=4096)&&r132_list_add(&r132_l,(void**)&(r132_sg->pSpecializationInfo->pMapEntries),(size_t)r132_sg->pSpecializationInfo->mapEntryCount*sizeof(VkSpecializationMapEntry),0)&&(r132_sg->pSpecializationInfo->dataSize<=(16u<<20))&&r132_list_add(&r132_l,(void**)&(r132_sg->pSpecializationInfo->pData),r132_sg->pSpecializationInfo->dataSize,0))) return VK_ERROR_INITIALIZATION_FAILED; } }

    (void)d; (void)a;
    if (c && !handle_kind_is(c, HK_PCACHE)) return VK_ERROR_INITIALIZATION_FAILED;   /* r221 (02-5): cache artesana; la nula es valida */
    if (n && (!ci || !out)) return VK_ERROR_INITIALIZATION_FAILED;   /* r107 (02-5) */
    if (!n || n > 65536) { RED8("create %u graphics pipelines", n); return VK_ERROR_OUT_OF_HOST_MEMORY; }  /* r42; r201 (02-8): createInfoCount 0 daba SUCCESS */
    dev_init();
    for (uint32_t i = 0; i < n; i++) out[i] = handle_live(pipe_make(&ci[i]), HK_PIPELINE);   // a pipeline Metal refuses is still handed out: its draws are skipped
    return VK_SUCCESS;
}
// A compute pipeline uses the shader's full local size; reducing it would change gl_LocalInvocationID.
static VkPipeline cpipe_make(const VkComputePipelineCreateInfo *ci) {
    VkPipeline p = zalloc(sizeof *p); p->compute_pipe = 1;
    if (ci->layout && !handle_kind_is(ci->layout, HK_PIPELAYOUT)) { RED8("compute pipeline with a forged or destroyed layout"); return p; }   /* r221 (02-5) */
    pipe_layout_hold(p, ci->layout);   /* r119 (02-1) */
    const VkPipelineShaderStageCreateInfo *st = &ci->stage; VkShaderModule m = st->module;
    if (!handle_kind_is(m, HK_SHADER)) { RED8("compute pipeline with no live module"); return p; }  /* r42; r221 (02-5) */
    strlcpy(p->keys, m->key, sizeof p->keys);
    const shinfo *si = shader_entry(m, st);
    id<MTLFunction> stage_fn = shader_function(m, si);
    if (st->stage != VK_SHADER_STAGE_COMPUTE_BIT || !stage_fn || !si || !si->comp) {
        RED8("compute pipeline: shader %s is not a compute shader of the library", m->key); return p;
    }
    p->cs = si; p->wg = MTLSizeMake(si->wg[0], si->wg[1], si->wg[2]);
    if (!argbuf_ok(p->cs)) {
        RED8("compute pipeline %s refused: argument buffers require Metal Tier2 (device %s)", m->key,
            g_ab_tier == MTLArgumentBuffersTier2 ? "Tier2" : "Tier1"); return p;
    }
    @autoreleasepool {
        id<MTLFunction> fn = spec_fn(shader_lib(m, si), stage_fn, st->pSpecializationInfo); NSError *err = nil;
        if (fn) p->cpso = [g_dev newComputePipelineStateWithFunction:fn error:&err];
        if (!p->cpso) { RED8("cannot build the compute pipeline (%s): %s", m->key, (err ? err.localizedDescription.UTF8String : NULL) ?: "no function"); return p; }
        NSUInteger n = p->wg.width * p->wg.height * p->wg.depth;
        if (n > p->cpso.maxTotalThreadsPerThreadgroup) {
            RED8("compute pipeline %s refused: local size %lux%lux%lu exceeds the %lu threads per threadgroup Metal allows", m->key,
                (unsigned long)p->wg.width, (unsigned long)p->wg.height, (unsigned long)p->wg.depth, (unsigned long)p->cpso.maxTotalThreadsPerThreadgroup);
            p->cpso = nil; return p;
        }
        if (!ab_init(p, ST_COMP, fn, p->cs)) { p->cpso = nil; ab_free(p); RED8("compute pipeline %s refused: argument-buffer initialization failed", m->key); return p; }
        g_n_pso++; OLOG("compute pipeline %s, local size %lux%lux%lu", m->key, (unsigned long)p->wg.width, (unsigned long)p->wg.height, (unsigned long)p->wg.depth);
    }
    return p;
}
VKB(vkCreateComputePipelines, VkResult, VkDevice d, VkPipelineCache c, uint32_t n, const VkComputePipelineCreateInfo *ci, const VkAllocationCallbacks *a, VkPipeline *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *ci,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(r132_bytes(n,sizeof *out,1<<20)); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 for (uint32_t r132_i=0;ci&&r132_i<n;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(ci[r132_i].pNext),0)) return VK_ERROR_INITIALIZATION_FAILED;
 for (uint32_t r132_i=0;ci&&r132_i<n;r132_i++) { VkPipelineShaderStageCreateInfo *r132_st=NULL; uint32_t r132_ns=0;
  r132_st=&ci[r132_i].stage; r132_ns=1;
  if (r132_ns>64||!1) return VK_ERROR_INITIALIZATION_FAILED;
  for (uint32_t r132_j=0;r132_st&&r132_j<r132_ns;r132_j++) { VkPipelineShaderStageCreateInfo *r132_sg=&r132_st[r132_j]; if (!(r132_list_add_chain(&r132_l,(void**)&(r132_sg->pNext),0)&&r132_list_add_str(&r132_l,&(r132_sg->pName),4096)&&r132_list_add(&r132_l,(void**)&(r132_sg->pSpecializationInfo),sizeof(VkSpecializationInfo),0))) return VK_ERROR_INITIALIZATION_FAILED;
   if (r132_sg->pSpecializationInfo&&!((r132_sg->pSpecializationInfo->mapEntryCount<=4096)&&r132_list_add(&r132_l,(void**)&(r132_sg->pSpecializationInfo->pMapEntries),(size_t)r132_sg->pSpecializationInfo->mapEntryCount*sizeof(VkSpecializationMapEntry),0)&&(r132_sg->pSpecializationInfo->dataSize<=(16u<<20))&&r132_list_add(&r132_l,(void**)&(r132_sg->pSpecializationInfo->pData),r132_sg->pSpecializationInfo->dataSize,0))) return VK_ERROR_INITIALIZATION_FAILED; } }

    (void)d; (void)a;
    if (c && !handle_kind_is(c, HK_PCACHE)) return VK_ERROR_INITIALIZATION_FAILED;   /* r221 (02-5): cache artesana; la nula es valida */
    if (!ci || !out) return VK_ERROR_INITIALIZATION_FAILED;   /* r107 (02-5); r201 (02-8): tambien con n 0 */
    if (!n || n > 65536) { RED8("create %u compute pipelines", n); return VK_ERROR_OUT_OF_HOST_MEMORY; }  /* r42; r201 (02-8) */
    dev_init();
    for (uint32_t i = 0; i < n; i++) out[i] = handle_live(cpipe_make(&ci[i]), HK_PIPELINE);   // as for graphics: a pipeline Metal refuses is handed out, and its dispatches are skipped
    return VK_SUCCESS;
}
VKB(vkDestroyPipeline, void, VkDevice d, VkPipeline p, const VkAllocationCallbacks *a) {
    (void)d; (void)a;
    if (!handle_claim(p, HK_PIPELINE)) return;   /* r155 (02-4) */
    p->pso = nil; p->dss = nil; p->cpso = nil; p->dss_dyn = nil; ab_free(p);
    p->tess_control = nil;
    for (int i = 0; i < 3; i++) p->tess_vertex[i] = nil;
    for (uint32_t i = 0; i < p->nset; i++) dsl_put(p->set[i]);
    if (p->nviewport > 1) { free(p->vp); free(p->sc); }
    handle_quarantine(p);
}

// ---------- Command buffers: recording ----------
enum { C_BRP = 1, C_BREND, C_ERP, C_PIPE, C_SETS, C_VB, C_IB, C_VP, C_SC, C_DRAWI, C_COPYB, C_COPYB2I, C_DRAW, C_PUSH, C_COPYI, C_COPYI2B, C_QRESET, C_QTS, C_QBEGIN, C_QEND, C_CLEARI, C_STENCIL,
       C_DISPATCH, C_DYN, C_DRAWIND, C_FILL, C_UPDATE, C_RESOLVE, C_BLIT, C_EV, C_EXEC, C_QCOPY, C_CLEARA, C_BARRIER, C_VPC, C_SCC, C_EDS, C_EVWAIT };   /* r108 (02-9) */
typedef struct { uint32_t op, size; } chdr;
typedef struct { VkRenderPass rp; VkFramebuffer fb; VkRect2D area; uint32_t nclear; VkClearValue clear[]; } c_brp;
typedef struct {
    VkImageView view, resolve;
    VkResolveModeFlagBits resolve_mode;
    VkAttachmentLoadOp load;
    VkAttachmentStoreOp store;
    VkClearValue clear;
} rend_att;
typedef struct {
    VkRenderingFlags flags;
    VkRect2D area;
    uint32_t layers, ncol;
    int has_depth, has_stencil;
    rend_att col[8], depth, stencil;
} c_brend;
typedef struct { VkPipeline p; int compute; } c_pipe;
typedef struct { uint32_t first, n, ndyn; int compute; VkDescriptorSet s[8]; uint64_t compat[8]; uint32_t dyn[]; } c_sets;
typedef struct { uint32_t first, n; VkBuffer b[14]; VkDeviceSize o[14]; VkDeviceSize s[14]; uint32_t smask; } c_vb;   // s/smask: strides from vkCmdBindVertexBuffers2EXT
typedef struct { VkBuffer b; VkDeviceSize o; VkIndexType t; } c_ib;
typedef struct { uint32_t first, n; VkViewport v[]; } c_vp;
typedef struct { uint32_t first, n; VkRect2D r[]; } c_sc;
typedef struct { uint32_t what, a, b, c, d, e; } c_eds;   // VK_EXT_extended_dynamic_state setters (what = EDS_*)
typedef struct { uint32_t count, inst, first; int32_t voff; uint32_t first_inst; } c_drawi;
typedef struct { VkBuffer src, dst; uint32_t n; VkBufferCopy r[]; } c_copyb;
typedef struct { VkBuffer src; VkImage dst; uint32_t n; VkBufferImageCopy r[]; } c_copyb2i;
typedef struct { uint32_t count, inst, first, first_inst; } c_draw;
typedef struct { uint32_t off, size; VkShaderStageFlags stages; uint8_t data[]; } c_push;
typedef struct { VkImage src, dst; uint32_t n; VkImageCopy r[]; } c_copyi;
typedef struct { VkImage src; VkBuffer dst; uint32_t n; VkBufferImageCopy r[]; } c_copyi2b;
typedef struct { VkQueryPool q; uint32_t first, n; VkPipelineStageFlagBits stage; } c_query;
typedef struct { int what; VkStencilFaceFlags faces; uint32_t v; } c_stencil;   // what: 0 compare mask, 1 write mask, 2 reference
typedef struct { VkImage im; int ds; VkClearValue v; uint32_t n; VkImageSubresourceRange r[]; } c_cleari;   // vkCmdClearColorImage / vkCmdClearDepthStencilImage
typedef struct { int what; float v[4]; } c_dyn;   // what: 0 blend constants, 1 depth bias (constant factor, clamp, slope factor)
typedef struct { VkBuffer b; VkDeviceSize o; uint32_t count, stride; int indexed; } c_drawind;   // Vk(DrawIndexed)IndirectCommand has the layout of Metal's indirect arguments
typedef struct { VkBuffer dst; VkDeviceSize off, size; uint32_t data; } c_fill;
typedef struct { VkBuffer dst; VkDeviceSize off; uint32_t size; uint8_t data[]; } c_update;
typedef struct { uint32_t x, y, z; VkBuffer b; VkDeviceSize o; } c_dispatch;   // b: VkDispatchIndirectCommand buffer, NULL for direct dispatch
typedef struct { VkImage src, dst; uint32_t n; VkImageResolve r[]; } c_resolve;
typedef struct { VkImage src, dst; VkFilter filter; uint32_t n; VkImageBlit r[]; } c_blit;
typedef struct { VkEvent e; int set; } c_ev;
typedef struct { uint32_t n; VkEvent e[]; } c_evwait;   /* r108 (02-9) */
typedef struct { uint32_t n; VkCommandBuffer cb[]; } c_exec;   // vkCmdExecuteCommands: secondary command buffers, replayed in place
typedef struct { VkQueryPool q; uint32_t first, n; VkBuffer dst; VkDeviceSize off, stride; VkQueryResultFlags fl; } c_qcopy;
typedef struct { uint32_t n, rects; VkClearAttachment attachments[]; } c_cleara;
static int cb_is_live(VkCommandBuffer cb);   /* r111 (02-6): definido con el registro de vivos */
/* r217 (03-1): el sumidero de rec() era una asignacion nueva por
 * comando descartado (cb nulo/liberado o sin memoria al crecer) que
 * nadie liberaba: repetir el comando fugaba sz cada vez. Todos los
 * llamantes escriben el registro al momento y no guardan el puntero,
 * asi que un sumidero por hilo reutilizable basta; se pone a cero
 * como hacia el anterior. Si ni el sumidero cabe, es el mismo OOM
 * fatal que ya tenia el camino. */
static void *rec_sink(size_t sz) {
    static __thread void *sink; static __thread size_t cap;
    size_t need = sz ? sz : 8;
    if (need > cap) {
        void *q = realloc(sink, need);
        if (!q) die("[vk] command sink out of memory %zu", need);
        sink = q; cap = need;
    }
    memset(sink, 0, need);
    return sink;
}
static void *rec(VkCommandBuffer cb, uint32_t op, size_t sz) {
    /* sz viene de conteos guest (regiones): sin cota, need y el doblado de
     * capacidad envolvían, realloc daba un buffer corto y el memcpy del
     * llamante escribía fuera. h->size además es uint32. */
    if (sz > (size_t)1 << 28) die("[vk] command record too large %zu", sz);
    /* r108 (02-1): cb nulo ya no aborta; los vkCmd* descartan antes de
     * rec() y esto es solo el sumidero inalcanzable para que un camino
     * olvidado escriba en memoria propia y no tumbe el host. */
    if (!cb) { RED1("a command recorded with no command buffer"); return rec_sink(sz); }
    /* r111 (02-6): grabar en un cb ya liberado (registro r110) era
     * UAF en cb->n/buf; se descarta en el sumidero como el nulo. */
    if (!cb_is_live(cb)) { RED1("a command recorded into a freed command buffer"); return rec_sink(sz); }
    size_t need = (sizeof(chdr) + sz + 7) & ~(size_t)7;
    if (cb->n + need > cb->cap) {
        size_t c = cb->cap ? cb->cap * 2 : 4096; while (c < cb->n + need) c *= 2;
        uint8_t *q = realloc(cb->buf, c);
        /* r157 (02-8): die() por OOM al crecer el command buffer
         * (conteo de comandos guest); el comando va al sumidero
         * como el cb nulo/liberado y se pierde, sin tumbar el host.
         * El sumidero se reutiliza por hilo (r217 03-1). */
        if (!q) { RED1("out of command buffer memory %zu: command dropped", c); return rec_sink(sz); }
        cb->buf = q; cb->cap = c;
    }
    chdr *h = (chdr *)(cb->buf + cb->n); h->op = op; h->size = (uint32_t)need; cb->n += need;
    return h + 1;
}
/* r110 (02-8): registro de command buffers vivos, como el de sets:
 * liberar el mismo dos veces (o tras destruir el pool) era doble free. */
static pthread_mutex_t g_cbs_mu = PTHREAD_MUTEX_INITIALIZER; static CFMutableSetRef g_cbs;
static void cb_live_add(VkCommandBuffer cb) {
    pthread_mutex_lock(&g_cbs_mu);
    if (!g_cbs) g_cbs = CFSetCreateMutable(NULL, 0, NULL);
    CFSetAddValue(g_cbs, cb);
    pthread_mutex_unlock(&g_cbs_mu);
}
static int cb_is_live(VkCommandBuffer cb) {   /* r111 (02-6) */
    pthread_mutex_lock(&g_cbs_mu);
    int ok = g_cbs && CFSetContainsValue(g_cbs, cb);
    pthread_mutex_unlock(&g_cbs_mu);
    return ok;
}
static int cb_live_claim(VkCommandBuffer cb) {   /* 1 si era vivo y queda reclamado */
    pthread_mutex_lock(&g_cbs_mu);
    int ok = g_cbs && CFSetContainsValue(g_cbs, cb);
    if (ok) CFSetRemoveValue(g_cbs, cb);
    pthread_mutex_unlock(&g_cbs_mu);
    return ok;
}
VK(vkCreateCommandPool, VkResult, VkDevice d, const VkCommandPoolCreateInfo *ci, const VkAllocationCallbacks *a, VkCommandPool *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    (void)d; (void)a;
    /* r112 (02-7): ci nulo y una familia distinta de la unica
     * anunciada creaban el pool igual. */
    if (!ci || !out || ci->queueFamilyIndex != 0 || (ci->flags & ~(VK_COMMAND_POOL_CREATE_TRANSIENT_BIT | VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT))) return VK_ERROR_INITIALIZATION_FAILED;   /* r113 (02-9): flags protected/ajenos */
    *out = handle_live(zalloc(sizeof **out), HK_CPOOL); return VK_SUCCESS;   /* r106 (02-8) */
}
static void cb_reset(VkCommandBuffer cb) {
    while (cb->pushes) {
        push_set *push = cb->pushes; cb->pushes = push->next;
        /* r256 (03-2): la cuota global que el push reclamo al
         * grabarse se devuelve aqui, como set_free con los del pool */
        atomic_fetch_sub(&g_desc_sets_live, 1);
        atomic_fetch_sub(&g_desc_live, push->set.L->total);
        set_live(&push->set, 0);   /* r111 (02-7) */
        set_release_contents(&push->set); handle_quarantine(push);   /* r222 (02-7): el set push vive dentro */
    }
    memset(cb->sets, 0, sizeof cb->sets);
    cb->n = 0;
}
static void cb_dispose(VkCommandBuffer cb) {
    cb_reset(cb); free(cb->buf); handle_quarantine(cb);   /* r222 (02-7): grabado en un C_EXEC y liberado */
}
static void cb_free(VkCommandBuffer cb) {
    if (!cb_live_claim(cb)) return;   /* r110 (02-8): ya liberado */
    VkCommandPool p = cb->pool;
    if (cb->prev) cb->prev->next = cb->next; else p->cbs = cb->next;
    if (cb->next) cb->next->prev = cb->prev;
    cb_dispose(cb);
}
VK(vkDestroyCommandPool, void, VkDevice d, VkCommandPool p, const VkAllocationCallbacks *a) {
    (void)d; (void)a;
    if (!handle_claim(p, HK_CPOOL)) return;   /* r155 (02-3) */
    for (VkCommandBuffer cb = p->cbs, next; cb; cb = next) {
        next = cb->next;
        cb_live_claim(cb);   /* r110 (02-8) */
        cb_dispose(cb);
    }
    handle_quarantine(p);
}
VK(vkResetCommandPool, VkResult, VkDevice d, VkCommandPool p, VkCommandPoolResetFlags f) { (void)d; if (!handle_kind_is(p, HK_CPOOL) || (f & ~VK_COMMAND_POOL_RESET_RELEASE_RESOURCES_BIT)) return VK_ERROR_INITIALIZATION_FAILED;   /* r221 (02-6) */   /* r107 (02-6); r113 (02-9) */ for (VkCommandBuffer c = p->cbs; c; c = c->next) cb_reset(c); return VK_SUCCESS; }
VK(vkAllocateCommandBuffers, VkResult, VkDevice d, const VkCommandBufferAllocateInfo *ai, VkCommandBuffer *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ai); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ai, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ai = (__typeof__(ai))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(ai?r132_bytes(ai->commandBufferCount,sizeof *out,1<<20):0); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ai||(r132_list_add_chain(&r132_l,(void**)&(ai->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    (void)d; if (!ai || (ai->commandBufferCount && !out)) return VK_ERROR_INITIALIZATION_FAILED;   /* r107 (02-6) */
    /* r123 (02-6): count 0 o pool nulo con count 0 daban SUCCESS
     * (ningun buffer, sin decirlo); como el resto de asignaciones. */
    if (!ai->commandBufferCount || !handle_kind_is(ai->commandPool, HK_CPOOL)) return VK_ERROR_INITIALIZATION_FAILED;   /* r221 (02-6) */
    if (ai->commandBufferCount > 65536) { RED8("allocate %u command buffers", ai->commandBufferCount); return VK_ERROR_OUT_OF_HOST_MEMORY; }  /* r42 */
    if (ai->level < VK_COMMAND_BUFFER_LEVEL_PRIMARY || ai->level > VK_COMMAND_BUFFER_LEVEL_SECONDARY) return VK_ERROR_INITIALIZATION_FAILED;   /* r112 (02-7); r124 (02-10): nivel negativo como primario */
    // secondary command buffers are recorded alike and replayed where vkCmdExecuteCommands names them
    for (uint32_t i = 0; i < ai->commandBufferCount; i++) {
        VkCommandBuffer cb = zalloc(sizeof *cb); cb->pool = ai->commandPool; cb->level = ai->level;   /* r116 (02-5) */
        cb->next = cb->pool->cbs; if (cb->next) cb->next->prev = cb; cb->pool->cbs = cb;
        cb_live_add(cb);   /* r110 (02-8) */
        out[i] = cb;
    }
    return VK_SUCCESS;
}
VK(vkFreeCommandBuffers, void, VkDevice d, VkCommandPool p, uint32_t n, const VkCommandBuffer *cbs) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *cbs,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, cbs, (size_t)r132_n0)) return; }
 cbs = (__typeof__(cbs))r132_s0.host;
 (void)d; if (!n) { RED1("vkFreeCommandBuffers with no buffers"); return; }   /* r199 (02-7) */
 if (n && !cbs) return;   /* r107 (02-6) */ if (n > (1u << 20)) { RED1("vkFreeCommandBuffers with %u buffers", n); n = 1u << 20; }
    /* r123 (02-5): el pool se ignoraba (gemelo de descriptor sets
     * r122 (02-6)): liberar por otro pool liberaba igual. Un buffer
     * ya ido se sigue ignorando (cb_free reclama el vivo). */
    for (uint32_t i = 0; i < n; i++) if (cbs[i]) {
        if (cb_is_live(cbs[i]) && cbs[i]->pool != p) { RED1("vkFreeCommandBuffers of a buffer from another pool"); continue; }
        cb_free(cbs[i]);
    } }  /* r42 */
VK(vkBeginCommandBuffer, VkResult, VkCommandBuffer cb, const VkCommandBufferBeginInfo *bi) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *bi); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, bi, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 bi = (__typeof__(bi))r132_s0.host;
 if (!(!bi||(r132_list_add_chain(&r132_l,(void**)&(bi->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!bi||(r132_list_add(&r132_l,(void**)&(bi->pInheritanceInfo),sizeof(VkCommandBufferInheritanceInfo),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!bi||(!bi->pInheritanceInfo||r132_list_add_chain(&r132_l,(void**)&(bi->pInheritanceInfo->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    if (!cb || !cb_is_live(cb)) return VK_ERROR_INITIALIZATION_FAILED;   /* r107 (02-6); r111 (02-6): liberado */
    /* r116 (02-4): bi se ignoraba entero: nulo daba SUCCESS, flags
     * ajenos se aceptaban y la herencia de un secundario se descartaba
     * sin avisar. */
    if (!bi || (bi->flags & ~(VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT | VK_COMMAND_BUFFER_USAGE_RENDER_PASS_CONTINUE_BIT | VK_COMMAND_BUFFER_USAGE_SIMULTANEOUS_USE_BIT)))
        return VK_ERROR_INITIALIZATION_FAILED;
    if (bi->flags & VK_COMMAND_BUFFER_USAGE_RENDER_PASS_CONTINUE_BIT)
        RED1("vkBeginCommandBuffer RENDER_PASS_CONTINUE: the secondary does not continue the render pass it was recorded for");
    if (bi->pInheritanceInfo && (bi->pInheritanceInfo->occlusionQueryEnable || bi->pInheritanceInfo->pipelineStatistics))
        RED1("vkBeginCommandBuffer inheritance occlusionQueryEnable %u pipelineStatistics %#x not implemented", bi->pInheritanceInfo->occlusionQueryEnable, bi->pInheritanceInfo->pipelineStatistics);
    cb_reset(cb); return VK_SUCCESS;
}
VK(vkEndCommandBuffer, VkResult, VkCommandBuffer cb) { return cb && cb_is_live(cb) ? VK_SUCCESS : VK_ERROR_INITIALIZATION_FAILED; }   /* r111 (02-6) */
VK(vkResetCommandBuffer, VkResult, VkCommandBuffer cb, VkCommandBufferResetFlags f) { if (!cb || !cb_is_live(cb) || (f & ~VK_COMMAND_BUFFER_RESET_RELEASE_RESOURCES_BIT)) return VK_ERROR_INITIALIZATION_FAILED;   /* r107 (02-6); r111 (02-6); r113 (02-9) */ cb_reset(cb); return VK_SUCCESS; }
/* r121 (02-7): offset negativo o extent pasado de lo anunciado
 * (16384) se grababa y el replay lo recortaba a su manera. */
static int render_area_ok(VkRect2D a) {
    return a.offset.x >= 0 && a.offset.y >= 0 && a.extent.width && a.extent.width <= 16384 &&
           a.extent.height && a.extent.height <= 16384;
}
VK(vkCmdBeginRenderPass, void, VkCommandBuffer cb, const VkRenderPassBeginInfo *bi, VkSubpassContents sc) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *bi); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, bi, (size_t)r132_n0)) return; }
 bi = (__typeof__(bi))r132_s0.host;
 if (!(!bi||(r132_list_add_chain(&r132_l,(void**)&(bi->pNext),0)))) return;
 if (!(!bi||(((bi->clearValueCount)<=64)&&r132_list_add(&r132_l,(void**)&(bi->pClearValues),(size_t)(bi->clearValueCount)*sizeof(VkClearValue),0)))) return;
 if (!cb) { RED1("vkCmdBeginRenderPass with no command buffer"); return; }   /* r108 (02-1) */
    if (!bi || (bi->clearValueCount && !bi->pClearValues)) { RED1("vkCmdBeginRenderPass without begin info or clear values"); return; }   /* r107 (02-7) */
    /* r115 (02-8): mas de 16 clear values se truncaban en silencio y
     * un subpass contents fuera de inline/secondary se ignoraba, como
     * el limite de 8 colores de BeginRendering avisa. */
    if (bi->clearValueCount > 16) RED1("vkCmdBeginRenderPass with %u clear values (limit 16)", bi->clearValueCount);
    /* r199 (02-9): contents invalido solo dejaba RED y el
     * pase se grababa igual; sin saber si el guest dibuja
     * inline o por secundarios, no se abre el pase. */
    if ((uint32_t)sc > VK_SUBPASS_CONTENTS_SECONDARY_COMMAND_BUFFERS) { RED1("vkCmdBeginRenderPass subpass contents %d invalid", sc); return; }
    /* r118 (02-4): renderPass/framebuffer nulos o area vacia se
     * grababan y el replay los rechazaba (o abria un pase de 0x0) sin
     * que el guest lo supiera al grabar, como las copias tras r116. */
    if (!handle_kind_is(bi->renderPass, HK_RENDERPASS) || !handle_kind_is(bi->framebuffer, HK_FRAMEBUFFER) || !render_area_ok(bi->renderArea))   /* r221 (02-6) */ { RED1("vkCmdBeginRenderPass without render pass, framebuffer or render area"); return; }   /* r121 (02-7) */
    /* r122 (02-4): el area podia salir del framebuffer y el
     * framebuffer ser de otro render pass (otro numero de
     * attachments): el replay lo recortaba o leia vistas de mas. */
    if (bi->framebuffer->n != bi->renderPass->natt ||
        (uint32_t)bi->renderArea.offset.x + bi->renderArea.extent.width > bi->framebuffer->w ||
        (uint32_t)bi->renderArea.offset.y + bi->renderArea.extent.height > bi->framebuffer->h) {
        RED1("vkCmdBeginRenderPass render area or framebuffer attachments outside its framebuffer"); return; }
    uint32_t nc = umin(bi->clearValueCount, 16);
    c_brp *c = rec(cb, C_BRP, sizeof *c + nc * sizeof(VkClearValue));
    c->rp = bi->renderPass; c->fb = bi->framebuffer; c->area = bi->renderArea; c->nclear = nc;
    if (nc) memcpy(c->clear, bi->pClearValues, nc * sizeof(VkClearValue));
}
VK(vkCmdEndRenderPass, void, VkCommandBuffer cb) { if (!cb) { RED1("vkCmdEndRenderPass with no command buffer"); return; }   /* r108 (02-1) */ rec(cb, C_ERP, 0); }
static rend_att copy_rend_att(const VkRenderingAttachmentInfo *a) {
    /* r221 (02-6): una vista artesana no entra en el comando grabado */
    return (rend_att){handle_kind_is(a->imageView, HK_IMAGEVIEW) ? a->imageView : NULL,
                      handle_kind_is(a->resolveImageView, HK_IMAGEVIEW) ? a->resolveImageView : NULL,
                      a->resolveMode, a->loadOp, a->storeOp, a->clearValue};
}
VK(vkCmdBeginRendering, void, VkCommandBuffer cb, const VkRenderingInfo *ri) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ri); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ri, (size_t)r132_n0)) return; }
 ri = (__typeof__(ri))r132_s0.host;
 if (!(!ri||(r132_list_add_chain(&r132_l,(void**)&(ri->pNext),0)))) return;
 if (!(!ri||(((ri->colorAttachmentCount)<=64)&&r132_list_add(&r132_l,(void**)&(ri->pColorAttachments),(size_t)(ri->colorAttachmentCount)*sizeof(VkRenderingAttachmentInfo),0)))) return;
 for (uint32_t r132_i=0;ri&&ri->pColorAttachments&&r132_i<ri->colorAttachmentCount;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(ri->pColorAttachments[r132_i].pNext),0)) return;
 if (!(!ri||(r132_list_add(&r132_l,(void**)&(ri->pDepthAttachment),sizeof(VkRenderingAttachmentInfo),0)&&r132_list_add(&r132_l,(void**)&(ri->pStencilAttachment),sizeof(VkRenderingAttachmentInfo),0)))) return;
 if (!(!ri||((!ri->pDepthAttachment||r132_list_add_chain(&r132_l,(void**)&(ri->pDepthAttachment->pNext),0))&&(!ri->pStencilAttachment||r132_list_add_chain(&r132_l,(void**)&(ri->pStencilAttachment->pNext),0))))) return;
 if (!cb) { RED1("vkCmdBeginRendering with no command buffer"); return; }   /* r108 (02-1) */
    if (!ri || (ri->colorAttachmentCount && !ri->pColorAttachments)) { RED1("vkCmdBeginRendering without rendering info or colour attachments"); return; }   /* r107 (02-7); r108 (02-3): ncol>0 sin vistas dimensionaba desde el area */
    if (ri->viewMask) RED1("vkCmdBeginRendering multiview (viewMask %#x) not implemented", ri->viewMask);
    if (ri->colorAttachmentCount > 8) RED1("vkCmdBeginRendering with %u color attachments (limit 8)", ri->colorAttachmentCount);
    /* r118 (02-4): flags ajenos, layerCount 0 (se subia a 1 en
     * silencio) o area vacia se grababan igual que el pase clasico. */
    /* r119 (02-6): layerCount pasado de maxFramebufferLayers (2048)
     * se recortaba en silencio al grabar y SUSPENDING+RESUMING a la
     * vez, que se excluyen, se grababa igual. */
    if ((ri->flags & ~(VK_RENDERING_CONTENTS_SECONDARY_COMMAND_BUFFERS_BIT | VK_RENDERING_SUSPENDING_BIT | VK_RENDERING_RESUMING_BIT)) ||
        ((ri->flags & VK_RENDERING_SUSPENDING_BIT) && (ri->flags & VK_RENDERING_RESUMING_BIT)) ||
        !ri->layerCount || ri->layerCount > 2048 || !render_area_ok(ri->renderArea)) { RED1("vkCmdBeginRendering flags %#x layers %u or render area not served", ri->flags, ri->layerCount); return; }   /* r121 (02-7) */
    /* r122 (02-3): los attachments no se miraban: load/store/resolve
     * fuera de rango, resolve sin vista, layout
     * que no es de attachment y una vista de color como depth (o al
     * reves) se grababan y el replay los interpretaba a su manera. */
    { int att_ok = 1;
      for (uint32_t i = 0; i < umin(ri->colorAttachmentCount, 8) && att_ok; i++) {
          const VkRenderingAttachmentInfo *a = &ri->pColorAttachments[i];
          const fmt_t *vf = handle_kind_is(a->imageView, HK_IMAGEVIEW) ? fmt_of(a->imageView->fmt) : NULL;   /* r221 (02-6) */
          /* r124 (02-9): el color con vista nula ignoraba load/store
           * fuera de rango (depth/stencil ya se miraban, r123 02-1) y
           * en todos la cota era solo superior: negativo se grababa. */
          att_ok = (!a->imageView && a->resolveMode == VK_RESOLVE_MODE_NONE &&
                    a->loadOp >= VK_ATTACHMENT_LOAD_OP_LOAD && a->loadOp <= VK_ATTACHMENT_LOAD_OP_DONT_CARE &&   /* r178 (02-1): cota inferior duplicada en load y store */
                    a->storeOp >= VK_ATTACHMENT_STORE_OP_STORE && a->storeOp <= VK_ATTACHMENT_STORE_OP_DONT_CARE) ||
              (vf && (vf->kind == K_COLOR || vf->kind == K_INT) &&
              a->loadOp >= VK_ATTACHMENT_LOAD_OP_LOAD && a->loadOp <= VK_ATTACHMENT_LOAD_OP_DONT_CARE && a->storeOp >= VK_ATTACHMENT_STORE_OP_STORE && a->storeOp <= VK_ATTACHMENT_STORE_OP_DONT_CARE &&
              (a->imageLayout == VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL || a->imageLayout == VK_IMAGE_LAYOUT_GENERAL ||
               a->imageLayout == VK_IMAGE_LAYOUT_ATTACHMENT_OPTIMAL_KHR ||
               a->imageLayout == VK_IMAGE_LAYOUT_SHARED_PRESENT_KHR) &&
              (a->resolveMode == VK_RESOLVE_MODE_NONE || handle_kind_is(a->resolveImageView, HK_IMAGEVIEW)) &&
              !(a->resolveMode & ~(VK_RESOLVE_MODE_SAMPLE_ZERO_BIT | VK_RESOLVE_MODE_AVERAGE_BIT |
                                    VK_RESOLVE_MODE_MIN_BIT | VK_RESOLVE_MODE_MAX_BIT)));
      }
      const VkRenderingAttachmentInfo *da = ri->pDepthAttachment, *sa = ri->pStencilAttachment;
      /* r123 (02-1): depth/stencil con vista nula pero resolve o
       * load/store fuera de rango se ignoraban enteros (el color nulo
       * si se miraba desde r122 (02-3)). */
      if (att_ok && ((da && da->imageView && !handle_kind_is(da->imageView, HK_IMAGEVIEW)) ||
                     (sa && sa->imageView && !handle_kind_is(sa->imageView, HK_IMAGEVIEW)))) att_ok = 0;   /* r221 (02-6) */
      if (att_ok && da && !da->imageView)
          att_ok = da->resolveMode == VK_RESOLVE_MODE_NONE &&
                   da->loadOp >= VK_ATTACHMENT_LOAD_OP_LOAD && da->loadOp <= VK_ATTACHMENT_LOAD_OP_DONT_CARE && da->storeOp >= VK_ATTACHMENT_STORE_OP_STORE && da->storeOp <=   /* r172 (02-1): a no existe fuera del bucle de color (no compilaba); cotas de da */ VK_ATTACHMENT_STORE_OP_DONT_CARE;
      if (att_ok && sa && !sa->imageView)
          att_ok = sa->resolveMode == VK_RESOLVE_MODE_NONE &&
                   sa->loadOp >= VK_ATTACHMENT_LOAD_OP_LOAD && sa->loadOp <= VK_ATTACHMENT_LOAD_OP_DONT_CARE && sa->storeOp >= VK_ATTACHMENT_STORE_OP_STORE && sa->storeOp <=   /* r172 (02-1): idem, cotas de sa */ VK_ATTACHMENT_STORE_OP_DONT_CARE;
      /* r123 (02-2): el area podia salir de la vista del attachment
       * (gemelo del framebuffer r122 (02-4)) y layerCount pasar de
       * las capas de la vista; el replay recortaba en silencio. */
      for (uint32_t i = 0; i < umin(ri->colorAttachmentCount, 8) && att_ok; i++) {
          const VkRenderingAttachmentInfo *a = &ri->pColorAttachments[i];
          if (a->imageView && a->imageView->tex)
              att_ok = (uint32_t)ri->renderArea.offset.x + ri->renderArea.extent.width <= a->imageView->tex.width &&
                       (uint32_t)ri->renderArea.offset.y + ri->renderArea.extent.height <= a->imageView->tex.height &&
                       ri->layerCount <= a->imageView->tex.arrayLength;
      }
      if (att_ok && da && da->imageView && da->imageView->tex)
          att_ok = (uint32_t)ri->renderArea.offset.x + ri->renderArea.extent.width <= da->imageView->tex.width &&
                   (uint32_t)ri->renderArea.offset.y + ri->renderArea.extent.height <= da->imageView->tex.height &&
                   ri->layerCount <= da->imageView->tex.arrayLength;
      if (att_ok && da && da->imageView) {
          const fmt_t *vf = fmt_of(da->imageView->fmt);
          att_ok = vf && fmt_has_depth(vf) && da->loadOp >= VK_ATTACHMENT_LOAD_OP_LOAD && da->loadOp <= VK_ATTACHMENT_LOAD_OP_DONT_CARE &&   /* r172 (02-1) */
              da->storeOp >= VK_ATTACHMENT_STORE_OP_STORE && da->storeOp <=   /* r172 (02-1) */ VK_ATTACHMENT_STORE_OP_DONT_CARE &&
              (da->imageLayout == VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL ||
               da->imageLayout == VK_IMAGE_LAYOUT_DEPTH_ATTACHMENT_OPTIMAL ||
               da->imageLayout == VK_IMAGE_LAYOUT_DEPTH_READ_ONLY_OPTIMAL ||
               da->imageLayout == VK_IMAGE_LAYOUT_ATTACHMENT_OPTIMAL_KHR ||
               da->imageLayout == VK_IMAGE_LAYOUT_GENERAL) &&
              (da->resolveMode == VK_RESOLVE_MODE_NONE || handle_kind_is(da->resolveImageView, HK_IMAGEVIEW));
      }
      if (att_ok && sa && sa->imageView) {
          const fmt_t *vf = fmt_of(sa->imageView->fmt);
          att_ok = vf && fmt_has_stencil(vf) && sa->loadOp >= VK_ATTACHMENT_LOAD_OP_LOAD && sa->loadOp <= VK_ATTACHMENT_LOAD_OP_DONT_CARE &&   /* r172 (02-1) */
              sa->storeOp >= VK_ATTACHMENT_STORE_OP_STORE && sa->storeOp <=   /* r172 (02-1) */ VK_ATTACHMENT_STORE_OP_DONT_CARE &&
              (sa->imageLayout == VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL ||
               sa->imageLayout == VK_IMAGE_LAYOUT_STENCIL_ATTACHMENT_OPTIMAL ||
               sa->imageLayout == VK_IMAGE_LAYOUT_STENCIL_READ_ONLY_OPTIMAL ||
               sa->imageLayout == VK_IMAGE_LAYOUT_ATTACHMENT_OPTIMAL_KHR ||
               sa->imageLayout == VK_IMAGE_LAYOUT_GENERAL) &&
              (sa->resolveMode == VK_RESOLVE_MODE_NONE || handle_kind_is(sa->resolveImageView, HK_IMAGEVIEW));
      }
      if (!att_ok) { RED1("vkCmdBeginRendering attachment load/store/resolve/layout/format not served"); return; } }
    c_brend *c = rec(cb, C_BREND, sizeof *c);
    memset(c, 0, sizeof *c);
    c->flags = ri->flags; c->area = ri->renderArea; c->layers = umin(umax(1, ri->layerCount), 2048);   /* r47: layers sin cota a renderTargetArrayLength y al bucle de capas de end_rp/clear (fb sí clampaba a 2048) */
    c->ncol = umin(ri->colorAttachmentCount, 8);
    for (uint32_t i = 0; i < c->ncol; i++) if (ri->pColorAttachments) c->col[i] = copy_rend_att(&ri->pColorAttachments[i]);
    if (ri->pDepthAttachment && ri->pDepthAttachment->imageView) { c->has_depth = 1; c->depth = copy_rend_att(ri->pDepthAttachment); }
    if (ri->pStencilAttachment && ri->pStencilAttachment->imageView) { c->has_stencil = 1; c->stencil = copy_rend_att(ri->pStencilAttachment); }
}
VK(vkCmdEndRendering, void, VkCommandBuffer cb) { if (!cb) { RED1("vkCmdEndRendering with no command buffer"); return; }   /* r108 (02-1) */ rec(cb, C_ERP, 0); }
static int bind_point(VkPipelineBindPoint bp) {   // 1 compute, 0 graphics, -1 other
    if (bp == VK_PIPELINE_BIND_POINT_COMPUTE) return 1;
    if (bp == VK_PIPELINE_BIND_POINT_GRAPHICS) return 0;
    RED1("pipeline bind point %d not implemented", bp); return -1;
}
VK(vkCmdBindPipeline, void, VkCommandBuffer cb, VkPipelineBindPoint bp, VkPipeline p) { if (!cb) { RED1("vkCmdBindPipeline with no command buffer"); return; }   /* r108 (02-1) */
    int k = bind_point(bp);
    /* r196 (02-1): bind point invalido rechazaba sin grabar
     * y el pipeline anterior seguia vivo en ambos puntos;
     * sin saber cual queria el guest, se limpian los dos. */
    if (k < 0) { for (int j = 0; j < 2; j++) { c_pipe *c = rec(cb, C_PIPE, sizeof *c); c->p = NULL; c->compute = j; } return; }
    /* r118 (02-2): pipeline nulo se grababa y el replay dejaba el
     * punto de enlace sin pipeline en silencio: draw/dispatch se
     * saltaban sin una linea que dijera por que. */
    /* r195 (02-5): rechazar sin grabar dejaba vivo el
     * pipeline anterior en ese punto de enlace; se graba
     * sin pipeline, como nacia el replay. */
    if (!handle_kind_is(p, HK_PIPELINE)) { RED1("vkCmdBindPipeline with no live pipeline: bind point cleared");   /* r221 (02-6) */ c_pipe *c = rec(cb, C_PIPE, sizeof *c); c->p = NULL; c->compute = k; return; }
    /* r119 (02-1): un pipeline de computo enlazado como grafico (o
     * al reves) se grababa y el replay lo saltaba sin linea que lo
     * dijera, como el nulo de r118 (02-2). */
    if (k != p->compute_pipe) { RED1("vkCmdBindPipeline %s pipeline at the %s bind point: bind point cleared", p->compute_pipe ? "compute" : "graphics", k ? "compute" : "graphics"); c_pipe *c = rec(cb, C_PIPE, sizeof *c); c->p = NULL; c->compute = k; return; }   /* r195 (02-5) */
    c_pipe *c = rec(cb, C_PIPE, sizeof *c); c->p = p; c->compute = k;
}
static void record_sets(VkCommandBuffer cb, int k, VkPipelineLayout l, uint32_t first, uint32_t n, const VkDescriptorSet *s, uint32_t ndyn, const uint32_t *dyn) {
    if (!cb) { RED1("vkCmdBindDescriptorSets with no command buffer"); return; }   /* r108 (02-1) */
    /* r224 (02-1): rec() descarta en el sumidero un cb forjado o
     * liberado, pero abajo se escribia cb->sets[k] tal cual:
     * escritura a traves del handle muerto. Sin cb vivo no se
     * graba nada, como el nulo. */
    if (!cb_is_live(cb)) { RED1("vkCmdBindDescriptorSets with a forged or freed command buffer"); return; }
    /* r41: conteos guest sin cota en los registros: ndyn/regiones enormes
     * hacían que rec() muriera (die, >256 MiB) o que el memcpy leyera el
     * array guest muy fuera de lo dado. Cotas muy por encima de lo real
     * (el replay usa <=16 offsets dinámicos por set y 8 sets; las copias
     * reales son de unas pocas regiones): fuera de eso, comando descartado. */
    if (!n) { RED1("vkCmdBindDescriptorSets with no sets"); return; }   /* r199 (02-6): conteo 0 en silencio, como las copias de r198 (02-10) */
    /* r116 (02-8): first pasado de 8 descartaba y n se truncaba en
     * silencio, como viewport/scissor antes de r115 (02-9). */
    /* r196 (02-2): first pasado de 8 rechazaba sin grabar y
     * los sets anteriores seguian vivos; se limpian los 8. */
    if (first >= 8) { RED1("vkCmdBindDescriptorSets first %u past 8 sets: sets cleared", first); first = 0; n = 8; s = NULL; ndyn = 0; dyn = NULL; }
    /* r195 (02-6): rechazar sin grabar dejaba vivos los sets
     * anteriores; se graban nulos en esos slots (el replay ya
     * los lee como sin set). */
    static const VkDescriptorSet null_sets[8] = {0};
    if (ndyn > 4096 || !s || (ndyn && !dyn)) { if (ndyn > 4096) RED1("vkCmdBindDescriptorSets with %u dynamic offsets: sets cleared", ndyn); else RED1("vkCmdBindDescriptorSets without sets or dynamic offsets: sets cleared"); s = null_sets; ndyn = 0; dyn = NULL; }   /* r107 (02-8) */
    /* r123 (02-8): un set nulo se grababa y ndyn distinto de los
     * offsets dinamicos de los sets se repartia en el replay con
     * ceros/desplazado, en silencio. */
    uint32_t room = 8 - first;   /* r173 (02-6): 8-first y umin(n,room) rehechos en cada cota; s[i]->L dos veces por set */
    { uint32_t want_dyn = 0; int sets_ok = 1;
      for (uint32_t i = 0, lim = umin(n, room); i < lim; i++) {
          VkDescriptorSet si = s[i];
          if (!si || !set_is_live(si)) { sets_ok = 0; break; }   /* r221 (02-6): set artesano/destruido, si->L era la desreferencia */
          want_dyn += si->L ? si->L->ndyn : 0;
      }
      if (!sets_ok || want_dyn != ndyn) { RED1("vkCmdBindDescriptorSets with a null set or %u dynamic offsets for %u expected: sets cleared", ndyn, want_dyn); s = null_sets; ndyn = 0; dyn = NULL; } }   /* r195 (02-6) */
    if (!handle_kind_is(l, HK_PIPELAYOUT)) RED1("vkCmdBindDescriptorSets with no live pipeline layout: recorded with no compatibility");   /* r221 (02-6) */   /* r116 (02-8) */
    if (n > room) { RED1("vkCmdBindDescriptorSets %u+%u past 8 sets, truncated", first, n); n = room; }   /* r173 (02-6) */
    c_sets *c = rec(cb, C_SETS, sizeof *c + ndyn * sizeof(uint32_t));
    c->first = first; c->n = n; c->ndyn = ndyn; c->compute = k;
    memcpy(c->s, s, n * sizeof *s); if (ndyn) memcpy(c->dyn, dyn, ndyn * sizeof *dyn);
    if (handle_kind_is(l, HK_PIPELAYOUT)) memcpy(c->compat, l->compat, sizeof c->compat); else memset(c->compat, 0, sizeof c->compat);
    recorded_set *sets = cb->sets[k];
    for (uint32_t i = 0; i < first; i++)
        if (sets[i].compat != c->compat[i]) sets[i] = (recorded_set){.compat = c->compat[i]};
    for (uint32_t i = first, end = first + n; i < end; i++) {   /* r173 (02-6): first+n y c->compat[i] rehechos por set */
        uint64_t compat_i = c->compat[i];
        if (sets[i].compat && sets[i].compat != compat_i)
            for (uint32_t j = i + 1; j < 8; j++) sets[j] = (recorded_set){.compat = c->compat[j]};
        VkDescriptorSet ds = s[i - first];
        sets[i] = (recorded_set){compat_i, ds && !ds->pool ? ds : NULL};
    }
}
VK(vkCmdBindDescriptorSets, void, VkCommandBuffer cb, VkPipelineBindPoint bp, VkPipelineLayout l, uint32_t first, uint32_t n, const VkDescriptorSet *s, uint32_t ndyn, const uint32_t *dyn) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *s,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, s, (size_t)r132_n0)) return; }
 s = (__typeof__(s))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(r132_bytes(ndyn,sizeof *dyn,1<<20)); if (r132_n1 < 0 || !r132_snap_in(&r132_s1, dyn, (size_t)r132_n1)) return; }
 dyn = (__typeof__(dyn))r132_s1.host;
 if (!cb) { RED1("vkCmdBindDescriptorSets with no command buffer"); return; }   /* r108 (02-1) */
    int k = bind_point(bp);
    /* r196 (02-2): bind point invalido, idem en ambos puntos. */
    if (k >= 0) record_sets(cb, k, l, first, n, s, ndyn, dyn);
    else if (n) { record_sets(cb, 0, l, 0, 8, NULL, 0, NULL); record_sets(cb, 1, l, 0, 8, NULL, 0, NULL); }
}
/* r196 (02-7/02-8): un push descriptor rechazado dejaba vivo
 * el set anterior en ese slot; se graba nulo ahi (ambos
 * puntos si el bind point no se conoce). */
static void clear_set_slot(VkCommandBuffer cb, int k, VkPipelineLayout l, uint32_t i) {
    if (i >= 8) return;
    if (k >= 0) record_sets(cb, k, l, i, 1, NULL, 0, NULL);
    else { record_sets(cb, 0, l, i, 1, NULL, 0, NULL); record_sets(cb, 1, l, i, 1, NULL, 0, NULL); }
}
// Every push records a snapshot. Later writes, and reuse of the guest's VkWriteDescriptorSet storage,
// cannot change what an earlier draw saw. The command buffer owns the snapshots until reset or free.
static VkDescriptorSet record_push_set(VkCommandBuffer cb, VkPipelineBindPoint bp, VkPipelineLayout l, uint32_t i) {
    if (!cb) { RED1("vkCmdPushDescriptorSet with no command buffer"); return NULL; }   /* r108 (02-1): cb->sets se desreferenciaba */
    if (!cb_is_live(cb)) { RED1("vkCmdPushDescriptorSet with a forged or freed command buffer"); return NULL; }   /* r224 (02-1): cb->sets/pushes del muerto, gemelo de record_sets */
    int k = bind_point(bp);
    /* r118 (02-8): layout nulo o set fuera del layout volvia NULL en
     * silencio y el push entero se perdia sin log, al reves que el
     * layout sin bit push de abajo, que si avisa. */
    if (k < 0) { clear_set_slot(cb, k, l, i); return NULL; }   /* r196 (02-7) */
    if (!handle_kind_is(l, HK_PIPELAYOUT) || i >= l->nset) { RED1("push descriptor: set %u outside its pipeline layout: set cleared", i);   /* r221 (02-6) */ clear_set_slot(cb, k, l, i); return NULL; }
    VkDescriptorSetLayout layout = l->set[i];
    if (!layout || !(layout->flags & VK_DESCRIPTOR_SET_LAYOUT_CREATE_PUSH_DESCRIPTOR_BIT_KHR)) {
        RED1("push descriptor: set %u has no push descriptor layout: set cleared", i); clear_set_slot(cb, k, l, i); return NULL;
    }
    /* r256 (03-2): cada push graba una foto del set (hasta
     * MAX_PUSH_DESCRIPTORS descriptores) retenida hasta el reset
     * del command buffer, pero no pasaba por la cuota global de
     * descriptores vivos de r43 (g_desc_live/g_desc_sets_live):
     * grabar pushes sin reset acumulaba fotos sin cota agregada
     * aunque los sets de pool estuvieran acotados. Misma cuota;
     * pasado el tope el slot se limpia y se dice, como un push
     * rechazado (r196). */
    int claimed_set = vk_claim_n(&g_desc_sets_live, 1ull << 18, 1);
    if (!claimed_set || !vk_claim_n(&g_desc_live, 8ull << 20, layout->total)) {
        if (claimed_set) atomic_fetch_sub(&g_desc_sets_live, 1);
        RED1("push descriptor past the global descriptor cap: set cleared");
        clear_set_slot(cb, k, l, i); return NULL;
    }
    push_set *push = zalloc(sizeof *push);
    VkDescriptorSet ds = &push->set;
    atomic_fetch_add(&layout->refs, 1);
    uint32_t total = layout->total;   /* r173 (02-9): layout->total releido en el zalloc y por descriptor al copiar el push anterior */
    ds->L = layout; ds->d = zalloc(umax(1, total) * sizeof *ds->d); ds->gen = ++g_set_gen;
    set_live(ds, 1);   /* r111 (02-7): vivo mientras el cb lo guarda, como un set del pool */
    const recorded_set *prev = &cb->sets[k][i];
    if (prev->pushed && prev->compat == l->compat[i])
        for (uint32_t j = 0; j < total; j++) ds->d[j] = prev->pushed->d[j];
    push->next = cb->pushes; cb->pushes = push;
    record_sets(cb, k, l, i, 1, &ds, 0, NULL);
    return ds;
}
VK(vkCmdPushDescriptorSetKHR, void, VkCommandBuffer cb, VkPipelineBindPoint bp, VkPipelineLayout l, uint32_t i, uint32_t n, const VkWriteDescriptorSet *writes) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *writes,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, writes, (size_t)r132_n0)) return; }
 writes = (__typeof__(writes))r132_s0.host;
 for (uint32_t r132_i=0;writes&&r132_i<n;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(writes[r132_i].pNext),0)) return;
 for (uint32_t r132_i=0;writes&&r132_i<n;r132_i++) { VkWriteDescriptorSet *r132_w=&writes[r132_i]; if (!((r132_w->descriptorCount<=4096)&&r132_list_add(&r132_l,(void**)&(r132_w->pImageInfo),(size_t)r132_w->descriptorCount*sizeof(VkDescriptorImageInfo),0)&&(r132_w->descriptorCount<=4096)&&r132_list_add(&r132_l,(void**)&(r132_w->pBufferInfo),(size_t)r132_w->descriptorCount*sizeof(VkDescriptorBufferInfo),0)&&(r132_w->descriptorCount<=4096)&&r132_list_add(&r132_l,(void**)&(r132_w->pTexelBufferView),(size_t)r132_w->descriptorCount*sizeof(VkBufferView),0))) return; }
 if (!cb) { RED1("vkCmdPushDescriptorSetKHR with no command buffer"); return; }   /* r108 (02-1) */
    /* r200 (02-1): descriptorWriteCount 0 (Vulkan exige > 0)
     * grababa un push set vacio heredando los descriptores
     * del push anterior compatible, en silencio; como el
     * caso sin writes de r196, RED y slot limpio. */
    if (!n) { RED1("vkCmdPushDescriptorSet with no writes: set cleared"); clear_set_slot(cb, bind_point(bp), l, i); return; }
    if (n && !writes) { RED1("vkCmdPushDescriptorSet without writes: set cleared"); clear_set_slot(cb, bind_point(bp), l, i); return; }   /* r107 (02-8); r196 (02-7) */
    if (n > 4096) RED1("vkCmdPushDescriptorSet with %u writes, truncated", n);   /* r118 (02-8): el corte a 4096 era en silencio */
    VkDescriptorSet ds = record_push_set(cb, bp, l, i);
    if (ds) for (uint32_t j = 0; j < n && j < 4096; j++) write_descriptors(ds, &writes[j]);  /* r42: n guest; layout push <=32 descriptores */
}
VK(vkCmdPushDescriptorSetWithTemplateKHR, void, VkCommandBuffer cb, VkDescriptorUpdateTemplate t, VkPipelineLayout l, uint32_t i, const void *data) { if (!cb) { RED1("vkCmdPushDescriptorSetWithTemplateKHR with no command buffer"); return; }   /* r108 (02-1) */
    /* r196 (02-8): gemelo de 02-7 en la forma con plantilla. */
    if (!handle_kind_is(t, HK_DTEMPLATE)) { RED1("push descriptor template with no live template: set cleared"); clear_set_slot(cb, -1, l, i); return; }   /* r221 (02-6) */   /* r47 */
    if (!data) { RED1("push descriptor template without data: set cleared"); clear_set_slot(cb, bind_point(t->bp), l, i); return; }   /* r118 (02-8): data nulo llegaba a write_template */
    if (t->type != VK_DESCRIPTOR_UPDATE_TEMPLATE_TYPE_PUSH_DESCRIPTORS_KHR || !t->pl || t->set != i ||
        !handle_kind_is(l, HK_PIPELAYOUT) || i >= l->nset || t->pl->set[t->set]->key != l->set[i]->key) {   /* r221 (02-6) */   /* r122 (02-5) */
        RED1("push descriptor template of another pipeline layout or set: set cleared"); clear_set_slot(cb, bind_point(t->bp), l, i); return; }
    VkDescriptorSet ds = record_push_set(cb, t->bp, l, i);
    if (ds) write_template(ds, t, data);
}
static void rec_vb(VkCommandBuffer cb, uint32_t first, uint32_t n, const VkBuffer *b, const VkDeviceSize *o, const VkDeviceSize *sizes, const VkDeviceSize *strides) {   /* r120 (02-3) */
    if (!cb) { RED1("vkCmdBindVertexBuffers with no command buffer"); return; }   /* r108 (02-1) */
    if (!n) { RED1("vkCmdBindVertexBuffers with no buffers"); return; }   /* r199 (02-6) */
    /* r116 (02-8): idem sets: descarte y truncado en silencio. */
    /* r196 (02-3): first pasado de 14 rechazaba sin grabar y
     * los buffers anteriores seguian vivos; slots fuera. */
    if (first >= 14) { RED1("vkCmdBindVertexBuffers first %u past 14 buffers: slots unbound", first); c_vb *c = rec(cb, C_VB, sizeof *c); c->first = 0; c->n = 14; c->smask = 0; memset(c->b, 0, sizeof c->b); memset(c->o, 0, sizeof c->o); memset(c->s, 0, sizeof c->s); return; }
    /* r195 (02-4): sin arrays, o con una entrada mala, se
     * rechazaba el enlace entero y los buffers anteriores
     * seguian vivos en todos los slots; se graba con los
     * slots malos desenlazados y los buenos aplicados. */
    if (!b || !o) { RED1("vkCmdBindVertexBuffers without buffers or offsets: slots unbound"); uint32_t lim0 = umin(n, 14 - first); c_vb *c = rec(cb, C_VB, sizeof *c); c->first = first; c->n = lim0; c->smask = 0; memset(c->b, 0, sizeof c->b); memset(c->o, 0, sizeof c->o); memset(c->s, 0, sizeof c->s); return; }   /* r107 (02-8) */
    /* r118 (02-3): uso y offset no se miraban al grabar (el indirecto
     * tras r117 (02-3) si): un buffer sin VERTEX_BUFFER o con el
     * offset fuera se grababa y solo el replay lo rechazaba. Una
     * entrada nula sigue valiendo (desenlazar). */
    uint32_t room = 14 - first, lim = umin(n, room);   /* r173 (02-7): umin/14-first rehechos y b[i]/b[i]->size/o[i]/sizes[i] releidos por buffer */
    uint32_t bad_mask = 0;   /* r195 (02-4) */
    for (uint32_t i = 0; i < lim; i++) {
        /* r120 (02-4): offset == size tambien fuera (desenlazar es
         * buffer nulo); r120 (02-3): sizes/strides de la forma 2 se
         * ignoraban enteros, tambien un size pasado del buffer o un
         * stride pasado de maxVertexInputBindingStride (2048). */
        VkBuffer bi = b[i];
        if (bi && (!handle_kind_is(bi, HK_BUFFER) || !(bi->usage & VK_BUFFER_USAGE_VERTEX_BUFFER_BIT) || o[i] >= bi->size ||   /* r221 (02-6) */
                     (sizes && sizes[i] != VK_WHOLE_SIZE && (!sizes[i] || sizes[i] > bi->size - o[i])) ||
                     (strides && strides[i] > 2048))) bad_mask |= 1u << i;   /* r195 (02-4) */
    }
    if (bad_mask) RED1("vkCmdBindVertexBuffers usage, offset, size or stride outside its buffer: bad slots unbound");
    if (n > room) RED1("vkCmdBindVertexBuffers %u+%u past 14 buffers, truncated", first, n);
    c_vb *c = rec(cb, C_VB, sizeof *c); c->first = first; c->n = lim; c->smask = 0;
    memcpy(c->b, b, lim * sizeof *b); memcpy(c->o, o, lim * sizeof *o); memset(c->s, 0, sizeof c->s);
    for (uint32_t i = 0; i < lim; i++) if (bad_mask >> i & 1) { c->b[i] = NULL; c->o[i] = 0; }   /* r195 (02-4) */
    for (uint32_t i = 0; strides && i < lim; i++) { c->s[i] = strides[i]; c->smask |= 1u << i; }
}
VK(vkCmdBindVertexBuffers, void, VkCommandBuffer cb, uint32_t first, uint32_t n, const VkBuffer *b, const VkDeviceSize *o) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *b,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, b, (size_t)r132_n0)) return; }
 b = (__typeof__(b))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(r132_bytes(n,sizeof *o,1<<20)); if (r132_n1 < 0 || !r132_snap_in(&r132_s1, o, (size_t)r132_n1)) return; }
 o = (__typeof__(o))r132_s1.host;
 if (!cb) { RED1("vkCmdBindVertexBuffers with no command buffer"); return; }   /* r108 (02-1) */
    rec_vb(cb, first, n, b, o, NULL, NULL);
}
// VK_EXT_extended_dynamic_state: Metal's setVertexBuffer:offset:attributeStride:atIndex: takes no byte length, so pSizes is only validated (r120 (02-3)), not applied.
VK(vkCmdBindVertexBuffers2EXT, void, VkCommandBuffer cb, uint32_t first, uint32_t n, const VkBuffer *b, const VkDeviceSize *o, const VkDeviceSize *sizes, const VkDeviceSize *strides) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s2 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s3 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *b,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, b, (size_t)r132_n0)) return; }
 b = (__typeof__(b))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(r132_bytes(n,sizeof *o,1<<20)); if (r132_n1 < 0 || !r132_snap_in(&r132_s1, o, (size_t)r132_n1)) return; }
 o = (__typeof__(o))r132_s1.host;
 { int64_t r132_n2 = (int64_t)(r132_bytes(n,sizeof *sizes,1<<20)); if (r132_n2 < 0 || !r132_snap_in(&r132_s2, sizes, (size_t)r132_n2)) return; }
 sizes = (__typeof__(sizes))r132_s2.host;
 { int64_t r132_n3 = (int64_t)(r132_bytes(n,sizeof *strides,1<<20)); if (r132_n3 < 0 || !r132_snap_in(&r132_s3, strides, (size_t)r132_n3)) return; }
 strides = (__typeof__(strides))r132_s3.host;
 if (!cb) { RED1("vkCmdBindVertexBuffers2EXT with no command buffer"); return; }   /* r108 (02-1) */
    rec_vb(cb, first, n, b, o, sizes, strides);   /* r120 (02-3): pSizes ya no se descarta sin mirar */
}
VK(vkCmdBindIndexBuffer, void, VkCommandBuffer cb, VkBuffer b, VkDeviceSize o, VkIndexType t) { if (!cb) { RED1("vkCmdBindIndexBuffer with no command buffer"); return; }   /* r108 (02-1) */
    /* r195 (02-3): rechazar sin grabar dejaba vivo el index
     * buffer anterior y el draw indexado leia de el; se graba
     * desenlazado, como un enlace nulo. */
    if (t != VK_INDEX_TYPE_UINT16 && t != VK_INDEX_TYPE_UINT32) { RED1("vkCmdBindIndexBuffer index type %d not served: index buffer unbound", t); c_ib *c = rec(cb, C_IB, sizeof *c); c->b = NULL; c->o = 0; c->t = VK_INDEX_TYPE_UINT16; return; }   /* r114 (02-8) */
    /* r118 (02-3): gemelo del vertex: sin INDEX_BUFFER o offset fuera
     * se grababa igual; nulo sigue valiendo (desenlazar). */
    /* r120 (02-4): offset == size y offset sin alinear al tipo de
     * indice se grababan; el replay leia fuera o desalineado. */
    if (b && (!handle_kind_is(b, HK_BUFFER) || !(b->usage & VK_BUFFER_USAGE_INDEX_BUFFER_BIT) || o >= b->size   /* r221 (02-6) */ || (o & (t == VK_INDEX_TYPE_UINT32 ? 3 : 1)))) { RED1("vkCmdBindIndexBuffer usage, offset or alignment outside its buffer: index buffer unbound"); c_ib *c = rec(cb, C_IB, sizeof *c); c->b = NULL; c->o = 0; c->t = t; return; }   /* r195 (02-3) */
    c_ib *c = rec(cb, C_IB, sizeof *c); c->b = b; c->o = o; c->t = t; }
/* r115 (02-9): fuera de rango el clasico descartaba el comando entero
 * en silencio y WithCount truncaba tambien en silencio; mismo recorte
 * avisado en ambos caminos. */
/* r119 (02-10): NaN/inf se saneaban a 0/1 en vp_of y un minDepth
 * mayor que maxDepth o fuera de [0,1] llegaba crudo a setViewport,
 * en silencio; el alto negativo sigue valiendo (maintenance1). */
static int viewport_ok(const VkViewport *v, uint32_t n) {
    for (uint32_t i = 0; i < n; i++) {
        float vx = v[i].x, vy = v[i].y, vw = v[i].width, vh = v[i].height, vmin = v[i].minDepth, vmax = v[i].maxDepth;   /* r168 (02-10): cada campo de v[i] releido en cada cota */
        /* r120 (02-2): el ancho negativo pasaba (solo el alto puede
         * serlo, maintenance1) y unas dimensiones pasadas de lo
         * anunciado (16384) llegaban crudas a setViewport. */
        if (!fin_fl(vx) || !fin_fl(vy) || !fin_fl(vw) || !fin_fl(vh) ||
            !(vw > 0) || vw > 16384 || !vh || vh > 16384 || vh < -16384 ||
            /* r121 (02-1): el origen (y su extremo) fuera de
             * viewportBoundsRange [-32768,32767] llegaba crudo. */
            vx < -32768 || vx > 32767 || vx + vw < -32768 || vx + vw > 32767 ||
            vy < -32768 || vy > 32767 || vy + vh < -32768 || vy + vh > 32767 ||
            !(vmin >= 0) || !(vmax <= 1) || vmin > vmax) return 0;
    }
    return 1;
}
VK(vkCmdSetViewport, void, VkCommandBuffer cb, uint32_t first, uint32_t n, const VkViewport *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *v,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) return; }
 v = (__typeof__(v))r132_s0.host;
 if (!cb) { RED1("vkCmdSetViewport with no command buffer"); return; }   /* r108 (02-1) */
    if (!n) { RED1("vkCmdSetViewport with no viewports"); return; }   /* r199 (02-6) */
    /* r196 (02-4): sin array o first pasado rechazaba sin
     * grabar y el viewport anterior seguia vivo; se graba
     * el fuera de pantalla de r194 en esos slots. */
    if (first >= MAX_VIEWPORTS) { RED1("vkCmdSetViewport first %u past %d viewports: nothing drawn with it", first, MAX_VIEWPORTS); first = 0; n = MAX_VIEWPORTS; v = NULL; }
    if (n > MAX_VIEWPORTS - first) { RED1("vkCmdSetViewport %u+%u past %d viewports, truncated", first, n, MAX_VIEWPORTS); n = MAX_VIEWPORTS - first; }
    /* r194 (02-9): rechazar sin grabar dejaba el viewport
     * anterior vivo (gemelo de r193 (02-5)); el estatico invalido
     * no construye el pipeline (r189). Se graba uno fuera de
     * pantalla: nada se dibuja con el. */
    int vp_bad = !v || !viewport_ok(v, n);
    if (vp_bad) RED1("vkCmdSetViewport values not served: nothing drawn with it");   /* r119 (02-10) */
    c_vp *c = rec(cb, C_VP, sizeof *c + n * sizeof *v);
    c->first = first; c->n = n; if (v) memcpy(c->v, v, n * sizeof *v);
    if (vp_bad) for (uint32_t i = 0; i < n; i++) c->v[i] = (VkViewport){-32768, -32768, 1, 1, 0, 1};
}
/* r122 (02-1): el scissor no se miraba (el viewport si, r119-r121):
 * offset negativo o extent pasado de lo anunciado llegaba crudo y
 * metal_scissor lo recortaba en el replay en silencio. Extent 0 vale
 * (nada se dibuja), como en Vulkan. */
static int scissor_ok(const VkRect2D *r, uint32_t n) {
    for (uint32_t i = 0; i < n; i++) {
        int32_t ox = r[i].offset.x, oy = r[i].offset.y;   /* r174 (02-6): offset/extent de r[i] releidos en cada cota, como viewport_ok en r168 */
        uint32_t ew = r[i].extent.width, eh = r[i].extent.height;
        if (ox < 0 || oy < 0 || ew > 16384 || eh > 16384 ||
            (uint32_t)ox + ew > 16384 || (uint32_t)oy + eh > 16384) return 0;
    }
    return 1;
}
VK(vkCmdSetScissor, void, VkCommandBuffer cb, uint32_t first, uint32_t n, const VkRect2D *r) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *r,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, r, (size_t)r132_n0)) return; }
 r = (__typeof__(r))r132_s0.host;
 if (!cb) { RED1("vkCmdSetScissor with no command buffer"); return; }   /* r108 (02-1) */
    if (!n) { RED1("vkCmdSetScissor with no scissors"); return; }   /* r199 (02-6) */
    /* r196 (02-5): gemelo de 02-4 en el scissor. */
    if (first >= MAX_VIEWPORTS) { RED1("vkCmdSetScissor first %u past %d scissors: nothing drawn with it", first, MAX_VIEWPORTS); first = 0; n = MAX_VIEWPORTS; r = NULL; }
    if (n > MAX_VIEWPORTS - first) { RED1("vkCmdSetScissor %u+%u past %d scissors, truncated", first, n, MAX_VIEWPORTS); n = MAX_VIEWPORTS - first; }
    int sc_bad = !r || !scissor_ok(r, n);   /* r194 (02-9): idem, extent 0 */
    if (sc_bad) RED1("vkCmdSetScissor values not served: nothing drawn with it");   /* r122 (02-1) */
    c_sc *c = rec(cb, C_SC, sizeof *c + n * sizeof *r);
    c->first = first; c->n = n; if (r) memcpy(c->r, r, n * sizeof *r);
    if (sc_bad) for (uint32_t i = 0; i < n; i++) c->r[i] = (VkRect2D){{0, 0}, {0, 0}};
}
VK(vkCmdSetViewportWithCountEXT, void, VkCommandBuffer cb, uint32_t n, const VkViewport *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *v,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) return; }
 v = (__typeof__(v))r132_s0.host;
 if (!cb) { RED1("vkCmdSetViewportWithCountEXT with no command buffer"); return; }   /* r108 (02-1) */
    if (!n) { RED1("vkCmdSetViewportWithCount with no viewports"); return; }   /* r199 (02-6) */
    if (n > MAX_VIEWPORTS) { RED1("vkCmdSetViewportWithCount %u past %d viewports, truncated", n, MAX_VIEWPORTS); n = MAX_VIEWPORTS; }   /* r115 (02-9) */
    int vp_bad = !v || !viewport_ok(v, n);   /* r194 (02-9) */
    if (vp_bad) RED1("vkCmdSetViewportWithCount values not served: nothing drawn with it");   /* r119 (02-10) */
    c_vp *c = rec(cb, C_VPC, sizeof *c + n * sizeof *v);
    c->first = 0; c->n = n; if (v) memcpy(c->v, v, n * sizeof *v);
    if (vp_bad) for (uint32_t i = 0; i < n; i++) c->v[i] = (VkViewport){-32768, -32768, 1, 1, 0, 1};
}
VK(vkCmdSetScissorWithCountEXT, void, VkCommandBuffer cb, uint32_t n, const VkRect2D *r) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *r,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, r, (size_t)r132_n0)) return; }
 r = (__typeof__(r))r132_s0.host;
 if (!cb) { RED1("vkCmdSetScissorWithCountEXT with no command buffer"); return; }   /* r108 (02-1) */
    if (!n) { RED1("vkCmdSetScissorWithCount with no scissors"); return; }   /* r199 (02-6) */
    if (n > MAX_VIEWPORTS) { RED1("vkCmdSetScissorWithCount %u past %d scissors, truncated", n, MAX_VIEWPORTS); n = MAX_VIEWPORTS; }   /* r115 (02-9) */
    int sc_bad = !r || !scissor_ok(r, n);   /* r194 (02-9) */
    if (sc_bad) RED1("vkCmdSetScissorWithCount values not served: nothing drawn with it");   /* r122 (02-1) */
    c_sc *c = rec(cb, C_SCC, sizeof *c + n * sizeof *r);
    c->first = 0; c->n = n; if (r) memcpy(c->r, r, n * sizeof *r);
    if (sc_bad) for (uint32_t i = 0; i < n; i++) c->r[i] = (VkRect2D){{0, 0}, {0, 0}};
}
static void rec_eds(VkCommandBuffer cb, uint32_t what, uint32_t a, uint32_t b, uint32_t c, uint32_t d, uint32_t e) {
    if (!cb) { RED1("an extended dynamic state command with no command buffer"); return; }   /* r108 (02-1) */
    *(c_eds *)rec(cb, C_EDS, sizeof(c_eds)) = (c_eds){what, a, b, c, d, e};
}
/* r194 (02-6/02-7/02-8): gemelos dinamicos de r193 (02-5):
 * rechazar sin grabar dejaba vivo el estado anterior en los
 * draws siguientes. Se graba el fallback estatico (sin cull,
 * CCW, triangulos, Always, Keep/Always). */
VK(vkCmdSetCullModeEXT, void, VkCommandBuffer cb, VkCullModeFlags m) { if (!cb) { RED1("vkCmdSetCullModeEXT with no command buffer"); return; }   /* r108 (02-1) */ if (m & ~3u) { RED1("vkCmdSetCullModeEXT flags %#x invalid: drawn without culling", m); m = VK_CULL_MODE_NONE; }   /* r114 (02-9); r194 (02-6) */ rec_eds(cb, EDS_CULL, m, 0, 0, 0, 0); }
VK(vkCmdSetFrontFaceEXT, void, VkCommandBuffer cb, VkFrontFace f) { if (!cb) { RED1("vkCmdSetFrontFaceEXT with no command buffer"); return; }   /* r108 (02-1) */ if ((uint32_t)f > 1) { RED1("vkCmdSetFrontFaceEXT %d invalid: drawn counter-clockwise", f); f = VK_FRONT_FACE_COUNTER_CLOCKWISE; }   /* r114 (02-9); r194 (02-6) */ rec_eds(cb, EDS_WIND, (uint32_t)f, 0, 0, 0, 0); }
VK(vkCmdSetPrimitiveTopologyEXT, void, VkCommandBuffer cb, VkPrimitiveTopology t) { if (!cb) { RED1("vkCmdSetPrimitiveTopologyEXT with no command buffer"); return; }   /* r108 (02-1) */
    if ((uint32_t)t > VK_PRIMITIVE_TOPOLOGY_PATCH_LIST) { RED1("vkCmdSetPrimitiveTopologyEXT %d invalid: drawn as triangles", t); t = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST; }   /* r114 (02-9); r194 (02-7) */
    if (t == VK_PRIMITIVE_TOPOLOGY_TRIANGLE_FAN) g_fan_pipes++;
    rec_eds(cb, EDS_PRIM, (uint32_t)t, 0, 0, 0, 0);
}
VK(vkCmdSetDepthTestEnableEXT, void, VkCommandBuffer cb, VkBool32 e) { if (!cb) { RED1("vkCmdSetDepthTestEnableEXT with no command buffer"); return; }   /* r108 (02-1) */ rec_eds(cb, EDS_DTEST, e != 0, 0, 0, 0, 0); }
VK(vkCmdSetDepthWriteEnableEXT, void, VkCommandBuffer cb, VkBool32 e) { if (!cb) { RED1("vkCmdSetDepthWriteEnableEXT with no command buffer"); return; }   /* r108 (02-1) */ rec_eds(cb, EDS_DWRITE, e != 0, 0, 0, 0, 0); }
VK(vkCmdSetDepthCompareOpEXT, void, VkCommandBuffer cb, VkCompareOp o) { if (!cb) { RED1("vkCmdSetDepthCompareOpEXT with no command buffer"); return; }   /* r108 (02-1) */ if ((uint32_t)o > 7) { RED1("vkCmdSetDepthCompareOpEXT %d invalid: drawn always", o); o = VK_COMPARE_OP_ALWAYS; }   /* r114 (02-9); r194 (02-7) */ rec_eds(cb, EDS_DCMP, (uint32_t)o, 0, 0, 0, 0); }
VK(vkCmdSetDepthBoundsTestEnableEXT, void, VkCommandBuffer cb, VkBool32 e) { if (!cb) { RED1("vkCmdSetDepthBoundsTestEnableEXT with no command buffer"); return; }   /* r108 (02-1) */ rec_eds(cb, EDS_DB_EN, e != 0, 0, 0, 0, 0); }
VK(vkCmdSetStencilTestEnableEXT, void, VkCommandBuffer cb, VkBool32 e) { if (!cb) { RED1("vkCmdSetStencilTestEnableEXT with no command buffer"); return; }   /* r108 (02-1) */ rec_eds(cb, EDS_STEST, e != 0, 0, 0, 0, 0); }
VK(vkCmdSetStencilOpEXT, void, VkCommandBuffer cb, VkStencilFaceFlags f, VkStencilOp fail, VkStencilOp pass, VkStencilOp dfail, VkCompareOp cmp) { if (!cb) { RED1("vkCmdSetStencilOpEXT with no command buffer"); return; }   /* r108 (02-1) */
    if (!f || (f & ~3u) || (uint32_t)fail > 7 || (uint32_t)pass > 7 || (uint32_t)dfail > 7 || (uint32_t)cmp > 7) {   /* r114 (02-9); r194 (02-8) */
        RED1("vkCmdSetStencilOpEXT face %#x ops %d/%d/%d cmp %d invalid: drawn keep/always", f, fail, pass, dfail, cmp);
        f &= 3u; if (!f) f = VK_STENCIL_FACE_FRONT_AND_BACK;
        if ((uint32_t)fail > 7) fail = VK_STENCIL_OP_KEEP;
        if ((uint32_t)pass > 7) pass = VK_STENCIL_OP_KEEP;
        if ((uint32_t)dfail > 7) dfail = VK_STENCIL_OP_KEEP;
        if ((uint32_t)cmp > 7) cmp = VK_COMPARE_OP_ALWAYS;
    }
    rec_eds(cb, EDS_SOP, f, (uint32_t)fail, (uint32_t)pass, (uint32_t)dfail, (uint32_t)cmp);
}
/* r64: EDS2 no existía ni se anunciaba; un pipeline con estos dynamic states caía en el RED de dynamic state desconocido
 * y dibujaba con el valor estático. Gemelos GL (RASTERIZER_DISCARD r62, POLYGON_OFFSET, PRIMITIVE_RESTART) y NVN. */
VK(vkCmdSetRasterizerDiscardEnableEXT, void, VkCommandBuffer cb, VkBool32 e) { if (!cb) { RED1("vkCmdSetRasterizerDiscardEnableEXT with no command buffer"); return; }   /* r108 (02-1) */ rec_eds(cb, EDS_DISCARD, e != 0, 0, 0, 0, 0); }
VK(vkCmdSetDepthBiasEnableEXT, void, VkCommandBuffer cb, VkBool32 e) { if (!cb) { RED1("vkCmdSetDepthBiasEnableEXT with no command buffer"); return; }   /* r108 (02-1) */ rec_eds(cb, EDS_BIAS_EN, e != 0, 0, 0, 0, 0); }
VK(vkCmdSetPrimitiveRestartEnableEXT, void, VkCommandBuffer cb, VkBool32 e) { if (!cb) { RED1("vkCmdSetPrimitiveRestartEnableEXT with no command buffer"); return; }   /* r108 (02-1) */ rec_eds(cb, EDS_RESTART, e != 0, 0, 0, 0, 0); }
// Vulkan 1.3 / 1.4 core names for promoted extended dynamic state and push descriptor commands
VK_ALIAS(vkCmdPushDescriptorSet, vkCmdPushDescriptorSetKHR);
VK_ALIAS(vkCmdPushDescriptorSetWithTemplate, vkCmdPushDescriptorSetWithTemplateKHR);
VK_ALIAS(vkCmdBindVertexBuffers2, vkCmdBindVertexBuffers2EXT);
VK_ALIAS(vkCmdSetViewportWithCount, vkCmdSetViewportWithCountEXT);
VK_ALIAS(vkCmdSetScissorWithCount, vkCmdSetScissorWithCountEXT);
VK_ALIAS(vkCmdSetCullMode, vkCmdSetCullModeEXT);
VK_ALIAS(vkCmdSetFrontFace, vkCmdSetFrontFaceEXT);
VK_ALIAS(vkCmdSetPrimitiveTopology, vkCmdSetPrimitiveTopologyEXT);
VK_ALIAS(vkCmdSetDepthTestEnable, vkCmdSetDepthTestEnableEXT);
VK_ALIAS(vkCmdSetDepthWriteEnable, vkCmdSetDepthWriteEnableEXT);
VK_ALIAS(vkCmdSetDepthCompareOp, vkCmdSetDepthCompareOpEXT);
VK_ALIAS(vkCmdSetDepthBoundsTestEnable, vkCmdSetDepthBoundsTestEnableEXT);
VK_ALIAS(vkCmdSetStencilTestEnable, vkCmdSetStencilTestEnableEXT);
VK_ALIAS(vkCmdSetStencilOp, vkCmdSetStencilOpEXT);
VK_ALIAS(vkCmdSetRasterizerDiscardEnable, vkCmdSetRasterizerDiscardEnableEXT);
VK_ALIAS(vkCmdSetDepthBiasEnable, vkCmdSetDepthBiasEnableEXT);
VK_ALIAS(vkCmdSetPrimitiveRestartEnable, vkCmdSetPrimitiveRestartEnableEXT);
/* r65: sufijos KHR de extensiones anunciadas (ver props2 arriba) */
VK_ALIAS(vkGetPhysicalDeviceProperties2KHR, vkGetPhysicalDeviceProperties2);
VK_ALIAS(vkGetPhysicalDeviceFeatures2KHR, vkGetPhysicalDeviceFeatures2);
VK_ALIAS(vkGetPhysicalDeviceFormatProperties2KHR, vkGetPhysicalDeviceFormatProperties2);
VK_ALIAS(vkGetPhysicalDeviceImageFormatProperties2KHR, vkGetPhysicalDeviceImageFormatProperties2);
VK_ALIAS(vkGetPhysicalDeviceQueueFamilyProperties2KHR, vkGetPhysicalDeviceQueueFamilyProperties2);
VK_ALIAS(vkGetPhysicalDeviceMemoryProperties2KHR, vkGetPhysicalDeviceMemoryProperties2);
VK_ALIAS(vkGetPhysicalDeviceSparseImageFormatProperties2KHR, vkGetPhysicalDeviceSparseImageFormatProperties2);
VK_ALIAS(vkGetBufferMemoryRequirements2KHR, vkGetBufferMemoryRequirements2);
VK_ALIAS(vkGetImageMemoryRequirements2KHR, vkGetImageMemoryRequirements2);
VK_ALIAS(vkGetImageSparseMemoryRequirements2KHR, vkGetImageSparseMemoryRequirements2);
VK_ALIAS_BIG(vkBindBufferMemory2KHR, vkBindBufferMemory2);   /* r208 (02-1): destino VKB */
VK_ALIAS_BIG(vkBindImageMemory2KHR, vkBindImageMemory2);   /* r208 (02-1): destino VKB */
VK_ALIAS(vkCreateDescriptorUpdateTemplateKHR, vkCreateDescriptorUpdateTemplate);
VK_ALIAS(vkDestroyDescriptorUpdateTemplateKHR, vkDestroyDescriptorUpdateTemplate);
VK_ALIAS(vkUpdateDescriptorSetWithTemplateKHR, vkUpdateDescriptorSetWithTemplate);
/* r127 (02-1): los 8 alias *2KHR van tras las definiciones *2
 * (abajo, antes de replay): VK_ALIAS referencia h_<destino> en su
 * inicializador y aqui aun no existian. */
VK_ALIAS(vkCmdBeginRenderingKHR, vkCmdBeginRendering);
VK_ALIAS(vkCmdEndRenderingKHR, vkCmdEndRendering);
VK_ALIAS(vkTrimCommandPoolKHR, vkTrimCommandPool);
VK(vkCmdDrawIndexed, void, VkCommandBuffer cb, uint32_t count, uint32_t inst, uint32_t first, int32_t voff, uint32_t first_inst) { if (!cb) { RED1("vkCmdDrawIndexed with no command buffer"); return; }   /* r108 (02-1) */
    /* r123 (02-7): first+count / first_inst+inst que envuelven
     * uint32 se grababan y el replay dibujaba otra cosa. */
    if (count > UINT32_MAX - first || inst > UINT32_MAX - first_inst) { RED1("vkCmdDrawIndexed first %u count %u firstInstance %u instances %u wrap", first, count, first_inst, inst); return; }
    *(c_drawi *)rec(cb, C_DRAWI, sizeof(c_drawi)) = (c_drawi){count, inst, first, voff, first_inst};
}
static int transfer_images(VkImage src, VkImageLayout sl, VkImage dst, VkImageLayout dl);   /* r116 (02-7): definido con blit/resolve, usado tambien por las copias */
static int transfer_src_image(VkImage im, VkImageLayout lay);
static int transfer_dst_image(VkImage im, VkImageLayout lay);
VK(vkCmdCopyBuffer, void, VkCommandBuffer cb, VkBuffer src, VkBuffer dst, uint32_t n, const VkBufferCopy *r) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *r,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, r, (size_t)r132_n0)) return; }
 r = (__typeof__(r))r132_s0.host;
 if (!cb) { RED1("vkCmdCopyBuffer with no command buffer"); return; }   /* r108 (02-1) */
    /* r117 (02-1): el gemelo buffer-buffer que r116 (02-7) dejo: sin
     * mirar nulo ni uso de transferencia, al reves que las demas copias. */
    if (!n || n > 65536 || (n && !r) || !handle_kind_is(src, HK_BUFFER) || !handle_kind_is(dst, HK_BUFFER) || !(src->usage & VK_BUFFER_USAGE_TRANSFER_SRC_BIT) || !(dst->usage & VK_BUFFER_USAGE_TRANSFER_DST_BIT))   /* r221 (02-6) */ { RED1("vkCmdCopyBuffer usage or region count"); return; }   /* r41: ver record_sets; r107 (02-9) */
    /* r123 (02-9): las regiones no se miraban al grabar: una fuera
     * de los buffers se saltaba en el replay en silencio. */
    for (uint32_t i = 0; i < n; i++)
        if (!r[i].size || r[i].srcOffset > src->size || r[i].size > src->size - r[i].srcOffset ||
            r[i].dstOffset > dst->size || r[i].size > dst->size - r[i].dstOffset) {
            RED1("vkCmdCopyBuffer region %u outside its buffers", i); return; }
    c_copyb *c = rec(cb, C_COPYB, sizeof *c + n * sizeof *r); c->src = src; c->dst = dst; c->n = n; if (n) memcpy(c->r, r, n * sizeof *r);   /* r109 (02-6) */
}
VK(vkCmdCopyBufferToImage, void, VkCommandBuffer cb, VkBuffer src, VkImage dst, VkImageLayout lay, uint32_t n, const VkBufferImageCopy *r) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *r,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, r, (size_t)r132_n0)) return; }
 r = (__typeof__(r))r132_s0.host;
 if (!cb) { RED1("vkCmdCopyBufferToImage with no command buffer"); return; }   /* r108 (02-1) */
    /* r116 (02-7): layout y uso se ignoraban, al reves que blit/resolve */
    if (!n || n > 65536 || (n && !r) || !handle_kind_is(src, HK_BUFFER) || !(src->usage & VK_BUFFER_USAGE_TRANSFER_SRC_BIT) || !transfer_dst_image(dst, lay) || dst->samples != 1)   /* r221 (02-6); r270 (03-2): buffer->MSAA abortaba en el blit, como blit/resolve ya exigian muestras */ { RED1("vkCmdCopyBufferToImage usage, layout, sample count or region count"); return; }   /* r107 (02-9) */
    c_copyb2i *c = rec(cb, C_COPYB2I, sizeof *c + n * sizeof *r); c->src = src; c->dst = dst; c->n = n; if (n) memcpy(c->r, r, n * sizeof *r);   /* r109 (02-6) */
}
VK(vkCmdDraw, void, VkCommandBuffer cb, uint32_t count, uint32_t inst, uint32_t first, uint32_t first_inst) { if (!cb) { RED1("vkCmdDraw with no command buffer"); return; }   /* r108 (02-1) */
    if (count > UINT32_MAX - first || inst > UINT32_MAX - first_inst) { RED1("vkCmdDraw first %u count %u firstInstance %u instances %u wrap", first, count, first_inst, inst); return; }   /* r123 (02-7) */
    *(c_draw *)rec(cb, C_DRAW, sizeof(c_draw)) = (c_draw){count, inst, first, first_inst};
}
VK(vkCmdDispatch, void, VkCommandBuffer cb, uint32_t x, uint32_t y, uint32_t z) { if (!cb) { RED1("vkCmdDispatch with no command buffer"); return; }   /* r108 (02-1) */
    /* r118 (02-10): 0 grupos se grababa y el replay lo saltaba en
     * silencio, y pasado el limite anunciado solo el replay avisaba;
     * al grabar, como el indirecto tras r117. */
    if (!x || !y || !z || x > 65535 || y > 65535 || z > 65535) { RED1("vkCmdDispatch %ux%ux%u workgroups not served", x, y, z); return; }
    *(c_dispatch *)rec(cb, C_DISPATCH, sizeof(c_dispatch)) = (c_dispatch){x, y, z, NULL, 0}; }
VK(vkCmdDispatchIndirect, void, VkCommandBuffer cb, VkBuffer b, VkDeviceSize o) { if (!cb) { RED1("vkCmdDispatchIndirect with no command buffer"); return; }   /* r108 (02-1) */
    /* r117 (02-3): buffer nulo se grababa como dispatch directo 0,0,0
     * (b nulo es el directo) y se saltaba en silencio; el uso indirecto
     * tampoco se miraba, como en el draw indirecto. */
    if (!handle_kind_is(b, HK_BUFFER) || !(b->usage & VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT)) { RED1("vkCmdDispatchIndirect without a live indirect buffer"); return; }   /* r221 (02-6) */
    /* r119 (02-2): el offset no se miraba al grabar (uso si, tras
     * r117 (02-3)): desalineado o fuera del buffer solo lo veia el
     * replay, como el dispatch directo antes de r118 (02-10). */
    if ((o & 3) || o > b->size || 12 > b->size - o) { RED1("vkCmdDispatchIndirect offset %llu outside its buffer", (unsigned long long)o); return; }
    *(c_dispatch *)rec(cb, C_DISPATCH, sizeof(c_dispatch)) = (c_dispatch){0, 0, 0, b, o}; }
// Metal has no base-workgroup coordinate: report and skip a non-zero base rather than dispatching with wrong global ids.
VK(vkCmdDispatchBase, void, VkCommandBuffer cb, uint32_t bx, uint32_t by, uint32_t bz, uint32_t x, uint32_t y, uint32_t z) { if (!cb) { RED1("vkCmdDispatchBase with no command buffer"); return; }   /* r108 (02-1) */
    if (bx || by || bz) { RED1("dispatch with a base workgroup (%u, %u, %u) not implemented", bx, by, bz); return; }
    h_vkCmdDispatch(cb, x, y, z);
}
VK(vkCmdSetBlendConstants, void, VkCommandBuffer cb, const float c[4]) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(16); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, c, (size_t)r132_n0)) return; }   /* r190 (02-1): el generador dejo un ? sin sustituir (parametro array const float c[4]): no compilaba */
 c = (__typeof__(c))r132_s0.host;
 if (!cb) { RED1("vkCmdSetBlendConstants with no command buffer"); return; }   /* r108 (02-1) */ /* r196 (02-6): sin constantes rechazaba sin grabar y las
     * anteriores seguian vivas; se graban ceros. */
    static const float r196_ceros[4] = {0};
    if (!c) { RED1("vkCmdSetBlendConstants without constants: drawn with zero constants"); c = r196_ceros; }   /* r107 (02-9) */
    /* r117 (02-8): NaN/inf iban crudos a setBlendColor. r194
     * (02-4): sin recorte a [0,1] (eso es GL); finito tal cual. */
    c_dyn *x = rec(cb, C_DYN, sizeof *x); x->what = 0; for (int i = 0; i < 4; i++) x->v[i] = fin_fl(c[i]) ? c[i] : 0; }
VK(vkCmdSetDepthBias, void, VkCommandBuffer cb, float c, float clamp, float slope) { if (!cb) { RED1("vkCmdSetDepthBias with no command buffer"); return; }   /* r108 (02-1) */
    /* r193 (02-5): rechazar sin grabar dejaba el bias anterior
     * vivo; el estatico no finito va a cero (r190). Grabar ceros. */
    if (!fin_fl(c) || !fin_fl(clamp) || !fin_fl(slope)) { RED1("vkCmdSetDepthBias %g %g %g not finite: drawn with no bias", (double)c, (double)clamp, (double)slope); c = clamp = slope = 0; }   /* r117 (02-8): NaN/inf a setDepthBias */
    c_dyn *x = rec(cb, C_DYN, sizeof *x); x->what = 1; x->v[0] = c; x->v[1] = clamp > 0 ? clamp : 0; x->v[2] = slope; x->v[3] = 0; }   /* r191 (02-9): gemelo dinamico */
VK(vkCmdSetLineWidth, void, VkCommandBuffer cb, float w) { if (!cb) { RED1("vkCmdSetLineWidth with no command buffer"); return; }   /* r108 (02-1) */
    if (w != 1.0f) RED1("vkCmdSetLineWidth %g not implemented: lines are one pixel wide", (double)w);   /* r116 (02-9): se descartaba sin mirar el valor */
}   // Metal draws lines one pixel wide (wideLines is not advertised: the width is 1)
VK(vkCmdSetDepthBounds, void, VkCommandBuffer cb, float lo, float hi) { if (!cb) { RED1("vkCmdSetDepthBounds with no command buffer"); return; }   /* r108 (02-1) */
    /* r119 (02-4): finito pero invertido o fuera de [0,1] se
     * grababa y dbnd_resolve lo recortaba en el replay en silencio,
     * como el NaN antes de r117 (02-8). */
    /* r193 (02-5): rechazar sin grabar dejaba los bounds
     * anteriores vivos; grabar un rango vacio que dbnd_resolve
     * lee como «nada pasa», como el estatico (nvn_dbnd.h). */
    if (!fin_fl(lo) || !fin_fl(hi) || lo < 0 || hi > 1 || lo > hi) { RED1("vkCmdSetDepthBounds %g %g not served: no fragment passes", (double)lo, (double)hi); lo = 2; hi = 1; }   /* r117 (02-8) */
    c_dyn *x = rec(cb, C_DYN, sizeof *x); x->what = 2; x->v[0] = lo; x->v[1] = hi; x->v[2] = x->v[3] = 0; }
VK(vkCmdSetDeviceMask, void, VkCommandBuffer cb, uint32_t m) { if (!cb) { RED1("vkCmdSetDeviceMask with no command buffer"); return; }   /* r108 (02-1) */ (void)cb; if (m != 1) RED1("device mask %#x: there is one device", m); }   // device groups of one device
static void rec_drawind(VkCommandBuffer cb, VkBuffer b, VkDeviceSize o, uint32_t count, uint32_t stride, int indexed) {
    if (!cb) { RED1("vkCmdDrawIndirect with no command buffer"); return; }   /* r108 (02-1) */
    if (!handle_kind_is(b, HK_BUFFER) || !(b->usage & VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT)) { RED1("vkCmdDrawIndirect without a live indirect buffer"); return; }   /* r221 (02-6) */   /* r117 (02-3) */
    /* r119 (02-3): gemelo del dispatch indirecto: offset, stride y
     * rango count*stride no se miraban al grabar y solo el replay
     * los rechazaba. Con count 1 el stride no se usa y no se exige. */
    /* r201 (02-6): drawCount 0 grababa un draw indirecto vacio
     * en silencio; Vulkan exige drawCount > 0. */
    if (!count) { RED1("vkCmdDrawIndirect with no draws"); return; }
    { uint64_t cmd = indexed ? sizeof(VkDrawIndexedIndirectCommand) : sizeof(VkDrawIndirectCommand);
      if (count && ((o & 3) || o > b->size || cmd > b->size - o ||
          (count > 1 && (stride < cmd || (stride & 3) || (uint64_t)(count - 1) > (b->size - o - cmd) / stride)))) {
          RED1("vkCmdDrawIndirect offset %llu count %u stride %u outside its buffer", (unsigned long long)o, count, stride); return; } }
    *(c_drawind *)rec(cb, C_DRAWIND, sizeof(c_drawind)) = (c_drawind){b, o, count, stride, indexed};
}
VK(vkCmdDrawIndirect, void, VkCommandBuffer cb, VkBuffer b, VkDeviceSize o, uint32_t count, uint32_t stride) { if (!cb) { RED1("vkCmdDrawIndirect with no command buffer"); return; }   /* r108 (02-1) */ rec_drawind(cb, b, o, count, stride, 0); }
VK(vkCmdDrawIndexedIndirect, void, VkCommandBuffer cb, VkBuffer b, VkDeviceSize o, uint32_t count, uint32_t stride) { if (!cb) { RED1("vkCmdDrawIndexedIndirect with no command buffer"); return; }   /* r108 (02-1) */ rec_drawind(cb, b, o, count, stride, 1); }
VK(vkCmdFillBuffer, void, VkCommandBuffer cb, VkBuffer dst, VkDeviceSize off, VkDeviceSize size, uint32_t data) { if (!cb) { RED1("vkCmdFillBuffer with no command buffer"); return; }   /* r108 (02-1) */
    /* r108 (02-8): offset/tamano no multiplos de 4 dejaban la cola sin
     * rellenar con patron de 4 bytes (UpdateBuffer ya exige alineacion) */
    if ((off & 3) || (size != VK_WHOLE_SIZE && (size & 3))) { RED1("vkCmdFillBuffer offset or size not a multiple of 4"); return; }
    /* r117 (02-2): destino nulo/sin uso de transferencia/fuera de rango
     * se grababa y solo el replay lo rechazaba, al reves que
     * UpdateBuffer, que valida todo al grabar. */
    /* r198 (02-10): size 0 (o WHOLE desde el final) se
     * grababa como un relleno que no rellena nada, sin RED;
     * Vulkan exige size > 0 y offset dentro del buffer. */
    if (!handle_kind_is(dst, HK_BUFFER) || !(dst->usage & VK_BUFFER_USAGE_TRANSFER_DST_BIT) || !size || off > dst->size   /* r221 (02-6) */ || (size == VK_WHOLE_SIZE && off >= dst->size) || (size != VK_WHOLE_SIZE && size > dst->size - off)) { RED1("vkCmdFillBuffer destination usage or range"); return; }
    *(c_fill *)rec(cb, C_FILL, sizeof(c_fill)) = (c_fill){dst, off, size, data};
}
VK(vkCmdUpdateBuffer, void, VkCommandBuffer cb, VkBuffer dst, VkDeviceSize off, VkDeviceSize size, const void *data) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(size,1,1<<28)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, data, (size_t)r132_n0)) return; }
 data = (__typeof__(data))r132_s0.host;
 if (!cb) { RED1("vkCmdUpdateBuffer with no command buffer"); return; }   /* r108 (02-1) */   // at most 65536 bytes, by the spec
    if (!handle_kind_is(dst, HK_BUFFER) || !data || !(dst->usage & VK_BUFFER_USAGE_TRANSFER_DST_BIT)   /* r221 (02-6) */ || !size || size > 65536 || ((off | size) & 3) || off > dst->size || size > dst->size - off) {
        RED1("vkCmdUpdateBuffer destination usage, alignment or range"); return;
    }
    c_update *c = rec(cb, C_UPDATE, sizeof *c + size); c->dst = dst; c->off = off; c->size = (uint32_t)size; memcpy(c->data, data, size);
}
static int transfer_src_image(VkImage im, VkImageLayout lay) {   /* r116 (02-7) */
    return handle_is_image(im) && (im->usage & VK_IMAGE_USAGE_TRANSFER_SRC_BIT) &&   /* r221 (02-6) */
        (lay == VK_IMAGE_LAYOUT_GENERAL || lay == VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL || lay == VK_IMAGE_LAYOUT_SHARED_PRESENT_KHR);
}
static int transfer_dst_image(VkImage im, VkImageLayout lay) {   /* r116 (02-7): destino de copia y de clear */
    return handle_is_image(im) && (im->usage & VK_IMAGE_USAGE_TRANSFER_DST_BIT) &&   /* r221 (02-6) */
        (lay == VK_IMAGE_LAYOUT_GENERAL || lay == VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL || lay == VK_IMAGE_LAYOUT_SHARED_PRESENT_KHR);
}
static int transfer_images(VkImage src, VkImageLayout sl, VkImage dst, VkImageLayout dl) {
    return transfer_src_image(src, sl) && transfer_dst_image(dst, dl);
}
VK(vkCmdBlitImage, void, VkCommandBuffer cb, VkImage src, VkImageLayout sl, VkImage dst, VkImageLayout dl, uint32_t n, const VkImageBlit *r, VkFilter f) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *r,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, r, (size_t)r132_n0)) return; }
 r = (__typeof__(r))r132_s0.host;
 if (!cb) { RED1("vkCmdBlitImage with no command buffer"); return; }   /* r108 (02-1) */
    if (!n || n > 65536 || (n && !r) || !transfer_images(src, sl, dst, dl) || src->samples != 1 || dst->samples != 1 || (f != VK_FILTER_NEAREST && f != VK_FILTER_LINEAR)) {   /* r107 (02-9) */
        RED1("vkCmdBlitImage usage, layout, sample count, filter or region count"); return;
    }
    c_blit *c = rec(cb, C_BLIT, sizeof *c + n * sizeof *r);
    c->src = src; c->dst = dst; c->filter = f; c->n = n; if (n) memcpy(c->r, r, n * sizeof *r);   /* r109 (02-6) */
}
VK(vkCmdResolveImage, void, VkCommandBuffer cb, VkImage src, VkImageLayout sl, VkImage dst, VkImageLayout dl, uint32_t n, const VkImageResolve *r) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *r,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, r, (size_t)r132_n0)) return; }
 r = (__typeof__(r))r132_s0.host;
 if (!cb) { RED1("vkCmdResolveImage with no command buffer"); return; }   /* r108 (02-1) */
    if (!n || n > 65536 || (n && !r) || !transfer_images(src, sl, dst, dl) || src->fmt != dst->fmt || src->samples <= 1 || dst->samples != 1) {   /* r107 (02-9) */
        RED1("vkCmdResolveImage usage, layout, format, sample count or region count"); return;
    }
    c_resolve *c = rec(cb, C_RESOLVE, sizeof *c + n * sizeof *r);
    c->src = src; c->dst = dst; c->n = n; if (n) memcpy(c->r, r, n * sizeof *r);   /* r109 (02-6) */
}
VK(vkCmdClearAttachments, void, VkCommandBuffer cb, uint32_t n, const VkClearAttachment *a, uint32_t nr, const VkClearRect *r) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *a,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, a, (size_t)r132_n0)) return; }
 a = (__typeof__(a))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(r132_bytes(nr,sizeof *r,1<<20)); if (r132_n1 < 0 || !r132_snap_in(&r132_s1, r, (size_t)r132_n1)) return; }
 r = (__typeof__(r))r132_s1.host;
 if (!cb) { RED1("vkCmdClearAttachments with no command buffer"); return; }   /* r108 (02-1) */
    if (!n || !nr || n > 64 || nr > 65536 || !a || !r) { RED1("vkCmdClearAttachments with %u attachments, %u rects", n, nr); return; }   /* r107 (02-9); r198 (02-10): conteo 0 grabado en silencio */
    /* r117 (02-7): aspectMask 0, ajeno o COLOR mezclado con DEPTH/
     * STENCIL se grababa y el replay solo limpiaba parte (el color exige
     * aspect exacto) o nada, en silencio; colorAttachment pasado de 8
     * igual. */
    for (uint32_t i = 0; i < n; i++) {
        VkImageAspectFlags am = a[i].aspectMask;   /* r171 (02-8): a[i].aspectMask leido seis veces por attachment */
        if (!am || (am & ~(VK_IMAGE_ASPECT_COLOR_BIT | VK_IMAGE_ASPECT_DEPTH_BIT | VK_IMAGE_ASPECT_STENCIL_BIT)) ||   /* r171 (02-8) */
            ((am & VK_IMAGE_ASPECT_COLOR_BIT) && am != VK_IMAGE_ASPECT_COLOR_BIT) ||   /* r171 (02-8) */
            (am == VK_IMAGE_ASPECT_COLOR_BIT && a[i].colorAttachment >= 8)) {   /* r171 (02-8) */
            RED1("vkCmdClearAttachments aspect %#x attachment %u not served", am, a[i].colorAttachment); return; }   /* r171 (02-8) */
    }
    /* r122 (02-2): los rects no se miraban: offset negativo, extent
     * pasado de lo anunciado o capas 0/pasadas se grababan y el
     * replay recortaba a su manera, como el renderArea de r121. */
    for (uint32_t i = 0; i < nr; i++) {
        VkRect2D rc = r[i].rect;   /* r171 (02-8): r[i].rect.offset/extent recalculados en cada cota por rect */
        if (rc.offset.x < 0 || rc.offset.y < 0 ||   /* r171 (02-8) */
            !rc.extent.width || rc.extent.width > 16384 ||   /* r171 (02-8) */
            !rc.extent.height || rc.extent.height > 16384 ||   /* r171 (02-8) */
            (uint32_t)rc.offset.x + rc.extent.width > 16384 ||   /* r171 (02-8) */
            (uint32_t)rc.offset.y + rc.extent.height > 16384 ||   /* r171 (02-8) */
            !r[i].layerCount || r[i].baseArrayLayer > 2048 || r[i].layerCount > 2048 - r[i].baseArrayLayer) {
            RED1("vkCmdClearAttachments rect or layers not served"); return; }
    }
    c_cleara *c = rec(cb, C_CLEARA, sizeof *c + n * sizeof *a + nr * sizeof *r);
    c->n = n; c->rects = nr; if (n) memcpy(c->attachments, a, n * sizeof *a); if (nr) memcpy(c->attachments + n, r, nr * sizeof *r);   /* r109 (02-6) */
}
VK(vkCmdNextSubpass, void, VkCommandBuffer cb, VkSubpassContents sc) { if (!cb) { RED1("vkCmdNextSubpass with no command buffer"); return; }   /* r108 (02-1) */ (void)cb; if ((uint32_t)sc > VK_SUBPASS_CONTENTS_SECONDARY_COMMAND_BUFFERS) RED1("vkCmdNextSubpass subpass contents %d invalid", sc);   /* r199 (02-9) */ RED1("render passes with several subpasses not implemented: the next subpass draws into the first one's attachments"); }
// Events: one serial queue runs every command in order, so a wait on an event set earlier on the queue is already met; the event's state is for the host to read
VK(vkCreateEvent, VkResult, VkDevice d, const VkEventCreateInfo *ci, const VkAllocationCallbacks *a, VkEvent *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    (void)d; (void)a; if (!ci || !out || (ci->flags & ~VK_EVENT_CREATE_DEVICE_ONLY_BIT)) return VK_ERROR_INITIALIZATION_FAILED;   /* r108 (02-2); r113 (02-4): ci nulo/flags ajenos */
    VkEvent e = zalloc(sizeof *e); atomic_store(&e->val, FENCE_NONE); e->device_only = !!(ci->flags & VK_EVENT_CREATE_DEVICE_ONLY_BIT); *out = handle_live(e, HK_EVENT); return VK_SUCCESS;   /* r121 (02-8) */
}
VK(vkDestroyEvent, void, VkDevice d, VkEvent e, const VkAllocationCallbacks *a) { (void)d; (void)a; if (handle_claim(e, HK_EVENT)) handle_quarantine(e); }   /* r155 (02-5) */
VK(vkGetEventStatus, VkResult, VkDevice d, VkEvent e) { (void)d; if (!handle_kind_is(e, HK_EVENT)) { RED1("vkGetEventStatus with a forged or destroyed event"); return VK_ERROR_INITIALIZATION_FAILED; }   /* r255 (03-4): gemelo de vkGetFenceStatus r254 03-4, contestaba EVENT_RESET para siempre; vkSetEvent/vkResetEvent ya daban error */ if (e->device_only) { RED1("vkGetEventStatus of a device-only event"); return VK_EVENT_RESET; }   /* r121 (02-8) */ uint64_t v = atomic_load(&e->val); return v != FENCE_NONE && atomic_load(&g_done) >= v ? VK_EVENT_SET : VK_EVENT_RESET; }   /* r108 (02-2) */
VK(vkSetEvent, VkResult, VkDevice d, VkEvent e) { (void)d; if (!handle_kind_is(e, HK_EVENT) || e->device_only) { if (handle_kind_is(e, HK_EVENT)) RED1("vkSetEvent of a device-only event"); return VK_ERROR_INITIALIZATION_FAILED; }   /* r221 (02-7) */   /* r121 (02-8) */ atomic_store(&e->val, 0); return VK_SUCCESS; }   /* r108 (02-2) */
VK(vkResetEvent, VkResult, VkDevice d, VkEvent e) { (void)d; if (!handle_kind_is(e, HK_EVENT) || e->device_only) { if (handle_kind_is(e, HK_EVENT)) RED1("vkResetEvent of a device-only event"); return VK_ERROR_INITIALIZATION_FAILED; }   /* r221 (02-7) */   /* r121 (02-8) */ atomic_store(&e->val, FENCE_NONE); return VK_SUCCESS; }   /* r108 (02-2) */
/* r119 (02-5): las etapas clasicas de eventos y barreras se
 * descartaban sin mirar (los flags de dependencia si, tras r117/
 * r118): etapa 0 o bits ajenos se aceptaban en silencio. */
static int stage_flags_ok(VkPipelineStageFlags st) {
    return st && !(st & ~(VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT | VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT | VK_PIPELINE_STAGE_VERTEX_INPUT_BIT |
        VK_PIPELINE_STAGE_VERTEX_SHADER_BIT | VK_PIPELINE_STAGE_TESSELLATION_CONTROL_SHADER_BIT | VK_PIPELINE_STAGE_TESSELLATION_EVALUATION_SHADER_BIT |
        VK_PIPELINE_STAGE_GEOMETRY_SHADER_BIT | VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT | VK_PIPELINE_STAGE_EARLY_FRAGMENT_TESTS_BIT |
        VK_PIPELINE_STAGE_LATE_FRAGMENT_TESTS_BIT | VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT | VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT |
        VK_PIPELINE_STAGE_TRANSFER_BIT | VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT | VK_PIPELINE_STAGE_HOST_BIT |
        VK_PIPELINE_STAGE_ALL_GRAPHICS_BIT | VK_PIPELINE_STAGE_ALL_COMMANDS_BIT));
}
/* r121 (02-4): bits de etapa 2 conocidos (los de WriteTimestamp2);
 * ResetEvent2 los descartaba sin mirar. */
static int stage2_flags_ok(VkPipelineStageFlags2 st) {
    return !(st & ~(VK_PIPELINE_STAGE_2_TOP_OF_PIPE_BIT | VK_PIPELINE_STAGE_2_DRAW_INDIRECT_BIT | VK_PIPELINE_STAGE_2_VERTEX_INPUT_BIT |
        VK_PIPELINE_STAGE_2_VERTEX_SHADER_BIT | VK_PIPELINE_STAGE_2_TESSELLATION_CONTROL_SHADER_BIT | VK_PIPELINE_STAGE_2_TESSELLATION_EVALUATION_SHADER_BIT |
        VK_PIPELINE_STAGE_2_GEOMETRY_SHADER_BIT | VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT | VK_PIPELINE_STAGE_2_EARLY_FRAGMENT_TESTS_BIT |
        VK_PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT | VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT | VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT |
        VK_PIPELINE_STAGE_2_ALL_TRANSFER_BIT | VK_PIPELINE_STAGE_2_TRANSFER_BIT | VK_PIPELINE_STAGE_2_BOTTOM_OF_PIPE_BIT | VK_PIPELINE_STAGE_2_HOST_BIT |
        VK_PIPELINE_STAGE_2_ALL_GRAPHICS_BIT | VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT | VK_PIPELINE_STAGE_2_COPY_BIT | VK_PIPELINE_STAGE_2_RESOLVE_BIT |
        VK_PIPELINE_STAGE_2_BLIT_BIT | VK_PIPELINE_STAGE_2_CLEAR_BIT | VK_PIPELINE_STAGE_2_INDEX_INPUT_BIT | VK_PIPELINE_STAGE_2_VERTEX_ATTRIBUTE_INPUT_BIT |
        VK_PIPELINE_STAGE_2_PRE_RASTERIZATION_SHADERS_BIT));
}
/* r197 (02-3): las mascaras de etapa dentro de las barreras de
 * un DependencyInfo no se miraban (solo conteos y flags de
 * dependencia): bits ajenos en Barrier2/SetEvent2/WaitEvents2
 * se aceptaban en silencio, al reves que las etapas clasicas
 * de r119 (02-5). NONE (0) si vale en una barrera sync2. */
static int dep_stages_ok(const VkDependencyInfo *di) {
    for (uint32_t i = 0; i < di->memoryBarrierCount; i++)
        if (!stage2_flags_ok(di->pMemoryBarriers[i].srcStageMask) || !stage2_flags_ok(di->pMemoryBarriers[i].dstStageMask)) return 0;
    for (uint32_t i = 0; i < di->bufferMemoryBarrierCount; i++)
        if (!stage2_flags_ok(di->pBufferMemoryBarriers[i].srcStageMask) || !stage2_flags_ok(di->pBufferMemoryBarriers[i].dstStageMask)) return 0;
    for (uint32_t i = 0; i < di->imageMemoryBarrierCount; i++)
        if (!stage2_flags_ok(di->pImageMemoryBarriers[i].srcStageMask) || !stage2_flags_ok(di->pImageMemoryBarriers[i].dstStageMask)) return 0;
    return 1;
}
VK(vkCmdSetEvent, void, VkCommandBuffer cb, VkEvent e, VkPipelineStageFlags st) { if (!cb) { RED1("vkCmdSetEvent with no command buffer"); return; }   /* r108 (02-1) */
    if (!stage_flags_ok(st)) { RED1("vkCmdSetEvent stage %#x not served", st); return; }   /* r119 (02-5) */
    if (!handle_kind_is(e, HK_EVENT)) { RED1("vkCmdSetEvent with no live event"); return; }   /* r221 (02-6) */   /* r117 (02-5): evento nulo grabado, el replay lo saltaba en silencio */
    *(c_ev *)rec(cb, C_EV, sizeof(c_ev)) = (c_ev){e, 1}; }
VK(vkCmdResetEvent, void, VkCommandBuffer cb, VkEvent e, VkPipelineStageFlags st) { if (!cb) { RED1("vkCmdResetEvent with no command buffer"); return; }   /* r108 (02-1) */
    if (!stage_flags_ok(st)) { RED1("vkCmdResetEvent stage %#x not served", st); return; }   /* r119 (02-5) */
    if (!handle_kind_is(e, HK_EVENT)) { RED1("vkCmdResetEvent with no live event"); return; }   /* r221 (02-6) */   /* r117 (02-5) */
    *(c_ev *)rec(cb, C_EV, sizeof(c_ev)) = (c_ev){e, 0}; }
static void rec_evwait(VkCommandBuffer cb, uint32_t n, const VkEvent *e) {   /* r108 (02-9) */
    if (!n) { RED1("vkCmdWaitEvents with no events"); return; }   /* r199 (02-6) */
    if (n > 65536 || !e) { RED1("vkCmdWaitEvents with %u events", n); return; }
    for (uint32_t i = 0; i < n; i++) if (!handle_kind_is(e[i], HK_EVENT)) { RED1("vkCmdWaitEvents with a null or forged event"); return; }   /* r221 (02-6) */   /* r117 (02-5) */
    c_evwait *c = rec(cb, C_EVWAIT, sizeof *c + n * sizeof *e); c->n = n; if (n) memcpy(c->e, e, n * sizeof *e);   /* r109 (02-6) */
}
VK(vkCmdWaitEvents, void, VkCommandBuffer cb, uint32_t n, const VkEvent *e, VkPipelineStageFlags s, VkPipelineStageFlags d, uint32_t nm, const VkMemoryBarrier *m,
   uint32_t nb, const VkBufferMemoryBarrier *b, uint32_t ni, const VkImageMemoryBarrier *i) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s2 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s3 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *e,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, e, (size_t)r132_n0)) return; }
 e = (__typeof__(e))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(r132_bytes(nm,sizeof *m,1<<20)); if (r132_n1 < 0 || !r132_snap_in(&r132_s1, m, (size_t)r132_n1)) return; }
 m = (__typeof__(m))r132_s1.host;
 { int64_t r132_n2 = (int64_t)(r132_bytes(nb,sizeof *b,1<<20)); if (r132_n2 < 0 || !r132_snap_in(&r132_s2, b, (size_t)r132_n2)) return; }
 b = (__typeof__(b))r132_s2.host;
 { int64_t r132_n3 = (int64_t)(r132_bytes(ni,sizeof *i,1<<20)); if (r132_n3 < 0 || !r132_snap_in(&r132_s3, i, (size_t)r132_n3)) return; }
 i = (__typeof__(i))r132_s3.host;
 for (uint32_t r132_i=0;m&&r132_i<nm;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(m[r132_i].pNext),0)) return;
 for (uint32_t r132_i=0;b&&r132_i<nb;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(b[r132_i].pNext),0)) return;
 for (uint32_t r132_i=0;i&&r132_i<ni;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(i[r132_i].pNext),0)) return;
 if (!cb) { RED1("vkCmdWaitEvents with no command buffer"); return; }   /* r108 (02-1) */
    if (!stage_flags_ok(s) || !stage_flags_ok(d)) { RED1("vkCmdWaitEvents stages %#x -> %#x not served", s, d); return; }   /* r119 (02-5) */
    /* r116 (02-6): las barreras que acompanan la espera se ignoraban y
     * el encoder no se cerraba, al reves que PipelineBarrier con las
     * mismas barreras. */
    if ((nm && !m) || (nb && !b) || (ni && !i)) { RED1("vkCmdWaitEvents with barrier count and no array"); return; }
    rec_evwait(cb, n, e);   /* r108 (02-9): la espera se graba y el replay avisa si el evento no esta senalado */
    if (nm || nb || ni) rec(cb, C_BARRIER, 0);
}
VK(vkCmdExecuteCommands, void, VkCommandBuffer cb, uint32_t n, const VkCommandBuffer *cbs) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *cbs,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, cbs, (size_t)r132_n0)) return; }
 cbs = (__typeof__(cbs))r132_s0.host;
 if (!cb) { RED1("vkCmdExecuteCommands with no command buffer"); return; }   /* r108 (02-1) */
    if (!cb_is_live(cb)) { RED1("vkCmdExecuteCommands with a forged or freed command buffer"); return; }   /* r224 (02-1): rec() iba al sumidero pero el memset(cb->sets) final escribia en el muerto */
    if (n > 65536 || (n && !cbs)) { RED1("vkCmdExecuteCommands with %u command buffers", n); return; }   /* r107 (02-9) */
    /* r118 (02-9): el nivel del anfitrion no se miraba (un secundario
     * ejecutando secundarios se grababa igual) y ejecutarse a si
     * mismo se reproducia hasta el corte de profundidad del replay,
     * varias veces, en vez de rechazarse al grabar. */
    if (cb_is_live(cb) && cb->level == VK_COMMAND_BUFFER_LEVEL_SECONDARY) { RED1("vkCmdExecuteCommands from a secondary command buffer"); return; }
    for (uint32_t i = 0; i < n; i++) if (cbs[i] == cb) { RED1("vkCmdExecuteCommands executing itself"); return; }
    /* r116 (02-5): un primario ejecutado desde otro se reproducia como
     * secundario sin aviso; el nivel ahora se guarda al asignar. */
    for (uint32_t i = 0; i < n; i++) if (cbs[i] && cb_is_live(cbs[i]) && cbs[i]->level == VK_COMMAND_BUFFER_LEVEL_PRIMARY) RED1("vkCmdExecuteCommands with a primary command buffer");
    /* r117 (02-9): una entrada nula o ya liberada se grababa igual: la
     * nula se saltaba en silencio y la liberada se reproducia sobre
     * memoria muerta (el replay no mira vivos). Solo entran los vivos. */
    uint32_t live_n = 0; for (uint32_t i = 0; i < n; i++) live_n += cbs[i] && cb_is_live(cbs[i]);
    if (live_n != n) RED1("vkCmdExecuteCommands with %u null or freed command buffers", n - live_n);
    /* r121 (02-2): sin secundarios vivos se grababa un exec vacio y
     * se borraban los sets registrados del primario. */
    if (!live_n) { if (!n) RED1("vkCmdExecuteCommands with no command buffers"); return; }
    c_exec *c = rec(cb, C_EXEC, sizeof *c + live_n * sizeof *cbs); c->n = live_n;
    for (uint32_t i = 0, k = 0; i < n; i++) if (cbs[i] && cb_is_live(cbs[i])) c->cb[k++] = cbs[i];
    memset(cb->sets, 0, sizeof cb->sets);   // a secondary has independent descriptor state
}
// Query results copied into a buffer are written when the submit completes (the pools' results are the CPU's): the CPU sees them after the submit's fence, a later GPU command
// of the same submit does not
VK(vkCmdCopyQueryPoolResults, void, VkCommandBuffer cb, VkQueryPool q, uint32_t first, uint32_t n, VkBuffer dst, VkDeviceSize off, VkDeviceSize stride, VkQueryResultFlags fl) { if (!cb) { RED1("vkCmdCopyQueryPoolResults with no command buffer"); return; }   /* r108 (02-1) */
    /* r121 (02-3): n=0 saltaba la validacion de flags de abajo. */
    /* r118 (02-7): flags de resultado ajenos (o WAIT+PARTIAL, que se
     * excluyen) se grababan y el replay los interpretaba a su manera
     * en silencio, como los de query tras r117 (02-6). */
    if ((fl & ~(VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WAIT_BIT | VK_QUERY_RESULT_WITH_AVAILABILITY_BIT | VK_QUERY_RESULT_PARTIAL_BIT)) ||
        ((fl & VK_QUERY_RESULT_WAIT_BIT) && (fl & VK_QUERY_RESULT_PARTIAL_BIT))) { RED1("vkCmdCopyQueryPoolResults flags %#x not served", fl); return; }
    if (!n) { RED1("vkCmdCopyQueryPoolResults with no queries"); return; }   /* r121 (02-3); r199 (02-6) */
    uint32_t word = fl & VK_QUERY_RESULT_64_BIT ? 8 : 4;
    uint32_t row = word * (fl & VK_QUERY_RESULT_WITH_AVAILABILITY_BIT ? 2 : 1);
    if (!handle_kind_is(q, HK_QUERY) || !handle_kind_is(dst, HK_BUFFER) || first > q->n || n > q->n - first || !(dst->usage & VK_BUFFER_USAGE_TRANSFER_DST_BIT)   /* r221 (02-6) */ || (off % word) || off > dst->size || row > dst->size - off ||
        (n > 1 && (stride < row || (stride % word) || stride > (dst->size - off - row) / (n - 1)))) {
        RED1("query copy range, destination usage or alignment"); return;
    }
    *(c_qcopy *)rec(cb, C_QCOPY, sizeof(c_qcopy)) = (c_qcopy){q, first, n, dst, off, stride, fl};
}
VK(vkCmdPushConstants, void, VkCommandBuffer cb, VkPipelineLayout l, VkShaderStageFlags st, uint32_t off, uint32_t size, const void *v) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 /* r263 (03-3): size pasado de la cota del snapshot (o v ilegible)
  * retornaba en silencio y las constantes anteriores seguian vivas,
  * contra la politica de cero de r195 de abajo. Sin foto, v nulo y
  * la rama de rango graba el cero recortado. */
 { int64_t r132_n0 = (int64_t)(r132_bytes(size,1,65536)); if (r132_n0 >= 0 && !r132_snap_in(&r132_s0, v, (size_t)r132_n0)) r132_s0.host = NULL; }
 v = (__typeof__(v))r132_s0.host;
 if (!cb) { RED1("vkCmdPushConstants with no command buffer"); return; }   /* r108 (02-1) */
    /* r195 (02-7): rechazar sin grabar dejaba vivas las
     * constantes anteriores; se graba el rango pedido a cero
     * en todas las etapas (recortado a los 256). */
    if (off >= 256 || size > 256 - off || (size && !v)) { RED1("push constant out of range: offset %u length %u, zeroed", off, size); uint32_t zo = off < 256 ? off : 0, zs = off < 256 ? (size > 256 - off ? 256 - off : size) : 256; if (!zs) zs = 256 - zo; c_push *c = rec(cb, C_PUSH, sizeof *c + zs); c->off = zo; c->size = zs; c->stages = VK_SHADER_STAGE_ALL_GRAPHICS | VK_SHADER_STAGE_COMPUTE_BIT; memset(c->data, 0, zs); return; }   /* r107 (02-9) */
    /* r115 (02-6): offset/size sin alinear a 4, etapas 0 o ajenas y
     * layout nulo se grababan; el replay copia por etapa conocida, asi
     * que con etapas 0/ajenas el push no llegaba a ningun shader. */
    /* r120 (02-6): size 0 y un rango pasado del push range del
     * layout (pc_size) se grababan: el shader leia constantes que
     * el layout no declara. */
    if (!handle_kind_is(l, HK_PIPELAYOUT) || !size || off + size > l->pc_size   /* r221 (02-6) */ || (off & 3) || (size & 3) || !st || (st != VK_SHADER_STAGE_ALL && (st & ~(VK_SHADER_STAGE_ALL_GRAPHICS | VK_SHADER_STAGE_COMPUTE_BIT)))) {
        RED1("vkCmdPushConstants layout %p stages %#x offset %u size %u not served, zeroed", (void *)l, st, off, size);   /* r195 (02-7) */
        uint32_t zs = size ? size : 256 - off; c_push *c = rec(cb, C_PUSH, sizeof *c + zs); c->off = off; c->size = zs; c->stages = VK_SHADER_STAGE_ALL_GRAPHICS | VK_SHADER_STAGE_COMPUTE_BIT; memset(c->data, 0, zs); return;
    }
    /* r121 (02-5): pc_size es el total; un push a una etapa sin
     * rango que lo cubra pasaba igual. */
    { static const VkShaderStageFlags bits[] = {VK_SHADER_STAGE_VERTEX_BIT, VK_SHADER_STAGE_TESSELLATION_CONTROL_BIT,
          VK_SHADER_STAGE_TESSELLATION_EVALUATION_BIT, VK_SHADER_STAGE_GEOMETRY_BIT, VK_SHADER_STAGE_FRAGMENT_BIT, VK_SHADER_STAGE_COMPUTE_BIT};
      for (size_t bi2 = 0; bi2 < sizeof bits / sizeof *bits; bi2++) {
          if (!(st & bits[bi2])) continue;
          int covered = 0;
          for (uint32_t ri2 = 0; ri2 < l->npc && !covered; ri2++) {
              const VkPushConstantRange *r = &l->pc[ri2];
              covered = (r->stageFlags & bits[bi2]) && r->offset <= off && off + size <= r->offset + r->size;
          }
          if (!covered) { RED1("vkCmdPushConstants stage %#x offset %u size %u outside its push ranges, zeroed", bits[bi2], off, size); c_push *c = rec(cb, C_PUSH, sizeof *c + size); c->off = off; c->size = size; c->stages = VK_SHADER_STAGE_ALL_GRAPHICS | VK_SHADER_STAGE_COMPUTE_BIT; memset(c->data, 0, size); return; }   /* r195 (02-7) */
      } }
    c_push *c = rec(cb, C_PUSH, sizeof *c + size); c->off = off; c->size = size; c->stages = st; if (size) memcpy(c->data, v, size);   /* r109 (02-6) */
}
VK(vkCmdCopyImage, void, VkCommandBuffer cb, VkImage src, VkImageLayout sl, VkImage dst, VkImageLayout dl, uint32_t n, const VkImageCopy *r) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *r,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, r, (size_t)r132_n0)) return; }
 r = (__typeof__(r))r132_s0.host;
 if (!cb) { RED1("vkCmdCopyImage with no command buffer"); return; }   /* r108 (02-1) */
    if (!n || n > 65536 || (n && !r) || !transfer_images(src, sl, dst, dl)) { RED1("vkCmdCopyImage usage, layout or region count"); return; }   /* r107 (02-9); r116 (02-7) */
    c_copyi *c = rec(cb, C_COPYI, sizeof *c + n * sizeof *r); c->src = src; c->dst = dst; c->n = n; if (n) memcpy(c->r, r, n * sizeof *r);   /* r109 (02-6) */
}
static void rec_stencil(VkCommandBuffer cb, int what, VkStencilFaceFlags faces, uint32_t v) { if (!cb) { RED1("a stencil command with no command buffer"); return; }   /* r108 (02-1) */
    /* r115 (02-7): cara 0 o bits fuera de front/back se grababan y el
     * replay no aplicaba nada, en silencio (r114 (02-9) en StencilOp). */
    /* r195 (02-2): rechazar sin grabar dejaba vivos la mascara/
     * referencia anteriores (gemelo de r194 (02-8) en
     * StencilOp): se graba sobre las caras validas, o ambas. */
    if (!faces || (faces & ~3u)) { RED1("a stencil command with face flags %#x invalid: applied to the valid faces", faces); faces &= 3u; if (!faces) faces = VK_STENCIL_FACE_FRONT_AND_BACK; }
    *(c_stencil *)rec(cb, C_STENCIL, sizeof(c_stencil)) = (c_stencil){what, faces, v};
}
VK(vkCmdSetStencilCompareMask, void, VkCommandBuffer cb, VkStencilFaceFlags f, uint32_t v) { if (!cb) { RED1("vkCmdSetStencilCompareMask with no command buffer"); return; }   /* r108 (02-1) */ rec_stencil(cb, 0, f, v); }
VK(vkCmdSetStencilWriteMask, void, VkCommandBuffer cb, VkStencilFaceFlags f, uint32_t v) { if (!cb) { RED1("vkCmdSetStencilWriteMask with no command buffer"); return; }   /* r108 (02-1) */ rec_stencil(cb, 1, f, v); }
VK(vkCmdSetStencilReference, void, VkCommandBuffer cb, VkStencilFaceFlags f, uint32_t v) { if (!cb) { RED1("vkCmdSetStencilReference with no command buffer"); return; }   /* r108 (02-1) */ rec_stencil(cb, 2, f, v); }
static void rec_clear(VkCommandBuffer cb, VkImage im, VkImageLayout lay, int ds, const VkClearValue *v, uint32_t n, const VkImageSubresourceRange *r) {
    if (!cb) { RED1("vkCmdClearImage with no command buffer"); return; }   /* r108 (02-1) */
    if (!n || n > 65536 || !r || !v || !transfer_dst_image(im, lay)) { RED1("vkCmdClear*Image usage, layout or range count"); return; }   /* r107 (02-9); r116 (02-7); r198 (02-10) */
    /* r121 (02-6): clear de color sobre depth (pase con attachment
     * de color sobre textura depth) y clear DS sobre color/aspecto
     * ausente (nada, en silencio) se grababan igual. */
    if (!ds && im->f->kind != K_COLOR && im->f->kind != K_INT) { RED1("vkCmdClearColorImage on a depth/stencil image"); return; }
    if (ds && !fmt_has_depth(im->f) && !fmt_has_stencil(im->f)) { RED1("vkCmdClearDepthStencilImage on a colour image"); return; }
    for (uint32_t i = 0; i < n; i++) {
        VkImageAspectFlags asp = r[i].aspectMask;
        int ok = ds ? (asp && !(asp & ~(VK_IMAGE_ASPECT_DEPTH_BIT | VK_IMAGE_ASPECT_STENCIL_BIT)) &&
                       (!(asp & VK_IMAGE_ASPECT_DEPTH_BIT) || fmt_has_depth(im->f)) &&
                       (!(asp & VK_IMAGE_ASPECT_STENCIL_BIT) || fmt_has_stencil(im->f)))
                    : asp == VK_IMAGE_ASPECT_COLOR_BIT;
        if (!ok) { RED1("vkCmdClear*Image aspect %#x not in its format", asp); return; }
        /* r197 (02-4): nivel/capa fuera de la imagen o conteo 0
         * se grababa y el replay lo saltaba o recortaba en
         * silencio (C_CLEARI); el clear no ocurria sin RED. */
        if (r[i].baseMipLevel >= im->mips || !r[i].levelCount ||
            (r[i].levelCount != VK_REMAINING_MIP_LEVELS && r[i].levelCount > im->mips - r[i].baseMipLevel) ||
            (im->type != VK_IMAGE_TYPE_3D && (r[i].baseArrayLayer >= im->layers || !r[i].layerCount ||
             (r[i].layerCount != VK_REMAINING_ARRAY_LAYERS && r[i].layerCount > im->layers - r[i].baseArrayLayer)))) {
            RED1("vkCmdClear*Image range level %u+%u layer %u+%u outside its image", r[i].baseMipLevel, r[i].levelCount, r[i].baseArrayLayer, r[i].layerCount); return; }
    }
    c_cleari *c = rec(cb, C_CLEARI, sizeof *c + n * sizeof *r); c->im = im; c->ds = ds; c->v = *v; c->n = n; if (n) memcpy(c->r, r, n * sizeof *r);   /* r109 (02-6) */
}
VK(vkCmdClearColorImage, void, VkCommandBuffer cb, VkImage im, VkImageLayout lay, const VkClearColorValue *col, uint32_t n, const VkImageSubresourceRange *r) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *col); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, col, (size_t)r132_n0)) return; }
 col = (__typeof__(col))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(r132_bytes(n,sizeof *r,1<<20)); if (r132_n1 < 0 || !r132_snap_in(&r132_s1, r, (size_t)r132_n1)) return; }
 r = (__typeof__(r))r132_s1.host;
 if (!cb) { RED1("vkCmdClearColorImage with no command buffer"); return; }   /* r108 (02-1) */
    if (!col) { RED1("vkCmdClearColorImage without colour"); return; }   /* r107 (02-9) */ VkClearValue v; v.color = *col; rec_clear(cb, im, lay, 0, &v, n, r);   /* r116 (02-7) */
}
VK(vkCmdClearDepthStencilImage, void, VkCommandBuffer cb, VkImage im, VkImageLayout lay, const VkClearDepthStencilValue *dsv, uint32_t n, const VkImageSubresourceRange *r) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *dsv); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, dsv, (size_t)r132_n0)) return; }
 dsv = (__typeof__(dsv))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(r132_bytes(n,sizeof *r,1<<20)); if (r132_n1 < 0 || !r132_snap_in(&r132_s1, r, (size_t)r132_n1)) return; }
 r = (__typeof__(r))r132_s1.host;
 if (!cb) { RED1("vkCmdClearDepthStencilImage with no command buffer"); return; }   /* r108 (02-1) */
    if (!dsv) { RED1("vkCmdClearDepthStencilImage without value"); return; }   /* r107 (02-9) */ VkClearValue v; v.depthStencil = *dsv; rec_clear(cb, im, lay, 1, &v, n, r);   /* r116 (02-7) */
}
VK(vkCmdCopyImageToBuffer, void, VkCommandBuffer cb, VkImage src, VkImageLayout lay, VkBuffer dst, uint32_t n, const VkBufferImageCopy *r) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *r,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, r, (size_t)r132_n0)) return; }
 r = (__typeof__(r))r132_s0.host;
 if (!cb) { RED1("vkCmdCopyImageToBuffer with no command buffer"); return; }   /* r108 (02-1) */
    if (!n || n > 65536 || (n && !r) || !transfer_src_image(src, lay) || !handle_kind_is(dst, HK_BUFFER) || !(dst->usage & VK_BUFFER_USAGE_TRANSFER_DST_BIT) || src->samples != 1)   /* r221 (02-6); r270 (03-2): MSAA->buffer abortaba en el blit */ { RED1("vkCmdCopyImageToBuffer usage, layout, sample count or region count"); return; }   /* r107 (02-9); r116 (02-7) */
    c_copyi2b *c = rec(cb, C_COPYI2B, sizeof *c + n * sizeof *r); c->src = src; c->dst = dst; c->n = n; if (n) memcpy(c->r, r, n * sizeof *r);   /* r109 (02-6) */
}
/* r117 (02-6): pool nulo, indice/rango fuera del pool y flags de query
 * ajenos se grababan y el replay recortaba o rechazaba en silencio
 * (CopyQueryPoolResults ya validaba al grabar). */
static int query_at(VkQueryPool q, uint32_t first, uint32_t n) { return handle_kind_is(q, HK_QUERY) && first <= q->n && n <= q->n - first; }   /* r221 (02-6) */
VK(vkCmdResetQueryPool, void, VkCommandBuffer cb, VkQueryPool q, uint32_t first, uint32_t n) { if (!cb) { RED1("vkCmdResetQueryPool with no command buffer"); return; }   /* r108 (02-1) */
    if (!n || !query_at(q, first, n)) { RED1("vkCmdResetQueryPool range outside its pool"); return; }   /* r199 (02-6): queryCount 0 */
    *(c_query *)rec(cb, C_QRESET, sizeof(c_query)) = (c_query){q, first, n, 0}; }
VK(vkCmdWriteTimestamp, void, VkCommandBuffer cb, VkPipelineStageFlagBits st, VkQueryPool q, uint32_t i) { if (!cb) { RED1("vkCmdWriteTimestamp with no command buffer"); return; }   /* r108 (02-1) */
    /* r120 (02-5): un bit ajeno suelto pasaba el chequeo de un solo
     * bit, y un pool de oclusion aceptaba timestamps (y al reves en
     * Begin/EndQuery): el replay lo rechazaba o lo contaba mal. */
    if (!query_at(q, i, 1) || q->type != VK_QUERY_TYPE_TIMESTAMP || !stage_flags_ok(st) || (st & (st - 1))) { RED1("vkCmdWriteTimestamp pool, index or stage %#x not served", st); return; }
    *(c_query *)rec(cb, C_QTS, sizeof(c_query)) = (c_query){q, i, 1, st}; }
VK(vkCmdBeginQuery, void, VkCommandBuffer cb, VkQueryPool q, uint32_t i, VkQueryControlFlags f) { if (!cb) { RED1("vkCmdBeginQuery with no command buffer"); return; }   /* r108 (02-1) */
    if (!query_at(q, i, 1) || q->type != VK_QUERY_TYPE_OCCLUSION || (f & ~VK_QUERY_CONTROL_PRECISE_BIT)) { RED1("vkCmdBeginQuery pool, index or flags %#x not served", f); return; }   /* r120 (02-5) */
    *(c_query *)rec(cb, C_QBEGIN, sizeof(c_query)) = (c_query){q, i, 1, 0}; }
VK(vkCmdEndQuery, void, VkCommandBuffer cb, VkQueryPool q, uint32_t i) { if (!cb) { RED1("vkCmdEndQuery with no command buffer"); return; }   /* r108 (02-1) */
    if (!query_at(q, i, 1) || q->type != VK_QUERY_TYPE_OCCLUSION) { RED1("vkCmdEndQuery pool or index outside its pool"); return; }   /* r120 (02-5) */
    *(c_query *)rec(cb, C_QEND, sizeof(c_query)) = (c_query){q, i, 1, 0}; }
// Barriers: one serial queue, and Metal tracks hazards between the passes and blits it encodes; closing the encoder at the
// dependency is what PipelineBarrier2 does so the next encoder sees the previous writes, and the classic barrier needs it the same
VK(vkCmdPipelineBarrier, void, VkCommandBuffer cb, VkPipelineStageFlags s, VkPipelineStageFlags d, VkDependencyFlags f, uint32_t nm, const VkMemoryBarrier *m,
   uint32_t nb, const VkBufferMemoryBarrier *b, uint32_t ni, const VkImageMemoryBarrier *i) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s2 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(nm,sizeof *m,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, m, (size_t)r132_n0)) return; }
 m = (__typeof__(m))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(r132_bytes(nb,sizeof *b,1<<20)); if (r132_n1 < 0 || !r132_snap_in(&r132_s1, b, (size_t)r132_n1)) return; }
 b = (__typeof__(b))r132_s1.host;
 { int64_t r132_n2 = (int64_t)(r132_bytes(ni,sizeof *i,1<<20)); if (r132_n2 < 0 || !r132_snap_in(&r132_s2, i, (size_t)r132_n2)) return; }
 i = (__typeof__(i))r132_s2.host;
 for (uint32_t r132_i=0;m&&r132_i<nm;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(m[r132_i].pNext),0)) return;
 for (uint32_t r132_i=0;b&&r132_i<nb;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(b[r132_i].pNext),0)) return;
 for (uint32_t r132_i=0;i&&r132_i<ni;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(i[r132_i].pNext),0)) return;
 if (!cb) { RED1("vkCmdPipelineBarrier with no command buffer"); return; }   /* r108 (02-1) */
    (void)m; (void)b; (void)i;
    if (!stage_flags_ok(s) || !stage_flags_ok(d)) { RED1("vkCmdPipelineBarrier stages %#x -> %#x not served", s, d); return; }   /* r119 (02-5) */
    /* r117 (02-4): conteos sin array (y flags de dependencia ajenos) se
     * aceptaban grabando la barrera, al reves que WaitEvents tras r116. */
    if ((nm && !m) || (nb && !b) || (ni && !i) || (f & ~(VK_DEPENDENCY_BY_REGION_BIT | VK_DEPENDENCY_DEVICE_GROUP_BIT | VK_DEPENDENCY_VIEW_LOCAL_BIT))) { RED1("vkCmdPipelineBarrier with barrier count and no array, or dependency flags %#x", f); return; }
    if (nm || nb || ni) rec(cb, C_BARRIER, 0);   /* r108 (02-7, sospecha confirmada en codigo): como la 2, no no-op */
}

VK(vkCmdPipelineBarrier2, void, VkCommandBuffer cb, const VkDependencyInfo *i) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *i); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, i, (size_t)r132_n0)) return; }
 i = (__typeof__(i))r132_s0.host;
 if (!(!i||(r132_list_add_chain(&r132_l,(void**)&(i->pNext),0)))) return;
 if (!(!i||(((i->memoryBarrierCount)<=4096)&&r132_list_add(&r132_l,(void**)&(i->pMemoryBarriers),(size_t)(i->memoryBarrierCount)*sizeof(VkMemoryBarrier2),0)&&((i->bufferMemoryBarrierCount)<=4096)&&r132_list_add(&r132_l,(void**)&(i->pBufferMemoryBarriers),(size_t)(i->bufferMemoryBarrierCount)*sizeof(VkBufferMemoryBarrier2),0)&&((i->imageMemoryBarrierCount)<=4096)&&r132_list_add(&r132_l,(void**)&(i->pImageMemoryBarriers),(size_t)(i->imageMemoryBarrierCount)*sizeof(VkImageMemoryBarrier2),0)))) return;
 for (uint32_t r132_i=0;i&&i->pMemoryBarriers&&r132_i<i->memoryBarrierCount;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(i->pMemoryBarriers[r132_i].pNext),0)) return;
 for (uint32_t r132_i=0;i&&i->pBufferMemoryBarriers&&r132_i<i->bufferMemoryBarrierCount;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(i->pBufferMemoryBarriers[r132_i].pNext),0)) return;
 for (uint32_t r132_i=0;i&&i->pImageMemoryBarriers&&r132_i<i->imageMemoryBarrierCount;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(i->pImageMemoryBarriers[r132_i].pNext),0)) return;
 if (!cb) { RED1("vkCmdPipelineBarrier2 with no command buffer"); return; }   /* r108 (02-1) */
    // The layer uses one queue and tracked Metal resources. Close the encoder at the dependency so the next one sees the previous writes.
    if (!i) { RED1("vkCmdPipelineBarrier2 without dependency info"); return; }   /* r107 (02-10) */
    if ((i->memoryBarrierCount && !i->pMemoryBarriers) || (i->bufferMemoryBarrierCount && !i->pBufferMemoryBarriers) || (i->imageMemoryBarrierCount && !i->pImageMemoryBarriers) ||
        (i->dependencyFlags & ~(VK_DEPENDENCY_BY_REGION_BIT | VK_DEPENDENCY_DEVICE_GROUP_BIT | VK_DEPENDENCY_VIEW_LOCAL_BIT)) || !dep_stages_ok(i)) { RED1("vkCmdPipelineBarrier2 with barrier count and no array, dependency flags %#x or barrier stages not served", i->dependencyFlags); return; }   /* r117 (02-4); r197 (02-3) */
    if (i->memoryBarrierCount || i->bufferMemoryBarrierCount || i->imageMemoryBarrierCount) rec(cb, C_BARRIER, 0);
}
VK(vkCmdSetEvent2, void, VkCommandBuffer cb, VkEvent e, const VkDependencyInfo *di) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *di); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, di, (size_t)r132_n0)) return; }
 di = (__typeof__(di))r132_s0.host;
 if (!(!di||(r132_list_add_chain(&r132_l,(void**)&(di->pNext),0)))) return;
 if (!(!di||(((di->memoryBarrierCount)<=4096)&&r132_list_add(&r132_l,(void**)&(di->pMemoryBarriers),(size_t)(di->memoryBarrierCount)*sizeof(VkMemoryBarrier2),0)&&((di->bufferMemoryBarrierCount)<=4096)&&r132_list_add(&r132_l,(void**)&(di->pBufferMemoryBarriers),(size_t)(di->bufferMemoryBarrierCount)*sizeof(VkBufferMemoryBarrier2),0)&&((di->imageMemoryBarrierCount)<=4096)&&r132_list_add(&r132_l,(void**)&(di->pImageMemoryBarriers),(size_t)(di->imageMemoryBarrierCount)*sizeof(VkImageMemoryBarrier2),0)))) return;
 for (uint32_t r132_i=0;di&&di->pMemoryBarriers&&r132_i<di->memoryBarrierCount;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(di->pMemoryBarriers[r132_i].pNext),0)) return;
 for (uint32_t r132_i=0;di&&di->pBufferMemoryBarriers&&r132_i<di->bufferMemoryBarrierCount;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(di->pBufferMemoryBarriers[r132_i].pNext),0)) return;
 for (uint32_t r132_i=0;di&&di->pImageMemoryBarriers&&r132_i<di->imageMemoryBarrierCount;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(di->pImageMemoryBarriers[r132_i].pNext),0)) return;
 if (!cb) { RED1("vkCmdSetEvent2 with no command buffer"); return; }   /* r108 (02-1) */
    /* r117 (02-5): las barreras del DependencyInfo se descartaban y el
     * encoder no se cerraba antes de senalar el evento, gemelo de
     * WaitEvents antes de r116 (02-6). */
    if (!di || (di->memoryBarrierCount && !di->pMemoryBarriers) || (di->bufferMemoryBarrierCount && !di->pBufferMemoryBarriers) || (di->imageMemoryBarrierCount && !di->pImageMemoryBarriers) ||
        (di->dependencyFlags & ~(VK_DEPENDENCY_BY_REGION_BIT | VK_DEPENDENCY_DEVICE_GROUP_BIT | VK_DEPENDENCY_VIEW_LOCAL_BIT)) || !dep_stages_ok(di)) { RED1("vkCmdSetEvent2 without dependency info or barrier arrays, dependency flags %#x or barrier stages not served", di ? di->dependencyFlags : 0); return; }   /* r118 (02-5): los flags que PipelineBarrier2 ya rechazaba tras r117 (02-4) */
    if (di->memoryBarrierCount || di->bufferMemoryBarrierCount || di->imageMemoryBarrierCount) rec(cb, C_BARRIER, 0);
    /* r120 (02-1): r119 (02-5) valido las etapas clasicas y estos
     * gemelos llamaban con etapa 0: SetEvent2/ResetEvent2 dejaron
     * de grabar el evento (RED1 y nada), la espera nunca se senalaba. */
    h_vkCmdSetEvent(cb, e, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT); }
VK(vkCmdResetEvent2, void, VkCommandBuffer cb, VkEvent e, VkPipelineStageFlags2 st) { if (!cb) { RED1("vkCmdResetEvent2 with no command buffer"); return; }   /* r108 (02-1) */
    if (!st || !stage2_flags_ok(st)) { RED1("vkCmdResetEvent2 stage %#llx not served", (unsigned long long)st); return; }   /* r121 (02-4); r197 (02-3): NONE no resetea en ninguna etapa */
    h_vkCmdResetEvent(cb, e, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT); }   /* r120 (02-1): etapa 0 tras r119 (02-5) */
VK(vkCmdWaitEvents2, void, VkCommandBuffer cb, uint32_t n, const VkEvent *e, const VkDependencyInfo *di) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *e,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, e, (size_t)r132_n0)) return; }
 e = (__typeof__(e))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *di); if (r132_n1 < 0 || !r132_snap_in(&r132_s1, di, (size_t)r132_n1)) return; }
 di = (__typeof__(di))r132_s1.host;
 if (!(!di||(r132_list_add_chain(&r132_l,(void**)&(di->pNext),0)))) return;
 if (!(!di||(((di->memoryBarrierCount)<=4096)&&r132_list_add(&r132_l,(void**)&(di->pMemoryBarriers),(size_t)(di->memoryBarrierCount)*sizeof(VkMemoryBarrier2),0)&&((di->bufferMemoryBarrierCount)<=4096)&&r132_list_add(&r132_l,(void**)&(di->pBufferMemoryBarriers),(size_t)(di->bufferMemoryBarrierCount)*sizeof(VkBufferMemoryBarrier2),0)&&((di->imageMemoryBarrierCount)<=4096)&&r132_list_add(&r132_l,(void**)&(di->pImageMemoryBarriers),(size_t)(di->imageMemoryBarrierCount)*sizeof(VkImageMemoryBarrier2),0)))) return;
 for (uint32_t r132_i=0;di&&di->pMemoryBarriers&&r132_i<di->memoryBarrierCount;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(di->pMemoryBarriers[r132_i].pNext),0)) return;
 for (uint32_t r132_i=0;di&&di->pBufferMemoryBarriers&&r132_i<di->bufferMemoryBarrierCount;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(di->pBufferMemoryBarriers[r132_i].pNext),0)) return;
 for (uint32_t r132_i=0;di&&di->pImageMemoryBarriers&&r132_i<di->imageMemoryBarrierCount;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(di->pImageMemoryBarriers[r132_i].pNext),0)) return;
 if (!cb) { RED1("vkCmdWaitEvents2 with no command buffer"); return; }   /* r108 (02-1) */
    if (!di || (di->memoryBarrierCount && !di->pMemoryBarriers) || (di->bufferMemoryBarrierCount && !di->pBufferMemoryBarriers) || (di->imageMemoryBarrierCount && !di->pImageMemoryBarriers) ||
        (di->dependencyFlags & ~(VK_DEPENDENCY_BY_REGION_BIT | VK_DEPENDENCY_DEVICE_GROUP_BIT | VK_DEPENDENCY_VIEW_LOCAL_BIT)) || !dep_stages_ok(di)) { RED1("vkCmdWaitEvents2 without dependency info or barrier arrays, dependency flags %#x or barrier stages not served", di ? di->dependencyFlags : 0); return; }   /* r116 (02-6): gemelo del clasico; r118 (02-5): flags como PipelineBarrier2 tras r117 */
    rec_evwait(cb, n, e);   /* r108 (02-9) */
    if (di->memoryBarrierCount || di->bufferMemoryBarrierCount || di->imageMemoryBarrierCount) rec(cb, C_BARRIER, 0);
}
VK(vkCmdWriteTimestamp2, void, VkCommandBuffer cb, VkPipelineStageFlags2 st, VkQueryPool q, uint32_t i) { if (!cb) { RED1("vkCmdWriteTimestamp2 with no command buffer"); return; }   /* r108 (02-1) */
    /* r118 (02-6): la conversion a una etapa clasica tapaba lo que el
     * clasico ya rechaza tras r117 (02-6): varios bits o bits ajenos
     * caian en BOTTOM_OF_PIPE en silencio. NONE (0) sigue valiendo,
     * como hasta ahora se mapeaba a TOP. */
    if (((st & (st - 1)) && st != VK_PIPELINE_STAGE_2_ALL_GRAPHICS_BIT && st != VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT &&
         st != VK_PIPELINE_STAGE_2_ALL_TRANSFER_BIT && st != VK_PIPELINE_STAGE_2_PRE_RASTERIZATION_SHADERS_BIT) || !stage2_flags_ok(st)) { RED1("vkCmdWriteTimestamp2 stage %#llx not served", (unsigned long long)st); return; }   /* r121 (02-4): mascara compartida */
    VkPipelineStageFlagBits s1 = (st == VK_PIPELINE_STAGE_2_TOP_OF_PIPE_BIT || st == VK_PIPELINE_STAGE_2_NONE)
        ? VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT : VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT;
    h_vkCmdWriteTimestamp(cb, s1, q, i);
}
VK(vkCmdCopyBuffer2, void, VkCommandBuffer cb, const VkCopyBufferInfo2 *ci) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return; }
 ci = (__typeof__(ci))r132_s0.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return;
 if (!(!ci||(((ci->regionCount)<=4096)&&r132_list_add(&r132_l,(void**)&(ci->pRegions),(size_t)(ci->regionCount)*sizeof(VkBufferCopy2),0)))) return;
 for (uint32_t r132_i=0;ci&&ci->pRegions&&r132_i<ci->regionCount;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(ci->pRegions[r132_i].pNext),0)) return;
 if (!cb) { RED1("vkCmdCopyBuffer2 with no command buffer"); return; }   /* r108 (02-1) */
    if (!ci || (ci->regionCount && !ci->pRegions)) { RED1("vkCmdCopyBuffer2 without info or regions"); return; }   /* r107 (02-10) */
    if (ci->regionCount > 65536) { RED1("vkCmdCopyBuffer2 with %u regions", ci->regionCount); return; }  /* r42: el wrapper alocaba/copiaba antes de la cota r41 del comando interno: zalloc moría */
    VkBufferCopy stk[16], *r = ci->regionCount <= 16 ? stk : zalloc(ci->regionCount * sizeof *r);
    for (uint32_t i = 0; i < ci->regionCount; i++) r[i] = (VkBufferCopy){ci->pRegions[i].srcOffset, ci->pRegions[i].dstOffset, ci->pRegions[i].size};
    h_vkCmdCopyBuffer(cb, ci->srcBuffer, ci->dstBuffer, ci->regionCount, r);
    if (r != stk) free(r);
}
VK(vkCmdCopyImage2, void, VkCommandBuffer cb, const VkCopyImageInfo2 *ci) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return; }
 ci = (__typeof__(ci))r132_s0.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return;
 if (!(!ci||(((ci->regionCount)<=4096)&&r132_list_add(&r132_l,(void**)&(ci->pRegions),(size_t)(ci->regionCount)*sizeof(VkImageCopy2),0)))) return;
 for (uint32_t r132_i=0;ci&&ci->pRegions&&r132_i<ci->regionCount;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(ci->pRegions[r132_i].pNext),0)) return;
 if (!cb) { RED1("vkCmdCopyImage2 with no command buffer"); return; }   /* r108 (02-1) */
    if (!ci || (ci->regionCount && !ci->pRegions)) { RED1("vkCmdCopyImage2 without info or regions"); return; }   /* r107 (02-10) */
    if (ci->regionCount > 65536) { RED1("vkCmdCopyImage2 with %u regions", ci->regionCount); return; }  /* r42: el wrapper alocaba/copiaba antes de la cota r41 del comando interno: zalloc moría */
    VkImageCopy stk[16], *r = ci->regionCount <= 16 ? stk : zalloc(ci->regionCount * sizeof *r);
    for (uint32_t i = 0; i < ci->regionCount; i++) {
        const VkImageCopy2 *p = &ci->pRegions[i];
        r[i] = (VkImageCopy){p->srcSubresource, p->srcOffset, p->dstSubresource, p->dstOffset, p->extent};
    }
    h_vkCmdCopyImage(cb, ci->srcImage, ci->srcImageLayout, ci->dstImage, ci->dstImageLayout, ci->regionCount, r);
    if (r != stk) free(r);
}
VK(vkCmdCopyBufferToImage2, void, VkCommandBuffer cb, const VkCopyBufferToImageInfo2 *ci) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return; }
 ci = (__typeof__(ci))r132_s0.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return;
 if (!(!ci||(((ci->regionCount)<=4096)&&r132_list_add(&r132_l,(void**)&(ci->pRegions),(size_t)(ci->regionCount)*sizeof(VkBufferImageCopy2),0)))) return;
 for (uint32_t r132_i=0;ci&&ci->pRegions&&r132_i<ci->regionCount;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(ci->pRegions[r132_i].pNext),0)) return;
 if (!cb) { RED1("vkCmdCopyBufferToImage2 with no command buffer"); return; }   /* r108 (02-1) */
    if (!ci || (ci->regionCount && !ci->pRegions)) { RED1("vkCmdCopyBufferToImage2 without info or regions"); return; }   /* r107 (02-10) */
    if (ci->regionCount > 65536) { RED1("vkCmdCopyBufferToImage2 with %u regions", ci->regionCount); return; }  /* r42: el wrapper alocaba/copiaba antes de la cota r41 del comando interno: zalloc moría */
    VkBufferImageCopy stk[16], *r = ci->regionCount <= 16 ? stk : zalloc(ci->regionCount * sizeof *r);
    for (uint32_t i = 0; i < ci->regionCount; i++) {
        const VkBufferImageCopy2 *p = &ci->pRegions[i];
        r[i] = (VkBufferImageCopy){p->bufferOffset, p->bufferRowLength, p->bufferImageHeight, p->imageSubresource, p->imageOffset, p->imageExtent};
    }
    h_vkCmdCopyBufferToImage(cb, ci->srcBuffer, ci->dstImage, ci->dstImageLayout, ci->regionCount, r);
    if (r != stk) free(r);
}
VK(vkCmdCopyImageToBuffer2, void, VkCommandBuffer cb, const VkCopyImageToBufferInfo2 *ci) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return; }
 ci = (__typeof__(ci))r132_s0.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return;
 if (!(!ci||(((ci->regionCount)<=4096)&&r132_list_add(&r132_l,(void**)&(ci->pRegions),(size_t)(ci->regionCount)*sizeof(VkBufferImageCopy2),0)))) return;
 for (uint32_t r132_i=0;ci&&ci->pRegions&&r132_i<ci->regionCount;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(ci->pRegions[r132_i].pNext),0)) return;
 if (!cb) { RED1("vkCmdCopyImageToBuffer2 with no command buffer"); return; }   /* r108 (02-1) */
    if (!ci || (ci->regionCount && !ci->pRegions)) { RED1("vkCmdCopyImageToBuffer2 without info or regions"); return; }   /* r107 (02-10) */
    if (ci->regionCount > 65536) { RED1("vkCmdCopyImageToBuffer2 with %u regions", ci->regionCount); return; }  /* r42: el wrapper alocaba/copiaba antes de la cota r41 del comando interno: zalloc moría */
    VkBufferImageCopy stk[16], *r = ci->regionCount <= 16 ? stk : zalloc(ci->regionCount * sizeof *r);
    for (uint32_t i = 0; i < ci->regionCount; i++) {
        const VkBufferImageCopy2 *p = &ci->pRegions[i];
        r[i] = (VkBufferImageCopy){p->bufferOffset, p->bufferRowLength, p->bufferImageHeight, p->imageSubresource, p->imageOffset, p->imageExtent};
    }
    h_vkCmdCopyImageToBuffer(cb, ci->srcImage, ci->srcImageLayout, ci->dstBuffer, ci->regionCount, r);
    if (r != stk) free(r);
}
VK(vkCmdBlitImage2, void, VkCommandBuffer cb, const VkBlitImageInfo2 *ci) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return; }
 ci = (__typeof__(ci))r132_s0.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return;
 if (!(!ci||(((ci->regionCount)<=4096)&&r132_list_add(&r132_l,(void**)&(ci->pRegions),(size_t)(ci->regionCount)*sizeof(VkImageBlit2),0)))) return;
 for (uint32_t r132_i=0;ci&&ci->pRegions&&r132_i<ci->regionCount;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(ci->pRegions[r132_i].pNext),0)) return;
 if (!cb) { RED1("vkCmdBlitImage2 with no command buffer"); return; }   /* r108 (02-1) */
    if (!ci || (ci->regionCount && !ci->pRegions)) { RED1("vkCmdBlitImage2 without info or regions"); return; }   /* r107 (02-10) */
    if (ci->regionCount > 65536) { RED1("vkCmdBlitImage2 with %u regions", ci->regionCount); return; }  /* r42: el wrapper alocaba/copiaba antes de la cota r41 del comando interno: zalloc moría */
    VkImageBlit stk[16], *r = ci->regionCount <= 16 ? stk : zalloc(ci->regionCount * sizeof *r);
    for (uint32_t i = 0; i < ci->regionCount; i++) {
        const VkImageBlit2 *p = &ci->pRegions[i];
        r[i] = (VkImageBlit){p->srcSubresource, {p->srcOffsets[0], p->srcOffsets[1]}, p->dstSubresource, {p->dstOffsets[0], p->dstOffsets[1]}};
    }
    h_vkCmdBlitImage(cb, ci->srcImage, ci->srcImageLayout, ci->dstImage, ci->dstImageLayout, ci->regionCount, r, ci->filter);
    if (r != stk) free(r);
}
VK(vkCmdResolveImage2, void, VkCommandBuffer cb, const VkResolveImageInfo2 *ci) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return; }
 ci = (__typeof__(ci))r132_s0.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return;
 if (!(!ci||(((ci->regionCount)<=4096)&&r132_list_add(&r132_l,(void**)&(ci->pRegions),(size_t)(ci->regionCount)*sizeof(VkImageResolve2),0)))) return;
 for (uint32_t r132_i=0;ci&&ci->pRegions&&r132_i<ci->regionCount;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(ci->pRegions[r132_i].pNext),0)) return;
 if (!cb) { RED1("vkCmdResolveImage2 with no command buffer"); return; }   /* r108 (02-1) */
    if (!ci || (ci->regionCount && !ci->pRegions)) { RED1("vkCmdResolveImage2 without info or regions"); return; }   /* r107 (02-10) */
    if (ci->regionCount > 65536) { RED1("vkCmdResolveImage2 with %u regions", ci->regionCount); return; }  /* r42: el wrapper alocaba/copiaba antes de la cota r41 del comando interno: zalloc moría */
    VkImageResolve stk[16], *r = ci->regionCount <= 16 ? stk : zalloc(ci->regionCount * sizeof *r);
    for (uint32_t i = 0; i < ci->regionCount; i++) {
        const VkImageResolve2 *p = &ci->pRegions[i];
        r[i] = (VkImageResolve){p->srcSubresource, p->srcOffset, p->dstSubresource, p->dstOffset, p->extent};
    }
    h_vkCmdResolveImage(cb, ci->srcImage, ci->srcImageLayout, ci->dstImage, ci->dstImageLayout, ci->regionCount, r);
    if (r != stk) free(r);
}

/* r127 (02-1): alias KHR de los *2 ya definidos arriba. */
VK_ALIAS(vkCmdPipelineBarrier2KHR, vkCmdPipelineBarrier2);
VK_ALIAS(vkCmdWriteTimestamp2KHR, vkCmdWriteTimestamp2);
VK_ALIAS(vkCmdCopyBuffer2KHR, vkCmdCopyBuffer2);
VK_ALIAS(vkCmdCopyImage2KHR, vkCmdCopyImage2);
VK_ALIAS(vkCmdCopyBufferToImage2KHR, vkCmdCopyBufferToImage2);
VK_ALIAS(vkCmdCopyImageToBuffer2KHR, vkCmdCopyImageToBuffer2);
VK_ALIAS(vkCmdBlitImage2KHR, vkCmdBlitImage2);
VK_ALIAS(vkCmdResolveImage2KHR, vkCmdResolveImage2);

// ---------- Command buffers: replay at submit ----------
// Each render encoder counting an occlusion query gets a slot in the submit's visibility buffer,
// and each timestamp marker gets a slot in the submit's MTLCounterSampleBuffer.
// Apply the writes in replay order on Metal completion, including starts and timestamps.
enum { QW_OCC = 0, QW_START = 1, QW_TS = 2, QW_TS_FALLBACK = 3 };
typedef struct { VkQueryPool q; uint32_t idx; uint32_t slot; uint8_t kind; } query_write;
typedef struct {
    uint64_t v;
    id<MTLBuffer> vis; uint32_t nvis, cap;
    id<MTLCounterSampleBuffer> ts_buf; uint32_t nts, ts_cap, ts_seg_start;
    uint32_t nwrites, write_cap; query_write *writes;
} subq_t;
typedef struct { uint64_t offset; uint32_t count, isz, restart, inst; int32_t base; uint32_t first_inst; } fan_p;   // vk_fan.metal's Fan
typedef struct { const void *cmd; uint64_t at; VkBuffer ib; fan_p p; } fan_job;   // an indexed fan converted ahead (fan_prepare): its arguments at s->fan_out + at, its indices 32 bytes on
typedef struct {
    id<MTLCommandBuffer> cb; id<MTLRenderCommandEncoder> re; id<MTLBlitCommandEncoder> be; id<MTLComputeCommandEncoder> ce;
    const chdr *cmd; const uint8_t *cmd_end;   // the command being replayed and the end of its command buffer (fan_prepare scans ahead)
    id<MTLBuffer> fan_out; fan_job *fj; uint32_t nfj, fjcap, fji; const void *fan_from, *fan_to;   // the indexed fans of the current stretch of the pass, and the commands its scan covered
    VkPipeline pipe, applied, cpipe; uint32_t rt_w, rt_h, rt_layers;   // cpipe: the compute pipeline bound
    id<MTLDepthStencilState> cur_dss;
    struct { VkDescriptorSet s; uint64_t compat; uint32_t dyn[16]; } set[8], cset[8];   // graphics and compute bind points have separate sets
    VkBuffer vb[14]; VkDeviceSize vbo[14]; VkDeviceSize vbs[14]; uint32_t vb_smask;
    VkBuffer ib; VkDeviceSize ibo; MTLIndexType it; uint32_t isz;
    VkViewport vp[MAX_VIEWPORTS]; VkRect2D sc[MAX_VIEWPORTS]; uint32_t have_vp, have_sc, vp_n, sc_n; int vp_dirty, sc_dirty;
    uint8_t pc[ST_COUNT][256];   // push writes can address the same bytes independently by shader stage
    subq_t *sq;
    // The current render pass: its descriptor (attachments created with deferred store actions) and the store actions it ends with; cut = its encoder was ended
    // for a copy or dispatch in the middle of the pass and is resumed (loading the attachments) at the next draw
    MTLRenderPassDescriptor *rpd; const fmt_t *rt_color[8]; MTLStoreAction st_col[8], st_d, st_s; int cut;
    VkRect2D rp_area; id<MTLTexture> rp_res[8];   // deferred partial resolves until final end_rp
    VkQueryPool aq; uint32_t aq_first;   // the occlusion query running (occ_start)
    uint32_t sdyn[3][2]; int sdyn_set[3], s_dirty;   // dynamic stencil compare mask / write mask / reference, front and back (C_STENCIL)
    float blend[4], bias[3], db[2], db_cur[2]; int have_blend, have_bias, have_db, db_live, d_dirty;   // dynamic blend constants, depth bias and depth bounds (C_DYN); db_live/db_cur: encoder's active bounds
    // VK_EXT_extended_dynamic_state live state on the command buffer (C_EDS)
    VkCullModeFlags cull; MTLWinding wind; MTLPrimitiveType dyn_prim; int dyn_fan;
    int dtest, dwrite, db_en, stest; MTLCompareFunction dcmp; VkStencilOpState sop[2];
    int have_cull, have_wind, have_prim, have_dtest, have_dwrite, have_dcmp, have_db_en, have_stest, have_sop[2], eds_dirty;
    int discard, bias_en, restart, have_discard, have_bias_en, have_restart;   /* r64: EDS2 */
    uint64_t enc_id;   // the render or compute encoder's number (g_enc_id), for argument-buffer residency
    // Per-encoder dirty tracking so unchanged state/VBs/descriptors/push-constants are not re-bound on every draw
    uint32_t vb_dirty, res_dirty, pc_dirty;
    int enc_cull, enc_wind, enc_fill, enc_clip;
} rs_t;
static inline void re_state_reset(rs_t *s) {
    s->applied = NULL; s->cur_dss = nil; s->vp_dirty = s->sc_dirty = 1; s->db_live = 0;
    s->vb_dirty = 0x3fffu; s->res_dirty = ~0u; s->pc_dirty = ~0u;
    s->enc_cull = s->enc_wind = s->enc_fill = s->enc_clip = -1;
}
// Reusable ring of shared staging slabs for transient push-descriptor argument buffers and small buffer updates (under g_qmu).
enum { VK_ARENA_N = 64, VK_ARENA_SLAB = 256u << 10 };
static struct { __strong id<MTLBuffer> buf; size_t used; uint64_t serial; } g_vk_arena[VK_ARENA_N];
static int g_vk_arena_cur = -1;
static id<MTLBuffer> vk_arena_alloc(uint64_t serial, size_t n, NSUInteger *off) {
    if (n > SIZE_MAX - 255u) return nil;   /* r253 (10-2): align envolvia a un slab pequeno, como la guarda GL r47 */
    size_t align = (n + 255u) & ~(size_t)255u;
    if (align < 256u) align = 256u;
    if (g_vk_arena_cur >= 0) {
        __typeof__(g_vk_arena[0]) *a = &g_vk_arena[g_vk_arena_cur];
        if (a->buf && a->used <= a->buf.length && align <= a->buf.length - a->used) {   /* r253 (10-2): used+align envolvia igual que en GL */
            *off = a->used; a->used += align; a->serial = serial; return a->buf;
        }
    }
    uint64_t done = atomic_load_explicit(&g_done, memory_order_acquire);
    size_t sz = align > VK_ARENA_SLAB ? align : VK_ARENA_SLAB;
    /* r262 (03-4): gemelo de la arena GL: cuota agregada y suelta del
     * slab completado mas grande (el reemplazo elegia el menor, el
     * enorme de un transitorio raro no salia nunca). */
    { size_t total = 0;
      for (int i = 0; i < VK_ARENA_N; i++) total += g_vk_arena[i].buf.length;
      while (total > (64u << 20)) {
          int big = -1;
          for (int i = 0; i < VK_ARENA_N; i++)
              if (i != g_vk_arena_cur && g_vk_arena[i].buf && g_vk_arena[i].serial <= done
                  && g_vk_arena[i].buf.length > VK_ARENA_SLAB   /* r266 (03-2): idem arena GL */
                  && (big < 0 || g_vk_arena[i].buf.length > g_vk_arena[big].buf.length)) big = i;
          if (big < 0) break;
          total -= g_vk_arena[big].buf.length; g_vk_arena[big].buf = nil; g_vk_arena[big].used = 0;
      } }
    /* r240 (10-2): best-fit entre los slabs completados. Antes
     * mandaba el primer hueco/completado: si era pequeno y un
     * slab grande completado esperaba despues, se asignaba
     * otro grande y se destruia el pequeno, fragmentando la
     * arena en slabs grandes duplicados. Sin hueco libre, al
     * reemplazar cae el completado mas pequeno. */
    int k = -1, vacio = -1, menor = -1;
    for (int i = 0; i < VK_ARENA_N; i++) {
        if (!g_vk_arena[i].buf) { if (vacio < 0) vacio = i; continue; }
        if (g_vk_arena[i].serial > done) continue;
        if (g_vk_arena[i].buf.length >= sz
            && (k < 0 || g_vk_arena[i].buf.length
                         < g_vk_arena[k].buf.length)) k = i;
        if (menor < 0 || g_vk_arena[i].buf.length
                         < g_vk_arena[menor].buf.length) menor = i;
    }
    if (k >= 0) {
        g_vk_arena[k].used = align; g_vk_arena[k].serial = serial; g_vk_arena_cur = k; *off = 0; return g_vk_arena[k].buf;
    }
    k = vacio >= 0 ? vacio : menor;
    /* r253 (10-2): el slab minimo de 256 KiB fallaba bajo
     * presion y el llamante saltaba el draw/update/copia
     * aunque el pedido fuese de 256 B; reintentar a la
     * mitad hasta el pedido, como la arena GL (r243). */
    id<MTLBuffer> b = nil;
    for (;;) {
        b = [g_dev newBufferWithLength:sz options:MTLResourceStorageModeShared];
        if (b || sz <= align) break;
        sz = sz / 2 > align ? sz / 2 : align;
    }
    if (!b) return nil;
    if (k >= 0) { g_vk_arena[k].buf = b; g_vk_arena[k].used = align; g_vk_arena[k].serial = serial; g_vk_arena_cur = k; }
    *off = 0; return b;
}
static uint64_t g_enc_id;   // under g_qmu: numbers the render and compute encoders replay creates (rs_t.enc_id)
static void end_blit(rs_t *s) { if (s->be) { [s->be endEncoding]; s->be = nil; } }
static void fan_prepare(rs_t *s, const chdr *h);
static void split_submit(rs_t *s);
static void wait_done(uint64_t v);
static void end_comp(rs_t *s) { if (s->ce) { [s->ce endEncoding]; s->ce = nil; } }
static MTLStoreAction keep(MTLStoreAction a) { return a == MTLStoreActionMultisampleResolve || a == MTLStoreActionStoreAndMultisampleResolve ? MTLStoreActionStoreAndMultisampleResolve : MTLStoreActionStore; }
static int clip_rect(VkRect2D r, uint32_t w, uint32_t h, MTLScissorRect *out) {
    int64_t x0 = r.offset.x > 0 ? r.offset.x : 0, y0 = r.offset.y > 0 ? r.offset.y : 0;
    int64_t x1 = (int64_t)r.offset.x + r.extent.width, y1 = (int64_t)r.offset.y + r.extent.height;
    if (x1 > (int64_t)w) x1 = w;
    if (y1 > (int64_t)h) y1 = h;
    if (x1 <= x0 || y1 <= y0) return 0;
    *out = (MTLScissorRect){(NSUInteger)x0, (NSUInteger)y0, (NSUInteger)(x1 - x0), (NSUInteger)(y1 - y0)};
    return 1;
}
static int rect_covers_tex(VkRect2D area, id<MTLTexture> t, NSUInteger level) {
    if (!t) return 1;
    uint32_t w = (uint32_t)MAX(t.width >> level, 1u), h = (uint32_t)MAX(t.height >> level, 1u);
    return area.offset.x <= 0 && area.offset.y <= 0 &&
           (int64_t)area.offset.x + area.extent.width >= (int64_t)w &&
           (int64_t)area.offset.y + area.extent.height >= (int64_t)h;
}
static void end_rp(rs_t *s, int final) {   // final: the pass's own store actions; otherwise everything is stored, to be loaded again when the pass resumes
    MTLRenderPassDescriptor *d = s->rpd;
    __auto_type re = s->re;   /* r176 (02-4): s->re pedido por attachment y en cada store al cerrar el pass */
    if (re) {
        for (int i = 0; i < 8; i++) if (d.colorAttachments[i].texture) [re setColorStoreAction:final ? s->st_col[i] : keep(s->st_col[i]) atIndex:i];
        if (d.depthAttachment.texture) [re setDepthStoreAction:final ? s->st_d : MTLStoreActionStore];
        if (d.stencilAttachment.texture) [re setStencilStoreAction:final ? s->st_s : MTLStoreActionStore];
        [re endEncoding]; s->re = nil;
    }
    if (!final || !d) return;
    for (int i = 0; i < 8; i++) {
        id<MTLTexture> dst = s->rp_res[i];
        if (!dst) continue;
        s->rp_res[i] = nil;
        MTLRenderPassColorAttachmentDescriptor *src = d.colorAttachments[i];
        if (!src.texture) continue;
        if (src.texture.sampleCount <= 1 || dst.sampleCount != 1 || dst.pixelFormat != src.texture.pixelFormat) { RED1("render pass resolve %lu samples format %lu to %lu samples format %lu", (unsigned long)src.texture.sampleCount, (unsigned long)src.texture.pixelFormat, (unsigned long)dst.sampleCount, (unsigned long)dst.pixelFormat); continue; }   /* r58 */
        uint32_t aw = (uint32_t)MAX(src.texture.width >> src.level, 1u), ah = (uint32_t)MAX(src.texture.height >> src.level, 1u);
        MTLScissorRect clip;
        if (!clip_rect(s->rp_area, umin(aw, (uint32_t)dst.width), umin(ah, (uint32_t)dst.height), &clip)) continue;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src.texture.pixelFormat width:aw height:ah mipmapped:NO];
        td.storageMode = MTLStorageModePrivate; td.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> temp = [g_dev newTextureWithDescriptor:td];
        if (!temp) { RED1("cannot allocate partial render pass resolve texture"); continue; }
        /* r158 (02-7): rt_layers es del guest (fb/capas) y podia pasar las slices de la vista resolve o de la fuente: destinationSlice/src.slice+layer fuera de la textura era excepcion Metal. */
        uint32_t res_layers = s->rt_layers;
        if (res_layers > dst.arrayLength) res_layers = (uint32_t)dst.arrayLength;
        if (src.slice >= src.texture.arrayLength) res_layers = 0;
        else if (res_layers > src.texture.arrayLength - src.slice) res_layers = (uint32_t)(src.texture.arrayLength - src.slice);
        if (res_layers != s->rt_layers) RED1("render pass resolve layers %u past source/resolve slices", s->rt_layers);
        for (uint32_t layer = 0; layer < res_layers; layer++) {
            MTLRenderPassDescriptor *rd = [MTLRenderPassDescriptor renderPassDescriptor];
            MTLRenderPassColorAttachmentDescriptor *rc = rd.colorAttachments[0];
            rc.texture = src.texture; rc.level = src.level; rc.slice = src.slice + layer;
            rc.resolveTexture = temp; rc.resolveLevel = 0; rc.resolveSlice = 0;
            rc.loadAction = MTLLoadActionLoad; rc.storeAction = MTLStoreActionStoreAndMultisampleResolve;
            [[s->cb renderCommandEncoderWithDescriptor:rd] endEncoding];
            id<MTLBlitCommandEncoder> be = [s->cb blitCommandEncoder];
            [be copyFromTexture:temp sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(clip.x, clip.y, 0)
                     sourceSize:MTLSizeMake(clip.width, clip.height, 1)
                      toTexture:dst destinationSlice:layer destinationLevel:0
              destinationOrigin:MTLOriginMake(clip.x, clip.y, 0)];
            [be endEncoding];
        }
    }
}
// A copy inside a render pass, which NVIDIA's driver runs: Super Mario Galaxy copies from its EFB in the middle of a pass (vkCmdCopyImage). The encoder ends here and
// the pass resumes at its next draw (resume_rp); without that, the rest of the pass's draws were dropped
static id<MTLBlitCommandEncoder> blit(rs_t *s, uint32_t op) {
    if (s->re) { static _Atomic int n; if (atomic_load(&n) < 3 && atomic_fetch_add(&n, 1) < 3)   /* r162 (02-4) */ OLOG("copy inside a render pass (command %u): the pass is split and the next draw continues it", op); end_rp(s, 0); s->cut = 1; }
    end_comp(s);
    if (!s->be) s->be = [s->cb blitCommandEncoder];
    return s->be;
}
// The occlusion query running counts the render encoder there is, each from a slot of its own in the submit's visibility buffer. It may have begun outside a render pass (Vulkan lets a query span
// from before a pass to after it: Super Mario 3D All-Stars' Sunshine, Hagi's GX) and a pass's encoder may be split for a copy: every encoder started while it runs gets a slot
/* r157 (02-5): die() por OOM al anotar una escritura de query;
 * sin anotar, el submit sigue. occ_start no cuenta si no anota.
 * r244 (03-1): los demas llamantes degradan a cero/reloj del
 * host en el acto, no al valor anterior como si fuera nuevo. */
static int query_record(subq_t *s, VkQueryPool pool, uint32_t idx, uint32_t slot, uint8_t kind) {
    if (s->nwrites == s->write_cap) {
        if (s->write_cap > UINT32_MAX / 2) { RED1("out of memory for query writes"); return 0; }   /* r158 (02-8): el doble envolvia a una capacidad menor y la escritura salia del array */
        uint32_t cap = s->write_cap ? 2 * s->write_cap : 16;
        query_write *next = realloc(s->writes, cap * sizeof *next);
        if (!next) { RED1("out of memory for query writes"); return 0; }
        s->writes = next; s->write_cap = cap;
    }
    s->writes[s->nwrites++] = (query_write){pool, idx, slot, kind};
    return 1;
}
static void occ_start(rs_t *s) {
    subq_t *q = s->sq; if (!s->aq || !s->re) return;
    /* r156 (02-2): sin visibility buffer (OOM al crearla, r106
     * (02-10)) el descriptor no la lleva y setVisibilityResultMode
     * Counting sobre ese encoder es excepcion Metal; y el handler
     * sumaba visibility[slot] con visibility NULL. Sin buffer no
     * se cuenta: la query queda a 0 por QW_START. */
    if (!q->vis) return;
    if (q->nvis == q->cap) { RED1("occlusion query: more encoders than the visibility buffer has slots"); return; }
    if (!query_record(q, s->aq, s->aq_first, q->nvis, QW_OCC)) return;   /* r157 (02-5) */
    [s->re setVisibilityResultMode:MTLVisibilityResultModeCounting offset:q->nvis * 8]; q->nvis++;
}
static void load_rp(rs_t *s) {
    end_blit(s); end_comp(s);
    MTLRenderPassDescriptor *d = s->rpd;
    for (int i = 0; i < 8; i++) if (d.colorAttachments[i].texture) d.colorAttachments[i].loadAction = MTLLoadActionLoad;
    if (d.depthAttachment.texture) d.depthAttachment.loadAction = MTLLoadActionLoad;
    if (d.stencilAttachment.texture) d.stencilAttachment.loadAction = MTLLoadActionLoad;
}
static void reopen_rp(rs_t *s) {
    fan_prepare(s, s->cmd);
    s->re = [s->cb renderCommandEncoderWithDescriptor:s->rpd]; s->cut = 0; g_n_resume++; s->enc_id = ++g_enc_id;
    re_state_reset(s);
    occ_start(s);
}
static void resume_rp(rs_t *s) { load_rp(s); reopen_rp(s); }

// An attachment opened with LOAD_OP_DONT_CARE is loaded, colour, depth and stencil alike: Vulkan leaves its contents undefined, the Switch's driver does no colour discard
// at render-pass begin or end (the macro it runs there is a no-op) and for depth and stencil only drops the ZCULL hints, so they survive there, and games read them.
// Re:ZERO's pfx pass blends its effects layer over the copy the pass before wrote into the same image, both opened with DONT_CARE; a DontCare load starts Apple's tiles
// empty, and the 3D world came out black. Its particle pass reopens the half-res depth with DONT_CARE and STORE, draws nothing, and the pfx pass samples that depth: a
// DontCare load stores whatever the tiles held (t_vk_dontcare; docs/reference/rendering.md, "Attachments opened with LOAD_OP_DONT_CARE")
static void clear_attachment_rects(rs_t *s, const VkClearAttachment *a, const VkClearRect *rects, uint32_t n);
static MTLStoreAction store_a(VkAttachmentStoreOp o) { return o == VK_ATTACHMENT_STORE_OP_DONT_CARE ? MTLStoreActionDontCare : MTLStoreActionStore; }
/* r58: Metal solo resuelve multisample -> single-sample, mismo formato y
 * mismas dimensiones en el nivel resuelto (NVN Downsample ya lo comprobaba y
 * escenificaba el resto); un resolve guest que no cumple iba crudo a
 * resolveTexture y la validación aborta. */
static int resolve_ok(id<MTLTexture> src, NSUInteger sl, id<MTLTexture> dst, NSUInteger dl) {
    return src && dst && src.sampleCount > 1 && dst.sampleCount == 1 && src.pixelFormat == dst.pixelFormat &&
           MAX(src.width >> sl, 1ul) == MAX(dst.width >> dl, 1ul) && MAX(src.height >> sl, 1ul) == MAX(dst.height >> dl, 1ul);
}
static void begin_rp(rs_t *s, const c_brp *c) {
    end_blit(s); end_comp(s);
    end_rp(s, 1); s->cut = 0;
    /* r222 (02-3): render pass/framebuffer grabados y destruidos
     * antes del submit se desreferenciaban (rp->ncol, fb->w/v). */
    if (!handle_kind_is(c->rp, HK_RENDERPASS) || !handle_kind_is(c->fb, HK_FRAMEBUFFER)) { RED1("render pass with no live render pass or framebuffer"); s->rpd = nil; return; }   /* r47: handles guardados nulos desreferenciados (begin_rend sí guardaba vistas) */
    for (int i = 0; i < 8; i++) s->rp_res[i] = nil;
    s->rp_area = c->area;
    VkRenderPass rp = c->rp; VkFramebuffer fb = c->fb;
    MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
    uint32_t w = fb->w, h = fb->h;
    VkClearAttachment pclears[9]; uint32_t npclear = 0;
    for (uint32_t i = 0; i < rp->ncol; i++) {
        int a = rp->col[i]; if (a < 0 || (uint32_t)a >= fb->n || !handle_kind_is(fb->v[a], HK_IMAGEVIEW)) continue;   /* r44: vista NULL guardada; r222 (02-3): o destruida tras crear el framebuffer */
        const ratt *at = &rp->att[a]; MTLRenderPassColorAttachmentDescriptor *ca = d.colorAttachments[i];
        ca.texture = fb->v[a]->tex; w = umin(w, (uint32_t)ca.texture.width); h = umin(h, (uint32_t)ca.texture.height);
        int full_c = fb->layers == 1 && rect_covers_tex(c->area, ca.texture, ca.level);
        s->rt_color[i] = fmt_of(at->fmt);
        if (at->load == VK_ATTACHMENT_LOAD_OP_CLEAR && (uint32_t)a < c->nclear) {
            if (full_c) { ca.loadAction = MTLLoadActionClear; ca.clearColor = fmt_clear_color(s->rt_color[i], &c->clear[a].color); }
            else { ca.loadAction = MTLLoadActionLoad; pclears[npclear++] = (VkClearAttachment){.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT, .colorAttachment = i, .clearValue.color = c->clear[a].color}; }
        } else {
            ca.loadAction = MTLLoadActionLoad;
        }
        // Preserve pixels outside renderArea when store op is DONT_CARE.
        s->st_col[i] = full_c ? store_a(at->store) : MTLStoreActionStore;
        ca.storeAction = MTLStoreActionUnknown;
        int r = rp->res[i];
        if (r >= 0 && (uint32_t)r < fb->n && handle_kind_is(fb->v[r], HK_IMAGEVIEW)) {   /* r222 (02-3) */
            id<MTLTexture> rt = fb->v[r]->tex;
            if (full_c && rect_covers_tex(c->area, rt, 0) && resolve_ok(ca.texture, 0, rt, 0)) {   /* r58 */
                ca.resolveTexture = rt;
                s->st_col[i] = at->store == VK_ATTACHMENT_STORE_OP_DONT_CARE ? MTLStoreActionMultisampleResolve : MTLStoreActionStoreAndMultisampleResolve;
            } else {
                s->st_col[i] = MTLStoreActionStore;
                s->rp_res[i] = rt;
            }
        }
    }
    int depth_a = rp->depth;   /* r181 (02-5): rp->depth leido tres veces en la guarda y otra al copiarlo a a */
    if (depth_a >= 0 && (uint32_t)depth_a < fb->n && handle_kind_is(fb->v[depth_a], HK_IMAGEVIEW)) {   /* r222 (02-3) */
        int a = depth_a; const ratt *at = &rp->att[a]; const fmt_t *f = fmt_of(at->fmt); id<MTLTexture> t = fb->v[a]->tex;
        w = umin(w, (uint32_t)t.width); h = umin(h, (uint32_t)t.height);
        int full_ds = fb->layers == 1 && rect_covers_tex(c->area, t, 0);
        VkImageAspectFlags ds_partial = 0;
        if (fmt_has_depth(f)) {
            if (at->load == VK_ATTACHMENT_LOAD_OP_CLEAR && (uint32_t)a < c->nclear) {
                if (full_ds) { d.depthAttachment.loadAction = MTLLoadActionClear; d.depthAttachment.clearDepth = clear_depth_of(c->clear[a].depthStencil.depth);   /* r57 */ }
                else { d.depthAttachment.loadAction = MTLLoadActionLoad; ds_partial |= VK_IMAGE_ASPECT_DEPTH_BIT; }
            } else {
                d.depthAttachment.loadAction = MTLLoadActionLoad;
            }
            d.depthAttachment.texture = t; s->st_d = full_ds ? store_a(at->store) : MTLStoreActionStore; d.depthAttachment.storeAction = MTLStoreActionUnknown;
        }
        if (fmt_has_stencil(f)) {
            if (at->sload == VK_ATTACHMENT_LOAD_OP_CLEAR && (uint32_t)a < c->nclear) {
                if (full_ds) { d.stencilAttachment.loadAction = MTLLoadActionClear; d.stencilAttachment.clearStencil = c->clear[a].depthStencil.stencil; }
                else { d.stencilAttachment.loadAction = MTLLoadActionLoad; ds_partial |= VK_IMAGE_ASPECT_STENCIL_BIT; }
            } else {
                d.stencilAttachment.loadAction = MTLLoadActionLoad;
            }
            d.stencilAttachment.texture = t; s->st_s = full_ds ? store_a(at->sstore) : MTLStoreActionStore; d.stencilAttachment.storeAction = MTLStoreActionUnknown;
        }
        if (ds_partial) pclears[npclear++] = (VkClearAttachment){.aspectMask = ds_partial, .clearValue.depthStencil = c->clear[a].depthStencil};
    }
    if (!rp->ncol && depth_a < 0) {   /* r181 (02-5) */ d.renderTargetWidth = fb->w; d.renderTargetHeight = fb->h; d.defaultRasterSampleCount = 1; }
    if (s->sq->vis) {
        d.visibilityResultBuffer = s->sq->vis;
        d.visibilityResultType = MTLVisibilityResultTypeAccumulate;   // Reset clears earlier encoders' slots too; the submit initialized this buffer to zero
    }
    s->rpd = d; s->rt_w = w; s->rt_h = h; s->rt_layers = fb->layers;
    if (npclear) {
        VkClearRect r = {c->area, 0, fb->layers};
        for (uint32_t i = 0; i < npclear; i++) clear_attachment_rects(s, &pclears[i], &r, 1);
    }
    fan_prepare(s, (const chdr *)((const uint8_t *)s->cmd + s->cmd->size));
    s->re = [s->cb renderCommandEncoderWithDescriptor:d]; s->enc_id = ++g_enc_id;
    // Dynamic viewport and scissor persist across render passes within a command buffer, as in Vulkan; the render target's size stands in only until the game sets them.
    // Resetting them at every pass drew Super Mario Galaxy's handheld UI 1.5x too big: it sets a 1280x720 viewport once and then draws through several passes into its 1920x1080 swapchain
    re_state_reset(s);
    g_n_pass++;
    occ_start(s);
}
static void begin_rend(rs_t *s, const c_brend *c) {
    end_blit(s); end_comp(s);
    end_rp(s, 1); s->cut = 0;
    for (int i = 0; i < 8; i++) { s->rp_res[i] = nil; s->rt_color[i] = NULL; }
    s->rp_area = c->area;
    MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
    int resuming = (c->flags & VK_RENDERING_RESUMING_BIT) != 0;
    int suspending = (c->flags & VK_RENDERING_SUSPENDING_BIT) != 0;
    uint32_t w = UINT32_MAX, h = UINT32_MAX; int any_att = 0;
    VkClearAttachment pclears[10]; uint32_t npclear = 0;
    for (uint32_t i = 0; i < c->ncol; i++) {
        const rend_att *at = &c->col[i];
        if (!handle_kind_is(at->view, HK_IMAGEVIEW) || !at->view->tex) continue;   /* r222 (02-3): vista grabada y destruida */
        any_att = 1;
        MTLRenderPassColorAttachmentDescriptor *ca = d.colorAttachments[i];
        ca.texture = at->view->tex; w = umin(w, (uint32_t)ca.texture.width); h = umin(h, (uint32_t)ca.texture.height);
        int full_c = c->layers == 1 && rect_covers_tex(c->area, ca.texture, ca.level);
        s->rt_color[i] = fmt_of(at->view->fmt);
        if (!resuming && at->load == VK_ATTACHMENT_LOAD_OP_CLEAR) {
            if (full_c) { ca.loadAction = MTLLoadActionClear; ca.clearColor = fmt_clear_color(s->rt_color[i], &at->clear.color); }
            else { ca.loadAction = MTLLoadActionLoad; pclears[npclear++] = (VkClearAttachment){.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT, .colorAttachment = i, .clearValue.color = at->clear.color}; }
        } else {
            ca.loadAction = MTLLoadActionLoad;
        }
        s->st_col[i] = (!suspending && full_c) ? store_a(at->store) : MTLStoreActionStore;
        ca.storeAction = MTLStoreActionUnknown;
        if (at->resolve_mode != VK_RESOLVE_MODE_NONE && handle_kind_is(at->resolve, HK_IMAGEVIEW) && at->resolve->tex) {   /* r222 (02-3) */
            id<MTLTexture> rt = at->resolve->tex;
            if (!suspending && full_c && rect_covers_tex(c->area, rt, 0) && resolve_ok(ca.texture, 0, rt, 0)) {   /* r58 */
                ca.resolveTexture = rt;
                s->st_col[i] = at->store == VK_ATTACHMENT_STORE_OP_DONT_CARE ? MTLStoreActionMultisampleResolve : MTLStoreActionStoreAndMultisampleResolve;
            } else if (!suspending) {
                s->st_col[i] = MTLStoreActionStore;
                s->rp_res[i] = rt;
            }
        }
    }
    if (c->has_depth && handle_kind_is(c->depth.view, HK_IMAGEVIEW) && c->depth.view->tex) {   /* r222 (02-3) */
        const rend_att *at = &c->depth; const fmt_t *f = fmt_of(at->view->fmt); id<MTLTexture> t = at->view->tex;
        if (fmt_has_depth(f)) {
            MTLRenderPassDepthAttachmentDescriptor *da = d.depthAttachment;   /* r166 (02-6): d.depthAttachment pedido por propiedad */
            any_att = 1; w = umin(w, (uint32_t)t.width); h = umin(h, (uint32_t)t.height);
            int full_d = c->layers == 1 && rect_covers_tex(c->area, t, 0);
            if (!resuming && at->load == VK_ATTACHMENT_LOAD_OP_CLEAR) {
                if (full_d) { da.loadAction = MTLLoadActionClear; da.clearDepth = clear_depth_of(at->clear.depthStencil.depth);   /* r57 */ }
                else { da.loadAction = MTLLoadActionLoad; pclears[npclear++] = (VkClearAttachment){.aspectMask = VK_IMAGE_ASPECT_DEPTH_BIT, .clearValue.depthStencil = at->clear.depthStencil}; }
            } else {
                da.loadAction = MTLLoadActionLoad;
            }
            da.texture = t; s->st_d = (!suspending && full_d) ? store_a(at->store) : MTLStoreActionStore; da.storeAction = MTLStoreActionUnknown;
            if (at->resolve_mode != VK_RESOLVE_MODE_NONE && handle_kind_is(at->resolve, HK_IMAGEVIEW) && at->resolve->tex) {   /* r222 (02-3) */
                id<MTLTexture> rt = at->resolve->tex;   /* r166 (02-6): resolve->tex pedido tres veces */
                if (!suspending && full_d && rect_covers_tex(c->area, rt, 0) && resolve_ok(t, 0, rt, 0)) {   /* r58 */
                    da.resolveTexture = rt;
                    da.depthResolveFilter = at->resolve_mode == VK_RESOLVE_MODE_MIN_BIT ? MTLMultisampleDepthResolveFilterMin :
                        at->resolve_mode == VK_RESOLVE_MODE_MAX_BIT ? MTLMultisampleDepthResolveFilterMax : MTLMultisampleDepthResolveFilterSample0;
                    s->st_d = at->store == VK_ATTACHMENT_STORE_OP_DONT_CARE ? MTLStoreActionMultisampleResolve : MTLStoreActionStoreAndMultisampleResolve;
                } else if (!suspending) RED1("partial dynamic rendering depth resolve not implemented");
            }
        }
    }
    if (c->has_stencil && handle_kind_is(c->stencil.view, HK_IMAGEVIEW) && c->stencil.view->tex) {   /* r222 (02-3) */
        const rend_att *at = &c->stencil; const fmt_t *f = fmt_of(at->view->fmt); id<MTLTexture> t = at->view->tex;
        if (t.pixelFormat == MTLPixelFormatX32_Stencil8) {
            /* r181 (02-6): cadenas depth.view/at->view recorridas dos veces (guarda y asignacion) */
            __auto_type aview = at->view; __auto_type aimg = aview->img; /* r212 (02-1): VkImageView y VkImage, tipos distintos */
            __auto_type dview = c->has_depth && handle_kind_is(c->depth.view, HK_IMAGEVIEW) ? c->depth.view : NULL;   /* r222 (02-3) */
            if (dview && dview->img == aimg && dview->tex) t = dview->tex;
            else if (aimg && handle_is_image(aimg) && aimg->tex) t = aimg->tex;   /* r223 (02-1): la vista viva guardaba la imagen destruida */
        }
        if (fmt_has_stencil(f)) {
            MTLRenderPassStencilAttachmentDescriptor *sa = d.stencilAttachment;   /* r166 (02-6): idem stencil */
            any_att = 1; w = umin(w, (uint32_t)t.width); h = umin(h, (uint32_t)t.height);
            int full_s = c->layers == 1 && rect_covers_tex(c->area, t, 0);
            if (!resuming && at->load == VK_ATTACHMENT_LOAD_OP_CLEAR) {
                if (full_s) { sa.loadAction = MTLLoadActionClear; sa.clearStencil = at->clear.depthStencil.stencil; }
                else { sa.loadAction = MTLLoadActionLoad; pclears[npclear++] = (VkClearAttachment){.aspectMask = VK_IMAGE_ASPECT_STENCIL_BIT, .clearValue.depthStencil = at->clear.depthStencil}; }
            } else {
                sa.loadAction = MTLLoadActionLoad;
            }
            sa.texture = t; s->st_s = (!suspending && full_s) ? store_a(at->store) : MTLStoreActionStore; sa.storeAction = MTLStoreActionUnknown;
            if (at->resolve_mode != VK_RESOLVE_MODE_NONE && handle_kind_is(at->resolve, HK_IMAGEVIEW) && at->resolve->tex && !suspending)   /* r223 (02-1): resolve de stencil grabado y destruido, gemelo de color/depth r222 */
                RED1("dynamic rendering stencil resolve not implemented");
        }
    }
    if (!any_att) {
        w = umin(umax(1, (uint32_t)umin64((uint64_t)MAX(0, c->area.offset.x) + c->area.extent.width, 16384)), 16384);   /* r47: offset+extent envolvía uint32 a renderTargetWidth */
        h = umin(umax(1, (uint32_t)umin64((uint64_t)MAX(0, c->area.offset.y) + c->area.extent.height, 16384)), 16384);
        d.renderTargetWidth = w; d.renderTargetHeight = h; d.defaultRasterSampleCount = 1;
    }
    if (c->layers > 1) d.renderTargetArrayLength = c->layers;
    if (s->sq->vis) {
        d.visibilityResultBuffer = s->sq->vis;
        d.visibilityResultType = MTLVisibilityResultTypeAccumulate;
    }
    s->rpd = d; s->rt_w = w; s->rt_h = h; s->rt_layers = c->layers;
    if (npclear) {
        VkClearRect r = {c->area, 0, c->layers};
        for (uint32_t i = 0; i < npclear; i++) clear_attachment_rects(s, &pclears[i], &r, 1);
    }
    fan_prepare(s, (const chdr *)((const uint8_t *)s->cmd + s->cmd->size));
    s->re = [s->cb renderCommandEncoderWithDescriptor:d]; s->enc_id = ++g_enc_id;
    re_state_reset(s);
    g_n_pass++;
    occ_start(s);
}
// Bind the resources a shader's table row lists, for one stage (ST_*)
static void put_buf(rs_t *s, int st, id<MTLBuffer> b, NSUInteger off, NSUInteger i) {
    if (compute_encoder_stage(st)) [s->ce setBuffer:b offset:off atIndex:i];
    else if (st == ST_FRAG) [s->re setFragmentBuffer:b offset:off atIndex:i];
    else if (st == ST_GEOM) [s->re setMeshBuffer:b offset:off atIndex:i];
    else [s->re setVertexBuffer:b offset:off atIndex:i];
}
static void put_tex(rs_t *s, int st, id<MTLTexture> t, NSUInteger i) {
    if (compute_encoder_stage(st)) [s->ce setTexture:t atIndex:i];
    else if (st == ST_FRAG) [s->re setFragmentTexture:t atIndex:i];
    else if (st == ST_GEOM) [s->re setMeshTexture:t atIndex:i];
    else [s->re setVertexTexture:t atIndex:i];
}
static void put_smp(rs_t *s, int st, id<MTLSamplerState> m, NSUInteger i) {
    if (compute_encoder_stage(st)) [s->ce setSamplerState:m atIndex:i];
    else if (st == ST_FRAG) [s->re setFragmentSamplerState:m atIndex:i];
    else if (st == ST_GEOM) [s->re setMeshSamplerState:m atIndex:i];
    else [s->re setVertexSamplerState:m atIndex:i];
}
typedef __typeof__(((rs_t *)0)->set[0]) replay_set;
static VkDescriptorSet shader_set(const replay_set *sets, VkPipeline p, uint32_t i) {
    if (i >= 8) return NULL;
    VkDescriptorSet ds = sets[i].s;
    if (ds && !set_is_live(ds)) return NULL;   /* r222 (02-2): liberado tras el bind grabado */
    if (ds && !ds->pool && (!p || sets[i].compat != p->compat[i])) return NULL;
    return ds;
}
static void bind_res(rs_t *s, VkPipeline p, const shinfo *si, int st) {
    if (!si) return;
    __typeof__(s->set[0]) *sets = st == ST_COMP ? s->cset : s->set;
    for (int i = 0; i < si->nres; i++) {
        const shres *r = &si->res[i];
        /* r176 (02-5): r->kind/set/binding releidos en la guarda, en
         * shader_set, en el log y en cada rama, por recurso y draw. */
        char rkind = r->kind; unsigned rset = r->set, rbinding = r->binding;
        if (!strchr("ubtcs", rkind) || !rkind) continue;   // p: bind_push; argument buffers (upper case, o, q): bind_args
        VkDescriptorSet ds = shader_set(sets, p, rset);
        if (!ds) { RED1("shader %s: set %u is not bound", si->key, rset); continue; }
        const VkDescriptorSetLayout L = ds->L; int bi = rbinding < 128 ? L->idx[rbinding] : -1;
        if (bi < 0 || !L->b[bi].count) {
            char have[256] = ""; size_t o = 0;
            for (uint32_t k = 0; k < L->n && o + 8 < sizeof have; k++) o += snprintf(have + o, sizeof have - o, " %u", L->b[k].binding);
            const VkDescriptorSetLayout PL = rset < p->nset ? p->set[rset] : NULL;   /* r176 (02-5) */
            RED1("shader %s: %u.%u is not in the bound set's layout %p (it has:%s); the pipeline layout's set %u is %p%s", si->key, rset, rbinding, (void *)L, have, rset, (void *)PL,
                 PL && rbinding < 128 && PL->idx[rbinding] >= 0 ? ", which has this binding: the set was not rebound with the pipeline" : "");
            continue;
        }
        const lbind *lb = &L->b[bi]; uint32_t n = umin(r->count, lb->count);
        for (uint32_t k = 0; k < n; k++) {
            const desc_t *e = &ds->d[lb->base + k]; NSUInteger slot = r->slot + k;
            switch (rkind) {   /* r176 (02-5) */
                case 'u': case 'b': {
                    if (!e->buf) { RED1("shader %s: buffer %u.%u[%u] is empty", si->key, rset, rbinding, k); break; }   /* r176 (02-5) */
                    VkDeviceSize off = e->off; if (lb->dyn >= 0 && lb->dyn + k < 16) off += sets[rset].dyn[lb->dyn + k];
                    if (off >= e->buf.length) { RED1("shader %s: buffer %u.%u[%u] dynamic offset outside it", si->key, rset, rbinding, k); break; }   /* r46: offset dinámico guardado sin revalidar; r176 (02-5) */
                    if (off & 15) { RED1("shader %s: buffer %u.%u[%u] offset %llu not 16-aligned", si->key, rset, rbinding, k, (unsigned long long)off); break; }   /* r59: anunciado 256; Metal exige 16 en constant y la validación aborta; r213 (02-2): faltaba k, 5 conversiones y 4 argumentos (UB variadico) */
                    put_buf(s, st, e->buf, off, slot);
                    break;
                }
                case 't': case 'c':
                    if (!e->tex) { RED1("shader %s: texture %u.%u[%u] is empty", si->key, rset, rbinding, k); break; }   /* r176 (02-5) */
                    put_tex(s, st, e->tex, slot);
                    if (rkind == 'c' && e->smp) put_smp(s, st, e->smp.state, slot);
                    break;
                case 's':
                    if (!e->smp || !e->smp.state) { RED1("shader %s: sampler %u.%u[%u] is empty", si->key, rset, rbinding, k); break; }   /* r176 (02-5) */
                    put_smp(s, st, e->smp.state, slot);
                    break;
            }
        }
    }
}
static void bind_push(rs_t *s, VkPipeline p, const shinfo *si, int st) {   // the push-constant block (kind p): the whole range of the pipeline layout, at least 16 bytes
    if (!si) return;
    /* r177 (02-4): nres, el tamano redondeado, la etapa y pc[st]
     * se rehacian por recurso p y draw; son de la llamada. */
    int sinres = si->nres, comp = compute_encoder_stage(st);
    uint32_t n = (umax(p->pc_size, 16) + 15) & ~15u;
    __auto_type spc = s->pc[st]; __auto_type sre = s->re; __auto_type sce = s->ce; /* r212 (02-1): uint8_t* e id<...> de protocolos distintos */
    for (int i = 0; i < sinres; i++) {
        __auto_type r = &si->res[i];
        if (r->kind != 'p') continue;
        NSUInteger slot = r->slot;
        if (comp) [sce setBytes:spc length:n atIndex:slot];
        else if (st == ST_FRAG) [sre setFragmentBytes:spc length:n atIndex:slot];
        else if (st == ST_GEOM) [sre setMeshBytes:spc length:n atIndex:slot];
        else [sre setVertexBytes:spc length:n atIndex:slot];
    }
}
/* r157 (02-6): die() por OOM al anotar recursos del argument
 * buffer (y al crecer la lista de samplers de abajo); sin la
 * anotacion el recurso no queda retenido, asi que el encode
 * falla como el sampler sin estado y el draw se salta. */
static inline int ab_res_add(__unsafe_unretained id<MTLResource> **arr, uint32_t *n, uint32_t *cap, __unsafe_unretained id<MTLResource> r) {
    if (!r) return 1;
    __unsafe_unretained id<MTLResource> *p = *arr;
    for (uint32_t i = 0; i < *n; i++) if (p[i] == r) return 1;
    if (*n == *cap) {
        if (*cap > UINT32_MAX / 2) { RED1("out of memory for argument buffer resources"); return 0; }   /* r158 (02-8) */
        uint32_t nc = *cap ? *cap * 2u : 16u;
        void *np = realloc(p, nc * sizeof *p);
        if (!np) { RED1("out of memory for argument buffer resources"); return 0; }
        p = (__unsafe_unretained id<MTLResource> *)np;
        *arr = p; *cap = nc;
    }
    p[(*n)++] = r;
    return 1;
}
static int ab_encode_ex(rs_t *s, abuf_t *a, VkDescriptorSet ds, const shinfo *si, uint64_t gen) {
    NSUInteger len = umax(16, (uint32_t)a->enc.encodedLength);
    if (s && !ds->pool) {
        a->buf = vk_arena_alloc(s->sq->v, len, &a->buf_off);
        a->buf_serial = s->sq->v;
    } else {
        a->buf = [g_dev newBufferWithLength:len options:MTLResourceStorageModeShared];
        a->buf_off = 0;
        a->buf_serial = 0;
    }
    if (!a->buf) {
        a->s = NULL; a->gen = 0; a->buf_serial = 0; a->nro = a->nrw = 0; a->keep = nil;
        RED1("cannot allocate an argument buffer for shader %s", si->key); return 0;
    }
    [a->enc setArgumentBuffer:a->buf offset:a->buf_off];
    a->nro = 0; a->nrw = 0;
    __unsafe_unretained id smp_stack[64];
    __unsafe_unretained id *smps = smp_stack;
    uint32_t nsmp = 0, smp_cap = 64;
    const struct VkDescriptorSetLayout_T *L = ds->L;
    /* r179 (02-10): r->kind/slot/binding/set/count/arg_id y
     * e->tex/smp/buf/off releidos por recurso y elemento al
     * codificar el argument buffer, por draw; locales. */
    int sinres = si->nres; unsigned aslot = a->slot;
    for (int i = 0; i < sinres; i++) {
        const shres *r = &si->res[i]; char rkind = r->kind;
        if (!is_arg(rkind) || r->slot != aslot) continue;
        unsigned rbinding = r->binding;
        int bi = rbinding < 128 ? L->idx[rbinding] : -1;
        if (bi < 0 || !L->b[bi].count) { RED1("shader %s: argument buffer member %u.%u is not in the bound set's layout", si->key, r->set, rbinding); continue; }
        const lbind *lb = &L->b[bi]; uint32_t n = umin(r->count, lb->count), lbase = lb->base, rargid = r->arg_id;
        for (uint32_t k = 0; k < n; k++) {
            const desc_t *e = &ds->d[lbase + k]; NSUInteger aid = rargid + k;
            switch (rkind) {
                case 'T': {
                    __auto_type etex = e->tex;
                    [a->enc setTexture:etex atIndex:aid];
                    if (etex) {
                        int ok = etex.usage & MTLTextureUsageShaderWrite ? ab_res_add(&a->rw, &a->nrw, &a->rw_cap, etex)
                                                                           : ab_res_add(&a->ro, &a->nro, &a->ro_cap, etex);
                        if (!ok) { if (smps != smp_stack) free(smps); a->s = NULL; a->gen = 0; a->buf = nil; a->buf_serial = 0; a->nro = a->nrw = 0; a->keep = nil; return 0; }   /* r157 (02-6) */
                    }
                    break;
                }
                case 'S': {
                    __auto_type esmp = e->smp;   /* r179 (02-10) */
                    id<MTLSamplerState> state = esmp ? [esmp argumentSampler] : nil;
                    if (esmp && !state) {
                        if (smps != smp_stack) free(smps);
                        a->s = NULL; a->gen = 0; a->buf = nil; a->buf_serial = 0; a->nro = a->nrw = 0; a->keep = nil;
                        return 0;
                    }
                    [a->enc setSamplerState:state atIndex:aid];
                    if (esmp) {
                        int dup = 0;
                        for (uint32_t j = 0; j < nsmp; j++) if (smps[j] == esmp) { dup = 1; break; }   /* r179 (02-10) */
                        if (!dup) {
                            if (nsmp == smp_cap) {
                                if (smp_cap > UINT32_MAX / 2) { RED1("out of memory for argument buffer samplers"); if (smps != smp_stack) free(smps); a->s = NULL; a->gen = 0; a->buf = nil; a->buf_serial = 0; a->nro = a->nrw = 0; a->keep = nil; return 0; }   /* r158 (02-8) */
                                uint32_t nc = smp_cap * 2u;
                                __unsafe_unretained id *ns = (__unsafe_unretained id *)malloc(nc * sizeof *ns);
                                if (!ns) { RED1("out of memory for argument buffer samplers"); if (smps != smp_stack) free(smps); a->s = NULL; a->gen = 0; a->buf = nil; a->buf_serial = 0; a->nro = a->nrw = 0; a->keep = nil; return 0; }   /* r157 (02-6) */
                                memcpy(ns, smps, nsmp * sizeof *ns);
                                if (smps != smp_stack) free(smps);
                                smps = ns; smp_cap = nc;
                            }
                            smps[nsmp++] = esmp;   /* r179 (02-10) */
                        }
                    }
                    break;
                }
                default: {
                    __auto_type ebuf = e->buf; VkDeviceSize eoff = e->off;   /* r179 (02-10) */
                    [a->enc setBuffer:(eoff & 15) ? nil : ebuf offset:(eoff & 15) ? 0 : eoff atIndex:aid];   /* r59: gemelo de bind_res */
                    if (ebuf) {
                        int ok = rkind == 'B' ? ab_res_add(&a->rw, &a->nrw, &a->rw_cap, ebuf)
                                                : ab_res_add(&a->ro, &a->nro, &a->ro_cap, ebuf);
                        if (!ok) { if (smps != smp_stack) free(smps); a->s = NULL; a->gen = 0; a->buf = nil; a->buf_serial = 0; a->nro = a->nrw = 0; a->keep = nil; return 0; }   /* r157 (02-6) */
                    }
                    break;   // U, B: the dynamic offset is added in the shader
                }
            }
        }
    }
    uint32_t total = a->nro + a->nrw + nsmp;
    if (total) {
        NSMutableArray *keep = [NSMutableArray arrayWithCapacity:total];
        for (uint32_t i = 0; i < a->nro; i++) [keep addObject:a->ro[i]];
        for (uint32_t i = 0; i < a->nrw; i++) [keep addObject:a->rw[i]];
        for (uint32_t i = 0; i < nsmp; i++) [keep addObject:smps[i]];
        a->keep = keep;
    } else {
        a->keep = nil;
    }
    if (smps != smp_stack) free(smps);
    a->s = ds; a->gen = gen; a->enc_id = 0; return 1;
}
static int ab_encode(abuf_t *a, VkDescriptorSet ds, const shinfo *si, uint64_t gen) {
    return ab_encode_ex(NULL, a, ds, si, gen);
}
static int bind_args(rs_t *s, VkPipeline p, const shinfo *si, int st) {   // a stage's argument buffers and the dynamic offsets of the buffers in them
    if (!si || !p->nab[st]) return 1;
    __typeof__(s->set[0]) *sets = st == ST_COMP ? s->cset : s->set;
    for (int k = 0; k < p->nab[st]; k++) {
        abuf_t *a = &p->ab[st][k]; VkDescriptorSet ds = shader_set(sets, p, a->set);
        if (!ds) { RED1("shader %s: set %u (an argument buffer) is not bound", si->key, a->set); return 0; }
        // Use the same generation for the cache lookup and re-encoding. A new generation invalidates the cached
        // argument buffer when descriptors change or an allocation reuses a set address.
        uint64_t gen = ds->gen;
        if ((a->s != ds || a->gen != gen || !a->buf || (a->buf_serial && a->buf_serial != s->sq->v)) && !ab_encode_ex(s, a, ds, si, gen)) return 0;
        put_buf(s, st, a->buf, a->buf_off, a->slot);
        if (a->enc_id == s->enc_id) continue;
        a->enc_id = s->enc_id;
        if (compute_encoder_stage(st)) {
            if (a->nro) [s->ce useResources:a->ro count:a->nro usage:MTLResourceUsageRead];
            if (a->nrw) [s->ce useResources:a->rw count:a->nrw usage:MTLResourceUsageRead | MTLResourceUsageWrite];
        } else {
            MTLRenderStages rs = st == ST_FRAG ? MTLRenderStageFragment : st == ST_GEOM ? MTLRenderStageMesh : MTLRenderStageVertex;
            if (a->nro) [s->re useResources:a->ro count:a->nro usage:MTLResourceUsageRead stages:rs];
            if (a->nrw) [s->re useResources:a->rw count:a->nrw usage:MTLResourceUsageRead | MTLResourceUsageWrite stages:rs];
        }
    }
    // r104: una tabla offline anterior a las filas o con count (o un
    // generador que aún no las emite) no puede servir un array
    // dinámico: sin cobertura o completa se salta con RED en vez de
    // leer todos los elementos desde la base.
    int sinres = si->nres;   /* r177 (02-5): nres y set/binding/count de r releidos en el barrido interior por recurso y draw */
    for (int i = 0; i < sinres; i++) {
        const shres *r = &si->res[i];
        if ((r->kind != 'U' && r->kind != 'B') || r->count <= 1 || r->set >= 8) continue;
        __auto_type rset = r->set; __auto_type rbinding = r->binding; __auto_type rcount = r->count; /* r212 (02-1): uint8_t frente a uint16_t */
        VkDescriptorSet ds = sets[rset].s; int bi = ds && rbinding < 128 ? ds->L->idx[rbinding] : -1;
        if (bi < 0 || ds->L->b[bi].dyn < 0) continue;
        int covered = 0;
        for (int j = 0; j < sinres && !covered; j++) {   /* r177 (02-5): sin break se barria la tabla entera tras cubrir */
            __auto_type o = &si->res[j];
            if (o->kind == 'o' && o->set == rset && o->binding == rbinding && o->count >= rcount) covered = 1;
        }
        if (!covered) { RED1("shader %s: dynamic buffer array set %u binding %u count %u has no dynamic offsets in its table; draws skipped", si->key, rset, rbinding, rcount); return 0; }
    }
    uint32_t off[32] = {0}; int q = -1, n = 0;
    for (int i = 0; i < si->nres; i++) {
        const shres *r = &si->res[i];
        if (r->kind == 'q') { q = r->slot; continue; }
        if (r->kind != 'o' || r->slot >= 32) continue;
        VkDescriptorSet ds = r->set < 8 ? sets[r->set].s : NULL; int bi = ds && r->binding < 128 ? ds->L->idx[r->binding] : -1;
        int rcount = r->count ? r->count : 1, rslot = r->slot;   /* r166 (02-7): count/slot/dyn releidos por elemento */
        int rdyn = bi >= 0 ? ds->L->b[bi].dyn : -1;
        // r104: un array dinámico en argument buffer lleva un offset
        // por elemento (count de la fila o), como la vía discreta.
        for (int k = 0; k < rcount && rslot + k < 32; k++)
            if (rdyn >= 0 && rdyn + k < 16) off[rslot + k] = sets[r->set].dyn[rdyn + k];
        if (rslot + rcount > n) n = rslot + rcount; if (n > 32) n = 32;
    }
    if (q >= 0) {
        NSUInteger len = ((NSUInteger)umax(4, n * 4) + 15) & ~(NSUInteger)15;
        if (compute_encoder_stage(st)) [s->ce setBytes:off length:len atIndex:q];
        else if (st == ST_FRAG) [s->re setFragmentBytes:off length:len atIndex:q];
        else if (st == ST_GEOM) [s->re setMeshBytes:off length:len atIndex:q];
        else [s->re setVertexBytes:off length:len atIndex:q];
    }
    return 1;
}
static MTLScissorRect metal_scissor(VkRect2D r, uint32_t w, uint32_t h) {
    // Metal requires the scissor to lie inside the render target.
    int64_t ox = r.offset.x, oy = r.offset.y;   /* r174 (02-7): offset.x/y releidos en x1/y1 y en x0/y0 por viewport y draw */
    int64_t x1 = ox + r.extent.width, y1 = oy + r.extent.height;
    x1 = x1 < 0 ? 0 : x1 > w ? w : x1;
    y1 = y1 < 0 ? 0 : y1 > h ? h : y1;
    int64_t x0 = ox < 0 ? 0 : ox > x1 ? x1 : ox;
    int64_t y0 = oy < 0 ? 0 : oy > y1 ? y1 : oy;
    return (MTLScissorRect){(NSUInteger)x0, (NSUInteger)y0, (NSUInteger)(x1 - x0), (NSUInteger)(y1 - y0)};
}
static MTLPrimitiveType draw_prim(const rs_t *s, int *fan) {
    VkPipeline p = s->pipe;
    if ((p->eds & EDS_PRIM) && s->have_prim) { *fan = s->dyn_fan; return s->dyn_prim; }
    *fan = p->fan; return p->prim;
}
static void apply_viewports(rs_t *s, VkPipeline p) {
    /* r174 (02-8): max_viewports() se pedia aunque ni vp ni sc
     * estuvieran sucios, y s->rt_w/rt_h y p->eds/nviewport se
     * releian entre las dos mitades por draw. */
    if (!s->vp_dirty && !s->sc_dirty) return;
    uint32_t max_vp = max_viewports(), rt_w = s->rt_w, rt_h = s->rt_h;
    uint32_t eds = p->eds, nviewport = p->nviewport;
    if (s->vp_dirty) {
        uint32_t n = (eds & EDS_VP_COUNT) && s->vp_n ? umin(s->vp_n, max_vp) : nviewport;
        MTLViewport v[MAX_VIEWPORTS];
        const MTLViewport *vp = p->vp;
        if (!vp) {
            MTLViewport full = {0, 0, rt_w, rt_h, 0, 1};
            for (uint32_t i = 0; i < n; i++) v[i] = s->have_vp >> i & 1 ? vp_of(&s->vp[i]) : full;
            vp = v;
        }
        if (n == 1) [s->re setViewport:vp[0]]; else [s->re setViewports:vp count:n];
        s->vp_dirty = 0;
    }
    if (s->sc_dirty) {
        uint32_t n = (eds & EDS_SC_COUNT) && s->sc_n ? umin(s->sc_n, max_vp) : nviewport;   /* r174 (02-8) */
        MTLScissorRect rects[MAX_VIEWPORTS];
        VkRect2D full = {{0, 0}, {rt_w, rt_h}};
        const VkRect2D *psc = p->sc;   /* r174 (02-8): p->sc por viewport */
        for (uint32_t i = 0; i < n; i++) {
            VkRect2D r = psc ? psc[i] : s->have_sc >> i & 1 ? s->sc[i] : full;
            rects[i] = metal_scissor(r, rt_w, rt_h);
        }
        if (n == 1) [s->re setScissorRect:rects[0]]; else [s->re setScissorRects:rects count:n];
        s->sc_dirty = 0;
    }
}
/* r46: rango guardado al grabar (copias, fill, update, indirectos,
 * índices) revalidado al replay contra el buffer y su memoria actual:
 * el buffer puede re-bindearse a una memoria menor tras grabar, y el
 * offset/tamaño guest nunca se validó en varias vías (la gemela
 * convertida y vkCmdUpdateBuffer sí). Fuera de rango era excepción
 * Metal, allocación enorme o lectura/escritura fuera de la asignación. */
static int buf_range_ok(VkBuffer b, uint64_t off, uint64_t size) {
    /* r222 (02-4): buffer grabado y destruido antes del submit (o su
     * memoria): b->mem/size y mem->size eran la desreferencia. */
    if (!handle_kind_is(b, HK_BUFFER) || !handle_kind_is(b->mem, HK_MEMORY)) return 0;   /* r171 (02-9): b->mem/size/off y mem->size releidos en cada cota */
    uint64_t bsize = b->size, boff = b->off, msize = b->mem->size;   /* r171 (02-9) */
    return off <= bsize && size <= bsize - off &&   /* r171 (02-9) */
           boff <= msize && off <= msize - boff &&   /* r171 (02-9) */
           size <= msize - boff - off;   /* r171 (02-9) */
}
/* r45: offset de vertex buffer guardado al grabar, revalidado contra el
 * buffer y su memoria al usarlo (setVertexBuffer/setBuffer: excepción
 * Metal con offset fuera). */
static int vb_off_ok(rs_t *s, uint32_t i) {
    VkBuffer b = s->vb[i];
    if (!handle_kind_is(b, HK_BUFFER) || !handle_kind_is(b->mem, HK_MEMORY)) return 0;   /* r222 (02-2): idem buf_range_ok */
    /* r177 (02-6): vbo[i] y mem->size/off releidos en cada cota,
     * por vertex buffer y draw. */
    __auto_type vbo = s->vbo[i], boff = b->off, msize = b->mem->size;
    return vbo < b->size && boff < msize && vbo < msize - boff;
}
static int pre_draw(rs_t *s) {
    if (!s->re && s->cut) resume_rp(s);
    VkPipeline p = s->pipe; id<MTLRenderCommandEncoder> re = s->re;
    if (!re) { RED1("draw outside a render pass"); return 0; }
    if (!p) return 0;
    uint32_t eds = p->eds;   /* r173 (02-8): p->eds releido unas veinte veces por draw en pre_draw */
    if (!p->pso) {   // a pipeline Metal did not build (a shader missing from the library, or refused): its draws are skipped, and each such pipeline is named once
        g_n_skip++;
        if (!p->told) { p->told = 1; LOG("[vk] [RED] draws skipped: the pipeline of shaders %s was not built", p->keys[0] ? p->keys : "(none)"); }
        return 0;
    }
    if (p->logic_on) { static uint64_t n; if (!n++) LOG("[vk] [RED] logic op %d not implemented: the pipeline draws with its shader's colour", p->logic);   /* r194 (02-2) */
        /* r154 (02-3): la linea de progreso salia cada 1000 draws
         * para siempre; primeras 8 marcas y basta. */
        if (!(n % 1000) && n <= 8000) LOG("[vk] logic op draws so far: %llu", (unsigned long long)n); }
    int cull_both = (eds & EDS_CULL) && s->have_cull ? s->cull == VK_CULL_MODE_FRONT_AND_BACK : p->cull_both;
    int dummy_fan = 0; MTLPrimitiveType prim = draw_prim(s, &dummy_fan);
    int draws_tris = p->geom ? p->gs->geom_out_prim == 3 : (prim == MTLPrimitiveTypeTriangle || prim == MTLPrimitiveTypeTriangleStrip);
    if (cull_both && draws_tris) return 0;
    if ((eds & EDS_DISCARD) && s->have_discard ? s->discard : p->discard && (eds & EDS_DISCARD)) return 0;   /* r64: sin rasterizar; el PSO dinámico sí rasteriza */
    int db_en = p->db_ok && ((eds & EDS_DB_EN) ? (s->have_db_en && s->db_en) : p->db_en);
    int dbk = DBND_OFF; float dbb[2] = {0, 1};
    if (db_en) {
        if (p->dyn_db) { if (s->have_db) dbk = dbnd_resolve(1, s->db[0], s->db[1], dbb); }
        else { dbk = p->dbk; dbb[0] = p->db[0]; dbb[1] = p->db[1]; }
    }
    int db_hw = (dbk == DBND_EMPTY || dbk == DBND_TEST) && mtl_depth_bounds_hw && mtl_depth_bounds_hw();   /* r173 (02-1): una sola consulta por draw, y nula si el simbolo no existe */
    if (dbk == DBND_EMPTY && db_hw) return 0;   // bounds no stored depth meets: nothing passes, and Metal refuses them (nvn_dbnd.h); drawn where the GPU has no test, as before
    if (s->applied != p) {
        [re setRenderPipelineState:p->pso];
        if (!p->dyn_smask && !(eds & EDS_DSS_MASK)) {
            id<MTLDepthStencilState> dss = p->dss ? p->dss : g_dss_off;
            if (s->cur_dss != dss) { [re setDepthStencilState:dss]; s->cur_dss = dss; }
        }
        __auto_type pfill = p->fill; __auto_type pclip = p->clip; __auto_type pbias = p->bias; /* r212 (02-1): MTLTriangleFillMode, MTLDepthClipMode e int */   /* r177 (02-7): fill/clip casteados dos veces y bias leido tres al aplicar el pipeline */
        if (s->enc_fill != (int)pfill) { [re setTriangleFillMode:pfill]; s->enc_fill = (int)pfill; }
        if (s->enc_clip != (int)pclip) { [re setDepthClipMode:pclip]; s->enc_clip = (int)pclip; }
        [re setDepthBias:pbias ? p->bias_c : 0 slopeScale:pbias ? p->bias_s : 0 clamp:pbias ? p->bias_cl : 0];
        [re setBlendColorRed:p->blend[0] green:p->blend[1] blue:p->blend[2] alpha:p->blend[3]];
        s->d_dirty = 1; s->s_dirty = 1; s->eds_dirty = 1;
        if (!p->dyn_sref) [re setStencilFrontReferenceValue:p->sref_f backReferenceValue:p->sref_b];
        VkPipeline old = s->applied;
        if (!old || old->nviewport != p->nviewport || ((old->eds ^ eds) & (EDS_VP_COUNT | EDS_SC_COUNT))) s->vp_dirty = s->sc_dirty = 1;
        else {
            if (old->vp != p->vp && (!old->vp || !p->vp || memcmp(old->vp, p->vp, p->nviewport * sizeof *p->vp))) s->vp_dirty = 1;
            if (old->sc != p->sc && (!old->sc || !p->sc || memcmp(old->sc, p->sc, p->nviewport * sizeof *p->sc))) s->sc_dirty = 1;   /* r181 (02-7): scissor estatico identico marcaba dirty siempre, como el viewport no */
        }
        s->res_dirty = ~0u; s->pc_dirty = ~0u;
        if (!old || old->vb_mask != p->vb_mask || ((old->eds ^ eds) & EDS_STRIDE) ||
            memcmp(old->vb_slot, p->vb_slot, sizeof p->vb_slot) ||
            ((eds & EDS_STRIDE) && memcmp(old->vb_stride, p->vb_stride, sizeof p->vb_stride)))
            s->vb_dirty = 0x3fffu;
        s->applied = p;
    }
    if (s->eds_dirty) {
        MTLCullMode cull = (eds & EDS_CULL) && s->have_cull ? cull_mtl(s->cull) : p->cull;
        MTLWinding wind = (eds & EDS_WIND) && s->have_wind ? s->wind : p->wind;
        if (s->enc_cull != (int)cull) { [re setCullMode:cull]; s->enc_cull = (int)cull; }
        if (s->enc_wind != (int)wind) { [re setFrontFacingWinding:wind]; s->enc_wind = (int)wind; }
        s->eds_dirty = 0;
    }
    if (s->d_dirty) {   // dynamic blend constants and depth bias, after the pipeline's own (a pipeline's depth bias applies only when it enables depth bias)
        if (p->dyn_blend && s->have_blend) [re setBlendColorRed:s->blend[0] green:s->blend[1] blue:s->blend[2] alpha:s->blend[3]];
        { int bias_on = (eds & EDS_BIAS_EN) && s->have_bias_en ? s->bias_en : p->bias;   /* r64 */
          if (!bias_on) [re setDepthBias:0 slopeScale:0 clamp:0];
          else if (p->dyn_bias && s->have_bias) [re setDepthBias:s->bias[0] slopeScale:s->bias[2] clamp:s->bias[1]];
          else if (eds & EDS_BIAS_EN) [re setDepthBias:p->bias_c slopeScale:p->bias_s clamp:p->bias_cl]; }
        s->d_dirty = 0;
    }
    if (dbk == DBND_TEST && db_hw) {   /* r173 (02-1) */
        if (!s->db_live || s->db_cur[0] != dbb[0] || s->db_cur[1] != dbb[1]) {
            [re setDepthTestMinBound:dbb[0] maxBound:dbb[1]];
            s->db_cur[0] = dbb[0]; s->db_cur[1] = dbb[1]; s->db_live = 1;
        }
    } else if (s->db_live) {
        [re setDepthTestMinBound:0 maxBound:1];
        s->db_live = 0;
    }
    if (s->s_dirty) {   // dynamic stencil reference and cached MTLDepthStencilState (stencil masks + VK_EXT_extended_dynamic_state depth/stencil)
        if (p->dyn_sref) [re setStencilFrontReferenceValue:s->sdyn_set[2] ? s->sdyn[2][0] : p->sref_f backReferenceValue:s->sdyn_set[2] ? s->sdyn[2][1] : p->sref_b];
        if (p->dyn_smask || (eds & EDS_DSS_MASK)) {
            int dtest = p->has_depth && ((eds & EDS_DTEST) && s->have_dtest ? s->dtest : p->dtest);
            int dwrite = p->has_depth && ((eds & EDS_DWRITE) && s->have_dwrite ? s->dwrite : p->dwrite);   /* r63: independiente del test, como el estático */
            MTLCompareFunction dcmp = dtest ? ((eds & EDS_DCMP) && s->have_dcmp ? s->dcmp : p->dcmp) : MTLCompareFunctionAlways;
            int stest = p->has_stencil && ((eds & EDS_STEST) && s->have_stest ? s->stest : p->stencil);
            VkStencilOpState f = p->sf, b = p->sb;
            if ((p->dyn_smask & 1) && s->sdyn_set[0]) { f.compareMask = s->sdyn[0][0]; b.compareMask = s->sdyn[0][1]; }
            if ((p->dyn_smask & 2) && s->sdyn_set[1]) { f.writeMask = s->sdyn[1][0]; b.writeMask = s->sdyn[1][1]; }
            if ((eds & EDS_SOP) && s->have_sop[0]) { f.failOp = s->sop[0].failOp; f.passOp = s->sop[0].passOp; f.depthFailOp = s->sop[0].depthFailOp; f.compareOp = s->sop[0].compareOp; }
            if ((eds & EDS_SOP) && s->have_sop[1]) { b.failOp = s->sop[1].failOp; b.passOp = s->sop[1].passOp; b.depthFailOp = s->sop[1].depthFailOp; b.compareOp = s->sop[1].compareOp; }
            dss_key_t k = {0};
            if (dtest || dwrite) { k.dtest = 1; k.dwrite = dwrite != 0; k.dcmp = (uint8_t)dcmp; }   /* r63: k.dtest = hay estado de profundidad (dcmp ya es Always sin test) */
            if (stest) {
                k.stest = 1;
                k.f_fail = (uint8_t)f.failOp; k.f_pass = (uint8_t)f.passOp; k.f_dfail = (uint8_t)f.depthFailOp; k.f_cmp = (uint8_t)f.compareOp; k.f_rmask = (uint8_t)(f.compareMask & 0xFF); k.f_wmask = (uint8_t)(f.writeMask & 0xFF);
                k.b_fail = (uint8_t)b.failOp; k.b_pass = (uint8_t)b.passOp; k.b_dfail = (uint8_t)b.depthFailOp; k.b_cmp = (uint8_t)b.compareOp; k.b_rmask = (uint8_t)(b.compareMask & 0xFF); k.b_wmask = (uint8_t)(b.writeMask & 0xFF);
            }
            id<MTLDepthStencilState> dss = dss_get(&k);
            if (s->cur_dss != dss) { [re setDepthStencilState:dss]; s->cur_dss = dss; }
        }
        s->s_dirty = 0;
    }
    if (s->vp_dirty || s->sc_dirty) apply_viewports(s, p);
    __auto_type pgeom = p->geom; __auto_type pinput = p->input_points; /* r212 (02-1): uint8_t frente a uint32_t */   /* r177 (02-8): geom/input_points leidos para el shader y otra vez para la etapa, por draw */
    const shinfo *vert = pgeom ? p->gs : pinput ? p->te : p->vs;
    int vert_stage = pgeom ? ST_GEOM : pinput ? ST_TESS_EVAL : ST_VERT;
    if (s->res_dirty & (1u << vert_stage)) {
        bind_res(s, p, vert, vert_stage);
        if (!bind_args(s, p, vert, vert_stage)) return 0;
        s->res_dirty &= ~(1u << vert_stage);
    }
    if (s->res_dirty & (1u << ST_FRAG)) {
        bind_res(s, p, p->fs, ST_FRAG);
        if (!bind_args(s, p, p->fs, ST_FRAG)) return 0;
        s->res_dirty &= ~(1u << ST_FRAG);
    }
    if (s->pc_dirty & (1u << vert_stage)) { bind_push(s, p, vert, vert_stage); s->pc_dirty &= ~(1u << vert_stage); }
    if (s->pc_dirty & (1u << ST_FRAG)) { bind_push(s, p, p->fs, ST_FRAG); s->pc_dirty &= ~(1u << ST_FRAG); }
    if (pinput || pgeom) return 1;   /* r177 (02-8) */
    uint32_t vb_need = p->vb_mask & s->vb_dirty;
    if (vb_need) {
        for (uint32_t m = vb_need; m; m &= m - 1u) {
            uint32_t i = (uint32_t)__builtin_ctz(m);
            VkBuffer b = s->vb[i]; if (!vb_off_ok(s, i)) { RED1("vertex buffer %u not bound or offset outside it", i); return 0; }
            /* r157 (02-3): abierto de r156, mem_buf nil pasado a
             * setters Metal sin desreferencia CPU (memoria liberada/
             * re-bindeada tras grabar): excepcion Metal. Sin buffer
             * no se dibuja, como el offset fuera de r45. */
            id<MTLBuffer> vbuf = mem_buf(b->mem);
            if (!vbuf) { RED1("vertex buffer %u has no Metal buffer", i); return 0; }
            NSUInteger voff = (NSUInteger)(b->off + s->vbo[i]); int vslot = p->vb_slot[i];   /* r174 (02-9): b->off+s->vbo[i] y p->vb_slot[i] rehechos en las dos ramas por buffer y draw */
            if (eds & EDS_STRIDE) {
                NSUInteger stride = (s->vb_smask >> i & 1) ? (NSUInteger)s->vbs[i] : p->vb_stride[i];
                if (stride > 2048) { RED1("dynamic vertex stride %lu over the advertised 2048", (unsigned long)stride); return 0; }   /* r58 */
                [re setVertexBuffer:vbuf offset:voff attributeStride:stride atIndex:vslot];
            } else {
                [re setVertexBuffer:vbuf offset:voff atIndex:vslot];
            }
        }
        s->vb_dirty &= ~vb_need;
    }
    return 1;
}
// Native Metal tessellation consumes three kinds of records produced by the control kernel: output vertices,
// per-patch varyings, and the half-precision factors used by the hardware tessellator. Each draw may reuse
// the same private buffer after the previous render encoder ends; Metal orders tracked resources on g_q.
static id<MTLBuffer> g_tess_scratch;
static NSUInteger tess_align(NSUInteger bytes) { return (bytes + 255) & ~(NSUInteger)255; }
static int capture_vertex_dispatch(rs_t *s, VkPipeline p, uint32_t count, uint32_t instances, uint32_t first, int32_t base, uint32_t first_instance, int indexed) {
    /* r59: baseVertex negativo es válido en VK, pero setStageInRegion toma
     * un origen sin signo: (NSUInteger)-1 era una región imposible. Sin
     * captura posible se salta el draw, como el stride de r58. */
    if (indexed && base < 0) { RED1("vertex capture with negative baseVertex %d not implemented", base); return 0; }
    for (uint32_t i = 0; i < 14; i++) if ((p->vb_mask >> i & 1) && !vb_off_ok(s, i)) {
        RED1("vertex capture buffer %u not bound or offset outside it", i); return 0;
    }
    if (s->re) { end_rp(s, 0); s->cut = 1; }
    end_blit(s); end_comp(s);
    s->ce = [s->cb computeCommandEncoder]; s->enc_id = ++g_enc_id;
    if (!s->ce) { RED1("cannot create vertex capture compute encoder"); return 0; }
    id<MTLComputePipelineState> vp = p->tess_vertex[indexed ? s->isz / 2 : 0];
    [s->ce setComputePipelineState:vp];
    bind_res(s, p, p->vs, ST_TESS_VERT); bind_push(s, p, p->vs, ST_TESS_VERT);
    if (!bind_args(s, p, p->vs, ST_TESS_VERT)) { end_comp(s); return 0; }
    [s->ce setBuffer:g_tess_scratch offset:0 atIndex:28];
    uint32_t vb_mask = p->vb_mask;   /* r175 (02-5): p->vb_mask/p->eds y b->off+s->vbo[i]/p->vb_slot[i] rehechos en las dos ramas por buffer y draw de captura */
    for (uint32_t i = 0; i < 14; i++) if (vb_mask >> i & 1) {
        VkBuffer b = s->vb[i];
        id<MTLBuffer> vbuf = mem_buf(b->mem);   /* r157 (02-3): idem en la captura */
        if (!vbuf) { RED1("vertex capture buffer %u has no Metal buffer", i); end_comp(s); return 0; }
        NSUInteger voff = (NSUInteger)(b->off + s->vbo[i]); int vslot = p->vb_slot[i];   /* r175 (02-5) */
        if (p->eds & EDS_STRIDE) {
            NSUInteger stride = s->vb_smask >> i & 1 ? s->vbs[i] : p->vb_stride[i];
            if (stride > 2048) { RED1("dynamic vertex stride %lu over the advertised 2048", (unsigned long)stride); end_comp(s); return 0; }   /* r58; r59: sin cerrar, el resume creaba un render encoder con el compute abierto */
            [s->ce setBuffer:vbuf offset:voff attributeStride:stride atIndex:vslot];
        } else [s->ce setBuffer:vbuf offset:voff atIndex:vslot];
    }
    if (indexed) {
        id<MTLBuffer> ibuf = mem_buf(s->ib->mem);   /* r157 (02-3) */
        if (!ibuf) { RED1("vertex capture index buffer has no Metal buffer"); end_comp(s); return 0; }
        [s->ce setBuffer:ibuf offset:s->ib->off + s->ibo + (VkDeviceSize)first * s->isz atIndex:30];
    }
    [s->ce setStageInRegion:MTLRegionMake2D(indexed ? (NSUInteger)base : first, first_instance, count, instances)];
    [s->ce dispatchThreads:MTLSizeMake(count, instances, 1) threadsPerThreadgroup:MTLSizeMake(vp.threadExecutionWidth, 1, 1)];
    return 1;
}
static void tess_draw(rs_t *s, uint32_t count, uint32_t instances, uint32_t first, int32_t base, uint32_t first_instance, int indexed) {
    VkPipeline p = s->pipe;
    if (!count || !instances || !p->pso) return;
    if (!s->rpd || (indexed && (!s->ib || !s->ib->mem || (s->isz != 2 && s->isz != 4)))) {
        RED1("tessellation draw has no render pass or supported index buffer"); return;
    }
    __auto_type input_points = p->input_points;   /* r175 (02-7): p->input_points/p->tc releidos en cada cota y dispatch, por draw de teselacion */
    uint32_t per_instance = count / input_points;
    if (!per_instance) return;
    count = per_instance * input_points;
    uint64_t patches = (uint64_t)per_instance * instances;
    if (patches > UINT32_MAX / 32) { RED1("tessellation patch count exceeds supported draw size"); return; }
    /* r156 (02-8): strides de la tabla sin cota (sh_tess_layout
     * solo exige numero) y patches hasta UINT32_MAX/32: los
     * productos y la suma envolvian uint64 a un total pequeno
     * (patches=134128242, stride=2115856127 -> total 17966) y el
     * scratch quedaba minusculo para la escritura GPU. */
    uint64_t capture64, varyings64, per_patch64, factors64, total64;
    __auto_type tc = p->tc;   /* r175 (02-7) */
    if (__builtin_mul_overflow(patches * (uint64_t)input_points, (uint64_t)p->vs->tess_input.stride, &capture64) ||
        __builtin_mul_overflow(patches * (uint64_t)tc->tess_points, (uint64_t)tc->tess_control.stride, &varyings64) ||
        __builtin_mul_overflow(patches, (uint64_t)tc->tess_patch.stride, &per_patch64) ||
        __builtin_mul_overflow(patches, (uint64_t)(tc->tess_domain == 3 ? sizeof(MTLTriangleTessellationFactorsHalf) : sizeof(MTLQuadTessellationFactorsHalf)), &factors64) ||
        __builtin_add_overflow(capture64, varyings64, &total64) ||
        __builtin_add_overflow(total64, per_patch64, &total64) ||
        __builtin_add_overflow(total64, factors64, &total64) ||
        total64 > g_dev.maxBufferLength) { RED1("tessellation scratch exceeds Metal buffer limits"); return; }
    NSUInteger capture = tess_align((NSUInteger)capture64);
    NSUInteger varyings = tess_align((NSUInteger)varyings64);
    NSUInteger per_patch = tess_align((NSUInteger)per_patch64);
    NSUInteger factors = tess_align((NSUInteger)factors64);
    NSUInteger total = capture + varyings + per_patch + factors;
    if (total > g_dev.maxBufferLength) { RED1("tessellation scratch exceeds Metal buffer limits"); return; }
    if (g_tess_scratch.length < total) g_tess_scratch = [g_dev newBufferWithLength:total options:MTLResourceStorageModePrivate];
    if (!g_tess_scratch) { RED1("cannot allocate tessellation scratch"); return; }
    if (!capture_vertex_dispatch(s, p, count, instances, first, base, first_instance, indexed)) return;
    [s->ce memoryBarrierWithScope:MTLBarrierScopeBuffers];
    [s->ce setComputePipelineState:p->tess_control];
    bind_res(s, p, p->tc, ST_TESS_CTRL); bind_push(s, p, p->tc, ST_TESS_CTRL);
    if (!bind_args(s, p, p->tc, ST_TESS_CTRL)) { end_comp(s); return; }
    uint32_t params[] = {(uint32_t)input_points, (uint32_t)patches};   /* r175 (02-7) */
    [s->ce setBytes:params length:sizeof params atIndex:29];
    [s->ce setBuffer:g_tess_scratch offset:0 atIndex:22];
    [s->ce setBuffer:g_tess_scratch offset:capture atIndex:28];
    [s->ce setBuffer:g_tess_scratch offset:capture + varyings atIndex:27];
    [s->ce setBuffer:g_tess_scratch offset:capture + varyings + per_patch atIndex:26];
    [s->ce dispatchThreadgroups:MTLSizeMake(patches, 1, 1) threadsPerThreadgroup:MTLSizeMake(tc->tess_points, 1, 1)];   /* r175 (02-7) */
    end_comp(s);
    if (!pre_draw(s)) return;
    [s->re setVertexBuffer:g_tess_scratch offset:capture atIndex:22];
    [s->re setVertexBuffer:g_tess_scratch offset:capture + varyings atIndex:20];
    [s->re setVertexBuffer:g_tess_scratch offset:capture + varyings + per_patch atIndex:26];
    [s->re setTessellationFactorBuffer:g_tess_scratch offset:capture + varyings + per_patch instanceStride:0];
    [s->re drawPatches:tc->tess_points patchStart:0 patchCount:patches patchIndexBuffer:nil patchIndexBufferOffset:0 instanceCount:1 baseInstance:0];   /* r175 (02-7) */
    g_n_draw++;
}
typedef struct {
    uint32_t prim_count, verts_per_inst, prims_per_inst, topology, vtx_stride, pos_desc;
    uint32_t loc_desc[32];
} geom_params_t;
static void geom_draw(rs_t *s, uint32_t count, uint32_t instances, uint32_t first, int32_t base, uint32_t first_instance, int indexed) {
    VkPipeline p = s->pipe;
    if (!count || !instances) return;
    if (!p->pso) { (void)pre_draw(s); return; }
    if (!s->rpd || (indexed && (!s->ib || !s->ib->mem || (s->isz != 2 && s->isz != 4)))) {
        RED1("geometry draw has no render pass or supported index buffer"); return;
    }
    int fan = 0; MTLPrimitiveType prim = draw_prim(s, &fan);
    uint32_t topo = 0, prims_per_inst = 0;
    if (fan) { RED1("geometry shader with triangle fan topology not implemented"); return; }
    __auto_type geom_in = p->gs->geom_in;   /* r175 (02-6): p->gs->geom_in releido en cada rama y en el RED, por draw de geometria VK */
    if (geom_in == 1 && prim == MTLPrimitiveTypePoint) { topo = 0; prims_per_inst = count; }
    else if (geom_in == 2 && prim == MTLPrimitiveTypeLine) { topo = 1; prims_per_inst = count / 2; }
    else if (geom_in == 2 && prim == MTLPrimitiveTypeLineStrip) { topo = 2; prims_per_inst = count >= 2 ? count - 1 : 0; }
    else if (geom_in == 3 && prim == MTLPrimitiveTypeTriangle) { topo = 3; prims_per_inst = count / 3; }
    else if (geom_in == 3 && prim == MTLPrimitiveTypeTriangleStrip) { topo = 4; prims_per_inst = count >= 3 ? count - 2 : 0; }
    else { RED1("geometry shader input primitive %u mismatches topology %lu", geom_in, (unsigned long)prim); return; }
    if (!prims_per_inst) return;
    uint64_t total_verts = (uint64_t)count * instances;
    uint64_t total_prims = (uint64_t)prims_per_inst * instances;
    uint64_t total_groups = total_prims * p->gs->geom_inv;
    if (total_prims > UINT32_MAX || total_groups > UINT32_MAX) { RED1("geometry draw primitive count exceeds supported size"); return; }
    /* r156 (02-8): idem, stride sin cota en sh_geom_vtx
     * (count=2176928491, inst=2, stride=4236874144 envolvia need
     * a 121792). */
    uint64_t need; __auto_type geom_stride = p->vs->geom_vtx.stride;   /* r175 (02-6): stride releido en la cota y en los parametros, por draw */
    if (__builtin_mul_overflow(total_verts, (uint64_t)geom_stride, &need) ||
        need > g_dev.maxBufferLength) { RED1("geometry capture scratch exceeds Metal buffer limits"); return; }
    NSUInteger total = tess_align((NSUInteger)need);
    if (g_tess_scratch.length < total) g_tess_scratch = [g_dev newBufferWithLength:total options:MTLResourceStorageModePrivate];
    if (!g_tess_scratch) { RED1("cannot allocate geometry capture scratch"); return; }
    if (!capture_vertex_dispatch(s, p, count, instances, first, base, first_instance, indexed)) return;
    end_comp(s);
    if (!pre_draw(s)) return;
    geom_params_t gp = {
        (uint32_t)total_prims, count, prims_per_inst, topo, geom_stride / 4, p->vs->geom_vtx.pos_desc, {0}   /* r175 (02-6) */
    };
    memcpy(gp.loc_desc, p->vs->geom_vtx.loc_desc, sizeof gp.loc_desc);
    [s->re setMeshBuffer:g_tess_scratch offset:0 atIndex:28];
    [s->re setMeshBytes:&gp length:sizeof gp atIndex:29];
    [s->re drawMeshThreadgroups:MTLSizeMake((NSUInteger)total_groups, 1, 1)
        threadsPerObjectThreadgroup:MTLSizeMake(1, 1, 1)
        threadsPerMeshThreadgroup:MTLSizeMake(1, 1, 1)];
    g_n_draw++;
}
// ---------- Triangle fans ----------
// Metal has no fan topology: a fan draws as a triangle list whose triangle i is (i+1, i+2, 0), Vulkan's order, so the first (provoking) vertex is the rim's; putting the anchor
// first changes flat-shaded attributes. A draw without indices indexes one shared list, its first vertex the base vertex, which keeps VertexIndex and BaseVertex.
// Indexed fans are converted on the GPU (dm/gfx/msl/vk_fan.metal), since copies earlier in the submission may write their indices. All of them up to the next command that may
// split the render encoder are converted in one compute pass before the encoder starts (fan_prepare): Vulkan copies nothing inside a render pass, and the copies this layer
// runs there anyway split the pass (blit), so the indices a stretch of the pass reads are final when it begins. Converting at each draw would split the encoder there, storing
// and loading every attachment once per draw. A restart index ends a fan (compared before vertexOffset is added); the conversion then compacts the runs into one list and
// writes its length into the draw's indirect arguments. docs/reference/rendering.md, "Vulkan triangle fans"; t_vk_fan
static id<MTLBuffer> g_fan_ib; static uint64_t g_fan_tris;   // the shared list (replay holds g_qmu); one it replaced stays alive in the command buffers that use it
static id<MTLBuffer> fan_shared(uint32_t tris) {
    if (tris > g_fan_tris) {
        /* r156 (02-7): se rellenaba hasta la capacidad duplicada
         * (casi 2x tris) aunque solo se pidieran tris, y cada
         * crecimiento rellenaba desde cero. Capacidad = longitud
         * del buffer; se rellena solo el tramo nuevo. */
        uint64_t cap = g_fan_ib ? g_fan_ib.length / 12 : 0;
        if (cap < tris) {
            uint64_t n = cap ? cap : 4096; while (n < tris) n *= 2;
            if (n * 12 > g_dev.maxBufferLength) n = tris;
            id<MTLBuffer> b = n * 12 <= g_dev.maxBufferLength ? [g_dev newBufferWithLength:n * 12 options:MTLResourceStorageModeShared] : nil;
            if (!b) { RED1("cannot allocate triangle fan indices (%u triangles)", tris); return nil; }
            g_fan_ib = b; g_fan_tris = 0; cap = n;
        }
        uint32_t *ix = g_fan_ib.contents;
        for (uint64_t i = g_fan_tris; i < tris; i++) { ix[3 * i] = (uint32_t)i + 1; ix[3 * i + 1] = (uint32_t)i + 2; ix[3 * i + 2] = 0; }
        g_fan_tris = tris;
    }
    return g_fan_ib;
}
static void fan_arrays(rs_t *s, const c_draw *x) {
    if (x->count < 3) return;
    id<MTLBuffer> b = fan_shared(x->count - 2); if (!b) return;
    [s->re drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:(NSUInteger)(x->count - 2) * 3 indexType:MTLIndexTypeUInt32 indexBuffer:b
              indexBufferOffset:0 instanceCount:x->inst baseVertex:x->first baseInstance:x->first_inst];
}
static int fan_scan_passes(uint32_t op) {   // commands that never end a render encoder; any other ends the scan
    switch (op) {
        case C_PIPE: case C_SETS: case C_VB: case C_IB: case C_VP: case C_SC: case C_VPC: case C_SCC: case C_DRAWI: case C_DRAW: case C_PUSH:
        case C_QRESET: case C_QBEGIN: case C_QEND: case C_STENCIL: case C_DYN: case C_EDS: return 1;
    }
    return 0;
}
static id<MTLBuffer> fan_convert(id<MTLCommandBuffer> cb, const fan_job *jobs, uint32_t n, uint64_t size) {
    if (!n) return nil;
    static id<MTLComputePipelineState> ps; static int failed;
    if (!ps && !failed) {
        NSError *e = nil; id<MTLLibrary> lib = host_msl_lib(g_dev, nil, "vk_fan", &e);
        /* r228 (02-3): sin libreria no es permanente (negativa de
         * host_msl caduca al minuto); reintentar, log una vez. Con
         * libreria y sin funcion/PSO si, como antes. */
        if (!lib) { static int said; if (!said) { said = 1; LOG("[vk] [RED] cannot build the triangle fan conversion yet (indexed fans are not drawn): %s", e.localizedDescription.UTF8String ?: "no error given"); } return nil; }
        id<MTLFunction> fn = [lib newFunctionWithName:@"vk_fan"];
        ps = fn ? [g_dev newComputePipelineStateWithFunction:fn error:&e] : nil;
        if (!ps) { failed = 1; LOG("[vk] [RED] cannot build the triangle fan conversion (indexed fans are not drawn): %s", e.localizedDescription.UTF8String ?: "no error given");   /* r201 (03-3) */ }
    }
    if (!ps) return nil;
    id<MTLBuffer> out = size <= g_dev.maxBufferLength ? [g_dev newBufferWithLength:size options:MTLResourceStorageModeShared] : nil;
    if (!out) { RED1("cannot allocate triangle fan indices (%llu bytes)", (unsigned long long)size); return nil; }
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:ps];
    for (uint32_t i = 0; i < n; i++) {
        const fan_job *j = &jobs[i];
        id<MTLBuffer> ibuf = mem_buf(j->ib->mem);   /* r157 (02-3): idem en el kernel de fans */
        if (!ibuf) { RED1("triangle fan index buffer has no Metal buffer"); [ce endEncoding]; return nil; }
        [ce setBuffer:ibuf offset:0 atIndex:0]; [ce setBuffer:out offset:j->at + 32 atIndex:1]; [ce setBuffer:out offset:j->at atIndex:2];
        [ce setBytes:&j->p length:sizeof j->p atIndex:3];
        NSUInteger threads = j->p.restart ? 1 : j->p.count - 2;   // restart compacts the runs without crossing a marker
        [ce dispatchThreads:MTLSizeMake(threads, 1, 1) threadsPerThreadgroup:MTLSizeMake(MIN(threads, ps.threadExecutionWidth), 1, 1)];
    }
    [ce endEncoding];
    return out;
}
static void fan_draw_converted(rs_t *s, id<MTLBuffer> out, uint64_t at) {
    [s->re drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexType:MTLIndexTypeUInt32 indexBuffer:out indexBufferOffset:at + 32
                  indirectBuffer:out indirectBufferOffset:at];
}
// Converts the indexed fans from command h up to the end of the stretch of the pass the encoder about to start covers, into one buffer, in one compute pass
static void fan_prepare(rs_t *s, const chdr *h) {
    s->nfj = s->fji = 0; s->fan_out = nil; s->fan_from = s->fan_to = h;
    if (!g_fan_pipes) return;
    VkPipeline pipe = s->pipe; VkBuffer ib = s->ib; VkDeviceSize ibo = s->ibo; uint32_t isz = s->isz; uint64_t size = 0;
    int have_prim = s->have_prim, dyn_fan = s->dyn_fan, have_restart = s->have_restart, restart = s->restart;   /* r64 */
    for (; (const uint8_t *)h < s->cmd_end && fan_scan_passes(h->op); h = (const chdr *)((const uint8_t *)h + h->size)) {
        const void *c = h + 1;
        if (h->op == C_PIPE && !((const c_pipe *)c)->compute) { VkPipeline fp = ((const c_pipe *)c)->p; pipe = handle_kind_is(fp, HK_PIPELINE) ? fp : NULL; }   /* r222 (02-2): el barrido leia pipe->eds/fan del destruido */
        else if (h->op == C_EDS && ((const c_eds *)c)->what == EDS_PRIM) { have_prim = 1; dyn_fan = ((const c_eds *)c)->a == VK_PRIMITIVE_TOPOLOGY_TRIANGLE_FAN; }
        else if (h->op == C_EDS && ((const c_eds *)c)->what == EDS_RESTART) { have_restart = 1; restart = ((const c_eds *)c)->a != 0; }
        else if (h->op == C_IB) { const c_ib *x = c; ib = handle_kind_is(x->b, HK_BUFFER) ? x->b : NULL; ibo = x->o; isz = x->t == VK_INDEX_TYPE_UINT32 ? 4 : 2; }   /* r222 (02-2) */
        else if (h->op == C_DRAWI) {
            const c_drawi *x = c; uint32_t xcount = x->count;   /* r176 (02-6): x->count releido en la guarda, en el rango, en el job y en el tamano, por draw indexado del barrido fan */
            int is_fan = pipe && ((pipe->eds & EDS_PRIM) && have_prim ? dyn_fan : pipe->fan);
            if (!is_fan || xcount < 3 || !x->inst || !buf_range_ok(ib, ibo + (uint64_t)x->first * isz, (uint64_t)xcount * isz)) continue;   /* r46: el kernel lee los índices en CPU/GPU desde ese offset */
            /* r157 (02-7): die() por OOM al anotar jobs de fan; sin
             * sitio se para el escaneo y se convierten los ya
             * anotados, el resto no se dibuja (fan_indexed). */
            if (s->nfj == s->fjcap) { if (s->fjcap > UINT32_MAX / 2) { RED1("out of memory for triangle fan jobs"); break; } uint32_t nc = s->fjcap ? 2 * s->fjcap : 16; fan_job *q = realloc(s->fj, nc * sizeof *s->fj); if (!q) { RED1("out of memory for triangle fan jobs"); break; } s->fj = q; s->fjcap = nc; }   /* r158 (02-8) */
            s->fj[s->nfj++] = (fan_job){c, size, ib, {ib->off + ibo + (VkDeviceSize)x->first * isz, xcount, isz, (uint32_t)((pipe->eds & EDS_RESTART) && have_restart ? restart : pipe->restart), x->inst, x->voff, x->first_inst}};   /* r176 (02-6) */
            size += (32 + (uint64_t)(xcount - 2) * 12 + 31) & ~31ull;   // arguments, then indices
        }
    }
    s->fan_to = h;
    s->fan_out = fan_convert(s->cb, s->fj, s->nfj, size);
    if (!s->fan_out) s->nfj = 0;
}
static const fan_job *fan_job_of(rs_t *s, const void *cmd) {   // draws replay in the order they were scanned
    while (s->fji < s->nfj && (const uint8_t *)s->fj[s->fji].cmd < (const uint8_t *)cmd) s->fji++;
    return s->fji < s->nfj && s->fj[s->fji].cmd == cmd ? &s->fj[s->fji] : NULL;
}
static void fan_indexed(rs_t *s, const c_drawi *x) {
    if (x->count < 3) return;
    const fan_job *j = fan_job_of(s, x);
    if (!j && ((const uint8_t *)x < (const uint8_t *)s->fan_from || (const uint8_t *)x >= (const uint8_t *)s->fan_to)) {
        // Past the scan, which a command stopped that did not end the encoder after all: split it here, converting from this draw on
        end_rp(s, 0); s->cut = 1;
        if (!pre_draw(s)) return;
        j = fan_job_of(s, x);
    }
    if (!j) return;   // not converted: reported by fan_prepare
    fan_draw_converted(s, s->fan_out, j->at);
}

static int restart_on(rs_t *s, VkPipeline pipe);
static void fan_indirect(rs_t *s, const c_drawind *x) {
    /* r155 (02-6): count solo estaba acotado por el tamano de la
     * memoria enlazada (hasta el heap de 3 GiB): jobs era una
     * asignacion proporcional a count y zalloc moria con OOM
     * ante un indirecto artesanal enorme. En trozos de 65536,
     * mismos dibujos en el mismo orden. */
    if (x->indexed && x->count > 65536) {
        for (uint32_t i = 0; i < x->count; i += 65536) {
            c_drawind sub = *x; sub.o += (VkDeviceSize)i * x->stride; sub.count = umin(65536, x->count - i);
            fan_indirect(s, &sub);
        }
        return;
    }
    // The argument buffer may have been written by the GPU. Finish that work before
    // sizing the generated indices, then use the direct fan draw and conversion paths.
    split_submit(s);
    /* r156 (02-3): mem_buf puede dar nil (asignacion aceptada
     * hasta el heap de 3 GiB pero mayor que maxBufferLength, u
     * OOM) y .contents era NULL: memcpy desde NULL+off. Otros
     * caminos ya lo guardan (vkMapMemory, conv_sync). */
    id<MTLBuffer> abuf = mem_buf(x->b->mem);
    if (!abuf) { RED1("indirect fan draw: argument buffer has no Metal buffer"); return; }
    const uint8_t *args = (const uint8_t *)abuf.contents + x->b->off + x->o;
    if (!x->indexed) {
        if (!pre_draw(s)) return;
        for (uint32_t i = 0; i < x->count; i++) {
            VkDrawIndirectCommand v;
            memcpy(&v, args + (size_t)i * x->stride, sizeof v);
            if (v.vertexCount < 3 || !v.instanceCount) continue;
            c_draw draw = {v.vertexCount, v.instanceCount, v.firstVertex, v.firstInstance};
            fan_arrays(s, &draw); g_n_draw++;
        }
        return;
    }
    fan_job *jobs = zalloc((size_t)x->count * sizeof *jobs);
    uint64_t size = 0; uint32_t n = 0;
    for (uint32_t i = 0; i < x->count; i++) {
        VkDrawIndexedIndirectCommand v;
        memcpy(&v, args + (size_t)i * x->stride, sizeof v);
        if (v.indexCount < 3 || !v.instanceCount) continue;
        if (!buf_range_ok(s->ib, s->ibo + (uint64_t)v.firstIndex * s->isz, (uint64_t)v.indexCount * s->isz)) continue;   /* r46: argumentos GPU sin revalidar */
        VkDeviceSize offset = s->ib->off + s->ibo + (VkDeviceSize)v.firstIndex * s->isz;
        fan_p p = {offset, v.indexCount, s->isz, (uint32_t)restart_on(s, s->pipe), v.instanceCount, v.vertexOffset, v.firstInstance};
        jobs[n++] = (fan_job){NULL, size, s->ib, p};
        size += (32 + (uint64_t)(v.indexCount - 2) * 12 + 31) & ~31ull;
    }
    id<MTLBuffer> out = fan_convert(s->cb, jobs, n, size);
    if (out && pre_draw(s)) {
        for (uint32_t i = 0; i < n; i++) fan_draw_converted(s, out, jobs[i].at);
        g_n_draw += n;
    }
    free(jobs);
}
/* r62: primitiveRestartEnable solo lo servía la conversión de fan; en listas (puntos/líneas/triángulos) el marcador
 * todo-unos se leía como vértice y desplazaba el agrupado — Metal solo reinicia strips, donde el marcador VK coincide
 * con el fijo de Metal. Gemelos: GL trocea por tramos y NVN tiene su maquinaria de listas. Aquí se trocea en CPU tras
 * split_submit (los índices pueden venir escritos por GPU en el mismo submit, como en fan_indirect) y se reanuda el pass. */
static int restart_on(rs_t *s, VkPipeline pipe) { return pipe && ((pipe->eds & EDS_RESTART) && s->have_restart ? s->restart : pipe->restart); }   /* r64 */
static int restart_list(rs_t *s, MTLPrimitiveType prim, int fan) {
    return !fan && restart_on(s, s->pipe) &&
           (prim == MTLPrimitiveTypePoint || prim == MTLPrimitiveTypeLine || prim == MTLPrimitiveTypeTriangle);
}
static void restart_spans(rs_t *s, MTLPrimitiveType prim, uint32_t count, uint32_t first, int32_t voff, uint32_t inst, uint32_t first_inst) {
    id<MTLBuffer> ibuf = mem_buf(s->ib->mem);   /* r156 (02-3): nil.contents leido en CPU */
    if (!ibuf) { RED1("restart spans: index buffer has no Metal buffer"); return; }
    const uint8_t *src = (const uint8_t *)ibuf.contents + s->ib->off + s->ibo + (uint64_t)first * s->isz;
    uint32_t mark = s->isz == 4 ? 0xffffffffu : 0xffffu, at = 0;
    for (uint32_t i = 0; i <= count; i++) {
        if (i < count && (s->isz == 4 ? ((const uint32_t *)src)[i] : ((const uint16_t *)src)[i]) != mark) continue;
        if (i > at) [s->re drawIndexedPrimitives:prim indexCount:i - at indexType:s->it indexBuffer:ibuf
                               indexBufferOffset:s->ib->off + s->ibo + (VkDeviceSize)(first + at) * s->isz
                               instanceCount:inst baseVertex:voff baseInstance:first_inst];
        at = i + 1;
    }
}
static void write_query_result(uint8_t *out, uint64_t value, int available, VkQueryResultFlags flags) {
    size_t word = flags & VK_QUERY_RESULT_64_BIT ? 8 : 4;
    if (available || (flags & VK_QUERY_RESULT_PARTIAL_BIT)) memcpy(out, &value, word);
    if (flags & VK_QUERY_RESULT_WITH_AVAILABILITY_BIT) {
        uint64_t status = available;
        memcpy(out + word, &status, word);
    }
}

static void copy_queries(rs_t *s, const c_qcopy *x) {
    if (!handle_kind_is(x->q, HK_QUERY) || !handle_kind_is(x->dst, HK_BUFFER) || !handle_kind_is(x->dst->mem, HK_MEMORY)) { RED1("query results copied with no live pool or buffer memory"); return; }   /* r222 (02-5) */
    if (x->first >= x->q->n) return;
    uint32_t n = umin(x->n, x->q->n - x->first);
    if (!n) return;
    {   /* r46: validado al grabar contra el buffer, no contra la memoria actual */
        uint64_t elem = (x->fl & VK_QUERY_RESULT_64_BIT ? 8 : 4) * (x->fl & VK_QUERY_RESULT_WITH_AVAILABILITY_BIT ? 2 : 1);
        uint64_t need = 0;
        if (__builtin_mul_overflow((uint64_t)(n - 1), x->stride, &need) || __builtin_add_overflow(need, elem, &need) ||
            !buf_range_ok(x->dst, x->off, need)) { RED1("query copy outside its buffer memory"); return; }
    }
    uint64_t pending = 0;
    for (uint32_t i = 0; i < n; i++) {
        uint64_t t = x->q->ticket[x->first + i];
        if (t != FENCE_NONE && t > pending) pending = t;
    }
    // The host's query values are collected on Metal completion. Resolve the prefix when
    // needed, then encode a transfer so later GPU work observes the writes in order.
    if (pending == s->sq->v) split_submit(s);
    else if (pending && (x->fl & VK_QUERY_RESULT_WAIT_BIT)) wait_done(pending);
    uint64_t done = atomic_load(&g_done);
    size_t word = x->fl & VK_QUERY_RESULT_64_BIT ? 8 : 4;
    size_t elem = word * (x->fl & VK_QUERY_RESULT_WITH_AVAILABILITY_BIT ? 2 : 1);
    id<MTLBuffer> stage = [g_dev newBufferWithLength:n * elem options:MTLResourceStorageModeShared];
    if (!stage) { RED1("cannot allocate staging for query copies"); return; }
    uint8_t *dst = stage.contents;
    id<MTLBuffer> buffer = mem_buf(x->dst->mem);
    /* r156 (02-4): destino sin MTLBuffer (r156 (02-3)) pasado a
     * copyFromBuffer:toBuffer:nil, excepcion Metal. */
    if (!buffer) { RED1("query copy destination has no Metal buffer"); return; }
    for (uint32_t i = 0; i < n; i++) {
        uint32_t k = x->first + i;
        int available = x->q->ticket[k] <= done;
        size_t start = available || (x->fl & VK_QUERY_RESULT_PARTIAL_BIT) ? 0 : word;
        if (start == elem) continue;
        write_query_result(dst + i * elem, available ? x->q->val[k] : 0, available, x->fl);
        id<MTLBlitCommandEncoder> be = blit(s, C_QCOPY);
        [be copyFromBuffer:stage sourceOffset:i * elem + start toBuffer:buffer
          destinationOffset:x->dst->off + x->off + i * x->stride + start size:elem - start];
    }
}

static uint32_t mip_dim(uint32_t size, uint32_t level) { return level < 32 ? umax(1, size >> level) : 1; }
static int transfer_layers(VkImage im, VkImageSubresourceLayers layers) {
    return im->tex && layers.mipLevel < im->mips &&
        layers.layerCount && layers.baseArrayLayer < im->layers && layers.layerCount <= im->layers - layers.baseArrayLayer;
}
static int offset_in_2d(VkOffset3D p, uint32_t w, uint32_t h) { return p.x >= 0 && p.y >= 0 && (uint32_t)p.x <= w && (uint32_t)p.y <= h; }
static int blit_offset(VkImage im, uint32_t mip, VkOffset3D p) {
    return offset_in_2d(p, mip_dim(im->w, mip), mip_dim(im->h, mip)) && p.z >= 0 && (uint32_t)p.z <= mip_dim(im->d, mip);
}
static void split_for_transfer(rs_t *s) {
    if (s->re) { end_rp(s, 0); s->cut = 1; }
    end_blit(s); end_comp(s);
}

static const char transfer_msl[] =
    "#include <metal_stdlib>\nusing namespace metal;\n"
    "struct V { float4 pos [[position]]; float2 uv; };\n"
    "vertex V blit_vs(uint i [[vertex_id]], constant float4 &uv [[buffer(0)]]) {"
    " float2 t=float2(i&1,i>>1); return {float4(t*float2(2,-2)+float2(-1,1),0,1), mix(uv.xy,uv.zw,t)}; }\n"
    "fragment float4 blit_float(V v [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) { return t.sample(s,v.uv); }\n"
    "uint2 pixel_coord(float2 uv, uint2 size) { return min(uint2(max(uv,0.0)*float2(size)),size-1); }\n"
    "fragment uint4 blit_uint(V v [[stage_in]], texture2d<uint> t [[texture(0)]]) { return t.read(pixel_coord(v.uv,uint2(t.get_width(),t.get_height()))); }\n"
    "fragment int4 blit_int(V v [[stage_in]], texture2d<int> t [[texture(0)]]) { return t.read(pixel_coord(v.uv,uint2(t.get_width(),t.get_height()))); }\n"
    "struct D { float z [[depth(any)]]; };\n"
    "fragment D blit_depth(V v [[stage_in]], depth2d<float> t [[texture(0)]]) { return {t.read(pixel_coord(v.uv,uint2(t.get_width(),t.get_height())))}; }\n"
    "fragment uint4 resolve_uint(V v [[stage_in]], texture2d_ms<uint> t [[texture(0)]]) { return t.read(pixel_coord(v.uv,uint2(t.get_width(),t.get_height())),0u); }\n"
    "fragment int4 resolve_int(V v [[stage_in]], texture2d_ms<int> t [[texture(0)]]) { return t.read(pixel_coord(v.uv,uint2(t.get_width(),t.get_height())),0u); }\n";
enum { BLIT_FLOAT, BLIT_UINT, BLIT_INT, RESOLVE_UINT, RESOLVE_INT, BLIT_DEPTH };
/* r266 (03-1): las caches de PSO de transferencia y de clear y sus
 * negativas no tenian cuota agregada y retenian cada clave vista
 * para todo el proceso, incluidas negativas ya caducadas. Cuota
 * por cache con salida de una clave vieja y poda de caducadas. */
static void vk_pso_cache_put(NSMutableDictionary *cache, id key, id pso, NSUInteger cap) {
    if (!cache[key]) while (cache.count >= cap) [cache removeObjectForKey:cache.allKeys.firstObject];
    cache[key] = pso;
}
static void vk_failed_cache_put(NSMutableDictionary *failed, id key) {
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (!failed[key] && failed.count >= 256) {
        NSMutableArray *fuera = nil;
        for (id k in failed) if (now >= [failed[k] unsignedLongLongValue]) { if (!fuera) fuera = [NSMutableArray array]; [fuera addObject:k]; }
        if (fuera) [failed removeObjectsForKeys:fuera];
        while (failed.count >= 256) {
            id vieja = nil; uint64_t hasta = UINT64_MAX;
            for (id k in failed) { uint64_t v = [failed[k] unsignedLongLongValue]; if (v < hasta) { hasta = v; vieja = k; } }
            if (!vieja) break;
            [failed removeObjectForKey:vieja];
        }
    }
    failed[key] = @(now + 60000000000ull);
}
static id<MTLRenderPipelineState> transfer_pso(MTLPixelFormat format, int variant) {
    static id<MTLLibrary> lib;
    static NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *psos;
    static NSString *const fn[] = {@"blit_float", @"blit_uint", @"blit_int", @"resolve_uint", @"resolve_int", @"blit_depth"};
    /* r153 (02-4): la clave NSNumber se creaba y se buscaba en el
     * diccionario en cada blit/transferencia; ultimo acierto
     * escalar primero (replay serial bajo g_qmu, como la cache). */
    static NSUInteger last_key; static id<MTLRenderPipelineState> last_pso;
    NSUInteger keyv = (NSUInteger)format * 8 + variant;
    if (last_pso && last_key == keyv) return last_pso;
    NSNumber *key = @(keyv);
    id<MTLRenderPipelineState> p = psos[key];   // replay is serial under g_qmu
    if (p) { last_key = keyv; last_pso = p; return p; }
    /* r151 (02-2): sin marca de fallo: una libreria o un PSO que
     * no compila se reintentaba y se logueaba en cada blit. Una
     * vez por clave (y la libreria una vez), como conv_copy_pso.
     * Parcial: un fallo transitorio deja ese blit sin dibujar
     * hasta reiniciar. */
    static NSMutableDictionary<NSNumber *, NSNumber *> *failed_keys; static uint64_t lib_failed_until;
    /* r242 (03-4): lib_failed era permanente y ademas la clave
     * entraba en failed_keys: un fallo transitorio al compilar
     * la libreria de transferencia apagaba ese blit (y todos)
     * hasta reiniciar, contra la negativa con caducidad de
     * host_msl (60 s, r228). La libreria se reintenta al
     * minuto; el PSO de una clave con libreria si queda
     * marcado, como antes. */
    /* r248 (03-1): la negativa del PSO seguia permanente: un
     * fallo transitorio (OOM al crear el PSO con libreria ya
     * compilada) apagaba ese formato/variante de blit para
     * todo el proceso. Caduca al minuto, como la libreria. */
    if ((lib_failed_until && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < lib_failed_until) ||
        (failed_keys[key] && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < failed_keys[key].unsignedLongLongValue)) return nil;
    NSError *err = nil;
    if (!lib) {
        /* r241 (03-3): options:nil dejaba el modo matematico al
         * defecto del sistema, el defecto que r240 cerro en
         * host_msl y que conv_copy_pso ya fija en Safe: pixel_coord
         * trunca uv*size y un fast-math que contraiga mix/multiplique
         * distinto mueve el pixel leido en el borde. Safe explicito,
         * como el kernel de conversion. */
        MTLCompileOptions *opts = [MTLCompileOptions new];
        if (@available(macOS 15.0, iOS 18.0, *)) opts.mathMode = MTLMathModeSafe;
        else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            opts.fastMathEnabled = NO;
#pragma clang diagnostic pop
        }
        lib = [g_dev newLibraryWithSource:@(transfer_msl) options:opts error:&err];
        if (!lib) { lib_failed_until = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 60000000000ull; LOG("[vk] [RED] image transfer shaders do not compile yet: %s", (err ? err.localizedDescription.UTF8String : NULL) ?: "no error given"); return nil; }   /* r242 (03-4): sin clave en failed_keys */
    }
    if (lib) {
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [lib newFunctionWithName:@"blit_vs"];
        d.fragmentFunction = [lib newFunctionWithName:fn[variant]];
        if (variant == BLIT_DEPTH) d.depthAttachmentPixelFormat = format;
        else d.colorAttachments[0].pixelFormat = format;
        p = [g_dev newRenderPipelineStateWithDescriptor:d error:&err];
    }
    if (!p) { if (!failed_keys) failed_keys = [NSMutableDictionary dictionary]; vk_failed_cache_put(failed_keys, key); LOG("[vk] [RED] image transfer pipeline for format %lu: %s", (unsigned long)format, (err ? err.localizedDescription.UTF8String : NULL) ?: "no error given"); return nil; }   /* r248 (03-1) */
    if (!psos) psos = [NSMutableDictionary new];
    vk_pso_cache_put(psos, key, p, 256); [failed_keys removeObjectForKey:key]; last_key = keyv; last_pso = p;   /* r248 (03-1): el exito limpia la negativa caducada */
    return p;
}

static id<MTLTexture> transfer_view(id<MTLTexture> tex, NSUInteger level, NSUInteger layer, MTLTextureType type) {
    if (tex.textureType == type && tex.mipmapLevelCount == 1) return tex;
    return [tex newTextureViewWithPixelFormat:tex.pixelFormat textureType:type levels:NSMakeRange(level, 1) slices:NSMakeRange(layer, 1)];
}
static void draw_transfer(rs_t *s, id<MTLTexture> src, id<MTLTexture> dst, uint32_t mip, uint32_t layer,
                          VkOffset3D a, VkOffset3D b, MTLViewport vp, int variant, VkFilter filter) {
    id<MTLRenderPipelineState> pso = transfer_pso(dst.pixelFormat, variant);
    if (!pso) return;
    split_for_transfer(s);
    float uv[4] = {(float)a.x / src.width, (float)a.y / src.height, (float)b.x / src.width, (float)b.y / src.height};
    MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
    MTLRenderPassAttachmentDescriptor *attachment = d.colorAttachments[0];
    if (variant == BLIT_DEPTH) attachment = d.depthAttachment;
    attachment.texture = dst; attachment.level = mip; attachment.slice = layer;
    attachment.loadAction = MTLLoadActionLoad; attachment.storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [s->cb renderCommandEncoderWithDescriptor:d];
    [e setRenderPipelineState:pso]; [e setViewport:vp]; [e setVertexBytes:uv length:sizeof uv atIndex:0]; [e setFragmentTexture:src atIndex:0];
    if (variant == BLIT_DEPTH) {
        static id<MTLDepthStencilState> write_depth;
        if (!write_depth) {
            MTLDepthStencilDescriptor *ds = [MTLDepthStencilDescriptor new];
            ds.depthCompareFunction = MTLCompareFunctionAlways; ds.depthWriteEnabled = YES;
            write_depth = [g_dev newDepthStencilStateWithDescriptor:ds];
        }
        [e setDepthStencilState:write_depth];
    } else if (variant == BLIT_FLOAT) {
        static id<MTLSamplerState> samplers[2];
        int linear = filter == VK_FILTER_LINEAR;
        if (!samplers[linear]) {
            MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
            sd.minFilter = sd.magFilter = linear ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
            samplers[linear] = [g_dev newSamplerStateWithDescriptor:sd];
        }
        [e setFragmentSamplerState:samplers[linear] atIndex:0];
    }
    [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4]; [e endEncoding]; g_n_copy++;
}

/* r252 (03-5): copia dentro de la misma MTLTexture (dos VkImage
 * sobre la misma asignacion, o la misma imagen): el blit directo
 * embarra el solape desplazado. Textura temporal del rectangulo
 * y dos blits en el mismo encoder; profundidad 1 (un volumen 3D
 * entero sigue directo, residual declarado). */
static id<MTLTexture> stage_tex(id<MTLTexture> src, NSUInteger w, NSUInteger h, NSUInteger layers) {   /* r255 (03-1): array si layers > 1, foto de todas las capas antes de escribir ninguna */
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src.pixelFormat width:w height:h mipmapped:NO];
    if (layers > 1) { td.textureType = MTLTextureType2DArray; td.arrayLength = layers; }
    /* r270 (03-2): la foto de una imagen MSAA salia de una muestra y
     * el blit MSAA->foto abortaba en validacion, gemelo de r268. */
    if (src.sampleCount > 1) { td.textureType = layers > 1 ? MTLTextureType2DMultisampleArray : MTLTextureType2DMultisample; td.sampleCount = src.sampleCount; }
    td.storageMode = MTLStorageModePrivate; td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;   /* r260 (03-4): la foto tambien se muestrea en la rama shader del blit */
    return [g_dev newTextureWithDescriptor:td];
}
/* r258 (03-1/03-2): alias lineal entre objetos distintos sobre la
 * misma asignacion. Solo la lineal no convertida vive sobre el
 * MTLBuffer de su memoria (la convertida tiene textura propia y
 * conv_sync ordena su memoria); coff+size ya se valido contra la
 * asignacion en el bind, sin desbordamiento. */
static int lin_img_alias(VkImage a, VkImage b) {
    return a->pitch && b->pitch && !a->f->conv && !b->f->conv && a->cmem && a->cmem == b->cmem &&
           a->coff < b->coff + b->size && b->coff < a->coff + a->size;
}
static int lin_buf_alias(VkBuffer buf, VkDeviceSize boff, VkDeviceSize bsize, VkImage im) {
    return im->pitch && !im->f->conv && im->cmem && buf->mem == im->cmem && bsize &&
           boff < im->coff + im->size && im->coff < boff + bsize;
}
static void blit_image(rs_t *s, const c_blit *x) {
    VkImage a = x->src, b = x->dst;
    if (!handle_is_image(a) || !handle_is_image(b) || !a->tex || !b->tex) { RED1("blit with no live source or destination image"); return; }   /* r222 (02-4): a->f era la primera desreferencia */
    int sk = a->f->kind, dk = b->f->kind, sign = fmt_is_signed_int(a->f);
    int volume = a->type == VK_IMAGE_TYPE_3D || b->type == VK_IMAGE_TYPE_3D;
    for (uint32_t i = 0; i < x->n; i++) {
        const VkImageBlit *r = &x->r[i];
        VkImageSubresourceLayers src = r->srcSubresource, dst = r->dstSubresource;
        VkOffset3D a0 = r->srcOffsets[0], a1 = r->srcOffsets[1], b0 = r->dstOffsets[0], b1 = r->dstOffsets[1];
        VkImageAspectFlags aspect = src.aspectMask;
        if (!transfer_layers(a, src) || !transfer_layers(b, dst) || src.layerCount != dst.layerCount || aspect != dst.aspectMask ||
            !blit_offset(a, src.mipLevel, a0) || !blit_offset(a, src.mipLevel, a1) || !blit_offset(b, dst.mipLevel, b0) || !blit_offset(b, dst.mipLevel, b1)) {
            RED1("invalid or unsupported vkCmdBlitImage region"); continue;
        }
        int dx = b1.x - b0.x, dy = b1.y - b0.y, dz = b1.z - b0.z;
        if (!dx || !dy || !dz || a0.x == a1.x || a0.y == a1.y || a0.z == a1.z) continue;
        int color = aspect == VK_IMAGE_ASPECT_COLOR_BIT;
        int exact_aspect = (color && (sk == K_COLOR || sk == K_INT || sk == K_BLOCK)) ||
                           (sk == K_DEPTH && aspect == VK_IMAGE_ASPECT_DEPTH_BIT) || (sk == K_STENCIL && aspect == VK_IMAGE_ASPECT_STENCIL_BIT) ||
                           (sk == K_DS && aspect == (VK_IMAGE_ASPECT_DEPTH_BIT | VK_IMAGE_ASPECT_STENCIL_BIT));
        int copy = exact_aspect && a->fmt == b->fmt && a->type == b->type && dx > 0 && dy > 0 && dz > 0 &&
                   dx == a1.x - a0.x && dy == a1.y - a0.y && dz == a1.z - a0.z &&
                   (x->filter == VK_FILTER_NEAREST || (sk != K_INT && sk != K_DEPTH && sk != K_STENCIL && sk != K_DS));
        int depth = aspect == VK_IMAGE_ASPECT_DEPTH_BIT && fmt_has_depth(a->f) && a->fmt == b->fmt && x->filter == VK_FILTER_NEAREST;
        int color_transfer = color && (sk == K_COLOR || sk == K_INT || sk == K_BLOCK) && (dk == K_COLOR || dk == K_INT) &&
                             ((sk == K_INT) == (dk == K_INT)) && (sk != K_INT || (sign == fmt_is_signed_int(b->f) && x->filter == VK_FILTER_NEAREST));
        if (!copy && (volume || a0.z || b0.z || a1.z != 1 || b1.z != 1 || (!depth && !color_transfer))) {
            RED1("unsupported vkCmdBlitImage format or region: format %d type %d (%d,%d,%d)-(%d,%d,%d) to %d type %d (%d,%d,%d)-(%d,%d,%d), aspect %#x filter %d",
                 a->fmt, a->type, a0.x, a0.y, a0.z, a1.x, a1.y, a1.z, b->fmt, b->type, b0.x, b0.y, b0.z, b1.x, b1.y, b1.z, aspect, x->filter);
            continue;
        }
        /* r255 (03-1): idem GL, la foto por capa de r252 era
         * secuencial entre capas de la region (0..n-1 sobre 1..n
         * releia lo pisado). Foto array de todas las capas de la
         * region antes de escribir ninguna. Entre regiones de un
         * mismo comando sigue secuencial (residual declarado). */
        if (copy && (a->tex == b->tex || lin_img_alias(a, b)) && dz == 1) {   /* r258 (03-1) */
            id<MTLTexture> stage = stage_tex(a->tex, (NSUInteger)dx, (NSUInteger)dy, src.layerCount);
            if (!stage) { RED1("cannot allocate staging texture for a same-image blit"); continue; }
            id<MTLBlitCommandEncoder> be = blit(s, C_BLIT);
            for (uint32_t l = 0; l < src.layerCount; l++)
                [be copyFromTexture:a->tex sourceSlice:src.baseArrayLayer + l sourceLevel:src.mipLevel sourceOrigin:MTLOriginMake(a0.x,a0.y,a0.z)
                         sourceSize:MTLSizeMake(dx,dy,1) toTexture:stage destinationSlice:src.layerCount > 1 ? l : 0 destinationLevel:0
                  destinationOrigin:MTLOriginMake(0,0,0)];
            for (uint32_t l = 0; l < src.layerCount; l++)
                [be copyFromTexture:stage sourceSlice:src.layerCount > 1 ? l : 0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                         sourceSize:MTLSizeMake(dx,dy,1) toTexture:b->tex destinationSlice:dst.baseArrayLayer + l destinationLevel:dst.mipLevel
                  destinationOrigin:MTLOriginMake(b0.x,b0.y,b0.z)];
            g_n_copy += src.layerCount; continue;
        }
        /* r260 (03-4): la rama shader (escala/conversion) del blit
         * muestreaba la fuente mientras renderizaba sobre el
         * destino: con la misma textura era el residual declarado
         * desde r252, y con dos lineales distintas sobre la misma
         * asignacion el gemelo que r258 (03-1) solo cerro en la
         * rama copy. Foto array del rectangulo fuente de todas
         * las capas antes de dibujar ninguna, como r255; el
         * muestreo lee la foto con las coordenadas trasladadas. */
        id<MTLTexture> blit_stage = nil; int stage_ox = 0, stage_oy = 0;
        if (!copy && (a->tex == b->tex || lin_img_alias(a, b))) {
            int sx = abs(a1.x - a0.x), sy = abs(a1.y - a0.y);
            stage_ox = umin(a0.x, a1.x); stage_oy = umin(a0.y, a1.y);
            blit_stage = stage_tex(a->tex, (NSUInteger)sx, (NSUInteger)sy, src.layerCount);
            if (!blit_stage) { RED1("cannot allocate staging texture for an aliased blit"); continue; }
            id<MTLBlitCommandEncoder> be = blit(s, C_BLIT);
            for (uint32_t l = 0; l < src.layerCount; l++)
                [be copyFromTexture:a->tex sourceSlice:src.baseArrayLayer + l sourceLevel:src.mipLevel sourceOrigin:MTLOriginMake(stage_ox,stage_oy,0)
                         sourceSize:MTLSizeMake(sx,sy,1) toTexture:blit_stage destinationSlice:src.layerCount > 1 ? l : 0 destinationLevel:0
                  destinationOrigin:MTLOriginMake(0,0,0)];
        }
        for (uint32_t l = 0; l < src.layerCount; l++) {
            uint32_t sl = src.baseArrayLayer + l, dl = dst.baseArrayLayer + l;
            if (copy) {
                [blit(s, C_BLIT) copyFromTexture:a->tex sourceSlice:sl sourceLevel:src.mipLevel sourceOrigin:MTLOriginMake(a0.x,a0.y,a0.z)
                                       sourceSize:MTLSizeMake(dx,dy,dz) toTexture:b->tex destinationSlice:dl destinationLevel:dst.mipLevel
                                destinationOrigin:MTLOriginMake(b0.x,b0.y,b0.z)];
                g_n_copy++; continue;
            }
            id<MTLTexture> view = blit_stage ? transfer_view(blit_stage, 0, src.layerCount > 1 ? l : 0, MTLTextureType2D)
                                             : transfer_view(a->tex, src.mipLevel, sl, MTLTextureType2D);   /* r260 (03-4) */
            if (!view) { RED1("vkCmdBlitImage source view unavailable"); continue; }
            VkOffset3D start = {dx < 0 ? a1.x : a0.x, dy < 0 ? a1.y : a0.y}, end = {dx < 0 ? a0.x : a1.x, dy < 0 ? a0.y : a1.y};
            if (blit_stage) { start.x -= stage_ox; end.x -= stage_ox; start.y -= stage_oy; end.y -= stage_oy; }   /* r260 (03-4) */
            MTLViewport vp = {umin(b0.x,b1.x), umin(b0.y,b1.y), abs(dx), abs(dy), 0, 1};
            int variant = sk == K_INT ? (sign ? BLIT_INT : BLIT_UINT) : BLIT_FLOAT;
            if (depth) variant = BLIT_DEPTH;
            draw_transfer(s, view, b->tex, dst.mipLevel, dl, start, end, vp, variant, x->filter);
        }
    }
}

static void resolve_image(rs_t *s, const c_resolve *x) {
    VkImage a = x->src, b = x->dst;
    if (!handle_is_image(a) || !handle_is_image(b) || !a->tex || !b->tex) { RED1("resolve with no live source or destination image"); return; }   /* r222 (02-4) */
    id<MTLTexture> atex = a->tex, btex = b->tex;   /* r166 (02-8): tex/sampleCount/pixelFormat pedidos por region y en el log */
    NSUInteger asc = atex.sampleCount, bsc = btex.sampleCount;
    MTLPixelFormat apf = atex.pixelFormat, bpf = btex.pixelFormat;
    int akind = a->f->kind;
    if (a->type != VK_IMAGE_TYPE_2D || b->type != VK_IMAGE_TYPE_2D || (akind != K_COLOR && akind != K_INT)) {   /* r166 (02-8) */
        RED1("vkCmdResolveImage requires a 2D color format"); return;
    }
    for (uint32_t i = 0; i < x->n; i++) {
        const VkImageResolve *r = &x->r[i];
        VkImageSubresourceLayers src = r->srcSubresource, dst = r->dstSubresource;
        VkOffset3D so = r->srcOffset, dest = r->dstOffset;
        VkExtent3D size = r->extent;
        uint32_t aw = mip_dim(a->w, src.mipLevel), ah = mip_dim(a->h, src.mipLevel), bw = mip_dim(b->w, dst.mipLevel), bh = mip_dim(b->h, dst.mipLevel);
        if (!transfer_layers(a, src) || !transfer_layers(b, dst) || src.aspectMask != VK_IMAGE_ASPECT_COLOR_BIT || dst.aspectMask != src.aspectMask ||
            src.layerCount != dst.layerCount || so.z || dest.z || size.depth != 1 || !size.width || !size.height ||
            !offset_in_2d(so, aw, ah) || !offset_in_2d(dest, bw, bh) || size.width > aw - so.x || size.height > ah - so.y || size.width > bw - dest.x || size.height > bh - dest.y) {
            RED1("invalid or unsupported vkCmdResolveImage region"); continue;
        }
        if (asc <= 1 || bsc != 1 || apf != bpf) {   /* r58; r166 (02-8) */
            RED1("vkCmdResolveImage from %lu samples format %lu to %lu samples format %lu", (unsigned long)asc,
                 (unsigned long)apf, (unsigned long)bsc, (unsigned long)bpf); continue;
        }
        int full = !so.x && !so.y && !dest.x && !dest.y && size.width == aw && size.height == ah && aw == bw && ah == bh;
        for (uint32_t l = 0; l < src.layerCount; l++) {
            uint32_t sl = src.baseArrayLayer + l, dl = dst.baseArrayLayer + l;
            if (akind == K_INT) {   /* r166 (02-8): kind/tex por capa */
                id<MTLTexture> view = transfer_view(atex, src.mipLevel, sl, MTLTextureType2DMultisample);
                if (!view) { RED1("integer vkCmdResolveImage source view unavailable"); continue; }
                VkOffset3D end = {so.x + size.width, so.y + size.height};
                MTLViewport vp = {dest.x, dest.y, size.width, size.height, 0, 1};
                draw_transfer(s, view, btex, dst.mipLevel, dl, so, end, vp, fmt_is_signed_int(a->f) ? RESOLVE_INT : RESOLVE_UINT, VK_FILTER_NEAREST);
                continue;
            }
            id<MTLTexture> target = btex;   /* r166 (02-8) */
            if (!full) {   // Metal resolves the entire source; commit only the requested rectangle to the destination.
                MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:apf width:aw height:ah mipmapped:NO];   /* r166 (02-8) */
                td.storageMode = MTLStorageModePrivate; td.usage = MTLTextureUsageRenderTarget;
                target = [g_dev newTextureWithDescriptor:td];
                if (!target) { RED1("cannot allocate partial resolve texture"); continue; }
            }
            split_for_transfer(s);
            MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
            MTLRenderPassColorAttachmentDescriptor *color = d.colorAttachments[0];
            color.texture = atex; color.level = src.mipLevel; color.slice = sl;
            color.resolveTexture = target; color.resolveLevel = full ? dst.mipLevel : 0; color.resolveSlice = full ? dl : 0;
            color.loadAction = MTLLoadActionLoad; color.storeAction = MTLStoreActionStoreAndMultisampleResolve;
            [[s->cb renderCommandEncoderWithDescriptor:d] endEncoding];
            if (!full) [blit(s, C_RESOLVE) copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(so.x,so.y,0)
                                                 sourceSize:MTLSizeMake(size.width,size.height,1) toTexture:btex destinationSlice:dl destinationLevel:dst.mipLevel
                                          destinationOrigin:MTLOriginMake(dest.x,dest.y,0)];
            g_n_copy++;
        }
    }
}
static int clear_covers_attachment(MTLRenderPassAttachmentDescriptor *a, const VkClearRect *rects, uint32_t n) {
    if (!a.texture) return 1;   // VK_ATTACHMENT_UNUSED and an absent depth / stencil aspect have no effect
    for (uint32_t i = 0; i < n; i++) {
        const VkClearRect *r = &rects[i];
        if (!r->baseArrayLayer && r->layerCount == 1 && !r->rect.offset.x && !r->rect.offset.y &&
            r->rect.extent.width == MAX(a.texture.width >> a.level, 1u) && r->rect.extent.height == MAX(a.texture.height >> a.level, 1u)) return 1;
    }
    return 0;
}
// vkCmdClearAttachments is independent of all game graphics state. A load action handles whole attachments; otherwise use the host's precompiled clear triangle in a
// separate load/store pass for each selected view layer. The game's encoder resumes through reopen_rp, restoring its bindings and allocating a new occlusion-query slot.
// Helper passes have no visibility buffer: Vulkan permits clears to contribute to occlusion queries, but does not require them to do so.
typedef struct { uint32_t color, depth, stencil, samples, kind; } attachment_clear_key;
static id<MTLRenderPipelineState> attachment_clear_pso(MTLRenderPassDescriptor *d, const fmt_t *f) {
    id<MTLTexture> color = d.colorAttachments[0].texture, depth = d.depthAttachment.texture, stencil = d.stencilAttachment.texture;
    id<MTLTexture> t = color ?: depth ?: stencil;
    attachment_clear_key k = {(uint32_t)color.pixelFormat, (uint32_t)depth.pixelFormat, (uint32_t)stencil.pixelFormat, (uint32_t)t.sampleCount,
        f && f->kind == K_INT ? (fmt_is_signed_int(f) ? 2u : 1u) : 0u};
    static NSMutableDictionary<NSData *, id<MTLRenderPipelineState>> *cache;
    /* r153 (02-4): la clave NSData se asignaba en cada clear de
     * attachment; ultimo acierto por memcmp de la clave entera. */
    static attachment_clear_key last_k; static id<MTLRenderPipelineState> last_pso;
    if (last_pso && !memcmp(&last_k, &k, sizeof k)) return last_pso;
    NSData *key = [NSData dataWithBytes:&k length:sizeof k]; id<MTLRenderPipelineState> pso = cache[key];
    if (pso) { last_k = k; last_pso = pso; return pso; }
    static id<MTLLibrary> lib;   /* r228 (02-4): sin marca permanente de libreria, ver abajo */
    /* r151 (02-2): la libreria tenia marca de fallo y el PSO no:
     * un PSO que no compila se reintentaba y se logueaba en cada
     * clear. Una vez por clave, como transfer_pso. */
    /* r248 (03-2): idem transfer_pso (03-1): la negativa del
     * PSO era permanente y un fallo transitorio apagaba ese
     * clear para todo el proceso; caduca al minuto. */
    static NSMutableDictionary<NSData *, NSNumber *> *failed_keys;
    if (failed_keys[key] && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < failed_keys[key].unsignedLongLongValue) return nil;
    NSError *e = nil;
    if (!lib) lib = host_msl_lib(g_dev, nil, "clear", &e);
    /* r228 (02-4): failed permanente dejaba los clears de
     * attachment sin libreria para todo el proceso tras un fallo
     * transitorio; la negativa de host_msl caduca y frena el
     * reintento, log una vez. Los PSO fallidos siguen por clave. */
    if (!lib) { static int said; if (!said) { said = 1; LOG("[vk] [RED] attachment clear shaders: %s", e.localizedDescription.UTF8String ?: "no error given"); } return nil; }   /* r201 (03-3) */
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.vertexFunction = [lib newFunctionWithName:@"clr_vs"];
    if (color) {
        static const char *types[] = {"float", "uint", "int"};
        p.fragmentFunction = [lib newFunctionWithName:[NSString stringWithFormat:@"clr_fs_0_%s", types[k.kind]]];
        p.colorAttachments[0].pixelFormat = color.pixelFormat;
    }
    p.depthAttachmentPixelFormat = depth.pixelFormat; p.stencilAttachmentPixelFormat = stencil.pixelFormat; p.rasterSampleCount = t.sampleCount;
    pso = [g_dev newRenderPipelineStateWithDescriptor:p error:&e];
    if (!pso) { if (!failed_keys) failed_keys = [NSMutableDictionary dictionary]; vk_failed_cache_put(failed_keys, key); LOG("[vk] [RED] attachment clear pipeline (%u/%u/%u, %u samples): %s", k.color, k.depth, k.stencil, k.samples, (e ? e.localizedDescription.UTF8String : NULL) ?: "no error given"); return nil; }   /* r248 (03-2) */
    if (!cache) cache = [NSMutableDictionary new]; vk_pso_cache_put(cache, key, pso, 128); [failed_keys removeObjectForKey:key]; last_k = k; last_pso = pso; return pso;   /* r248 (03-2): el exito limpia la negativa caducada */
}
static id<MTLDepthStencilState> attachment_clear_dss(int depth, int stencil) {
    static id<MTLDepthStencilState> cache[2][2];
    if (cache[depth][stencil]) return cache[depth][stencil];
    MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new]; d.depthCompareFunction = MTLCompareFunctionAlways; d.depthWriteEnabled = depth;
    if (stencil) {
        MTLStencilDescriptor *st = [MTLStencilDescriptor new]; st.stencilCompareFunction = MTLCompareFunctionAlways; st.depthStencilPassOperation = MTLStencilOperationReplace;
        st.writeMask = 0xff; d.frontFaceStencil = d.backFaceStencil = st;
    }
    return cache[depth][stencil] = [g_dev newDepthStencilStateWithDescriptor:d];
}
static void attachment_clear_layer(MTLRenderPassAttachmentDescriptor *dst, MTLRenderPassAttachmentDescriptor *src, uint32_t layer) {
    dst.texture = src.texture; dst.level = src.level;
    if (src.texture.textureType == MTLTextureType3D) dst.depthPlane = src.depthPlane + layer;
    else dst.slice = src.slice + layer;   // src.texture is already the Vulkan view, including its base mip and array layer
    dst.loadAction = MTLLoadActionLoad; dst.storeAction = MTLStoreActionStore;
}
static void clear_attachment_rects(rs_t *s, const VkClearAttachment *a, const VkClearRect *rects, uint32_t n) {
    MTLRenderPassDescriptor *source = s->rpd;
    BOOL color = a->aspectMask == VK_IMAGE_ASPECT_COLOR_BIT;
    BOOL depth = (a->aspectMask & VK_IMAGE_ASPECT_DEPTH_BIT) && source.depthAttachment.texture;
    BOOL stencil = (a->aspectMask & VK_IMAGE_ASPECT_STENCIL_BIT) && source.stencilAttachment.texture;
    MTLRenderPassAttachmentDescriptor *at = color ? source.colorAttachments[a->colorAttachment] : depth ? source.depthAttachment : source.stencilAttachment;
    if (!at.texture || (!color && !depth && !stencil)) return;
    const fmt_t *f = color ? s->rt_color[a->colorAttachment] : NULL;
    float z = depth ? (float)clear_depth_of(a->clearValue.depthStencil.depth) : 0;   /* r57: the triangle twin of the load-action clear */
    /* r158 (02-7): idem en clear: la capa elegida por el rect podia pasar las slices del attachment. */
    uint32_t clear_layers = s->rt_layers;
    {
        NSUInteger slices = at.texture.textureType == MTLTextureType3D ? at.texture.depth : at.texture.arrayLength;
        NSUInteger base_slice = at.texture.textureType == MTLTextureType3D ? at.depthPlane : at.slice;
        if (base_slice >= slices) clear_layers = 0;
        else if (clear_layers > slices - base_slice) clear_layers = (uint32_t)(slices - base_slice);
        if (clear_layers != s->rt_layers) RED1("clear attachment layers %u past attachment slices", s->rt_layers);
    }
    for (uint32_t layer = 0; layer < clear_layers; layer++) {
        BOOL selected = NO;
        for (uint32_t j = 0; j < n; j++) if (layer >= rects[j].baseArrayLayer && layer - rects[j].baseArrayLayer < rects[j].layerCount) { selected = YES; break; }
        if (!selected) continue;
        MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
        if (color) attachment_clear_layer(d.colorAttachments[0], at, layer);
        else {
            // Bind both planes when present, preserving the plane this clear does not write.
            if (source.depthAttachment.texture) attachment_clear_layer(d.depthAttachment, source.depthAttachment, layer);
            if (source.stencilAttachment.texture) attachment_clear_layer(d.stencilAttachment, source.stencilAttachment, layer);
        }
        id<MTLRenderPipelineState> pso = attachment_clear_pso(d, f); if (!pso) return;
        id<MTLRenderCommandEncoder> en = [s->cb renderCommandEncoderWithDescriptor:d];
        [en setRenderPipelineState:pso]; [en setDepthStencilState:attachment_clear_dss(depth, stencil)];
        [en setVertexBytes:&z length:sizeof z atIndex:0];
        if (color) [en setFragmentBytes:&a->clearValue.color length:sizeof a->clearValue.color atIndex:0];   // retain integer bits, including values above INT32_MAX
        if (stencil) [en setStencilReferenceValue:a->clearValue.depthStencil.stencil];
        uint32_t aw = (uint32_t)MAX(at.texture.width >> at.level, 1u), ah = (uint32_t)MAX(at.texture.height >> at.level, 1u);
        [en setViewport:(MTLViewport){0, 0, aw, ah, 0, 1}];
        [en setCullMode:MTLCullModeNone];
        for (uint32_t j = 0; j < n; j++) {
            const VkClearRect *r = &rects[j];
            if (layer < r->baseArrayLayer || layer - r->baseArrayLayer >= r->layerCount) continue;
            MTLScissorRect sc;
            if (!clip_rect(r->rect, aw, ah, &sc)) continue;
            [en setScissorRect:sc];
            [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        }
        [en endEncoding];
    }
}
static void clear_attachments(rs_t *s, const c_cleara *x) {
    MTLRenderPassDescriptor *d = s->rpd;
    if ((!s->re && !s->cut) || !d) { RED1("vkCmdClearAttachments outside a render pass"); return; }
    if (!x->n || !x->rects) return;
    const VkClearRect *rects = (const void *)(x->attachments + x->n);
    BOOL whole = s->rt_layers == 1 && d.renderTargetArrayLength <= 1;
    for (uint32_t i = 0; i < x->n; i++) {
        const VkClearAttachment *a = &x->attachments[i];
        NSUInteger color = a->colorAttachment;
        if (a->aspectMask == VK_IMAGE_ASPECT_COLOR_BIT && color >= 8) { RED1("vkCmdClearAttachments color attachment exceeds the host limit"); return; }
        if (a->aspectMask == VK_IMAGE_ASPECT_COLOR_BIT && !clear_covers_attachment(d.colorAttachments[color], rects, x->rects)) whole = NO;
        if ((a->aspectMask & VK_IMAGE_ASPECT_DEPTH_BIT) && !clear_covers_attachment(d.depthAttachment, rects, x->rects)) whole = NO;
        if ((a->aspectMask & VK_IMAGE_ASPECT_STENCIL_BIT) && !clear_covers_attachment(d.stencilAttachment, rects, x->rects)) whole = NO;
    }
    if (s->re) end_rp(s, 0);
    load_rp(s);
    if (!whole) {
        for (uint32_t i = 0; i < x->n; i++) clear_attachment_rects(s, &x->attachments[i], rects, x->rects);
        reopen_rp(s); return;
    }
    for (uint32_t i = 0; i < x->n; i++) {
        const VkClearAttachment *a = &x->attachments[i];
        if (a->aspectMask == VK_IMAGE_ASPECT_COLOR_BIT) {
            MTLRenderPassColorAttachmentDescriptor *color = d.colorAttachments[a->colorAttachment];
            if (!color.texture) continue;
            color.loadAction = MTLLoadActionClear;
            color.clearColor = fmt_clear_color(s->rt_color[a->colorAttachment], &a->clearValue.color);
        }
        if (a->aspectMask & VK_IMAGE_ASPECT_DEPTH_BIT) {
            d.depthAttachment.loadAction = MTLLoadActionClear;
            d.depthAttachment.clearDepth = clear_depth_of(a->clearValue.depthStencil.depth);   /* r57 */
        }
        if (a->aspectMask & VK_IMAGE_ASPECT_STENCIL_BIT) {
            d.stencilAttachment.loadAction = MTLLoadActionClear;
            d.stencilAttachment.clearStencil = a->clearValue.depthStencil.stencil;
        }
    }
    reopen_rp(s);
}
// GPU compute unpack/pack for converted formats (fmt_t.conv) in buffer <-> image copies: executes on the command buffer's serial Metal queue so
// GPU-written staging buffers and render-target readbacks observe exact submission order with no pipeline stall.
_Static_assert(CV_R4G4 == 1 && CV_B4G4R4A4 == 2 && CV_B5G6R5 == 3 && CV_B5G5R5A1 == 4 && CV_A4R4G4B4 == 5 && CV_A4B4G4R4 == 6 && CV_D24 == 7,
               "conv_msl expects CV_* enum values 1..7");
typedef struct {
    uint64_t pack_off, pack_bpr, pack_bpi, exp_bpr, exp_bpi;
    uint32_t conv, w, h, d, ob, pad;
} conv_copy_params_t;
static const char conv_msl[] =
    "#include <metal_stdlib>\nusing namespace metal;\n"
    "struct ConvParams {\n"
    "    ulong pack_off, pack_bpr, pack_bpi, exp_bpr, exp_bpi;\n"
    "    uint conv, w, h, d, ob, pad;\n"
    "};\n"
    "static inline uint cx4(uint v) { return v * 17u; }\n"
    /* r240 (03-2): la replicacion de bits erraba por 1 en 4/32 valores
     * de 5 bits y 10/64 de 6 (3 -> 24, exacto 25); expansion unorm
     * exacta con redondeo, como cp4/5/6 al empaquetar. */
    "static inline uint cx5(uint v) { return (v * 255u + 15u) / 31u; }\n"
    "static inline uint cx6(uint v) { return (v * 255u + 31u) / 63u; }\n"
    "static inline uint cp4(uint c) { return (c * 15u + 127u) / 255u; }\n"
    "static inline uint cp5(uint c) { return (c * 31u + 127u) / 255u; }\n"
    "static inline uint cp6(uint c) { return (c * 63u + 127u) / 255u; }\n"
    "kernel void conv_unpack_buf(device const uchar *src [[buffer(0)]], device uchar *dst [[buffer(1)]],\n"
    "                            constant ConvParams &p [[buffer(2)]], uint3 gid [[thread_position_in_grid]]) {\n"
    "    if (gid.x >= p.w || gid.y >= p.h || gid.z >= p.d) return;\n"
    "    ulong so = p.pack_off + ulong(gid.z) * p.pack_bpi + ulong(gid.y) * p.pack_bpr;\n"
    "    ulong eo = ulong(gid.z) * p.exp_bpi + ulong(gid.y) * p.exp_bpr + ulong(gid.x) * p.ob;\n"
    "    if (p.conv == 1u) { uchar b = src[so + gid.x]; dst[eo] = uchar(cx4(b >> 4)); dst[eo + 1] = uchar(cx4(b & 15u)); return; }\n"
    "    if (p.conv == 7u) {\n"
    "        ulong sp = so + ulong(gid.x) * 4u;\n"
    "        uint w = uint(src[sp]) | (uint(src[sp + 1]) << 8) | (uint(src[sp + 2]) << 16);\n"
    "        uint bits = as_type<uint>(float(w) / 16777215.0f);\n"
    "        dst[eo] = uchar(bits); dst[eo + 1] = uchar(bits >> 8); dst[eo + 2] = uchar(bits >> 16); dst[eo + 3] = uchar(bits >> 24);\n"
    "        return;\n"
    "    }\n"
    "    ulong sp = so + ulong(gid.x) * 2u;\n"
    "    uint v = uint(src[sp]) | (uint(src[sp + 1]) << 8);\n"
    "    uint r = 0, g = 0, b = 0, a = 255;\n"
    "    if (p.conv == 2u) { r = cx4((v >> 4) & 15u); g = cx4((v >> 8) & 15u); b = cx4(v >> 12); a = cx4(v & 15u); }\n"
    "    else if (p.conv == 3u) { r = cx5(v & 31u); g = cx6((v >> 5) & 63u); b = cx5(v >> 11); a = 255u; }\n"
    "    else if (p.conv == 4u) { r = cx5((v >> 1) & 31u); g = cx5((v >> 6) & 31u); b = cx5(v >> 11); a = (v & 1u) ? 255u : 0u; }\n"
    "    else if (p.conv == 5u) { r = cx4((v >> 8) & 15u); g = cx4((v >> 4) & 15u); b = cx4(v & 15u); a = cx4(v >> 12); }\n"
    "    else if (p.conv == 6u) { r = cx4(v & 15u); g = cx4((v >> 4) & 15u); b = cx4((v >> 8) & 15u); a = cx4(v >> 12); }\n"
    "    dst[eo] = uchar(r); dst[eo + 1] = uchar(g); dst[eo + 2] = uchar(b); dst[eo + 3] = uchar(a);\n"
    "}\n"
    "kernel void conv_pack_buf(device const uchar *src [[buffer(0)]], device uchar *dst [[buffer(1)]],\n"
    "                          constant ConvParams &p [[buffer(2)]], uint3 gid [[thread_position_in_grid]]) {\n"
    "    if (gid.x >= p.w || gid.y >= p.h || gid.z >= p.d) return;\n"
    "    ulong eo = ulong(gid.z) * p.exp_bpi + ulong(gid.y) * p.exp_bpr + ulong(gid.x) * p.ob;\n"
    "    ulong so = p.pack_off + ulong(gid.z) * p.pack_bpi + ulong(gid.y) * p.pack_bpr;\n"
    "    if (p.conv == 1u) { dst[so + gid.x] = uchar((cp4(src[eo]) << 4) | cp4(src[eo + 1])); return; }\n"
    "    if (p.conv == 7u) {\n"
    "        uint bits = uint(src[eo]) | (uint(src[eo + 1]) << 8) | (uint(src[eo + 2]) << 16) | (uint(src[eo + 3]) << 24);\n"
    "        float d = as_type<float>(bits);\n"
    "        float c = isnan(d) ? 0.0f : clamp(d, 0.0f, 1.0f);\n"
    /* r240 (03-3): rint(c * 16777215.0f) redondeaba dos veces: el
     * producto float caia en el .5 exacto y el empate a par bajaba
     * valores cuyo producto exacto ya pasaba de .5 (p. ej. el float
     * siguiente a 2^-25 salia 0 en vez de 1). Conversion entera
     * exacta con empate a par, la de pack_d24s8.metal. */
    "        uint bits_c = as_type<uint>(c); uint exponent = (bits_c >> 23) & 255u; uint v = 0u;\n"
    "        if (exponent >= 102u) { uint shift = 150u - exponent; ulong product = ulong((bits_c & 0x7fffffu) | 0x800000u) * 0xfffffful; v = uint(product >> shift); ulong halfway = 1ul << (shift - 1u); ulong remainder = product & ((halfway << 1u) - 1ul); if (remainder > halfway || (remainder == halfway && (v & 1u))) v++; }\n"
    "        ulong dp = so + ulong(gid.x) * 4u;\n"
    "        dst[dp] = uchar(v); dst[dp + 1] = uchar(v >> 8); dst[dp + 2] = uchar(v >> 16); dst[dp + 3] = 0u;\n"
    "        return;\n"
    "    }\n"
    "    uint r = src[eo], g = src[eo + 1], b = src[eo + 2], a = src[eo + 3], v = 0;\n"
    "    if (p.conv == 2u) v = (cp4(b) << 12) | (cp4(g) << 8) | (cp4(r) << 4) | cp4(a);\n"
    "    else if (p.conv == 3u) v = (cp5(b) << 11) | (cp6(g) << 5) | cp5(r);\n"
    "    else if (p.conv == 4u) v = (cp5(b) << 11) | (cp5(g) << 6) | (cp5(r) << 1) | (a >= 128u ? 1u : 0u);\n"
    "    else if (p.conv == 5u) v = (cp4(a) << 12) | (cp4(r) << 8) | (cp4(g) << 4) | cp4(b);\n"
    "    else if (p.conv == 6u) v = (cp4(a) << 12) | (cp4(b) << 8) | (cp4(g) << 4) | cp4(r);\n"
    "    ulong dp = so + ulong(gid.x) * 2u;\n"
    "    dst[dp] = uchar(v); dst[dp + 1] = uchar(v >> 8);\n"
    "}\n";
static id<MTLComputePipelineState> conv_copy_pso(int pack) {
    static id<MTLLibrary> lib;
    static id<MTLComputePipelineState> psos[2];
    /* r228 (02-2): failed era compartido: si unpack fallaba, pack
     * ni se intentaba (y al reves), aunque son funciones distintas
     * de la misma libreria. Fallo por direccion; el de libreria se
     * reintenta una vez por la otra direccion y luego queda en las
     * dos marcas. */
    static int failed[2];
    if (psos[pack] || failed[pack]) return psos[pack];
    NSError *err = nil;
    if (!lib) {
        MTLCompileOptions *opts = [MTLCompileOptions new];
        if (@available(macOS 15.0, iOS 18.0, *)) {
            opts.mathMode = MTLMathModeSafe;
        } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            opts.fastMathEnabled = NO;
#pragma clang diagnostic pop
        }
        lib = [g_dev newLibraryWithSource:@(conv_msl) options:opts error:&err];
    }
    if (lib) {
        id<MTLFunction> fn = [lib newFunctionWithName:pack ? @"conv_pack_buf" : @"conv_unpack_buf"];
        if (fn) psos[pack] = [g_dev newComputePipelineStateWithFunction:fn error:&err];
    }
    if (!psos[pack]) { failed[pack] = 1; LOG("[vk] [RED] converted format copy kernel (%s): %s", pack ? "pack" : "unpack", (err ? err.localizedDescription.UTF8String : NULL) ?: "missing function"); }   /* r228 (02-2) */
    return psos[pack];
}
static int conv_copy_setup(VkImage im, id<MTLBuffer> buf, uint64_t buf_off, const VkBufferImageCopy *r, NSUInteger pitch, NSUInteger bpi, conv_copy_params_t *out, uint64_t *total_out) {
    const fmt_t *f = im->f; int is3d = im->type == VK_IMAGE_TYPE_3D;
    uint32_t ew = r->imageExtent.width, eh = r->imageExtent.height, ed = is3d ? r->imageExtent.depth : 1;
    uint32_t nslices = is3d ? ed : r->imageSubresource.layerCount;
    if (!ew || !eh || !ed || !nslices) return 0;
    if (!transfer_layers(im, r->imageSubresource) || r->imageOffset.x < 0 || r->imageOffset.y < 0 || (is3d && r->imageOffset.z < 0)) {
        RED1("converted format copy out of image bounds (format %d)", (int)im->fmt); return 0;
    }
    uint32_t mip = r->imageSubresource.mipLevel;   /* r178 (02-9): mipLevel leido tres veces para las tres dimensiones */
    uint32_t mw = mip_dim(im->w, mip), mh = mip_dim(im->h, mip), md = is3d ? mip_dim(im->d, mip) : 1;
    if ((uint64_t)r->imageOffset.x + ew > mw || (uint64_t)r->imageOffset.y + eh > mh || (is3d && (uint64_t)r->imageOffset.z + ed > md)) {
        RED1("converted format copy region exceeds mip extent (format %d)", (int)im->fmt); return 0;
    }
    uint32_t ob = conv_ob(f->conv);
    uint64_t exp_bpr = (uint64_t)ew * ob, exp_bpi = exp_bpr * eh;
    if (eh && exp_bpi / eh != exp_bpr) { RED1("converted format copy size overflow (format %d)", (int)im->fmt); return 0; }
    uint64_t total_exp = exp_bpi * nslices;
    if (total_exp / nslices != exp_bpi || total_exp > g_dev.maxBufferLength) { RED1("converted format copy buffer too large (format %d)", (int)im->fmt); return 0; }
    uint64_t need_pack = (uint64_t)(nslices - 1) * bpi + (uint64_t)(eh - 1) * pitch + (uint64_t)ew * f->bytes;
    if (buf_off > buf.length || need_pack > buf.length - buf_off) {
        RED1("converted format copy exceeds buffer bounds (format %d, off %llu need %llu len %llu)", (int)im->fmt,
             (unsigned long long)buf_off, (unsigned long long)need_pack, (unsigned long long)buf.length);
        return 0;
    }
    *out = (conv_copy_params_t){buf_off, pitch, bpi, exp_bpr, exp_bpi, (uint32_t)f->conv, ew, eh, nslices, ob, 0};
    *total_out = total_exp;
    return 1;
}
static void conv_copy_dispatch(rs_t *s, id<MTLComputePipelineState> pso, id<MTLBuffer> src, id<MTLBuffer> dst, const conv_copy_params_t *p) {
    split_for_transfer(s);
    id<MTLComputeCommandEncoder> ce = [s->cb computeCommandEncoder];
    if (!ce) { RED1("cannot create compute encoder for converted format copy"); return; }
    [ce setComputePipelineState:pso];
    [ce setBuffer:src offset:0 atIndex:0];
    [ce setBuffer:dst offset:0 atIndex:1];
    [ce setBytes:p length:sizeof *p atIndex:2];
    [ce dispatchThreadgroups:MTLSizeMake((p->w + 15) / 16, (p->h + 15) / 16, p->d) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [ce endEncoding];
}
static void conv_b2i(rs_t *s, id<MTLBuffer> sb, uint64_t src_off, VkImage im, const VkBufferImageCopy *r, NSUInteger pitch, NSUInteger bpi, MTLBlitOption opt) {
    conv_copy_params_t p; uint64_t total_exp = 0;
    if (!conv_copy_setup(im, sb, src_off, r, pitch, bpi, &p, &total_exp)) return;
    id<MTLComputePipelineState> pso = conv_copy_pso(0);
    if (!pso) return;
    id<MTLBuffer> tb = [g_dev newBufferWithLength:(NSUInteger)total_exp options:MTLResourceStorageModePrivate];
    if (!tb) { RED1("cannot allocate %llu-byte staging buffer for converted upload (format %d)", (unsigned long long)total_exp, (int)im->fmt); return; }
    conv_copy_dispatch(s, pso, sb, tb, &p);
    id<MTLBlitCommandEncoder> be = blit(s, C_COPYB2I);
    int is3d = im->type == VK_IMAGE_TYPE_3D;
    if (is3d) {
        [be copyFromBuffer:tb sourceOffset:0 sourceBytesPerRow:(NSUInteger)p.exp_bpr sourceBytesPerImage:(NSUInteger)p.exp_bpi
                sourceSize:MTLSizeMake(p.w, p.h, p.d) toTexture:im->tex
          destinationSlice:0 destinationLevel:r->imageSubresource.mipLevel
         destinationOrigin:MTLOriginMake(r->imageOffset.x, r->imageOffset.y, r->imageOffset.z) options:opt];
    } else {
        for (uint32_t l = 0; l < p.d; l++)
            [be copyFromBuffer:tb sourceOffset:(NSUInteger)(l * p.exp_bpi) sourceBytesPerRow:(NSUInteger)p.exp_bpr
           sourceBytesPerImage:im->layers > 1 ? (NSUInteger)p.exp_bpi : 0
                    sourceSize:MTLSizeMake(p.w, p.h, 1) toTexture:im->tex
              destinationSlice:r->imageSubresource.baseArrayLayer + l destinationLevel:r->imageSubresource.mipLevel
             destinationOrigin:MTLOriginMake(r->imageOffset.x, r->imageOffset.y, 0) options:opt];
    }
}
static void conv_i2b(rs_t *s, VkImage im, id<MTLBuffer> db, uint64_t dst_off, const VkBufferImageCopy *r, NSUInteger pitch, NSUInteger bpi, MTLBlitOption opt) {
    conv_copy_params_t p; uint64_t total_exp = 0;
    if (!conv_copy_setup(im, db, dst_off, r, pitch, bpi, &p, &total_exp)) return;
    id<MTLComputePipelineState> pso = conv_copy_pso(1);
    if (!pso) return;
    id<MTLBuffer> tb = [g_dev newBufferWithLength:(NSUInteger)total_exp options:MTLResourceStorageModePrivate];
    if (!tb) { RED1("cannot allocate %llu-byte staging buffer for converted readback (format %d)", (unsigned long long)total_exp, (int)im->fmt); return; }
    id<MTLBlitCommandEncoder> be = blit(s, C_COPYI2B);
    int is3d = im->type == VK_IMAGE_TYPE_3D;
    if (is3d) {
        [be copyFromTexture:im->tex sourceSlice:0 sourceLevel:r->imageSubresource.mipLevel
               sourceOrigin:MTLOriginMake(r->imageOffset.x, r->imageOffset.y, r->imageOffset.z)
                 sourceSize:MTLSizeMake(p.w, p.h, p.d)
                   toBuffer:tb destinationOffset:0 destinationBytesPerRow:(NSUInteger)p.exp_bpr destinationBytesPerImage:(NSUInteger)p.exp_bpi options:opt];
    } else {
        for (uint32_t l = 0; l < p.d; l++)
            [be copyFromTexture:im->tex sourceSlice:r->imageSubresource.baseArrayLayer + l sourceLevel:r->imageSubresource.mipLevel
                   sourceOrigin:MTLOriginMake(r->imageOffset.x, r->imageOffset.y, 0)
                     sourceSize:MTLSizeMake(p.w, p.h, 1)
                       toBuffer:tb destinationOffset:(NSUInteger)(l * p.exp_bpi) destinationBytesPerRow:(NSUInteger)p.exp_bpr destinationBytesPerImage:(NSUInteger)p.exp_bpi options:opt];
    }
    conv_copy_dispatch(s, pso, tb, db, &p);
}
// Aspect-aware buffer pitch and Metal blit option shared by C_COPYB2I and C_COPYI2B.
// For combined depth/stencil formats, Vulkan packs a single aspect tightly (1-byte stencil or 4-byte float depth), matching Metal's per-aspect blit options.
static void buf_img_layout(const fmt_t *f, const VkBufferImageCopy *r, NSUInteger *bpr_out, NSUInteger *bpi_out, MTLBlitOption *opt_out) {
    uint32_t rl = r->bufferRowLength ? r->bufferRowLength : r->imageExtent.width;
    uint32_t ih = r->bufferImageHeight ? r->bufferImageHeight : r->imageExtent.height;
    MTLBlitOption opt = MTLBlitOptionNone;
    NSUInteger tb = f->bytes;
    if (f->kind == K_DS) {
        int st = (r->imageSubresource.aspectMask & VK_IMAGE_ASPECT_STENCIL_BIT) != 0;
        opt = st ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionDepthFromDepthStencil;
        tb = st ? 1 : 4;
    }
    NSUInteger bpr = (NSUInteger)((rl + f->bw - 1) / f->bw) * tb;
    *bpr_out = bpr;
    *bpi_out = bpr * ((ih + f->bh - 1) / f->bh);
    *opt_out = opt;
}
/* r46: región de copia guardada al grabar sin revalidar en las vías no
 * convertidas (blit/resolve y la convertida sí revalidaban): nivel/capa/
 * offset/extent fuera de la imagen, o el rango del buffer fuera de su
 * asignación, llegaban a copyFromBuffer/copyFromTexture tal cual
 * (excepción Metal). El pitch guest además puede envolver en bpi. */
static int img_region_ok(VkImage im, VkImageSubresourceLayers sub, VkOffset3D off, VkExtent3D ext) {
    if (!im || !transfer_layers(im, sub) || !ext.width || !ext.height || !ext.depth) return 0;
    uint32_t mw = mip_dim(im->w, sub.mipLevel), mh = mip_dim(im->h, sub.mipLevel);
    if (off.x < 0 || off.y < 0 || (uint32_t)off.x > mw || ext.width > mw - (uint32_t)off.x ||
        (uint32_t)off.y > mh || ext.height > mh - (uint32_t)off.y) return 0;
    if (im->type == VK_IMAGE_TYPE_3D) {
        uint32_t md = mip_dim(im->d, sub.mipLevel);
        if (off.z < 0 || (uint32_t)off.z > md || ext.depth > md - (uint32_t)off.z) return 0;
    }
    return 1;
}
static int buf_img_ok(VkBuffer b, const fmt_t *f, const VkBufferImageCopy *r, int is3d, NSUInteger *bpr_io, NSUInteger *bpi_io) {
    uint64_t tb = f->bytes;
    if (f->kind == K_DS) tb = (r->imageSubresource.aspectMask & VK_IMAGE_ASPECT_STENCIL_BIT) ? 1 : 4;
    uint64_t row_bytes = (uint64_t)((r->imageExtent.width + f->bw - 1) / f->bw) * tb;
    uint64_t rows = (r->imageExtent.height + f->bh - 1) / f->bh;
    uint64_t slices = is3d ? r->imageExtent.depth : r->imageSubresource.layerCount;
    uint64_t bpr = *bpr_io, bpi = *bpi_io;
    if (!slices || bpr < row_bytes) return 0;
    if (rows == 1 && slices == 1) bpr = row_bytes;   // pitch enorme con una sola fila: no se lee, pero Metal lo recibe
    uint64_t last = 0, need = 0;
    if (__builtin_mul_overflow(rows - 1, bpr, &last) || __builtin_add_overflow(last, row_bytes, &last)) return 0;
    if (slices == 1) bpi = last;
    else if (bpi < last) return 0;   // incluye el bpi envuelto de buf_img_layout
    if (__builtin_mul_overflow(slices - 1, bpi, &need) || __builtin_add_overflow(need, last, &need)) return 0;
    if (!buf_range_ok(b, r->bufferOffset, need)) return 0;
    *bpr_io = (NSUInteger)bpr; *bpi_io = (NSUInteger)bpi;
    return 1;
}
static void write_timestamp(rs_t *s, const c_query *x) {
    if (!handle_kind_is(x->q, HK_QUERY) || x->first >= x->q->n) return;   /* r47; r222 (02-5) */
    subq_t *q = s->sq;
    x->q->ticket[x->first] = q->v;
    if (g_ts_ok && q->ts_buf && q->nts < q->ts_cap) {
        split_for_transfer(s);
        uint32_t slot = q->nts++;
        // Classic Metal on Apple Silicon only samples at stage boundaries and may overlap independent encoders across pipes.
        // Bracket a minimal scratch blit encoder with device-local MTLEvent barriers to capture an ordered GPU point per marker.
        uint64_t ev0 = ++g_ts_ev_val;
        [s->cb encodeSignalEvent:g_ts_ev value:ev0];
        [s->cb encodeWaitForEvent:g_ts_ev value:ev0];
        MTLBlitPassDescriptor *bpd = [MTLBlitPassDescriptor blitPassDescriptor];
        MTLBlitPassSampleBufferAttachmentDescriptor *sa = bpd.sampleBufferAttachments[0];
        sa.sampleBuffer = q->ts_buf;
        if (x->stage == VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT) {
            sa.startOfEncoderSampleIndex = slot;
            sa.endOfEncoderSampleIndex = MTLCounterDontSample;
        } else {
            sa.startOfEncoderSampleIndex = MTLCounterDontSample;
            sa.endOfEncoderSampleIndex = slot;
        }
        id<MTLBlitCommandEncoder> be = [s->cb blitCommandEncoderWithDescriptor:bpd];
        [be fillBuffer:g_ts_scratch range:NSMakeRange(0, 4) value:0];
        [be endEncoding];
        uint64_t ev1 = ++g_ts_ev_val;
        [s->cb encodeSignalEvent:g_ts_ev value:ev1];
        [s->cb encodeWaitForEvent:g_ts_ev value:ev1];
        /* r244 (03-1): el ticket ya esta publicado (arriba); si la
         * escritura no se anota por OOM, el valor viejo quedaba
         * disponible como si fuera el nuevo. Fallback inmediato
         * del reloj del host, como QW_TS_FALLBACK en el handler. */
        if (!query_record(q, x->q, x->first, slot, QW_TS)) x->q->val[x->first] = now_ns();
    } else {
        if (!query_record(q, x->q, x->first, 0, QW_TS_FALLBACK)) x->q->val[x->first] = now_ns();   /* r244 (03-1): idem */
    }
}
static void clear_replayed_pushes(replay_set *sets) {
    for (uint32_t i = 0; i < 8; i++)
        if (sets[i].s && (!set_is_live(sets[i].s) || !sets[i].s->pool)) sets[i] = (replay_set){0};   /* r222 (02-2) */
}
static void replay_ops(rs_t *s, VkCommandBuffer cb, int depth) {   /* r47: profundidad de C_EXEC (count_ops ya cortaba en 2; el replay no cortaba) */
    const chdr *prev_cmd = s->cmd; const uint8_t *prev_end = s->cmd_end;
    s->cmd_end = cb->buf + cb->n;
    for (size_t o = 0; o < cb->n;) {
        const chdr *h = (const chdr *)(cb->buf + o); const void *c = h + 1; o += h->size; s->cmd = h;
        switch (h->op) {
            case C_BRP: begin_rp(s, c); break;
            case C_BREND: begin_rend(s, c); break;
            case C_ERP: end_rp(s, 1); s->cut = 0; s->rpd = nil; break;
            case C_PIPE: { const c_pipe *x = c; VkPipeline rp = handle_kind_is(x->p, HK_PIPELINE) ? x->p : NULL;   /* r222 (02-2): pipeline grabado y destruido: draw/dispatch lo desreferenciaban */
                if (x->p && !rp) RED1("a recorded pipeline was destroyed before the submit: unbound");
                if (x->compute) s->cpipe = rp; else s->pipe = rp; break; }
            case C_SETS: {
                const c_sets *x = c; uint32_t k = 0; replay_set *sets = x->compute ? s->cset : s->set;
                int push = x->s[0] && set_is_live(x->s[0]) && !x->s[0]->pool;   /* r222 (02-2) */
                for (uint32_t i = 0; i < x->first; i++) {
                    VkDescriptorSet old = sets[i].s;
                    if (sets[i].compat != x->compat[i] && (!old || !set_is_live(old) || push || !old->pool)) {   /* r222 (02-2) */
                        sets[i].s = NULL; sets[i].compat = x->compat[i];
                    }
                }
                for (uint32_t i = 0; i < x->n && x->first + i < 8; i++) {
                    uint32_t si = x->first + i;
                    if (sets[si].compat && sets[si].compat != x->compat[si])
                        for (uint32_t j = si + 1; j < 8; j++) {
                            VkDescriptorSet old = sets[j].s;
                            if (!old || !set_is_live(old) || push || !old->pool) { sets[j].s = NULL; sets[j].compat = x->compat[j]; }   /* r222 (02-2) */
                        }
                    VkDescriptorSet ds = x->s[i] && set_is_live(x->s[i]) ? x->s[i] : NULL;   /* r222 (02-2): set grabado y liberado (pool reset/destroy) antes del submit: ds->L era la desreferencia */
                    if (x->s[i] && !ds) RED1("a recorded descriptor set was freed before the submit: unbound");
                    sets[si].s = ds; sets[si].compat = x->compat[si];
                    for (uint32_t j = 0; ds && j < ds->L->ndyn; j++, k++) if (j < 16) sets[si].dyn[j] = k < x->ndyn ? x->dyn[k] : 0;
                }
                if (!x->compute) s->res_dirty = ~0u;
                break;
            }
            case C_DISPATCH: {   // Vulkan dispatches are outside render passes; Metal tracks hazards between passes, blits and compute encoders
                const c_dispatch *x = c; VkPipeline p = s->cpipe;
                if (!p) { g_n_skip_disp++; break; }
                if (!p->cpso) {
                    g_n_skip_disp++;
                    if (!p->told) { p->told = 1; LOG("[vk] [RED] dispatch skipped: compute pipeline %s was not built", p->keys[0] ? p->keys : "(none)"); }
                    break;
                }
                if (!x->b && (!x->x || !x->y || !x->z)) break;
                if (!x->b && (x->x > 65535 || x->y > 65535 || x->z > 65535)) { RED1("dispatch past the advertised workgroup count"); g_n_skip_disp++; break; }   /* r46 */
                if (x->b && !buf_range_ok(x->b, x->o, 12)) { RED1("indirect dispatch: arguments outside their buffer"); g_n_skip_disp++; break; }   /* r46: offset guardado sin revalidar, como el draw indirecto de r45 */
                if (x->b && (x->b->off + x->o) & 3) { RED1("indirect dispatch offset not 4-aligned"); g_n_skip_disp++; break; }   /* r59 */
                if (s->re) { end_rp(s, 0); s->cut = 1; }
                end_blit(s);
                if (!s->ce) { s->ce = [s->cb computeCommandEncoder]; s->enc_id = ++g_enc_id; if (s->ce) g_n_comp_enc++; }
                if (!s->ce) { RED1("cannot create a compute encoder"); g_n_skip_disp++; break; }
                [s->ce setComputePipelineState:p->cpso];
                bind_res(s, p, p->cs, ST_COMP); bind_push(s, p, p->cs, ST_COMP);
                if (!bind_args(s, p, p->cs, ST_COMP)) { g_n_skip_disp++; break; }
                if (x->b) {   /* r157 (02-1): mem_buf nil a dispatch indirecto, excepcion Metal */
                    id<MTLBuffer> ab = mem_buf(x->b->mem);
                    if (!ab) { RED1("indirect dispatch: argument buffer has no Metal buffer"); g_n_skip_disp++; break; }
                    [s->ce dispatchThreadgroupsWithIndirectBuffer:ab indirectBufferOffset:x->b->off + x->o threadsPerThreadgroup:p->wg];
                }
                else [s->ce dispatchThreadgroups:MTLSizeMake(x->x, x->y, x->z) threadsPerThreadgroup:p->wg];
                g_n_disp++;
                break;
            }
            case C_DYN: {
                const c_dyn *x = c;
                if (x->what == 0) { memcpy(s->blend, x->v, sizeof s->blend); s->have_blend = 1; }
                else if (x->what == 1) { memcpy(s->bias, x->v, sizeof s->bias); s->have_bias = 1; }
                else { s->db[0] = x->v[0]; s->db[1] = x->v[1]; s->have_db = 1; }
                s->d_dirty = 1; break;
            }
            case C_DRAWIND: {
                const c_drawind *x = c;
                if (!x->count) break;
                if (s->pipe && s->pipe->input_points) { RED1("indirect tessellation draw not implemented"); break; }
                if (s->pipe && s->pipe->geom) { RED1("indirect geometry draw not implemented"); break; }
                if (!pre_draw(s)) break;
                if (!handle_kind_is(x->b, HK_BUFFER) || !handle_kind_is(x->b->mem, HK_MEMORY)) { RED1("indirect draw: the buffer has no live bound memory"); break; }   /* r222 (02-4) */
                /* r45: offset/count/stride guardados al grabar sin
                 * revalidar: fan_indirect los lee en CPU (memcpy desde
                 * contents+off+o+i*stride) y el camino normal los pasa
                 * como indirectBufferOffset; fuera del buffer/memoria
                 * era lectura host fuera o excepción Metal. */
                { uint64_t cmd = x->indexed ? sizeof(VkDrawIndexedIndirectCommand) : sizeof(VkDrawIndirectCommand);
                  uint64_t base = x->b->off, memsz = x->b->mem->size;
                  if (x->o > x->b->size || cmd > x->b->size - x->o ||
                      (x->count > 1 && x->stride < cmd) ||
                      base > memsz || x->o > memsz - base || cmd > memsz - base - x->o ||
                      (x->count > 1 && (uint64_t)(x->count - 1) > (memsz - base - x->o - cmd) / x->stride)) {
                      RED1("indirect draw arguments outside their buffer (off %llu count %u stride %u)", (unsigned long long)x->o, x->count, x->stride); break; } }
                if (x->indexed && !buf_range_ok(s->ib, s->ibo, s->isz)) { RED1("index buffer not bound or offset outside it"); break; }   /* r46 */
                if (((x->b->off + x->o) & 3) || (x->count > 1 && x->stride & 3) || (x->indexed && (s->ib->off + s->ibo) % s->isz)) { RED1("indirect draw offset/stride or index offset not aligned"); break; }   /* r59: indirectBufferOffset/indexBufferOffset crudos */
                int fan = 0; MTLPrimitiveType prim = draw_prim(s, &fan);
                if (fan) { fan_indirect(s, x); break; }
                if (x->indexed && restart_list(s, prim, fan)) {   /* r62: ver restart_spans */
                    split_submit(s);
                    id<MTLBuffer> abuf = mem_buf(x->b->mem);   /* r156 (02-3) */
                    if (!abuf) { RED1("indirect restart draw: argument buffer has no Metal buffer"); break; }
                    const uint8_t *args = (const uint8_t *)abuf.contents + x->b->off + x->o;
                    if (pre_draw(s)) for (uint32_t i = 0; i < x->count; i++) {
                        VkDrawIndexedIndirectCommand v;
                        memcpy(&v, args + (size_t)i * x->stride, sizeof v);
                        if (!v.indexCount || !v.instanceCount) continue;
                        if (!buf_range_ok(s->ib, s->ibo + (uint64_t)v.firstIndex * s->isz, (uint64_t)v.indexCount * s->isz)) continue;
                        restart_spans(s, prim, v.indexCount, v.firstIndex, v.vertexOffset, v.instanceCount, v.firstInstance);
                        g_n_draw++;
                    }
                    break;
                }
                id<MTLBuffer> ab = mem_buf(x->b->mem);
                /* r157 (02-1): idem en el draw indirecto normal y su
                 * index buffer (el camino restart ya guardaba, r156). */
                id<MTLBuffer> ibm = x->indexed ? mem_buf(s->ib->mem) : nil;
                if (!ab || (x->indexed && !ibm)) { RED1("indirect draw: argument or index buffer has no Metal buffer"); break; }
                for (uint32_t i = 0; i < x->count; i++) {
                    NSUInteger ao = x->b->off + x->o + (NSUInteger)i * x->stride;
                    if (x->indexed) [s->re drawIndexedPrimitives:prim indexType:s->it indexBuffer:ibm indexBufferOffset:s->ib->off + s->ibo indirectBuffer:ab indirectBufferOffset:ao];
                    else [s->re drawPrimitives:prim indirectBuffer:ab indirectBufferOffset:ao];
                    g_n_draw++;
                }
                break;
            }
            case C_FILL: {   // Metal fills bytes: a 4-byte pattern whose bytes differ is copied from a buffer filled with it
                const c_fill *x = c; VkBuffer b = x->dst;
                if (!handle_kind_is(b, HK_BUFFER) || !handle_kind_is(b->mem, HK_MEMORY)) { RED1("a filled buffer has no live bound memory"); break; }   /* r222 (02-4) */
                /* r46: off/size guardados sin validar (vkCmdUpdateBuffer
                 * sí): off > size con WHOLE_SIZE envolvía a un n enorme
                 * que dimensionaba la allocación y el bucle de patrón. */
                if (x->off > b->size || (x->size != VK_WHOLE_SIZE && x->size > b->size - x->off)) { RED1("fill outside its buffer"); break; }
                VkDeviceSize n = x->size == VK_WHOLE_SIZE ? (b->size - x->off) & ~(VkDeviceSize)3 : x->size;
                if (!n) break;
                if (!buf_range_ok(b, x->off, n)) { RED1("fill outside its memory"); break; }
                id<MTLBlitCommandEncoder> be = blit(s, h->op); id<MTLBuffer> db = mem_buf(b->mem); uint8_t b0 = x->data & 0xFF;
                /* r156 (02-1): destino sin MTLBuffer pasado a
                 * fillBuffer/copy, y el staging del patron era
                 * proporcional a n sin comprobar nil: n mayor que
                 * maxBufferLength daba t nil y w[i] escribia en
                 * NULL. Staging fijo de 64 KiB por tramos, mismo
                 * resultado y orden. */
                if (!db) { RED1("fill destination has no Metal buffer"); break; }
                if (x->data == b0 * 0x01010101u) [be fillBuffer:db range:NSMakeRange(b->off + x->off, n) value:b0];
                else {
                    VkDeviceSize chunk = n < 65536 ? n : 65536;
                    id<MTLBuffer> t = [g_dev newBufferWithLength:chunk options:MTLResourceStorageModeShared];
                    if (!t) { RED1("cannot make a staging buffer for a pattern fill"); break; }
                    uint32_t *w = t.contents;
                    for (VkDeviceSize i = 0; i < chunk / 4; i++) w[i] = x->data;
                    for (VkDeviceSize at = 0; at < n; at += chunk) {
                        VkDeviceSize m = n - at < chunk ? n - at : chunk;
                        [be copyFromBuffer:t sourceOffset:0 toBuffer:db destinationOffset:b->off + x->off + at size:m];
                    }
                }
                g_n_copy++;
                break;
            }
            case C_UPDATE: {   // the recorded bytes, copied in submission order from a staging slab (or dedicated buffer for huge updates)
                const c_update *x = c; uint32_t usize = x->size;   /* r181 (02-8): x->size releido en rango, guarda, staging, RED, memcpy y blit */
                if (!buf_range_ok(x->dst, x->off, usize)) { RED1("an updated buffer has no bound memory or the range left it"); break; }   /* r46: re-bindeado a memoria menor tras grabar */
                if (!usize) break;
                NSUInteger soff = 0;
                id<MTLBuffer> t = usize <= 65536 ? vk_arena_alloc(s->sq->v, usize, &soff) : [g_dev newBufferWithLength:usize options:MTLResourceStorageModeShared];
                if (!t) { RED1("cannot make a buffer for the %u bytes of a buffer update", usize); break; }
                id<MTLBuffer> db = mem_buf(x->dst->mem);   /* r157 (02-2): mem_buf nil a copyFromBuffer:toBuffer:nil */
                if (!db) { RED1("an updated buffer has no Metal buffer"); break; }
                memcpy((uint8_t *)t.contents + soff, x->data, usize);   /* r181 (02-8) */
                [blit(s, h->op) copyFromBuffer:t sourceOffset:soff toBuffer:db destinationOffset:x->dst->off + x->off size:usize];
                g_n_copy++;
                break;
            }
            case C_RESOLVE: resolve_image(s, c); break;
            case C_BLIT: blit_image(s, c); break;
            case C_CLEARA: clear_attachments(s, c); break;
            case C_BARRIER: split_for_transfer(s); break;
            case C_EV: { const c_ev *x = c; if (handle_kind_is(x->e, HK_EVENT)) atomic_store(&x->e->val, x->set ? s->sq->v : FENCE_NONE); break; }   /* r46: evento nulo guardado; r222 (02-5): o destruido */
            case C_EVWAIT: {   /* r108 (02-9): espera ignorada en la cola serial, pero un evento nunca senalado (ni en la cola ni por el host) se ve en el log */
                const c_evwait *x = c;
                for (uint32_t i = 0; i < x->n; i++)
                    if (handle_kind_is(x->e[i], HK_EVENT) && atomic_load(&x->e[i]->val) == FENCE_NONE) RED1("vkCmdWaitEvents on an event that was never set: the wait does not stop the queue");   /* r222 (02-5) */
                break;
            }
            case C_EXEC: {   // inside the primary's render pass, if it is in one
                const c_exec *x = c;
                if (depth >= 4) { RED1("vkCmdExecuteCommands nested past 4: skipped (a command buffer executing itself recursed without bound)"); break; }   /* r47 */
                clear_replayed_pushes(s->set); clear_replayed_pushes(s->cset);
                s->res_dirty = ~0u;
                for (uint32_t i = 0; i < x->n; i++) if (x->cb[i] && cb_is_live(x->cb[i])) {   /* r222 (02-5): secundario grabado y liberado antes del submit: cb->buf/n */
                    replay_ops(s, x->cb[i], depth + 1);
                    clear_replayed_pushes(s->set); clear_replayed_pushes(s->cset);
                    s->res_dirty = ~0u;
                }
                break;
            }
            case C_QCOPY: copy_queries(s, c); break;
            case C_VB: {
                const c_vb *x = c;
                for (uint32_t i = 0; i < x->n; i++) {
                    uint32_t k = x->first + i;
                    VkBuffer vb = handle_kind_is(x->b[i], HK_BUFFER) ? x->b[i] : NULL;   /* r222 (02-2): vertex buffer grabado y destruido */
                    int changed = s->vb[k] != vb || s->vbo[k] != x->o[i];
                    s->vb[k] = vb; s->vbo[k] = x->o[i];
                    if (x->smask >> i & 1) {
                        if (!(s->vb_smask >> k & 1) || s->vbs[k] != x->s[i]) changed = 1;
                        s->vbs[k] = x->s[i]; s->vb_smask |= 1u << k;
                    }
                    if (changed) s->vb_dirty |= 1u << k;
                }
                break;
            }
            case C_VPC: {
                const c_vp *x = c; memcpy(s->vp + x->first, x->v, x->n * sizeof *x->v);
                s->have_vp |= ((1u << x->n) - 1) << x->first; s->vp_n = x->n; s->vp_dirty = 1; break;
            }
            case C_SCC: {
                const c_sc *x = c; memcpy(s->sc + x->first, x->r, x->n * sizeof *x->r);
                s->have_sc |= ((1u << x->n) - 1) << x->first; s->sc_n = x->n; s->sc_dirty = 1; break;
            }
            case C_EDS: {
                const c_eds *x = c;
                switch (x->what) {
                    case EDS_CULL: s->cull = x->a; s->have_cull = 1; s->eds_dirty = 1; break;
                    case EDS_WIND: s->wind = (VkFrontFace)x->a == VK_FRONT_FACE_CLOCKWISE ? MTLWindingClockwise : MTLWindingCounterClockwise; s->have_wind = 1; s->eds_dirty = 1; break;
                    case EDS_PRIM: s->dyn_prim = prim_of((VkPrimitiveTopology)x->a, &s->dyn_fan); s->have_prim = 1; break;
                    case EDS_DTEST: s->dtest = x->a != 0; s->have_dtest = 1; s->s_dirty = 1; break;
                    case EDS_DWRITE: s->dwrite = x->a != 0; s->have_dwrite = 1; s->s_dirty = 1; break;
                    case EDS_DCMP: if (x->a <= VK_COMPARE_OP_ALWAYS) { s->dcmp = (MTLCompareFunction)x->a; s->have_dcmp = 1; s->s_dirty = 1; } break;
                    case EDS_DB_EN: s->db_en = x->a != 0; s->have_db_en = 1; break;
                    case EDS_DISCARD: s->discard = x->a != 0; s->have_discard = 1; break;   /* r64 */
                    case EDS_BIAS_EN: s->bias_en = x->a != 0; s->have_bias_en = 1; s->d_dirty = 1; break;
                    case EDS_RESTART: s->restart = x->a != 0; s->have_restart = 1; break;
                    case EDS_STEST: s->stest = x->a != 0; s->have_stest = 1; s->s_dirty = 1; break;
                    case EDS_SOP:
                        if (x->b <= VK_STENCIL_OP_DECREMENT_AND_WRAP && x->c <= VK_STENCIL_OP_DECREMENT_AND_WRAP &&
                            x->d <= VK_STENCIL_OP_DECREMENT_AND_WRAP && x->e <= VK_COMPARE_OP_ALWAYS) {
                            if (x->a & VK_STENCIL_FACE_FRONT_BIT) { s->sop[0].failOp = (VkStencilOp)x->b; s->sop[0].passOp = (VkStencilOp)x->c; s->sop[0].depthFailOp = (VkStencilOp)x->d; s->sop[0].compareOp = (VkCompareOp)x->e; s->have_sop[0] = 1; }
                            if (x->a & VK_STENCIL_FACE_BACK_BIT) { s->sop[1].failOp = (VkStencilOp)x->b; s->sop[1].passOp = (VkStencilOp)x->c; s->sop[1].depthFailOp = (VkStencilOp)x->d; s->sop[1].compareOp = (VkCompareOp)x->e; s->have_sop[1] = 1; }
                            s->s_dirty = 1;
                        }
                        break;
                }
                break;
            }
            case C_IB: { const c_ib *x = c; s->ib = handle_kind_is(x->b, HK_BUFFER) ? x->b : NULL; s->ibo = x->o;   /* r222 (02-2): index buffer grabado y destruido */ s->it = x->t == VK_INDEX_TYPE_UINT32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16; s->isz = x->t == VK_INDEX_TYPE_UINT32 ? 4 : 2; break; }
            case C_VP: {
                const c_vp *x = c; memcpy(s->vp + x->first, x->v, x->n * sizeof *x->v);
                s->have_vp |= ((1u << x->n) - 1) << x->first; s->vp_dirty = 1; break;
            }
            case C_SC: {
                const c_sc *x = c; memcpy(s->sc + x->first, x->r, x->n * sizeof *x->r);
                s->have_sc |= ((1u << x->n) - 1) << x->first; s->sc_dirty = 1; break;
            }
            case C_DRAWI: {
                const c_drawi *x = c;
                /* r46: first/count guardados + offset del index buffer sin
                 * revalidar contra buffer/memoria (normal, fan, tess y
                 * geom leen los índices de ahí). */
                if (x->count && x->inst && !buf_range_ok(s->ib, s->ibo + (uint64_t)x->first * s->isz, (uint64_t)x->count * s->isz)) { RED1("indexed draw outside its index buffer"); break; }
                if (x->count && x->inst && s->ib && (s->ib->off + s->ibo) % s->isz) { RED1("index buffer offset not %u-aligned", s->isz); break; }   /* r59 */
                if (s->pipe && s->pipe->input_points) { tess_draw(s, x->count, x->inst, x->first, x->voff, x->first_inst, 1); break; }
                if (s->pipe && s->pipe->geom) { geom_draw(s, x->count, x->inst, x->first, x->voff, x->first_inst, 1); break; }
                if (!x->count || !x->inst || !s->pipe) break;   /* r62: draw_prim desreferencia pipe; antes pre_draw lo cortaba */
                if (!s->ib || !s->ib->mem) { RED1("index buffer not bound"); break; }
                int fan = 0; MTLPrimitiveType prim = draw_prim(s, &fan);
                if (restart_list(s, prim, fan)) {   /* r62: ver restart_spans */
                    split_submit(s);
                    if (pre_draw(s)) { restart_spans(s, prim, x->count, x->first, x->voff, x->inst, x->first_inst); g_n_draw++; }
                    break;
                }
                if (!pre_draw(s)) break;
                if (fan) { fan_indexed(s, x); g_n_draw++; break; }
                { id<MTLBuffer> ibm = mem_buf(s->ib->mem);   /* r157 (02-1): idem en el draw indexado directo */
                  if (!ibm) { RED1("index buffer has no Metal buffer"); break; }
                  [s->re drawIndexedPrimitives:prim indexCount:x->count indexType:s->it indexBuffer:ibm
                             indexBufferOffset:s->ib->off + s->ibo + (VkDeviceSize)x->first * s->isz instanceCount:x->inst baseVertex:x->voff baseInstance:x->first_inst]; }
                g_n_draw++;
                break;
            }
            case C_COPYB: {
                const c_copyb *x = c; if (!handle_kind_is(x->src, HK_BUFFER) || !handle_kind_is(x->dst, HK_BUFFER) || !handle_kind_is(x->src->mem, HK_MEMORY) || !handle_kind_is(x->dst->mem, HK_MEMORY)) { RED1("a copied buffer has no live bound memory"); break; }   /* r222 (02-4) */
                id<MTLBlitCommandEncoder> be = blit(s, h->op); id<MTLBuffer> sb = mem_buf(x->src->mem), db = mem_buf(x->dst->mem);
                if (!sb || !db) { RED1("a copied buffer has no Metal buffer"); break; }   /* r157 (02-2) */
                for (uint32_t i = 0; i < x->n; i++) {
                    if (!x->r[i].size || !buf_range_ok(x->src, x->r[i].srcOffset, x->r[i].size) ||
                        !buf_range_ok(x->dst, x->r[i].dstOffset, x->r[i].size)) { RED1("buffer copy region outside its buffers"); continue; }   /* r46 */
                    uint64_t so = x->src->off + x->r[i].srcOffset, dof = x->dst->off + x->r[i].dstOffset;
                    /* r252 (03-5): mismo MTLBuffer (dos VkBuffer sobre
                     * la misma asignacion) con regiones solapadas y
                     * desplazadas: el blit directo embarra la fuente
                     * aun sin leer. Foto por la arena del serial. */
                    if (sb == db && so != dof && so < dof + x->r[i].size && dof < so + x->r[i].size) {
                        NSUInteger aoff = 0; id<MTLBuffer> stage = vk_arena_alloc(s->sq->v, (size_t)x->r[i].size, &aoff);
                        if (!stage) { RED1("cannot allocate staging buffer for an overlapping buffer copy"); continue; }
                        [be copyFromBuffer:sb sourceOffset:so toBuffer:stage destinationOffset:aoff size:x->r[i].size];
                        [be copyFromBuffer:stage sourceOffset:aoff toBuffer:db destinationOffset:dof size:x->r[i].size];
                    } else
                    [be copyFromBuffer:sb sourceOffset:so toBuffer:db destinationOffset:dof size:x->r[i].size];
                }
                g_n_copy += x->n;
                break;
            }
            case C_COPYB2I: {
                const c_copyb2i *x = c; VkImage im = x->dst; const fmt_t *f = handle_is_image(im) ? im->f : NULL;   /* r222 (02-4) */
                if (!handle_kind_is(x->src, HK_BUFFER) || !handle_kind_is(x->src->mem, HK_MEMORY) || !f || !im->tex) { RED1("the upload buffer has no live bound memory or the image was not created"); break; }
                id<MTLBuffer> sb = mem_buf(x->src->mem);
                if (!sb) { RED1("the upload buffer has no Metal buffer"); break; }   /* r157 (02-2) */
                for (uint32_t i = 0; i < x->n; i++) {
                    const VkBufferImageCopy *r = &x->r[i];
                    NSUInteger bpr, bpi; MTLBlitOption opt;
                    buf_img_layout(f, r, &bpr, &bpi, &opt);
                    if (!img_region_ok(im, r->imageSubresource, r->imageOffset, r->imageExtent) ||
                        !buf_img_ok(x->src, f, r, im->type == VK_IMAGE_TYPE_3D, &bpr, &bpi)) { RED1("buffer-to-image copy region outside its image or buffer"); continue; }   /* r46 */
                    if (f->conv && opt != MTLBlitOptionStencilFromDepthStencil) { conv_b2i(s, sb, x->src->off + r->bufferOffset, im, r, bpr, bpi, opt); continue; }
                    id<MTLBlitCommandEncoder> be = blit(s, h->op);
                    int is3d = im->type == VK_IMAGE_TYPE_3D;
                    /* r258 (03-2): buffer e imagen lineal sobre la
                     * misma asignacion con solape desplazado: el
                     * blit directo pisaba bytes fuente aun sin
                     * leer (la textura lineal vive sobre ese
                     * MTLBuffer). Foto en textura temporal; la
                     * lineal es 2D de una capa y un nivel. */
                    if (lin_buf_alias(x->src, x->src->off + r->bufferOffset, (VkDeviceSize)bpi * r->imageSubresource.layerCount, im) &&
                        r->imageExtent.width && r->imageExtent.height) {
                        id<MTLTexture> stage = stage_tex(im->tex, r->imageExtent.width, r->imageExtent.height, 1);
                        if (!stage) { RED1("cannot allocate staging texture for an aliased buffer-to-image copy"); continue; }
                        [be copyFromBuffer:sb sourceOffset:x->src->off + r->bufferOffset sourceBytesPerRow:bpr sourceBytesPerImage:bpi
                                sourceSize:MTLSizeMake(r->imageExtent.width, r->imageExtent.height, 1) toTexture:stage
                          destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0) options:opt];
                        [be copyFromTexture:stage sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                                 sourceSize:MTLSizeMake(r->imageExtent.width, r->imageExtent.height, 1) toTexture:im->tex
                           destinationSlice:r->imageSubresource.baseArrayLayer destinationLevel:r->imageSubresource.mipLevel
                          destinationOrigin:MTLOriginMake(r->imageOffset.x, r->imageOffset.y, 0)];
                        continue;
                    }
                    for (uint32_t l = 0; l < (is3d ? 1 : r->imageSubresource.layerCount); l++)
                        [be copyFromBuffer:sb sourceOffset:x->src->off + r->bufferOffset + l * bpi sourceBytesPerRow:bpr sourceBytesPerImage:is3d || im->layers > 1 ? bpi : 0
                                sourceSize:MTLSizeMake(r->imageExtent.width, r->imageExtent.height, is3d ? r->imageExtent.depth : 1) toTexture:im->tex
                          destinationSlice:is3d ? 0 : r->imageSubresource.baseArrayLayer + l destinationLevel:r->imageSubresource.mipLevel
                         destinationOrigin:MTLOriginMake(r->imageOffset.x, r->imageOffset.y, is3d ? r->imageOffset.z : 0) options:opt];
                }
                g_n_copy += x->n;
                break;
            }
            case C_DRAW: {
                const c_draw *x = c;
                if (s->pipe && s->pipe->input_points) { tess_draw(s, x->count, x->inst, x->first, 0, x->first_inst, 0); break; }
                if (s->pipe && s->pipe->geom) { geom_draw(s, x->count, x->inst, x->first, 0, x->first_inst, 0); break; }
                if (!x->count || !x->inst || !pre_draw(s)) break;
                int fan = 0; MTLPrimitiveType prim = draw_prim(s, &fan);
                if (fan) { fan_arrays(s, x); g_n_draw++; break; }
                [s->re drawPrimitives:prim vertexStart:x->first vertexCount:x->count instanceCount:x->inst baseInstance:x->first_inst];
                g_n_draw++;
                break;
            }
            case C_PUSH: {
                const c_push *x = c;
                const VkShaderStageFlags stages[ST_COUNT] = {VK_SHADER_STAGE_VERTEX_BIT, VK_SHADER_STAGE_FRAGMENT_BIT, VK_SHADER_STAGE_COMPUTE_BIT,
                    VK_SHADER_STAGE_VERTEX_BIT, VK_SHADER_STAGE_TESSELLATION_CONTROL_BIT, VK_SHADER_STAGE_TESSELLATION_EVALUATION_BIT, VK_SHADER_STAGE_GEOMETRY_BIT};
                for (int st = 0; st < ST_COUNT; st++) if (x->stages & stages[st]) {
                    memcpy(s->pc[st] + x->off, x->data, x->size);
                    s->pc_dirty |= 1u << st;
                }
                break;
            }
            case C_COPYI: {
                const c_copyi *x = c; VkImage a = x->src, b = x->dst;
                if (!handle_is_image(a) || !handle_is_image(b) || !a->tex || !b->tex) { RED1("a copied image was not created or was destroyed"); break; }   /* r222 (02-4) */
                if (a->tex.pixelFormat != b->tex.pixelFormat) { RED1("image copy between different formats (%d → %d) not implemented", a->fmt, b->fmt); break; }
                id<MTLBlitCommandEncoder> be = blit(s, h->op);
                for (uint32_t i = 0; i < x->n; i++) {
                    const VkImageCopy *r = &x->r[i]; int a3 = a->type == VK_IMAGE_TYPE_3D, b3 = b->type == VK_IMAGE_TYPE_3D;
                    VkImageSubresourceLayers dsub = r->dstSubresource; dsub.layerCount = r->srcSubresource.layerCount;
                    /* r197 (02-5): el layerCount destino se pisaba
                     * con el origen, el aspectMask no se miraba y
                     * en 2D un extent.depth > 1 o z != 0 copiaba
                     * una sola capa en silencio. */
                    if (r->dstSubresource.layerCount != r->srcSubresource.layerCount ||
                        !r->srcSubresource.aspectMask || r->srcSubresource.aspectMask != r->dstSubresource.aspectMask ||
                        (r->srcSubresource.aspectMask & ~(VK_IMAGE_ASPECT_COLOR_BIT | VK_IMAGE_ASPECT_DEPTH_BIT | VK_IMAGE_ASPECT_STENCIL_BIT)) ||
                        (!a3 && (r->srcOffset.z || r->extent.depth != 1)) || (!b3 && (r->dstOffset.z || r->extent.depth != 1)) ||
                        !img_region_ok(a, r->srcSubresource, r->srcOffset, r->extent) ||
                        !img_region_ok(b, dsub, r->dstOffset, r->extent)) { RED1("image copy region outside its images"); continue; }   /* r46 */
                    uint32_t nl = a3 ? 1 : r->srcSubresource.layerCount;
                    /* r255 (03-1): idem blit, foto array de todas las
                     * capas de la region antes de escribir ninguna
                     * (r252 stageaba capa a capa en secuencia). */
                    if ((a->tex == b->tex || lin_img_alias(a, b)) && r->extent.depth == 1 && r->extent.width && r->extent.height) {   /* r258 (03-1) */
                        id<MTLTexture> stage = stage_tex(a->tex, r->extent.width, r->extent.height, nl);
                        if (!stage) { RED1("cannot allocate staging texture for a same-image copy"); continue; }
                        for (uint32_t l = 0; l < nl; l++)
                            [be copyFromTexture:a->tex sourceSlice:a3 ? 0 : r->srcSubresource.baseArrayLayer + l sourceLevel:r->srcSubresource.mipLevel
                                   sourceOrigin:MTLOriginMake(r->srcOffset.x, r->srcOffset.y, a3 ? r->srcOffset.z : 0)
                                     sourceSize:MTLSizeMake(r->extent.width, r->extent.height, 1) toTexture:stage
                               destinationSlice:nl > 1 ? l : 0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                        for (uint32_t l = 0; l < nl; l++)
                            [be copyFromTexture:stage sourceSlice:nl > 1 ? l : 0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                                     sourceSize:MTLSizeMake(r->extent.width, r->extent.height, 1) toTexture:b->tex
                               destinationSlice:b3 ? 0 : r->dstSubresource.baseArrayLayer + l destinationLevel:r->dstSubresource.mipLevel
                              destinationOrigin:MTLOriginMake(r->dstOffset.x, r->dstOffset.y, b3 ? r->dstOffset.z : 0)];
                        continue;
                    }
                    for (uint32_t l = 0; l < nl; l++) {
                        [be copyFromTexture:a->tex sourceSlice:a3 ? 0 : r->srcSubresource.baseArrayLayer + l sourceLevel:r->srcSubresource.mipLevel
                               sourceOrigin:MTLOriginMake(r->srcOffset.x, r->srcOffset.y, a3 ? r->srcOffset.z : 0)
                                 sourceSize:MTLSizeMake(r->extent.width, r->extent.height, a3 ? r->extent.depth : 1) toTexture:b->tex
                           destinationSlice:b3 ? 0 : r->dstSubresource.baseArrayLayer + l destinationLevel:r->dstSubresource.mipLevel
                          destinationOrigin:MTLOriginMake(r->dstOffset.x, r->dstOffset.y, b3 ? r->dstOffset.z : 0)];
                    }
                }
                g_n_copy += x->n;
                break;
            }
            case C_COPYI2B: {   // read-back into a buffer (shared storage: the CPU sees it once the submit's fence has signalled)
                const c_copyi2b *x = c; VkImage im = x->src; const fmt_t *f = handle_is_image(im) ? im->f : NULL;   /* r222 (02-4) */
                if (!handle_kind_is(x->dst, HK_BUFFER) || !handle_kind_is(x->dst->mem, HK_MEMORY) || !f || !im->tex) { RED1("the readback buffer has no live bound memory or the image was not created"); break; }
                id<MTLBuffer> db = mem_buf(x->dst->mem);
                if (!db) { RED1("the readback buffer has no Metal buffer"); break; }   /* r157 (02-2) */
                for (uint32_t i = 0; i < x->n; i++) {
                    const VkBufferImageCopy *r = &x->r[i]; int is3d = im->type == VK_IMAGE_TYPE_3D;
                    NSUInteger bpr, bpi; MTLBlitOption opt;
                    buf_img_layout(f, r, &bpr, &bpi, &opt);
                    if (!img_region_ok(im, r->imageSubresource, r->imageOffset, r->imageExtent) ||
                        !buf_img_ok(x->dst, f, r, is3d, &bpr, &bpi)) { RED1("image-to-buffer copy region outside its image or buffer"); continue; }   /* r46 */
                    if (f->conv && opt != MTLBlitOptionStencilFromDepthStencil) { conv_i2b(s, im, db, x->dst->off + r->bufferOffset, r, bpr, bpi, opt); continue; }
                    id<MTLBlitCommandEncoder> be = blit(s, h->op);
                    /* r258 (03-2): idem imagen lineal -> buffer
                     * sobre la misma asignacion: foto temporal
                     * antes de escribir el buffer destino. */
                    if (lin_buf_alias(x->dst, x->dst->off + r->bufferOffset, (VkDeviceSize)bpi * r->imageSubresource.layerCount, im) &&
                        r->imageExtent.width && r->imageExtent.height) {
                        id<MTLTexture> stage = stage_tex(im->tex, r->imageExtent.width, r->imageExtent.height, 1);
                        if (!stage) { RED1("cannot allocate staging texture for an aliased image-to-buffer copy"); continue; }
                        [be copyFromTexture:im->tex sourceSlice:r->imageSubresource.baseArrayLayer sourceLevel:r->imageSubresource.mipLevel
                               sourceOrigin:MTLOriginMake(r->imageOffset.x, r->imageOffset.y, 0)
                                 sourceSize:MTLSizeMake(r->imageExtent.width, r->imageExtent.height, 1)
                                   toTexture:stage destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                        [be copyFromTexture:stage sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                                 sourceSize:MTLSizeMake(r->imageExtent.width, r->imageExtent.height, 1)
                                   toBuffer:db destinationOffset:x->dst->off + r->bufferOffset destinationBytesPerRow:bpr destinationBytesPerImage:bpi options:opt];
                        continue;
                    }
                    for (uint32_t l = 0; l < (is3d ? 1 : r->imageSubresource.layerCount); l++)
                        [be copyFromTexture:im->tex sourceSlice:is3d ? 0 : r->imageSubresource.baseArrayLayer + l sourceLevel:r->imageSubresource.mipLevel
                               sourceOrigin:MTLOriginMake(r->imageOffset.x, r->imageOffset.y, is3d ? r->imageOffset.z : 0)
                                 sourceSize:MTLSizeMake(r->imageExtent.width, r->imageExtent.height, is3d ? r->imageExtent.depth : 1)
                                   toBuffer:db destinationOffset:x->dst->off + r->bufferOffset + l * bpi destinationBytesPerRow:bpr destinationBytesPerImage:bpi options:opt];
                }
                g_n_copy += x->n;
                break;
            }
            case C_QRESET: { const c_query *x = c; if (handle_kind_is(x->q, HK_QUERY)) for (uint32_t i = 0; i < x->n && x->first < x->q->n && i < x->q->n - x->first; i++) x->q->ticket[x->first + i] = FENCE_NONE; break; }   /* r47: pool nulo guardado; first+i envolvía; r222 (02-5): o destruido */
            case C_QTS: write_timestamp(s, c); break;
            case C_QBEGIN: {
                const c_query *x = c; subq_t *q = s->sq;
                if (!s->re && s->cut) resume_rp(s);
                if (!handle_kind_is(x->q, HK_QUERY)) { RED1("occlusion query with no live pool"); break; }   /* r47; r222 (02-5) */
                if (x->q->type != VK_QUERY_TYPE_OCCLUSION) { RED1("query type %d not implemented", x->q->type); break; }
                if (!q->vis || x->first >= x->q->n) { RED1("occlusion query past its pool"); break; }
                /* r109 (02-8, sospecha): Metal cuenta un offset de
                 * visibilidad por encoder; sustituir la activa dejaba
                 * la primera sin resultado para siempre. */
                if (s->aq) { RED1("occlusion query begun while another is active: not started"); break; }
                s->aq = x->q; s->aq_first = x->first; x->q->ticket[x->first] = FENCE_NONE;
                /* r244 (03-1): si QW_START no se anota por OOM, el
                 * conteo QW_OCC sumaba sobre el valor viejo (o el
                 * viejo quedaba disponible al cerrar). Cero ya, y
                 * occ_start suma sobre cero. */
                if (!query_record(q, x->q, x->first, 0, QW_START)) x->q->val[x->first] = 0;
                occ_start(s);
                break;
            }
            case C_STENCIL: { const c_stencil *x = c; if (x->faces & VK_STENCIL_FACE_FRONT_BIT) s->sdyn[x->what][0] = x->v; if (x->faces & VK_STENCIL_FACE_BACK_BIT) s->sdyn[x->what][1] = x->v;
                              s->sdyn_set[x->what] = 1; s->s_dirty = 1; break; }
            case C_CLEARI: {   // an image cleared outside a render pass (Super Mario 3D All-Stars' Super Mario 64 clears its depth buffer so): a pass per level and layer/depth plane that only clears
                const c_cleari *x = c; VkImage im = x->im;
                if (!handle_is_image(im) || !im->tex) { RED1("a cleared image was not created or was destroyed"); break; }   /* r222 (02-4) */
                if (s->re) { end_rp(s, 0); s->cut = 1; }
                end_blit(s); end_comp(s);
                int is3d = im->type == VK_IMAGE_TYPE_3D;
                for (uint32_t i = 0; i < x->n; i++) {
                    const VkImageSubresourceRange *r = &x->r[i];
                    if (r->baseMipLevel >= im->mips) continue;
                    uint32_t rem_m = im->mips - r->baseMipLevel;
                    uint32_t nm = r->levelCount == VK_REMAINING_MIP_LEVELS ? rem_m : umin(r->levelCount, rem_m);
                    uint32_t nl_arr = 0;
                    if (!is3d) {
                        if (r->baseArrayLayer >= im->layers) continue;
                        uint32_t rem_l = im->layers - r->baseArrayLayer;
                        nl_arr = r->layerCount == VK_REMAINING_ARRAY_LAYERS ? rem_l : umin(r->layerCount, rem_l);
                    }
                    for (uint32_t m = 0; m < nm; m++) {
                        uint32_t level = r->baseMipLevel + m;
                        uint32_t nl = is3d ? mip_dim(im->d, level) : nl_arr;
                        for (uint32_t l = 0; l < nl; l++) {
                            MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
                            if (!x->ds) {
                                MTLRenderPassColorAttachmentDescriptor *a = d.colorAttachments[0]; a.texture = im->tex; a.level = level;
                                if (is3d) { a.slice = 0; a.depthPlane = l; } else a.slice = r->baseArrayLayer + l;
                                a.loadAction = MTLLoadActionClear; a.storeAction = MTLStoreActionStore;
                                a.clearColor = fmt_clear_color(im->f, &x->v.color);
                            } else {
                                if (fmt_has_depth(im->f) && (r->aspectMask & VK_IMAGE_ASPECT_DEPTH_BIT)) {
                                    MTLRenderPassDepthAttachmentDescriptor *a = d.depthAttachment; a.texture = im->tex; a.level = level;
                                    if (is3d) { a.slice = 0; a.depthPlane = l; } else a.slice = r->baseArrayLayer + l;
                                    a.loadAction = MTLLoadActionClear; a.storeAction = MTLStoreActionStore; a.clearDepth = clear_depth_of(x->v.depthStencil.depth);   /* r57 */
                                }
                                if (fmt_has_stencil(im->f) && (r->aspectMask & VK_IMAGE_ASPECT_STENCIL_BIT)) {
                                    MTLRenderPassStencilAttachmentDescriptor *a = d.stencilAttachment; a.texture = im->tex; a.level = level;
                                    if (is3d) { a.slice = 0; a.depthPlane = l; } else a.slice = r->baseArrayLayer + l;
                                    a.loadAction = MTLLoadActionClear; a.storeAction = MTLStoreActionStore; a.clearStencil = x->v.depthStencil.stencil;
                                }
                                if (!d.depthAttachment.texture && !d.stencilAttachment.texture) continue;
                            }
                            [[s->cb renderCommandEncoderWithDescriptor:d] endEncoding];
                        }
                    }
                }
                break;
            }
            case C_QEND: {
                const c_query *x = c;
                /* r109 (02-8): cerrar solo la query nombrada */
                if (s->aq && handle_kind_is(s->aq, HK_QUERY) && x->q == s->aq && x->first == s->aq_first) {   /* r222 (02-5) */
                    s->aq->ticket[s->aq_first] = s->sq->v;
                    s->aq = NULL;
                    if (s->re) [s->re setVisibilityResultMode:MTLVisibilityResultModeDisabled offset:0];
                } else RED1("vkCmdEndQuery for a query that is not the active one");
                break;
            }
            default: RED8("unknown command %u in the command buffer", h->op); o = cb->n; break;
        }
    }
    s->cmd = prev_cmd; s->cmd_end = prev_end;
}
static void replay(rs_t *s, VkCommandBuffer cb) {
    if (!cb) return;   /* r100: as count_ops */
    replay_ops(s, cb, 0);
    if (s->aq) { RED1("occlusion query not ended when the command buffer ended"); s->aq = NULL; }   /* r229 (02-7): como el render pass sin cerrar; el ticket quedaba FENCE_NONE sin decirlo */
    if (s->re || s->cut) { RED1("render pass not ended when the command buffer ended"); end_rp(s, 1); s->cut = 0; }
    end_blit(s); end_comp(s);
    free(s->fj); s->fj = NULL; s->nfj = s->fjcap = 0; s->fan_out = nil;
}
// Per command buffer, before it is replayed: occlusion queries begun, encoders a query may span (a pass, or what splits a pass's encoder), and timestamp markers, secondary buffers included
static void count_ops(VkCommandBuffer c, uint32_t *cap, uint32_t *nsplit, uint32_t *nts, int depth) {
    if (!c) return;   /* r100: a null command buffer in a submit (host_scan_cb already skipped it) crashed here / in replay */
    for (size_t o = 0; o < c->n; o += ((const chdr *)(c->buf + o))->size) {
        const chdr *h = (const chdr *)(c->buf + o); uint32_t op = h->op;
        *cap += op == C_QBEGIN;
        *nts += op == C_QTS;
        *nsplit += op == C_BRP || op == C_BREND || op == C_COPYB || op == C_COPYB2I || op == C_COPYI || op == C_COPYI2B || op == C_CLEARI || op == C_DISPATCH ||
                   op == C_FILL || op == C_UPDATE || op == C_RESOLVE || op == C_BLIT || op == C_QCOPY || op == C_QTS || op == C_DRAWIND || op == C_EXEC || op == C_BARRIER || op == C_CLEARA;
        if (op == C_EXEC && depth < 2) { const c_exec *x = (const void *)(h + 1); for (uint32_t i = 0; i < x->n; i++) if (x->cb[i] && cb_is_live(x->cb[i])) count_ops(x->cb[i], cap, nsplit, nts, depth + 1); }   /* r222 (02-5) */
    }
}

// ---------- Queue, fences, semaphores ----------
static int fence_done(VkFence f) { if (!handle_kind_is(f, HK_FENCE)) return 0;   /* r221 (02-7) */ uint64_t v = atomic_load(&f->val);   /* r47 */ return v != FENCE_NONE && atomic_load(&g_done) >= v; }
/* r241 (02-3): señalar una fence ya cumplida (val <= g_done) sin
 * broadcast dejaba al esperante de vkWaitForFences dormido hasta
 * el siguiente submit o el fin de su tramo, que desde r240
 * (02-5) es el aviso de 5 s y luego hasta 1 h (los tramos de
 * 100 ms lo enmascaraban). Todo camino que deja una fence hecha
 * publica y despierta; el store va antes de tomar g_done_mu, el
 * mismo cerrojo bajo el que el esperante escanea y espera. */
static void fence_publish(VkFence f, uint64_t v) {
    atomic_store(&f->val, v);
    if (v <= atomic_load(&g_done)) { pthread_mutex_lock(&g_done_mu); pthread_cond_broadcast(&g_done_cv); pthread_mutex_unlock(&g_done_mu); }
}
static void done_advance(uint64_t v, int failed) {
    pthread_mutex_lock(&g_done_mu);
    if (failed && g_ev && g_ev.signaledValue < v) g_ev.signaledValue = v;   // Metal may complete a failed command buffer without executing encodeSignalEvent:
    if (v > atomic_load(&g_done)) atomic_store(&g_done, v);
    pthread_cond_broadcast(&g_done_cv);
    pthread_mutex_unlock(&g_done_mu);
}
static uint64_t submit_segment(id<MTLCommandBuffer> cb, subq_t *q, VkFence fence, int last) {
    uint64_t v = ++g_ev_val;
    uint32_t ts_from = q->ts_seg_start, ts_count = q->nts - ts_from;
    q->ts_seg_start = q->nts;
    /* r242 (02-1): [g_q commandBuffer] puede dar nil (device
     * perdido/OOM, en vkQueueSubmit o tras un split_submit):
     * encode/handler/commit sobre nil no hacen nada, la fence
     * quedaba con val=v y g_done nunca llegaba a v: el guest
     * esperaba en vkWaitForFences/vkQueueWaitIdle para siempre
     * y el sq final se fugaba. Sin cb no hay trabajo GPU que
     * esperar: queries con el fallback del handler de error,
     * fence publicada y done avanzado como un cb fallido. */
    if (!cb) {
        RED1("no Metal command buffer for submission %llu: segment dropped, fence signalled as failed", (unsigned long long)v);
        if (fence) atomic_store(&fence->val, v);
        uint64_t at = now_ns();
        for (uint32_t i = 0; i < q->nwrites; i++) {
            const query_write *w = &q->writes[i];
            if (!handle_kind_is(w->q, HK_QUERY) || w->idx >= w->q->n) continue;
            if (w->kind == QW_START) w->q->val[w->idx] = 0;
            else if (w->kind == QW_TS || w->kind == QW_TS_FALLBACK) w->q->val[w->idx] = at;
        }
        if (last) { q->vis = nil; q->ts_buf = nil; free(q->writes); free(q); }
        done_advance(v, 1);
        return v;
    }
    [cb encodeSignalEvent:g_ev value:v];
    if (fence) atomic_store(&fence->val, v);
    [cb addCompletedHandler:^(id<MTLCommandBuffer> c) {
        int failed = c.status == MTLCommandBufferStatusError || c.error != nil;
        if (c.error) { vk_gpu_lost_check(c.error); /* r131 (02-9): handler en hilo arbitrario; contador atomico */ static _Atomic int k; if (atomic_load(&k) < 20 && atomic_fetch_add(&k, 1) < 20)   /* r162 (02-4): fetch_add por error para siempre */ LOG("[vk] [RED] command buffer error (submission %llu): %s", (unsigned long long)v, c.error.localizedDescription.UTF8String ?: "no error given"); }   /* r201 (03-3) */
        /* r200 (03-6): el cast de GPUEndTime*1e9 sin cota (NaN/enorme
         * es UB, gemelo GL r193); fuera de rango, el reloj del host
         * como cuando no hay tiempo GPU. */
        double gpu_ns = c.GPUEndTime * 1e9;
        uint64_t at = gpu_ns > 0 && gpu_ns < 18446744073709551616.0 ? (uint64_t)gpu_ns : now_ns();
        const uint64_t *visibility = q->vis.contents;
        NSData *tsd = (q->ts_buf && ts_count) ? [q->ts_buf resolveCounterRange:NSMakeRange(ts_from, ts_count)] : nil;
        const MTLCounterResultTimestamp *tsr = tsd.bytes;
        size_t tsn = tsd.length / sizeof *tsr;
        for (uint32_t i = 0; i < q->nwrites; i++) {
            const query_write *w = &q->writes[i];
            /* r222 (02-5): el pool podia destruirse tras el submit y
             * antes de completar: w->q->val era escritura en memoria
             * liberada en el hilo de completado. */
            if (!handle_kind_is(w->q, HK_QUERY) || w->idx >= w->q->n) continue;
            if (w->kind == QW_TS) {
                uint32_t k = w->slot - ts_from;
                uint64_t raw = (tsr && k < tsn) ? tsr[k].timestamp : MTLCounterErrorValue;
                w->q->val[w->idx] = (raw != MTLCounterErrorValue && raw != 0) ? raw : at;
            } else if (w->kind == QW_TS_FALLBACK) w->q->val[w->idx] = at;
            else if (w->kind == QW_START) w->q->val[w->idx] = 0;
            else if (visibility) w->q->val[w->idx] += visibility[w->slot];   /* r156 (02-2) */
        }
        if (last) { q->vis = nil; q->ts_buf = nil; free(q->writes); free(q); }
        done_advance(v, failed);   // publish completion only after the query writes
    }];
    [cb commit];
    return v;
}

static void split_submit(rs_t *s) {
    if (s->re) { end_rp(s, 0); s->cut = 1; }
    end_blit(s); end_comp(s);
    wait_done(submit_segment(s->cb, s->sq, NULL, 0));
    s->sq->nwrites = 0; s->sq->v = g_ev_val + 1;
    s->cb = [g_q commandBuffer];
}

// Empty submissions and small buffer-only transfers need no Metal command buffer when the queue is idle:
// every VkBuffer is backed by MTLResourceStorageModeShared memory, so executing them under g_qmu preserves
// exact submission order and visibility to subsequent GPU submissions without a GPU round-trip.
enum { HOST_TRANSFER_LIMIT = 1024 * 1024 };
static int host_buf_range(VkBuffer b, VkDeviceSize off, VkDeviceSize sz, uint8_t **ptr_out) {
    if (!handle_kind_is(b, HK_BUFFER) || !handle_kind_is(b->mem, HK_MEMORY)) return 0;   /* r222 (02-4): via host del submit, mismo grabado-destruido */
    id<MTLBuffer> mb = mem_buf(b->mem);
    if (!mb) return 0;
    VkDeviceSize base = b->off + off;
    if (base < b->off || base > mb.length || sz > mb.length - base) return 0;
    void *p = mb.contents;
    if (!p && sz) return 0;
    if (ptr_out) *ptr_out = (uint8_t *)p + base;
    return 1;
}
static int host_scan_cb(VkCommandBuffer cb, int allow_buf, int *has_buf, uint64_t *bytes, int depth) {
    if (!cb) return 1;
    for (size_t o = 0; o < cb->n; o += ((const chdr *)(cb->buf + o))->size) {
        const chdr *h = (const chdr *)(cb->buf + o);
        const void *c = h + 1;
        switch (h->op) {
            case C_BARRIER: break;
            case C_EXEC: {
                if (depth >= 2) return 0;
                const c_exec *x = c;
                for (uint32_t i = 0; i < x->n; i++)
                    if (x->cb[i] && !cb_is_live(x->cb[i])) return 0;   /* r222 (02-5): secundario liberado: al replay, que lo salta */
                    else if (!host_scan_cb(x->cb[i], allow_buf, has_buf, bytes, depth + 1)) return 0;
                break;
            }
            case C_COPYB: {
                if (!allow_buf) return 0;
                const c_copyb *x = c;
                if (!handle_kind_is(x->src, HK_BUFFER) || !handle_kind_is(x->dst, HK_BUFFER)) return 0;   /* r222 (02-4) */
                for (uint32_t i = 0; i < x->n; i++) {
                    VkDeviceSize sz = x->r[i].size;
                    if (sz > HOST_TRANSFER_LIMIT - *bytes) return 0;
                    if (!host_buf_range(x->src, x->r[i].srcOffset, sz, NULL) ||
                        !host_buf_range(x->dst, x->r[i].dstOffset, sz, NULL)) return 0;
                    *bytes += sz;
                }
                *has_buf = 1;
                break;
            }
            case C_FILL: {
                if (!allow_buf) return 0;
                const c_fill *x = c;
                if (!handle_kind_is(x->dst, HK_BUFFER) || x->off > x->dst->size) return 0;   /* r222 (02-4) */
                VkDeviceSize sz = x->size == VK_WHOLE_SIZE ? (x->dst->size - x->off) & ~(VkDeviceSize)3 : x->size;
                if (((x->dst->off + x->off) & 3) || (sz & 3) || sz > HOST_TRANSFER_LIMIT - *bytes) return 0;
                if (!host_buf_range(x->dst, x->off, sz, NULL)) return 0;
                *bytes += sz;
                *has_buf = 1;
                break;
            }
            case C_UPDATE: {
                if (!allow_buf) return 0;
                const c_update *x = c;
                if (!handle_kind_is(x->dst, HK_BUFFER) || x->size > HOST_TRANSFER_LIMIT - *bytes) return 0;   /* r222 (02-4) */
                if (!host_buf_range(x->dst, x->off, x->size, NULL)) return 0;
                *bytes += x->size;
                *has_buf = 1;
                break;
            }
            default: return 0;
        }
    }
    return 1;
}
static void host_exec_cb(VkCommandBuffer cb, int depth) {
    if (!cb) return;
    for (size_t o = 0; o < cb->n; o += ((const chdr *)(cb->buf + o))->size) {
        const chdr *h = (const chdr *)(cb->buf + o);
        const void *c = h + 1;
        switch (h->op) {
            case C_BARRIER: break;
            case C_EXEC: {
                if (depth >= 2) break;
                const c_exec *x = c;
                for (uint32_t i = 0; i < x->n; i++) if (x->cb[i] && cb_is_live(x->cb[i])) host_exec_cb(x->cb[i], depth + 1);   /* r222 (02-5) */
                break;
            }
            case C_COPYB: {
                const c_copyb *x = c;
                for (uint32_t i = 0; i < x->n; i++) {
                    uint8_t *sp = NULL, *dp = NULL;
                    if (x->r[i].size && host_buf_range(x->src, x->r[i].srcOffset, x->r[i].size, &sp) &&
                        host_buf_range(x->dst, x->r[i].dstOffset, x->r[i].size, &dp))
                        memmove(dp, sp, x->r[i].size);
                }
                g_n_copy += x->n;
                break;
            }
            case C_FILL: {
                const c_fill *x = c;
                if (!handle_kind_is(x->dst, HK_BUFFER)) break;   /* r222 (02-4): host_exec sin scan previo que lo cubra todo */
                VkDeviceSize sz = x->size == VK_WHOLE_SIZE ? (x->dst->size - x->off) & ~(VkDeviceSize)3 : x->size;
                if (!sz) break;
                uint8_t *dp = NULL;
                if (host_buf_range(x->dst, x->off, sz, &dp)) {
                    uint8_t b0 = x->data & 0xFF;
                    if (x->data == b0 * 0x01010101u) memset(dp, b0, sz);
                    else { uint32_t *w = (uint32_t *)dp; for (VkDeviceSize i = 0; i < sz / 4; i++) w[i] = x->data; }
                }
                g_n_copy++;
                break;
            }
            case C_UPDATE: {
                const c_update *x = c;
                if (!x->size) break;
                uint8_t *dp = NULL;
                if (host_buf_range(x->dst, x->off, x->size, &dp)) memcpy(dp, x->data, x->size);
                g_n_copy++;
                break;
            }
            default: break;
        }
    }
}
static int try_host_submit(uint32_t n, const VkSubmitInfo *si, VkFence f) {
    int idle = atomic_load(&g_done) >= g_ev_val;
    int has_buf = 0;
    uint64_t bytes = 0;
    for (uint32_t i = 0; i < n; i++)
        for (uint32_t j = 0; j < si[i].commandBufferCount; j++)
            if (!host_scan_cb(si[i].pCommandBuffers[j], idle, &has_buf, &bytes, 0)) return 0;
    if (has_buf) {
        for (uint32_t i = 0; i < n; i++)
            for (uint32_t j = 0; j < si[i].commandBufferCount; j++)
                host_exec_cb(si[i].pCommandBuffers[j], 0);
    }
    if (f) fence_publish(f, g_ev_val);   /* r241 (02-3) */
    g_n_submit++;
    return 1;
}

VKB(vkQueueSubmit, VkResult, VkQueue q, uint32_t n, const VkSubmitInfo *si, VkFence f) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *si,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, si, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 si = (__typeof__(si))r132_s0.host;
 for (uint32_t r132_i=0;si&&r132_i<n;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(si[r132_i].pNext),0)) return VK_ERROR_INITIALIZATION_FAILED;
 for (uint32_t r132_i=0;si&&r132_i<n;r132_i++) if (!((si[r132_i].waitSemaphoreCount<=4096)&&r132_list_add(&r132_l,(void**)&(si[r132_i].pWaitSemaphores),(size_t)si[r132_i].waitSemaphoreCount*sizeof(VkSemaphore),0)&&(si[r132_i].waitSemaphoreCount<=4096)&&r132_list_add(&r132_l,(void**)&(si[r132_i].pWaitDstStageMask),(size_t)si[r132_i].waitSemaphoreCount*sizeof(VkPipelineStageFlags),0)&&(si[r132_i].commandBufferCount<=4096)&&r132_list_add(&r132_l,(void**)&(si[r132_i].pCommandBuffers),(size_t)si[r132_i].commandBufferCount*sizeof(VkCommandBuffer),0)&&(si[r132_i].signalSemaphoreCount<=4096)&&r132_list_add(&r132_l,(void**)&(si[r132_i].pSignalSemaphores),(size_t)si[r132_i].signalSemaphoreCount*sizeof(VkSemaphore),0))) return VK_ERROR_INITIALIZATION_FAILED;

    (void)q;
    /* r221 (02-7): la fence se senala en submit_segment/try_host_submit sin validar */
    if (f && !handle_kind_is(f, HK_FENCE)) { RED1("vkQueueSubmit with a forged or destroyed fence"); return VK_ERROR_INITIALIZATION_FAILED; }
    /* r42: n/commandBufferCount guest sin cota leían si[]/pCommandBuffers fuera en el replay */
    if (n > 4096 || (n && !si)) { RED1("vkQueueSubmit with %u submits", n); return VK_ERROR_OUT_OF_HOST_MEMORY; }
    { uint64_t tot = 0; for (uint32_t i = 0; i < n; i++) { tot += si[i].commandBufferCount; if (tot > 65536) { RED1("vkQueueSubmit with over 65536 command buffers"); return VK_ERROR_OUT_OF_HOST_MEMORY; }
        if (si[i].commandBufferCount && !si[i].pCommandBuffers) { RED1("vkQueueSubmit with no command buffer array"); return VK_ERROR_OUT_OF_HOST_MEMORY; }
        /* r114 (02-10): semaforos de espera/senal con conteo y sin array se ignoraban y el submit iba igual. */
        if ((si[i].waitSemaphoreCount && (!si[i].pWaitSemaphores || !si[i].pWaitDstStageMask)) || (si[i].signalSemaphoreCount && !si[i].pSignalSemaphores)) { RED1("vkQueueSubmit with semaphore count and no array"); return VK_ERROR_OUT_OF_HOST_MEMORY; }
        /* r116 (02-1): con arrays tampoco se miraban: la espera no
         * detenia nada y la senal nunca se emitia, como QueueSubmit2
         * antes de r115 (02-1). Error hasta servirlos. */
        if (si[i].waitSemaphoreCount || si[i].signalSemaphoreCount) { RED1("vkQueueSubmit with %u wait / %u signal semaphores not implemented", si[i].waitSemaphoreCount, si[i].signalSemaphoreCount); return VK_ERROR_FEATURE_NOT_PRESENT; }
        /* r119 (02-9): el pNext del submit (timeline semaphore,
         * submit protegido) se descartaba y el submit iba como
         * normal, como los flags de QueueSubmit2 antes de r117. */
        if (si[i].pNext) { RED1("vkQueueSubmit with a pNext chain not implemented"); return VK_ERROR_FEATURE_NOT_PRESENT; }
        /* r116 (02-5): un secundario sometido directo se reproducia
         * como primario sin aviso. */
        for (uint32_t j = 0; j < si[i].commandBufferCount; j++) {
            VkCommandBuffer c = si[i].pCommandBuffers[j];
            /* r118 (02-1): una entrada nula se saltaba con SUCCESS (y
             * la fence senalada como si hubiera corrido) y una ya
             * liberada se desreferenciaba en host_scan/count/replay
             * (cb->n sobre memoria muerta), al reves que ExecuteCommands
             * tras r117 (02-9), que solo graba los vivos. */
            if (!c || !cb_is_live(c)) { RED1("vkQueueSubmit with a null or freed command buffer"); return VK_ERROR_INITIALIZATION_FAILED; }
            if (c->level == VK_COMMAND_BUFFER_LEVEL_SECONDARY) RED1("vkQueueSubmit with a secondary command buffer");
        } } }   /* r100: read through the null array in try_host_submit */
    /* r231 (02-1): la puerta iba antes que g_qmu, al reves que
     * NVN/GL: un segundo submit ya contaba como en vuelo mientras
     * esperaba el mutex, y dm_gfx_suspend lo esperaba a el tambien
     * (replay y GPU tras decidir fondo, sin cota con N submits).
     * Ademas conv_sync corria fuera de g_qmu y podia reescribir
     * (replaceRegion) una textura convertida que otro submit
     * estaba usando en su replay. Cerrojo primero, puerta y
     * conv_sync dentro. */
    pthread_mutex_lock(&g_qmu);
    dm_gfx_enter();   // blocks while the app is in the background (iOS allows no GPU work there)
    @autoreleasepool {
        conv_sync();
        if (!try_host_submit(n, si, f)) {
            id<MTLCommandBuffer> cb = [g_q commandBuffer];
            subq_t *sq = zalloc(sizeof *sq); sq->v = g_ev_val + 1; uint32_t nsplit = 0, nts = 0;
            for (uint32_t i = 0; i < n; i++)   // occlusion and timestamp queries need their buffers before the first encoder
                for (uint32_t j = 0; j < si[i].commandBufferCount; j++) count_ops(si[i].pCommandBuffers[j], &sq->cap, &nsplit, &nts, 0);
            if (sq->cap) {
                sq->cap += nsplit;
                sq->vis = [g_dev newBufferWithLength:sq->cap * 8 options:MTLResourceStorageModeShared];
                /* r106 (02-10): buffer nulo (OOM) -> memset(NULL.contents);
                 * el replay ya guarda sq->vis antes de usarlo. */
                if (sq->vis) memset(sq->vis.contents, 0, sq->cap * 8);
                else RED1("cannot create the visibility buffer (%u slots)", sq->cap);
            }
            if (nts && g_ts_ok) {
                MTLCounterSampleBufferDescriptor *csd = [MTLCounterSampleBufferDescriptor new];
                csd.counterSet = g_ts_set;
                csd.storageMode = MTLStorageModeShared;
                csd.sampleCount = nts;
                NSError *cerr = nil;
                sq->ts_buf = [g_dev newCounterSampleBufferWithDescriptor:csd error:&cerr];
                if (sq->ts_buf) sq->ts_cap = nts;
                else RED1("cannot create timestamp counter sample buffer (%u samples): %s", nts, (cerr ? cerr.localizedDescription.UTF8String : NULL) ?: "unknown");
            }
            for (uint32_t i = 0; i < n; i++)
                for (uint32_t j = 0; j < si[i].commandBufferCount; j++) {
                    rs_t s = {0}; s.cb = cb; s.sq = sq;
                    replay(&s, si[i].pCommandBuffers[j]); cb = s.cb;
                }
            submit_segment(cb, sq, f, 1);
            g_n_submit++;
        }
        pthread_mutex_unlock(&g_qmu);
    }
    dm_gfx_leave();
    /* r264 (03-3): el trabajo se reprodujo igual (la fence
     * avanza como fallida y nadie queda colgado), pero con la
     * GPU perdida el submit no es un exito. */
    return atomic_load(&g_vk_gpu_lost) ? VK_ERROR_DEVICE_LOST : VK_SUCCESS;
}
VKB(vkQueueSubmit2, VkResult, VkQueue q, uint32_t n, const VkSubmitInfo2 *si, VkFence f) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *si,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, si, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 si = (__typeof__(si))r132_s0.host;
 for (uint32_t r132_i=0;si&&r132_i<n;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(si[r132_i].pNext),0)) return VK_ERROR_INITIALIZATION_FAILED;
 for (uint32_t r132_i=0;si&&r132_i<n;r132_i++) if (!((si[r132_i].waitSemaphoreInfoCount<=4096)&&r132_list_add(&r132_l,(void**)&(si[r132_i].pWaitSemaphoreInfos),(size_t)si[r132_i].waitSemaphoreInfoCount*sizeof(VkSemaphoreSubmitInfo),0)&&(si[r132_i].commandBufferInfoCount<=4096)&&r132_list_add(&r132_l,(void**)&(si[r132_i].pCommandBufferInfos),(size_t)si[r132_i].commandBufferInfoCount*sizeof(VkCommandBufferSubmitInfo),0)&&(si[r132_i].signalSemaphoreInfoCount<=4096)&&r132_list_add(&r132_l,(void**)&(si[r132_i].pSignalSemaphoreInfos),(size_t)si[r132_i].signalSemaphoreInfoCount*sizeof(VkSemaphoreSubmitInfo),0))) return VK_ERROR_INITIALIZATION_FAILED;
 for (uint32_t r132_i=0;si&&r132_i<n;r132_i++) for (uint32_t r132_j=0;si[r132_i].pWaitSemaphoreInfos&&r132_j<si[r132_i].waitSemaphoreInfoCount;r132_j++) if (!r132_list_add_chain(&r132_l,(void**)&(si[r132_i].pWaitSemaphoreInfos[r132_j].pNext),0)) return VK_ERROR_INITIALIZATION_FAILED;
 for (uint32_t r132_i=0;si&&r132_i<n;r132_i++) for (uint32_t r132_j=0;si[r132_i].pCommandBufferInfos&&r132_j<si[r132_i].commandBufferInfoCount;r132_j++) if (!r132_list_add_chain(&r132_l,(void**)&(si[r132_i].pCommandBufferInfos[r132_j].pNext),0)) return VK_ERROR_INITIALIZATION_FAILED;
 for (uint32_t r132_i=0;si&&r132_i<n;r132_i++) for (uint32_t r132_j=0;si[r132_i].pSignalSemaphoreInfos&&r132_j<si[r132_i].signalSemaphoreInfoCount;r132_j++) if (!r132_list_add_chain(&r132_l,(void**)&(si[r132_i].pSignalSemaphoreInfos[r132_j].pNext),0)) return VK_ERROR_INITIALIZATION_FAILED;

    /* r42: total_cb en uint32 envolvía (p. ej. 2 submits de 2^31): zalloc corto y la copia escribía fuera del heap host */
    if (n > 4096 || (n && !si)) { RED1("vkQueueSubmit2 with %u submits", n); return VK_ERROR_OUT_OF_HOST_MEMORY; }
    uint64_t total64 = 0;
    for (uint32_t i = 0; i < n; i++) { total64 += si[i].commandBufferInfoCount; if (total64 > 65536) { RED1("vkQueueSubmit2 with over 65536 command buffers"); return VK_ERROR_OUT_OF_HOST_MEMORY; }
        if (si[i].commandBufferInfoCount && !si[i].pCommandBufferInfos) { RED1("vkQueueSubmit2 with no command buffer info array"); return VK_ERROR_OUT_OF_HOST_MEMORY; }   /* r100: as vkQueueSubmit */
        /* r115 (02-1): la conversion a VkSubmitInfo solo copia command
         * buffers; los semaforos de espera/senal se descartaban sin
         * validar y la senal nunca se emitia. Error hasta servirlos. */
        if ((si[i].waitSemaphoreInfoCount && !si[i].pWaitSemaphoreInfos) || (si[i].signalSemaphoreInfoCount && !si[i].pSignalSemaphoreInfos)) { RED1("vkQueueSubmit2 with semaphore count and no array"); return VK_ERROR_OUT_OF_HOST_MEMORY; }
        if (si[i].waitSemaphoreInfoCount || si[i].signalSemaphoreInfoCount) { RED1("vkQueueSubmit2 with %u wait / %u signal semaphores not implemented", si[i].waitSemaphoreInfoCount, si[i].signalSemaphoreInfoCount); return VK_ERROR_FEATURE_NOT_PRESENT; }
        /* r117 (02-10): flags del submit (protegido) y deviceMask de cada
         * command buffer se descartaban en la conversion: un submit
         * protegido o para otro dispositivo iba como normal en el unico. */
        if (si[i].flags) { RED1("vkQueueSubmit2 flags %#x not implemented", si[i].flags); return VK_ERROR_FEATURE_NOT_PRESENT; }
        if (si[i].pNext) { RED1("vkQueueSubmit2 with a pNext chain not implemented"); return VK_ERROR_FEATURE_NOT_PRESENT; }   /* r119 (02-9) */
        for (uint32_t j = 0; j < si[i].commandBufferInfoCount; j++)
            if (si[i].pCommandBufferInfos[j].deviceMask != 1) { RED1("vkQueueSubmit2 device mask %#x: there is one device", si[i].pCommandBufferInfos[j].deviceMask); return VK_ERROR_FEATURE_NOT_PRESENT; } }
    uint32_t total_cb = (uint32_t)total64;
    VkSubmitInfo stk_si[16], *sub = n <= 16 ? stk_si : zalloc(n * sizeof *sub);
    VkCommandBuffer stk_cb[32], *cbs = total_cb <= 32 ? stk_cb : zalloc(umax(1, total_cb) * sizeof *cbs);
    uint32_t off = 0;
    for (uint32_t i = 0; i < n; i++) {
        uint32_t cnt = si[i].commandBufferInfoCount;
        for (uint32_t j = 0; j < cnt; j++) cbs[off + j] = si[i].pCommandBufferInfos[j].commandBuffer;
        sub[i] = (VkSubmitInfo){.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = cnt, .pCommandBuffers = cnt ? &cbs[off] : NULL};
        off += cnt;
    }
    VkResult r = h_vkQueueSubmit(q, n, sub, f);
    if (sub != stk_si) free(sub);
    if (cbs != stk_cb) free(cbs);
    return r;
}
VK(vkQueueBindSparse, VkResult, VkQueue q, uint32_t n, const VkBindSparseInfo *bi, VkFence f) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *bi,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, bi, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 bi = (__typeof__(bi))r132_s0.host;
 for (uint32_t r132_i=0;bi&&r132_i<n;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(bi[r132_i].pNext),0)) return VK_ERROR_INITIALIZATION_FAILED;

    (void)q; (void)bi; if (n) RED1("sparse binding not implemented");
    /* r108 (02-4): con error la fence no se senala; r109 (02-1): en
     * exito se senala con g_ev_val, no al instante, para no saltarse
     * los submits anteriores de la cola. */
    if (!n && f && !handle_kind_is(f, HK_FENCE)) { RED1("vkQueueBindSparse with a forged or destroyed fence"); return VK_ERROR_INITIALIZATION_FAILED; }   /* r221 (02-7) */
    if (!n && f) { pthread_mutex_lock(&g_qmu); fence_publish(f, g_ev_val); pthread_mutex_unlock(&g_qmu); }   /* r241 (02-3) */
    /* r265 (03-5): gemelo de r264 (03-3) que quedo: el bind vacio
     * salia SUCCESS tras perder la GPU, con la fence publicada. */
    return n ? VK_ERROR_FEATURE_NOT_PRESENT : atomic_load(&g_vk_gpu_lost) ? VK_ERROR_DEVICE_LOST : VK_SUCCESS;
}
static void wait_done(uint64_t v) {
    pthread_mutex_lock(&g_done_mu);
    while (atomic_load(&g_done) < v) pthread_cond_wait(&g_done_cv, &g_done_mu);
    pthread_mutex_unlock(&g_done_mu);
}
void dm_vk_drain(void) { pthread_mutex_lock(&g_qmu); uint64_t v = g_ev_val; pthread_mutex_unlock(&g_qmu); wait_done(v); }   // dm_gfx_suspend (hle_nvn.c)
VKB(vkQueueWaitIdle, VkResult, VkQueue q) { (void)q; pthread_mutex_lock(&g_qmu); uint64_t v = g_ev_val; pthread_mutex_unlock(&g_qmu); wait_done(v); return atomic_load(&g_vk_gpu_lost) ? VK_ERROR_DEVICE_LOST : VK_SUCCESS; }   /* r261 (03-2): tras AccessRevoked/DeviceRemoved las fences avanzan como fallidas y esto (y vkDeviceWaitIdle por aqui) devolvia SUCCESS: el guest daba el trabajo por hecho. Vulkan permite DEVICE_LOST aqui */
VKB(vkDeviceWaitIdle, VkResult, VkDevice d) { (void)d; return h_vkQueueWaitIdle(&g_queue); }
VK(vkCreateFence, VkResult, VkDevice d, const VkFenceCreateInfo *ci, const VkAllocationCallbacks *a, VkFence *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    (void)d; (void)a; if (!ci || !out) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-9) */
    /* r112 (02-9): flags ajenos y exportar la fence (handleTypes en
     * pNext) se aceptaban como una fence normal. */
    if (ci->flags & ~VK_FENCE_CREATE_SIGNALED_BIT) return VK_ERROR_INITIALIZATION_FAILED;
    { int pn_n = 0;
      for (const VkBaseInStructure *x = ci->pNext; x && pn_n++ < 64; x = x->pNext)
          if (x->sType == VK_STRUCTURE_TYPE_EXPORT_FENCE_CREATE_INFO &&
              ((const VkExportFenceCreateInfo *)x)->handleTypes) return VK_ERROR_FEATURE_NOT_PRESENT; }
    VkFence f = zalloc(sizeof *f); atomic_store(&f->val, ci->flags & VK_FENCE_CREATE_SIGNALED_BIT ? 0 : FENCE_NONE); *out = handle_live(f, HK_FENCE); return VK_SUCCESS;
}
VK(vkDestroyFence, void, VkDevice d, VkFence f, const VkAllocationCallbacks *a) { (void)d; (void)a; if (handle_claim(f, HK_FENCE)) handle_quarantine(f); }   /* r155 (02-5) */
VK(vkResetFences, VkResult, VkDevice d, uint32_t n, const VkFence *f) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *f,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, f, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 f = (__typeof__(f))r132_s0.host;
 (void)d; if (!n || (n && !f)) return VK_ERROR_INITIALIZATION_FAILED;   /* r199 (02-7): fenceCount 0 */
 if (n > 65536) { RED1("vkResetFences with %u fences", n); return VK_ERROR_OUT_OF_HOST_MEMORY; }   /* r114 (02-7): truncaba y devolvia SUCCESS con el resto sin resetear, al reves que WaitForFences */
 /* r254 (03-1): una fence forjada/destruida se saltaba y el resto se
  * reseteaba con SUCCESS, al reves que vkWaitForFences (r221), que la
  * rechaza. Validar todo antes de tocar ninguna (la nula se salta,
  * como en la espera r47): o se resetean las vivas o ninguna. */
 for (uint32_t i = 0; i < n; i++) if (f[i] && !handle_kind_is(f[i], HK_FENCE)) { RED1("vkResetFences with a forged or destroyed fence"); return VK_ERROR_INITIALIZATION_FAILED; }
 for (uint32_t i = 0; i < n; i++) if (f[i]) atomic_store(&f[i]->val, FENCE_NONE); return VK_SUCCESS; }   /* r221 (02-7) */  /* r42 */
/* r254 (03-4): una fence forjada/destruida/nula contestaba NOT_READY
 * para siempre (el guest que la sondea no sale nunca), en vez del
 * error que vkWaitForFences/vkResetFences ya dan por ese handle. */
VK(vkGetFenceStatus, VkResult, VkDevice d, VkFence f) { (void)d; if (!handle_kind_is(f, HK_FENCE)) { RED1("vkGetFenceStatus with a forged or destroyed fence"); return VK_ERROR_INITIALIZATION_FAILED; } return fence_done(f) ? VK_SUCCESS : VK_NOT_READY; }
VKB(vkWaitForFences, VkResult, VkDevice d, uint32_t n, const VkFence *fs, VkBool32 all, uint64_t timeout) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *fs,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, fs, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 fs = (__typeof__(fs))r132_s0.host;

    (void)d;
    if (!n) return VK_ERROR_INITIALIZATION_FAILED;   /* r199 (02-7): fenceCount 0 daba SUCCESS */
    if (n > 65536 || (n && !fs)) { RED1("vkWaitForFences with %u fences", n); return VK_ERROR_OUT_OF_HOST_MEMORY; }  /* r42; r106 (02-9) array nulo */
    /* r108 (02-6): n=0 con all=false esperaba el timeout entero (cuelgue
     * con UINT64_MAX) y las fences nulas impedian llegar a n con all */
    uint32_t total = 0; for (uint32_t i = 0; i < n; i++) { if (fs[i] && !handle_kind_is(fs[i], HK_FENCE)) { RED1("vkWaitForFences with a forged or destroyed fence"); return VK_ERROR_INITIALIZATION_FAILED; } total += fs[i] != NULL; }   /* r221 (02-7) */
    if (!total) return VK_SUCCESS;
    uint64_t t0 = now_ns(); int warned = 0;
    pthread_mutex_lock(&g_done_mu);
    for (;;) {
        /* r206 (02-6): cada despertar (done_advance hace broadcast en
         * cada submit) reescaneaba hasta 65536 fences con una carga
         * atomica de g_done por fence y sin salida temprana. Una
         * foto de g_done por escaneo y corte en cuanto el resultado
         * ya esta decidido (any: una hecha; all: ya no se llega). */
        uint64_t done = atomic_load(&g_done);
        uint32_t k = 0, seen = 0;
        for (uint32_t i = 0; i < n; i++) {
            if (fs[i]) { uint64_t v = atomic_load(&fs[i]->val); seen++; k += v != FENCE_NONE && done >= v; }   /* r47: fence nula en el array */
            if (!all && k) break;
            if (all && k + (total - seen) < total) break;   /* ya no se llega a total en este escaneo */
        }
        /* r264 (03-3): tras perder la GPU las fences avanzan
         * como fallidas; SUCCESS daba el trabajo por hecho,
         * como la espera de idle antes de r261. */
        if (all ? k == total : k > 0) { pthread_mutex_unlock(&g_done_mu); return atomic_load(&g_vk_gpu_lost) ? VK_ERROR_DEVICE_LOST : VK_SUCCESS; }   /* r108 (02-6) */
        uint64_t el = now_ns() - t0;
        if (el >= timeout) { pthread_mutex_unlock(&g_done_mu); return VK_TIMEOUT; }
        if (!warned && el > 5000000000ull) { warned = 1; LOG("[vk] [RED] fence wait over 5 s (%u fences, %u done; a fence never submitted never completes)", n, k); }
        /* r240 (02-5): tramos de 100 ms despertaban al esperante
         * 10 veces/s aunque done_advance ya hace broadcast al
         * completar; el tramo solo hace falta para el aviso de
         * 5 s y para el deadline. Hasta el aviso, un tramo;
         * despues, el resto (tope 1 h para no desbordar el
         * timespec con timeout infinito). */
        uint64_t left = timeout - el;
        uint64_t step = left;
        if (!warned && el <= 5000000000ull && step > 5000000001ull - el) step = 5000000001ull - el;
        if (step > 3600000000000ull) step = 3600000000000ull;
        struct timespec ts = {(time_t)(step / 1000000000ull), (long)(step % 1000000000ull)};
        pthread_cond_timedwait_relative_np(&g_done_cv, &g_done_mu, &ts);
    }
}
VK(vkCreateQueryPool, VkResult, VkDevice d, const VkQueryPoolCreateInfo *ci, const VkAllocationCallbacks *a, VkQueryPool *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    (void)d; (void)a; if (!ci || !out) return VK_ERROR_INITIALIZATION_FAILED;   /* r106 (02-9) */
    if (ci->queryCount > (1u << 20)) { RED8("query pool with %u queries", ci->queryCount); return VK_ERROR_OUT_OF_HOST_MEMORY; }   /* r41: zalloc(n*8) moría con un conteo guest absurdo */
    /* r109 (02-9): tipo no implementado o conteo 0 no crean pool */
    if (!ci->queryCount || ci->flags || ci->pipelineStatistics) return VK_ERROR_INITIALIZATION_FAILED;   /* r114 (02-3): flags/estadisticas sin tipo statistics se aceptaban */
    if (ci->queryType != VK_QUERY_TYPE_TIMESTAMP && ci->queryType != VK_QUERY_TYPE_OCCLUSION) { RED8("query pool type %d not implemented", ci->queryType); return VK_ERROR_FEATURE_NOT_PRESENT; }
    VkQueryPool q = zalloc(sizeof *q); q->type = ci->queryType; q->n = ci->queryCount;
    q->val = zalloc(umax(1, q->n) * sizeof *q->val); q->ticket = zalloc(umax(1, q->n) * sizeof *q->ticket);
    for (uint32_t i = 0; i < q->n; i++) q->ticket[i] = FENCE_NONE;
    VLOG("query pool %p: type %d, %u queries", (void *)q, q->type, q->n);
    *out = handle_live(q, HK_QUERY); return VK_SUCCESS;
}
VK(vkDestroyQueryPool, void, VkDevice d, VkQueryPool q, const VkAllocationCallbacks *a) { (void)d; (void)a; if (handle_claim(q, HK_QUERY)) { free(q->val); free(q->ticket); handle_quarantine(q); } }   /* r155 (02-5) */
VKB(vkGetQueryPoolResults, VkResult, VkDevice d, VkQueryPool q, uint32_t first, uint32_t n, size_t size, void *data, VkDeviceSize stride, VkQueryResultFlags fl) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(size,1,1<<28)); if (r132_n0 < 0 || !r132_snap_outz(&r132_s0, data, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 data = (__typeof__(data))r132_s0.host;

    (void)d; VkResult res = VK_SUCCESS; int w64 = fl & VK_QUERY_RESULT_64_BIT, av = fl & VK_QUERY_RESULT_WITH_AVAILABILITY_BIT;
    /* r118 (02-7): gemelo de la copia a buffer: flags ajenos o
     * WAIT+PARTIAL se interpretaban en silencio.
     * r121 (02-3): antes del atajo de n=0 de r120 (02-8), que los
     * saltaba. */
    if ((fl & ~(VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WAIT_BIT | VK_QUERY_RESULT_WITH_AVAILABILITY_BIT | VK_QUERY_RESULT_PARTIAL_BIT)) ||
        ((fl & VK_QUERY_RESULT_WAIT_BIT) && (fl & VK_QUERY_RESULT_PARTIAL_BIT))) { RED1("vkGetQueryPoolResults flags %#x not served", fl); return VK_ERROR_INITIALIZATION_FAILED; }
    /* r120 (02-8): pedir 0 resultados contestaba NOT_READY (y con
     * data nulo igual): no hay nada que leer, es SUCCESS. */
    if (handle_kind_is(q, HK_QUERY) && !n && first <= q->n) return VK_SUCCESS;   /* r221 (02-7) */
    if (!handle_kind_is(q, HK_QUERY) || !data) return VK_NOT_READY;   /* r47 */
    /* r47: first+i envolvía uint32 y i*stride envolvía size_t: la comprobación
     * contra size pasaba y write_query_result escribía fuera del data guest
     * (la vía de copia a buffer sí revalidaba con overflow, r46). */
    /* r115 (02-2): pedir mas queries de las que quedan recortaba n y
     * devolvia SUCCESS con la cola del buffer sin tocar, como si
     * hubiera leido todo; error como la copia a buffer valida. */
    if (first > q->n || n > q->n - first) { RED1("vkGetQueryPoolResults %u+%u past pool of %u", first, n, q->n); return VK_ERROR_INITIALIZATION_FAILED; }
    uint64_t elem = (uint64_t)(w64 ? 8 : 4) * (av ? 2 : 1);
    if (!n || elem > size) return VK_NOT_READY;
    if (n > 1 && stride < elem) return VK_NOT_READY;   /* r108 (02-5): stride menor que el elemento solapaba escrituras, como la copia a buffer */
    /* r119 (02-7): el stride sin alinear a la palabra se aceptaba
     * (la copia a buffer si lo exige) y un size corto recortaba n
     * devolviendo el prefijo como si hubiera leido todo, el gemelo
     * del rango de pool de r115 (02-2). */
    if (n > 1 && (stride % (w64 ? 8 : 4))) { RED1("vkGetQueryPoolResults stride %llu not aligned", (unsigned long long)stride); return VK_ERROR_INITIALIZATION_FAILED; }
    if (n > 1 && (uint64_t)(n - 1) > (size - elem) / stride) { RED1("vkGetQueryPoolResults %u results do not fit in %zu bytes", n, size); return VK_ERROR_INITIALIZATION_FAILED; }
    /* r206 (02-7): con WAIT se esperaba query a query (un wait_done
     * por resultado, cada uno con su condvar); los tickets son
     * seriales de la misma cola, basta esperar el mayor una vez,
     * como la copia a buffer ya hacia. */
    if (fl & VK_QUERY_RESULT_WAIT_BIT) {
        uint64_t pending = 0;
        for (uint32_t i = 0; i < n; i++) {
            uint64_t t = q->ticket[first + i];
            if (t != FENCE_NONE && t > pending) pending = t;
        }
        if (pending) wait_done(pending);   // a query no submit has written yet stays unavailable instead of waiting forever
    }
    /* r265 (03-5): idem la espera de resultados: tras perder la GPU
     * los tickets avanzan como fallidos y el WAIT salia SUCCESS con
     * valores que el trabajo perdido nunca escribio. */
    if ((fl & VK_QUERY_RESULT_WAIT_BIT) && atomic_load(&g_vk_gpu_lost)) return VK_ERROR_DEVICE_LOST;
    for (uint32_t i = 0; i < n; i++) {
        uint32_t k = first + i; uint64_t t = q->ticket[k];
        int ok = t != FENCE_NONE && atomic_load(&g_done) >= t;
        write_query_result((uint8_t *)data + (size_t)i * (size_t)stride, ok ? q->val[k] : 0, ok, fl);
        if (!ok) res = VK_NOT_READY;
    }
    return res;
}
VK(vkCreateSemaphore, VkResult, VkDevice d, const VkSemaphoreCreateInfo *ci, const VkAllocationCallbacks *a, VkSemaphore *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    (void)d; (void)a; if (!ci || !out || ci->flags) return VK_ERROR_INITIALIZATION_FAILED;   /* r112 (02-9): ci nulo; r114 (02-4): flags ajenos */
    /* r112 (02-9): un semaforo timeline (feature 1.2 anunciada a 0) o
     * exportable se creaba como binario y el guest esperaba valores. */
    { int pn_n = 0;
      for (const VkBaseInStructure *x = ci->pNext; x && pn_n++ < 64; x = x->pNext) {
          if (x->sType == VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO &&
              ((const VkSemaphoreTypeCreateInfo *)x)->semaphoreType != VK_SEMAPHORE_TYPE_BINARY)
              return VK_ERROR_FEATURE_NOT_PRESENT;
          if (x->sType == VK_STRUCTURE_TYPE_EXPORT_SEMAPHORE_CREATE_INFO &&
              ((const VkExportSemaphoreCreateInfo *)x)->handleTypes) return VK_ERROR_FEATURE_NOT_PRESENT;
      } }
    *out = handle_live(zalloc(sizeof **out), HK_SEMAPHORE); return VK_SUCCESS;   // every submit runs in order on one queue: waits are already satisfied; r106 (02-9)
}
VK(vkDestroySemaphore, void, VkDevice d, VkSemaphore s, const VkAllocationCallbacks *a) { (void)d; (void)a; if (handle_claim(s, HK_SEMAPHORE)) handle_quarantine(s); }   /* r155 (02-5) */

// ---------- Swapchain and present ----------
VKB(vkCreateSwapchainKHR, VkResult, VkDevice d, const VkSwapchainCreateInfoKHR *ci, const VkAllocationCallbacks *a, VkSwapchainKHR *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!ci||(((ci->queueFamilyIndexCount)<=64)&&r132_list_add(&r132_l,(void**)&(ci->pQueueFamilyIndices),(size_t)(ci->queueFamilyIndexCount)*sizeof(uint32_t),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    (void)d; (void)a;
    if (!ci || !out) return VK_ERROR_INITIALIZATION_FAILED;   /* r105 (02-2) */
    /* r116 (02-10): flags se aceptaban como normales sin servir
     * ninguno (mutable format, protected, split bind regions...). */
    if (ci->flags) { RED8("swap chain flags %#x not implemented", ci->flags); return VK_ERROR_INITIALIZATION_FAILED; }
    /* r120 (02-9): el pNext se descartaba (present id, regiones...)
     * y las familias del sharing concurrente no se miraban: solo
     * existe la 0, como en buffer/imagen. */
    if (ci->pNext) { RED8("swap chain with a pNext chain not implemented"); return VK_ERROR_FEATURE_NOT_PRESENT; }
    if (ci->imageSharingMode == VK_SHARING_MODE_CONCURRENT && ci->pQueueFamilyIndices)
        for (uint32_t i = 0; i < ci->queueFamilyIndexCount && i < 64; i++)
            if (ci->pQueueFamilyIndices[i] != 0) { RED8("swap chain queue family %u: there is one", ci->pQueueFamilyIndices[i]); return VK_ERROR_INITIALIZATION_FAILED; }
    if (ci->imageSharingMode == VK_SHARING_MODE_CONCURRENT && ci->queueFamilyIndexCount > 64) return VK_ERROR_INITIALIZATION_FAILED;
    if (!ci->clipped) RED1("swap chain clipped VK_FALSE not implemented: served as clipped");   /* r116 (02-10) */
    dev_init();
    const fmt_t *f = fmt_of(ci->imageFormat);
    if (!f || f->pf == MTLPixelFormatInvalid) { RED8("swap chain format %d not mapped", ci->imageFormat); return VK_ERROR_FORMAT_NOT_SUPPORTED; }
    /* r44: extent guest sin cota llegaba al descriptor Metal (excepción), como en vkCreateImage */
    if (!ci->imageExtent.width || ci->imageExtent.width > 16384 || !ci->imageExtent.height || ci->imageExtent.height > 16384) {
        RED8("swap chain extent %ux%u over limits", ci->imageExtent.width, ci->imageExtent.height);
        return VK_ERROR_OUT_OF_DEVICE_MEMORY;
    }
    /* r109 (02-7): fuera de lo anunciado (maxImageCount 4, una capa)
     * es error, no un recorte en silencio */
    if (ci->minImageCount < 2 || ci->minImageCount > 4 || ci->imageArrayLayers != 1) {   /* r110 (02-10): tambien bajo el minimo anunciado */
        RED8("swap chain with %u images, %u layers, past the advertised caps", ci->minImageCount, ci->imageArrayLayers);
        return VK_ERROR_OUT_OF_DEVICE_MEMORY;
    }
    /* r110 (02-10): formato/colorspace y presentMode fuera de las
     * listas anunciadas se aceptaban y se presentaba otra cosa. */
    if (!handle_kind_is(ci->surface, HK_SURFACE)) return VK_ERROR_SURFACE_LOST_KHR;   /* r221 (02-8) */
    { int fmt_ok = 0, mode_ok = 0;
      for (uint32_t i = 0; i < sizeof surface_formats / sizeof *surface_formats; i++)
          fmt_ok |= surface_formats[i].format == ci->imageFormat && surface_formats[i].colorSpace == ci->imageColorSpace;
      for (uint32_t i = 0; i < sizeof surface_present_modes / sizeof *surface_present_modes; i++)
          mode_ok |= surface_present_modes[i] == ci->presentMode;
      if (!fmt_ok || !mode_ok) {
          RED8("swap chain format %d colorspace %d present mode %d not advertised", ci->imageFormat, ci->imageColorSpace, ci->presentMode);
          return VK_ERROR_FORMAT_NOT_SUPPORTED;
      } }
    /* r111 (02-10): el resto de lo anunciado en las capacidades
     * (extent maximo, compositeAlpha opaco, transform identidad/
     * inherit, uso soportado y sharing) se ignoraba y se presentaba
     * otra cosa en silencio. */
    { VkSurfaceCapabilitiesKHR caps;
      h_vkGetPhysicalDeviceSurfaceCapabilitiesKHR(NULL, ci->surface, &caps);
      if (ci->imageExtent.width > caps.maxImageExtent.width || ci->imageExtent.height > caps.maxImageExtent.height ||
          ci->compositeAlpha != VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR ||
          (ci->preTransform != VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR && ci->preTransform != VK_SURFACE_TRANSFORM_INHERIT_BIT_KHR) ||
          (ci->imageSharingMode == VK_SHARING_MODE_CONCURRENT &&
           (!ci->queueFamilyIndexCount || !ci->pQueueFamilyIndices)) ||
          !ci->imageUsage || (ci->imageUsage & ~caps.supportedUsageFlags) ||   /* r113 (02-5): el uso anunciado no se comprobaba pese al comentario de r111 */
          ci->imageSharingMode < VK_SHARING_MODE_EXCLUSIVE || ci->imageSharingMode > VK_SHARING_MODE_CONCURRENT) {   /* r124 (02-10): sharing negativo como exclusivo */
          RED8("swap chain extent %ux%u alpha %#x transform %#x sharing %d past the advertised caps",
              ci->imageExtent.width, ci->imageExtent.height, ci->compositeAlpha, ci->preTransform, ci->imageSharingMode);
          return VK_ERROR_FORMAT_NOT_SUPPORTED;
      } }
    VkSwapchainKHR sc = zalloc(sizeof *sc); sc->n = umin(umax(ci->minImageCount, 2), 4);
    /* r200 (03-7): mutex/cond init sin comprobar: un fallo dejaba un
     * swapchain «creado» cuyo lock/wait/destroy era UB. */
    if (pthread_mutex_init(&sc->mu, NULL)) { free(sc); RED8("swap chain mutex could not be created"); return VK_ERROR_OUT_OF_HOST_MEMORY; }
    if (pthread_cond_init(&sc->cv, NULL)) { pthread_mutex_destroy(&sc->mu); free(sc); RED8("swap chain condition could not be created"); return VK_ERROR_OUT_OF_HOST_MEMORY; }
    @autoreleasepool {
        for (uint32_t i = 0; i < sc->n; i++) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f->pf width:ci->imageExtent.width height:ci->imageExtent.height mipmapped:NO];
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | (ci->imageUsage & VK_IMAGE_USAGE_STORAGE_BIT ? MTLTextureUsageShaderWrite : 0);
            td.storageMode = MTLStorageModePrivate;
            VkImage im = zalloc(sizeof *im); im->swap = 1;
            im->tex = [g_dev newTextureWithDescriptor:td]; im->f = f; im->fmt = ci->imageFormat; im->type = VK_IMAGE_TYPE_2D;
            im->usage = ci->imageUsage;
            im->w = ci->imageExtent.width; im->h = ci->imageExtent.height; im->d = im->mips = im->layers = im->samples = 1;
            /* r105 (02-7): textura nula (sin device/OOM) daba un
             * swapchain «creado» imposible de presentar. */
            if (!im->tex) {
                for (uint32_t j = 0; j < i; j++) { handle_forget(sc->img[j]); mtl_ext_tex_release(sc->img[j]->serial); sc->img[j]->tex = nil; free(sc->img[j]); }   /* r221 (02-8) */
                free(im); pthread_cond_destroy(&sc->cv); pthread_mutex_destroy(&sc->mu); free(sc);
                RED8("swap chain image %u: no Metal texture", i);
                return VK_ERROR_OUT_OF_DEVICE_MEMORY;
            }
            im->serial = mtl_ext_tex((__bridge void *)im->tex);
            sc->img[i] = im;
            (void)handle_live(im, HK_SWAPIMAGE);   /* r221 (02-8): valida como imagen, destroy no-op */
        }
    }
    /* r116 (02-10): el oldSwapchain quedaba vivo y presentable en
     * paralelo; el original lo retira al recrear (ya no se adquiere de
     * el, y el guest lo destruye). Solo tras crear el nuevo: si la
     * creacion falla, el viejo sigue vivo. */
    /* r218 (02-2): un oldSwapchain ya destruido (recrear dos
     * veces con el mismo, el patrón de salida de r155) o
     * artesanal se desreferenciaba para poner retired: escritura
     * en memoria liberada. Solo si sigue vivo en el registro. */
    /* r219 (02-3): retired se escribia/leia pelado mientras el
     * resto del estado del swapchain va bajo sc->mu; un acquire
     * concurrente podia no ver el retiro. Bajo el mismo mutex. */
    if (ci->oldSwapchain && handle_kind_is(ci->oldSwapchain, HK_SWAPCHAIN)) {   /* r221 (02-8) */
        /* r227 (02-6): despertar un acquire bloqueado en el
         * retirado para que salga OUT_OF_DATE sin esperar un
         * present que puede no llegar. */
        pthread_mutex_lock(&ci->oldSwapchain->mu); ci->oldSwapchain->retired = 1; pthread_cond_broadcast(&ci->oldSwapchain->cv); pthread_mutex_unlock(&ci->oldSwapchain->mu);
    }
    VLOG("swap chain %ux%u format %d, %u images (at least %u requested), present mode %d", ci->imageExtent.width, ci->imageExtent.height, ci->imageFormat, sc->n, ci->minImageCount, ci->presentMode);
    *out = handle_live(sc, HK_SWAPCHAIN); return VK_SUCCESS;
}
VKB(vkDestroySwapchainKHR, void, VkDevice d, VkSwapchainKHR sc, const VkAllocationCallbacks *a) {
    (void)d; (void)a; if (!handle_claim(sc, HK_SWAPCHAIN)) return;   /* r155 (02-3) */
    /* r219 (02-3): los tickets se leian pelados mientras present
     * los escribe bajo sc->mu; foto bajo el mutex y espera fuera. */
    uint64_t tickets[4] = {0};
    pthread_mutex_lock(&sc->mu); memcpy(tickets, sc->ticket, sizeof tickets); pthread_mutex_unlock(&sc->mu);
    for (uint32_t i = 0; i < sc->n && i < 4; i++) { if (tickets[i]) mtl_present_wait(tickets[i]); }   /* r105 (02-2) */
    // The present path keeps each texture until its presents have completed on the GPU, then lets it go (mtl_ext_tex_release); kept for good before, at every recreation
    for (uint32_t i = 0; i < sc->n && i < 4; i++) if (sc->img[i]) { handle_forget(sc->img[i]); mtl_ext_tex_release(sc->img[i]->serial); sc->img[i]->tex = nil; handle_quarantine(sc->img[i]); }   /* r221 (02-8); r222 (02-7) */   /* r105 (02-2) */
    pthread_cond_destroy(&sc->cv);
    pthread_mutex_destroy(&sc->mu);
    handle_quarantine(sc);
}
VK(vkGetSwapchainImagesKHR, VkResult, VkDevice d, VkSwapchainKHR sc, uint32_t *n, VkImage *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *n); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, n, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 n = (__typeof__(n))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(n?r132_bytes(*n,sizeof *out,1<<20):0); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;

    (void)d; if (!handle_kind_is(sc, HK_SWAPCHAIN) || !n) return VK_ERROR_SURFACE_LOST_KHR;   /* r105 (02-2); r221 (02-8) */
    if (!out) { *n = sc->n; return VK_SUCCESS; }
    uint32_t k = umin(*n, sc->n); memcpy(out, sc->img, k * sizeof *out); *n = k; return k < sc->n ? VK_INCOMPLETE : VK_SUCCESS;
}
static _Atomic uint64_t g_next_acq;   // pacing without the display link: the earliest time of the next acquire (one frame period after the previous one); r219 (02-1): acquires concurrentes lo leian/escribian pelado
static uint64_t vk_now_default(void) { return now_ns(); }
static int vk_ticket_ready_default(uint64_t tk) { return !tk || mtl_present_texture_ready(tk, 0); }
static int vk_ticket_wait_default(uint64_t tk, uint64_t timeout_ns) { return !tk || mtl_present_wait_timeout(tk, timeout_ns); }
static void vk_sleep_default(uint64_t ns) { struct timespec ts = {(time_t)(ns / 1000000000ull), (long)(ns % 1000000000ull)}; while (nanosleep(&ts, &ts) && errno == EINTR) {} }   /* r201 (03-9): una senal acortaba la espera del acquire (el deadline del llamante ya se juzgo antes) */
static uint64_t (*g_vk_now_ns)(void) = vk_now_default;
static int (*g_vk_ticket_ready)(uint64_t tk) = vk_ticket_ready_default;
static int (*g_vk_ticket_wait)(uint64_t tk, uint64_t timeout_ns) = vk_ticket_wait_default;
static void (*g_vk_sleep_ns)(uint64_t ns) = vk_sleep_default;
static int (*g_vk_link_active)(void) = mtl_link_active;
static int (*g_vk_link_wait_tick)(int vsyncs, uint64_t timeout_ns) = mtl_link_wait_tick;

static uint64_t vk_rem_ns(uint64_t dl) {
    if (dl == UINT64_MAX) return UINT64_MAX;
    uint64_t now = g_vk_now_ns();
    return now >= dl ? 0 : dl - now;
}
// Snapshot unheld slots and prefer an immediately ready image starting at sc->next, else the unheld image with the oldest pending ticket.
// Returns 1 if an unheld candidate exists (with *out_ready set when ready now), or 0 if every image is currently held by the guest.
static int vk_pick_image(VkSwapchainKHR sc, uint32_t *out_idx, uint64_t *out_tk, int *out_ready) {
    uint8_t held[sizeof sc->held]; uint64_t ticket[sizeof sc->ticket / sizeof sc->ticket[0]];
    const uint32_t n = sc->n;
    pthread_mutex_lock(&sc->mu);
    const uint32_t start = sc->next;
    memcpy(held, sc->held, sizeof held);
    memcpy(ticket, sc->ticket, sizeof ticket);
    pthread_mutex_unlock(&sc->mu);
    for (uint32_t off = 0; off < n; off++) {
        uint32_t c = (start + off) % n;
        if (!held[c] && g_vk_ticket_ready(ticket[c])) { *out_idx = c; *out_tk = ticket[c]; *out_ready = 1; return 1; }
    }
    int found = 0; uint32_t best = 0; uint64_t best_tk = UINT64_MAX;
    for (uint32_t off = 0; off < n; off++) {
        uint32_t c = (start + off) % n;
        if (!held[c] && (!found || ticket[c] < best_tk)) { found = 1; best = c; best_tk = ticket[c]; }
    }
    if (found) { *out_idx = best; *out_tk = best_tk; *out_ready = 0; return 1; }
    *out_ready = 0;
    return 0;
}
// Try to atomically claim an already-ready unheld image whose ticket has not changed since it was checked.
// r227 (02-6): -1 si el swapchain se retiro (recrear con el como
// oldSwapchain) mientras el acquire esperaba: retired solo se
// miraba al entrar y el acquire bloqueado acababa reclamando una
// imagen del retirado en vez de salir VK_ERROR_OUT_OF_DATE_KHR.
static int vk_try_claim(VkSwapchainKHR sc, uint32_t idx, uint64_t expected_tk) {
    pthread_mutex_lock(&sc->mu);
    if (sc->retired) { pthread_mutex_unlock(&sc->mu); return -1; }
    int ok = !sc->held[idx] && sc->ticket[idx] == expected_tk;
    if (ok) { sc->held[idx] = 1; sc->next = (idx + 1) % sc->n; }
    pthread_mutex_unlock(&sc->mu);
    return ok;
}
// FIFO pacing for blocking callers, bounded by one monotonic deadline dl. Returns 1 when paced (with *next_acq_out set for commit on success), 0 on deadline expiry.
static int vk_pace_wait(uint64_t dl, uint64_t *next_acq_out) {
    int fps = mtl_fps_target();   /* r240 (02-6): pedido tres veces por acquire (periodo y vsyncs) */
    uint64_t period = 1000000000ull / (uint64_t)fps;
    if (g_vk_link_active()) {
        uint64_t cap = 2 * period;
        if (dl != UINT64_MAX) {
            uint64_t rem = vk_rem_ns(dl);
            if (!rem) return 0;
            if (rem < cap) cap = rem;
        }
        int vsyncs = 60 / fps; if (vsyncs < 1) vsyncs = 1;   /* r240 (02-6) */   // 90/120 fps target (r22): 60/90 and 60/120 are 0 in integer division, and a 0-vsync wait is not a pace
        if (g_vk_link_wait_tick(vsyncs, cap)) {
            *next_acq_out = g_vk_now_ns() + period;
            return 1;
        }
        if (dl != UINT64_MAX && g_vk_now_ns() >= dl) return 0;   // caller deadline expired: do not fall through to nanosleep
    }
    uint64_t now = g_vk_now_ns();
    uint64_t next_acq = atomic_load_explicit(&g_next_acq, memory_order_relaxed);   /* r219 (02-1): una foto por espera */
    if (next_acq > now) {
        uint64_t need = next_acq - now;
        if (dl != UINT64_MAX) {
            uint64_t rem = now >= dl ? 0 : dl - now;
            if (need > rem) {
                if (rem) g_vk_sleep_ns(rem);
                return 0;
            }
        }
        g_vk_sleep_ns(need);
        now = g_vk_now_ns();
    }
    *next_acq_out = next_acq && now < next_acq + period ? next_acq + period : now + period;   /* r219 (02-1) */
    return 1;
}
VKB(vkAcquireNextImageKHR, VkResult, VkDevice d, VkSwapchainKHR sc, uint64_t timeout, VkSemaphore sem, VkFence f, uint32_t *idx) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *idx); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, idx, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 idx = (__typeof__(idx))r132_s0.host;

    (void)d;
    if (!handle_kind_is(sc, HK_SWAPCHAIN) || !idx || !sc->n) return VK_ERROR_SURFACE_LOST_KHR;   /* r221 (02-8) */
    if ((f && !handle_kind_is(f, HK_FENCE)) || (sem && !handle_kind_is(sem, HK_SEMAPHORE))) return VK_ERROR_SURFACE_LOST_KHR;   /* r103/r104 (02-2): n=0 colgaba con timeout infinito */
    pthread_mutex_lock(&sc->mu); int retired = sc->retired; pthread_mutex_unlock(&sc->mu);   /* r219 (02-3) */
    if (retired) return VK_ERROR_OUT_OF_DATE_KHR;   /* r116 (02-10): retirado al recrear, no se adquiere mas de el */
    if (timeout == 0) {
        for (uint32_t tries = 0; tries < sc->n + 1; tries++) {
            uint32_t c = 0; uint64_t tk = 0; int ready = 0;
            if (!vk_pick_image(sc, &c, &tk, &ready) || !ready) return VK_NOT_READY;
            int claimed = vk_try_claim(sc, c, tk);   /* r227 (02-6) */
            if (claimed < 0) return VK_ERROR_OUT_OF_DATE_KHR;
            if (claimed) {
                if (f) fence_publish(f, 0);   /* r241 (02-3) */
                *idx = c; return VK_SUCCESS;
            }
        }
        return VK_NOT_READY;
    }
    uint64_t start = g_vk_now_ns();
    uint64_t dl = timeout == UINT64_MAX || timeout > UINT64_MAX - start ? UINT64_MAX : start + timeout;
    uint64_t next_acq = atomic_load_explicit(&g_next_acq, memory_order_relaxed);   /* r219 (02-1) */
    if (!vk_pace_wait(dl, &next_acq)) return VK_TIMEOUT;
    for (;;) {
        uint32_t c = 0; uint64_t tk = 0; int ready = 0;
        if (vk_pick_image(sc, &c, &tk, &ready)) {
            if (!ready) {
                uint64_t rem = vk_rem_ns(dl);
                if (!rem || !g_vk_ticket_wait(tk, rem)) return VK_TIMEOUT;
            }
            int claimed = vk_try_claim(sc, c, tk);   /* r227 (02-6) */
            if (claimed < 0) return VK_ERROR_OUT_OF_DATE_KHR;
            if (claimed) {
                atomic_store_explicit(&g_next_acq, next_acq, memory_order_relaxed);   /* r219 (02-1) */
                if (f) fence_publish(f, 0);   /* r241 (02-3) */
                *idx = c; return VK_SUCCESS;
            }
            continue;
        }
        // Every image is currently held by the guest: wait for vkQueuePresentKHR to release one within the remaining budget
        pthread_mutex_lock(&sc->mu);
        if (sc->retired) { pthread_mutex_unlock(&sc->mu); return VK_ERROR_OUT_OF_DATE_KHR; }   /* r227 (02-6) */
        int all_held = 1;
        for (uint32_t j = 0; j < sc->n; j++) if (!sc->held[j]) { all_held = 0; break; }
        if (all_held) {
            if (dl == UINT64_MAX) {
                pthread_cond_wait(&sc->cv, &sc->mu);
            } else {
                uint64_t rem = vk_rem_ns(dl);
                if (!rem) { pthread_mutex_unlock(&sc->mu); return VK_TIMEOUT; }
                struct timespec rel = {(time_t)(rem / 1000000000ull), (long)(rem % 1000000000ull)};
                pthread_cond_timedwait_relative_np(&sc->cv, &sc->mu, &rel);
            }
        }
        pthread_mutex_unlock(&sc->mu);
    }
}
static uint64_t g_frames;
static void frame_end(void) {
    static uint64_t pd, pp, ps, pc, pdisp, pq, psdisp;
    uint64_t f = ++g_frames, dr = g_n_draw, pa = g_n_pass, su = g_n_submit, co = g_n_copy, di = g_n_disp, sk = g_n_skip, sd = g_n_skip_disp;
    if (f <= 3 || f % 300 == 0)
        VLOG("frame %llu: draws %llu (skipped %llu), dispatches %llu (skipped %llu), passes %llu, submits %llu, copies %llu (since the last record, %llu frames); pipelines so far %llu, buffer memory %.1f MB",
             (unsigned long long)f, (unsigned long long)(dr - pd), (unsigned long long)(sk - pq), (unsigned long long)(di - pdisp), (unsigned long long)(sd - psdisp),
             (unsigned long long)(pa - pp), (unsigned long long)(su - ps), (unsigned long long)(co - pc), (unsigned long long)(f <= 3 ? 1 : 300), (unsigned long long)g_n_pso, g_mem_bytes / 1048576.0);
    if (f <= 3 || f % 300 == 0) { pd = dr; pp = pa; ps = su; pc = co; pdisp = di; pq = sk; psdisp = sd; }
    dm_guest_frame_tick();
}
VKB(vkQueuePresentKHR, VkResult, VkQueue q, const VkPresentInfoKHR *pi) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *pi); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, pi, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 pi = (__typeof__(pi))r132_s0.host;
 if (!(!pi||(r132_list_add_chain(&r132_l,(void**)&(pi->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;
 if (!(!pi||(((pi->waitSemaphoreCount)<=64)&&r132_list_add(&r132_l,(void**)&(pi->pWaitSemaphores),(size_t)(pi->waitSemaphoreCount)*sizeof(VkSemaphore),0)&&((pi->swapchainCount)<=64)&&r132_list_add(&r132_l,(void**)&(pi->pSwapchains),(size_t)(pi->swapchainCount)*sizeof(VkSwapchainKHR),0)&&((pi->swapchainCount)<=64)&&r132_list_add(&r132_l,(void**)&(pi->pImageIndices),(size_t)(pi->swapchainCount)*sizeof(uint32_t),0)&&(pi->swapchainCount<=64)&&r132_list_add(&r132_l,(void**)&(pi->pResults),(size_t)pi->swapchainCount*sizeof(VkResult),1)))) return VK_ERROR_INITIALIZATION_FAILED;

    /* r227 (02-7): la validacion de abajo iba tras dm_gfx_enter:
     * un present invalido en fondo bloqueaba el hilo guest hasta
     * volver a primer plano en vez de salir con su error, al
     * reves que vkQueueSubmit, que valida antes de la puerta.
     * Validar primero; la puerta sigue antes de presentar. */
    (void)q;
    /* r102: pi/pSwapchains/pImageIndices nulos se desreferenciaban, y un
     * índice >= n (o un swapchain nulo) salía VK_SUCCESS sin presentar,
     * con la imagen held para siempre. Error por entrada y en el retorno;
     * las entradas válidas se presentan igual. */
    /* r201 (02-9): swapchainCount 0 presentaba nada y devolvia
     * VK_SUCCESS; Vulkan exige swapchainCount > 0. */
    if (!pi || !pi->swapchainCount || !pi->pSwapchains || !pi->pImageIndices) {
        RED1("vkQueuePresentKHR with no present info or arrays");
        return VK_ERROR_OUT_OF_DATE_KHR;
    }
    /* r116 (02-2): los semaforos de espera del present se descartaban:
     * presentaba aunque el que debia ordenarlo tras el render nunca se
     * senalizara, como submit/submit2 antes de r115/r116. */
    if (pi->waitSemaphoreCount && !pi->pWaitSemaphores) { RED1("vkQueuePresentKHR with semaphore count and no array"); return VK_ERROR_OUT_OF_HOST_MEMORY; }
    if (pi->waitSemaphoreCount) { RED1("vkQueuePresentKHR with %u wait semaphores not implemented", pi->waitSemaphoreCount); return VK_ERROR_FEATURE_NOT_PRESENT; }
    /* r120 (02-10): el pNext del present se descartaba: con una
     * fence de present en la cadena el guest la esperaba para
     * siempre y presentabamos como normal. */
    if (pi->pNext) { RED1("vkQueuePresentKHR with a pNext chain not implemented"); return VK_ERROR_FEATURE_NOT_PRESENT; }
    /* r231 (02-2): sin mutex propio, dos presents concurrentes
     * entraban en la puerta a la vez (la suspension esperaba a
     * ambos, presentando tras decidir fondo) y frame_end corria
     * en paralelo sobre sus estaticos planos (g_frames/pd/pp...).
     * Cerrojo antes de la puerta, hasta despues de frame_end. */
    pthread_mutex_lock(&g_pres_mu);
    dm_gfx_enter();   /* r227 (02-7) */
    pthread_mutex_lock(&g_qmu); uint64_t v = g_ev_val; pthread_mutex_unlock(&g_qmu);
    int crop[4]; dm_vi_layer_crop(crop);   // the vi layer crop (hle_vi.c): Super Mario Galaxy shows the top-left 1280x720 of its 1920x1080 swapchain in handheld mode
    int presentadas = 0;   /* r103 (02-1) */
    VkResult result = pi->swapchainCount > 16 ? VK_ERROR_OUT_OF_DATE_KHR : VK_SUCCESS;   /* r42/r102: pasadas 16 no se presentan; no decir éxito (pResults no se toca fuera de 16) */
    if (pi->swapchainCount > 16) RED1("vkQueuePresentKHR with %u swapchains, over 16", pi->swapchainCount);
    for (uint32_t i = 0; i < pi->swapchainCount && i < 16; i++) {  /* r42: swapchainCount guest; escribía pResults[] fuera */
        VkSwapchainKHR sc = pi->pSwapchains[i]; uint32_t k = pi->pImageIndices[i];
        if (!handle_kind_is(sc, HK_SWAPCHAIN)) {   /* r221 (02-8) */ if (pi->pResults) pi->pResults[i] = VK_ERROR_OUT_OF_DATE_KHR; result = VK_ERROR_OUT_OF_DATE_KHR; continue; }   /* r47/r102 */
        uint32_t n = umin(sc->n, (uint32_t)(sizeof sc->img / sizeof *sc->img));
        if (k >= n) {
            RED1("vkQueuePresentKHR image index %u of %u", k, n);
            if (pi->pResults) pi->pResults[i] = VK_ERROR_OUT_OF_DATE_KHR;
            result = VK_ERROR_OUT_OF_DATE_KHR;
            continue;
        }
        /* r104 (02-1): imagen nula o ticket 0 no es present éxito;
         * held se conserva y la entrada sale con error. */
        if (!sc->img[k]) {
            RED1("vkQueuePresentKHR null image %u", k);
            if (pi->pResults) pi->pResults[i] = VK_ERROR_OUT_OF_DATE_KHR;
            result = VK_ERROR_OUT_OF_DATE_KHR;
            continue;
        }
        /* r105 (02-6): la misma imagen dos veces en un present
         * sobrescribia el ticket y perdia la primera espera. */
        int duplicada = 0;
        for (uint32_t j = 0; j < i; j++)
            if (pi->pSwapchains[j] == sc && pi->pImageIndices[j] == k) duplicada = 1;
        if (duplicada) {
            RED1("vkQueuePresentKHR image %u presented twice in one call", k);
            if (pi->pResults) pi->pResults[i] = VK_ERROR_OUT_OF_DATE_KHR;
            result = VK_ERROR_OUT_OF_DATE_KHR;
            continue;
        }
        /* r116 (02-3): held se escribia pero nunca se leia al presentar:
         * la misma imagen dos veces en llamadas distintas, o una nunca
         * adquirida, se presentaba de nuevo con SUCCESS. Error por
         * entrada conservandola, como los demas errores de present. */
        /* r219 (02-2): comprobar held y soltar el mutex dejaba una
         * ventana check-then-act: dos presents concurrentes de la
         * misma imagen veian held=1, presentaban los dos y el
         * segundo ticket pisaba el primero. Reclamar en la misma
         * toma (held=2, presentando: acquire lo sigue viendo
         * ocupado) y restaurar a 1 si el present falla. */
        pthread_mutex_lock(&sc->mu); int held = sc->held[k] == 1; if (held) sc->held[k] = 2; pthread_mutex_unlock(&sc->mu);
        if (!held) {
            RED1("vkQueuePresentKHR image %u not acquired", k);
            if (pi->pResults) pi->pResults[i] = VK_ERROR_OUT_OF_DATE_KHR;
            result = VK_ERROR_OUT_OF_DATE_KHR;
            continue;
        }
        int fit = crop[0] >= 0 && crop[1] >= 0 && crop[2] > 0 && crop[3] > 0 &&
                  (int64_t)crop[0] + crop[2] <= sc->img[k]->w && (int64_t)crop[1] + crop[3] <= sc->img[k]->h;   /* r47: crop x+w desbordaba int */
        uint64_t tk = mtl_present_ext(sc->img[k]->serial, 1.0 / mtl_fps_target(), (__bridge void *)g_ev, v, fit ? crop : NULL, 0);   // top row first
        if (!tk) {
            pthread_mutex_lock(&sc->mu); if (sc->held[k] == 2) sc->held[k] = 1; pthread_mutex_unlock(&sc->mu);   /* r219 (02-2): sigue adquirida, como antes */
            RED1("vkQueuePresentKHR present ticket 0, image %u", k);
            if (pi->pResults) pi->pResults[i] = VK_ERROR_OUT_OF_DATE_KHR;
            result = VK_ERROR_OUT_OF_DATE_KHR;
            continue;
        }
        pthread_mutex_lock(&sc->mu);
        sc->ticket[k] = tk;
        sc->held[k] = 0;
        pthread_cond_broadcast(&sc->cv);
        pthread_mutex_unlock(&sc->mu);
        if (pi->pResults) pi->pResults[i] = VK_SUCCESS;
        presentadas++;
    }
    dm_gfx_leave();
    if (presentadas) frame_end();   /* r103 (02-1): sin presentar no hay tick */
    pthread_mutex_unlock(&g_pres_mu);   /* r231 (02-2) */
    return result;
}

// ---------- Function lookup ----------
static const hle_ent *g_vk_sec; static unsigned long g_vk_sec_sz;
static void vk_sec_init(void) {   /* r105 (02-8): sec/sz se publicaban sin sincronizar */
    g_vk_sec = (const hle_ent *)getsectiondata(DM_HOST_IMAGE, "__DATA", "swhle", &g_vk_sec_sz);
}
static void *vk_lookup(const char *name) {
    if (!name || strncmp(name, "vk", 2)) return NULL;
    /* r125 (02-4): un nombre guest sin cota se recorria entero,
     * se duplicaba con strdup sin mirar el fallo (un NULL en
     * seen[] tumbaba el siguiente lookup en strcmp) y salia crudo
     * al log. Ningun nombre vk real pasa de 96; mas largo no
     * existe y no se registra. */
    size_t n = strnlen(name, 97);
    if (n > 96) return NULL;
    /* r154 (02-4): cada lookup escaneaba la seccion entera (y la
     * lista seen bajo mutex) aunque el loader pidiera el mismo
     * nombre en bucle; ultimo acierto por contenido. La seccion
     * es inmutable tras vk_sec_init.
     * r155 (02-7): alternar dos nombres perdia siempre el unico
     * acierto y pagaba el escaneo entero por llamada, como
     * host_msl antes de r153 (02-5). Anillo de 4. */
    static char last_name[4][97]; static void *last_fn[4]; static int last_valid[4], last_next;
    static pthread_mutex_t last_mu = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&last_mu);
    for (int i = 0; i < 4; i++) if (last_valid[i] && !strcmp(last_name[i], name)) { void *f = last_fn[i]; pthread_mutex_unlock(&last_mu); return f; }
    pthread_mutex_unlock(&last_mu);
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, vk_sec_init);
    const hle_ent *sec = g_vk_sec; unsigned long sz = g_vk_sec_sz;
    void *fn = NULL;
    for (int pass = 0; pass < 2 && !fn; pass++) {
        size_t len = pass ? n - 3 : n;
        if (pass && (n < 4 || strcmp(name + n - 3, "KHR"))) break;   // second pass: an extension function promoted to core under the name without KHR
        for (unsigned long i = 0; i < sz / sizeof *sec && !fn; i++) if (!strncmp(sec[i].name, name, len) && !sec[i].name[len]) fn = sec[i].fn;
    }
    static const char *seen[512]; static int nseen; static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&mu);
    int known = 0; for (int i = 0; i < nseen; i++) if (!strcmp(seen[i], name)) { known = 1; break; }
    if (!known && nseen < 512) { char *dup = strdup(name); if (dup) seen[nseen++] = dup; VLOG("lookup %s → %s", vk_name_log(name), fn ? "host implementation" : "none (returns null)"); }   /* r125 (02-4) */
    pthread_mutex_unlock(&mu);
    pthread_mutex_lock(&last_mu);
    { int i = last_next; last_next = (last_next + 1) & 3; memcpy(last_name[i], name, n + 1); last_fn[i] = fn; last_valid[i] = 1; }   /* r154 (02-4); r155 (02-7) */
    pthread_mutex_unlock(&last_mu);
    return fn;
}
/* r66: core 1.1/swapchain/EDS2 anunciados sin función (salto a nulo). */
VK(vkEnumeratePhysicalDeviceGroups, VkResult, VkInstance i, uint32_t *n, VkPhysicalDeviceGroupProperties *g) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *n); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, n, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 n = (__typeof__(n))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(n?r132_bytes(*n,sizeof *g,1<<20):0); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, g, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 g = (__typeof__(g))r132_s1.host;
 for (uint32_t r132_i=0;g&&n&&r132_i<*n;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(g[r132_i].pNext),1)) return VK_ERROR_INITIALIZATION_FAILED;

    (void)i; if (!n) return VK_ERROR_INITIALIZATION_FAILED;   /* r104 (02-9) */
    if (!g) { *n = 1; return VK_SUCCESS; }
    if (!*n) return VK_INCOMPLETE;
    *n = 1; g[0].physicalDeviceCount = 1; g[0].physicalDevices[0] = &g_pdev; g[0].subsetAllocation = VK_FALSE; return VK_SUCCESS;
}
VK(vkGetPhysicalDeviceExternalBufferProperties, void, VkPhysicalDevice pd, const VkPhysicalDeviceExternalBufferInfo *info, VkExternalBufferProperties *p) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *info); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, info, (size_t)r132_n0)) return; }
 info = (__typeof__(info))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *p); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, p, (size_t)r132_n1)) return; }
 p = (__typeof__(p))r132_s1.host;
 if (!(!info||(r132_list_add_chain(&r132_l,(void**)&(info->pNext),0)))) return;
 if (!(!p||(r132_list_add_chain(&r132_l,(void**)&(p->pNext),1)))) return;

    (void)pd; (void)info; if (!p) return; memset(&p->externalMemoryProperties, 0, sizeof p->externalMemoryProperties);
}
VK(vkGetPhysicalDeviceExternalFenceProperties, void, VkPhysicalDevice pd, const VkPhysicalDeviceExternalFenceInfo *info, VkExternalFenceProperties *p) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *info); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, info, (size_t)r132_n0)) return; }
 info = (__typeof__(info))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *p); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, p, (size_t)r132_n1)) return; }
 p = (__typeof__(p))r132_s1.host;
 if (!(!info||(r132_list_add_chain(&r132_l,(void**)&(info->pNext),0)))) return;
 if (!(!p||(r132_list_add_chain(&r132_l,(void**)&(p->pNext),1)))) return;

    (void)pd; (void)info; if (!p) return; p->exportFromImportedHandleTypes = p->compatibleHandleTypes = 0; p->externalFenceFeatures = 0;
}
VK(vkGetPhysicalDeviceExternalSemaphoreProperties, void, VkPhysicalDevice pd, const VkPhysicalDeviceExternalSemaphoreInfo *info, VkExternalSemaphoreProperties *p) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *info); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, info, (size_t)r132_n0)) return; }
 info = (__typeof__(info))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *p); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, p, (size_t)r132_n1)) return; }
 p = (__typeof__(p))r132_s1.host;
 if (!(!info||(r132_list_add_chain(&r132_l,(void**)&(info->pNext),0)))) return;
 if (!(!p||(r132_list_add_chain(&r132_l,(void**)&(p->pNext),1)))) return;

    (void)pd; (void)info; if (!p) return; p->exportFromImportedHandleTypes = p->compatibleHandleTypes = 0; p->externalSemaphoreFeatures = 0;
}
VK(vkGetDeviceGroupPeerMemoryFeatures, void, VkDevice d, uint32_t heap, uint32_t local, uint32_t remote, VkPeerMemoryFeatureFlags *f) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *f); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, f, (size_t)r132_n0)) return; }
 f = (__typeof__(f))r132_s0.host;

    (void)d; (void)heap; (void)local; (void)remote; if (f) *f = 0;
}
VK(vkGetDescriptorSetLayoutSupport, void, VkDevice d, const VkDescriptorSetLayoutCreateInfo *ci, VkDescriptorSetLayoutSupport *s) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *s); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, s, (size_t)r132_n1)) return; }
 s = (__typeof__(s))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return;
 if (!(!s||(r132_list_add_chain(&r132_l,(void**)&(s->pNext),1)))) return;
 if (!(!ci||(((ci->bindingCount)<=4096)&&r132_list_add(&r132_l,(void**)&(ci->pBindings),(size_t)(ci->bindingCount)*sizeof(VkDescriptorSetLayoutBinding),0)))) return;
 for (uint32_t r132_i=0;ci&&ci->pBindings&&r132_i<ci->bindingCount;r132_i++) if (!((ci->pBindings[r132_i].descriptorCount<=(1u<<20))&&r132_list_add(&r132_l,(void**)&(ci->pBindings[r132_i].pImmutableSamplers),(size_t)ci->pBindings[r132_i].descriptorCount*sizeof(VkSampler),0))) /* r134: el parentesis invertido nunca copiaba con count en cota (guest en sitio) y solo copiaba para rechazar fuera de ella; cota del cuerpo (total 1<<20), no 4096 */ return;

    (void)d; if (!s) return;
    /* r112 (02-8): siempre TRUE, tambien para el layout que
     * vkCreateDescriptorSetLayout salta/rechaza (binding >=128,
     * duplicado, count 0, tipo invalido, total o push pasado): el
     * guest que pregunta antes de crear elegia ese layout. */
    s->supported = VK_FALSE;
    if (!ci || (ci->bindingCount && !ci->pBindings) || ci->bindingCount > MAXB ||
        (ci->flags & ~VK_DESCRIPTOR_SET_LAYOUT_CREATE_PUSH_DESCRIPTOR_BIT_KHR)) return;   /* r121 (02-10) */
    uint32_t total = 0, ndyn = 0; uint64_t seen[2] = {0, 0};
    for (uint32_t i = 0; i < ci->bindingCount; i++) {
        const VkDescriptorSetLayoutBinding *b = &ci->pBindings[i];
        /* r125 (02-1): tipo negativo (r124 lo cerro en create pero
         * no aqui), stageFlags ajenos y samplers inmutables en un
         * binding no-sampler o nulos daban supported=TRUE para un
         * layout que vkCreateDescriptorSetLayout salta. */
        if (b->binding >= 128 || !b->descriptorCount ||
            b->descriptorType < VK_DESCRIPTOR_TYPE_SAMPLER || b->descriptorType > VK_DESCRIPTOR_TYPE_INPUT_ATTACHMENT) return;
        if (b->stageFlags != VK_SHADER_STAGE_ALL &&
            (b->stageFlags & ~(VK_SHADER_STAGE_ALL_GRAPHICS | VK_SHADER_STAGE_COMPUTE_BIT))) return;
        if (b->pImmutableSamplers && b->descriptorType != VK_DESCRIPTOR_TYPE_SAMPLER &&
            b->descriptorType != VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER) return;
        if (b->descriptorCount > (1u << 20) - total) return;
        if (b->pImmutableSamplers)
            for (uint32_t j = 0; j < b->descriptorCount; j++)
                if (!handle_kind_is(b->pImmutableSamplers[j], HK_SAMPLER)) return;   /* r221 (02-3) */
        if (seen[b->binding / 64] >> (b->binding % 64) & 1) return;
        seen[b->binding / 64] |= 1ull << (b->binding % 64);
        total += b->descriptorCount;   /* cota ya mirada arriba, r125 (02-1) */
        if (is_dyn(b->descriptorType)) ndyn += b->descriptorCount;
    }
    if ((ci->flags & VK_DESCRIPTOR_SET_LAYOUT_CREATE_PUSH_DESCRIPTOR_BIT_KHR) &&
        (total > MAX_PUSH_DESCRIPTORS || ndyn)) return;
    s->supported = VK_TRUE;
}
VK(vkGetRenderAreaGranularity, void, VkDevice d, VkRenderPass rp, VkExtent2D *g) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *g); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, g, (size_t)r132_n0)) return; }
 g = (__typeof__(g))r132_s0.host;
 (void)d; (void)rp; if (g) *g = (VkExtent2D){1, 1}; }
VKB(vkAcquireNextImage2KHR, VkResult, VkDevice d, const VkAcquireNextImageInfoKHR *info, uint32_t *idx) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *info); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, info, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 info = (__typeof__(info))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *idx); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, idx, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 idx = (__typeof__(idx))r132_s1.host;
 if (!(!info||(r132_list_add_chain(&r132_l,(void**)&(info->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;

    if (!info || info->deviceMask != 1) return VK_ERROR_SURFACE_LOST_KHR;   /* r103 (02-2); r114 (02-5): deviceMask de otro dispositivo se ignoraba (hay uno) */
    if (info->pNext) { RED1("vkAcquireNextImage2KHR with a pNext chain not implemented"); return VK_ERROR_FEATURE_NOT_PRESENT; }   /* r120 (02-10) */
    return h_vkAcquireNextImageKHR(d, info->swapchain, info->timeout, info->semaphore, info->fence, idx);
}
VK(vkGetSwapchainStatusKHR, VkResult, VkDevice d, VkSwapchainKHR sc) { (void)d; return handle_kind_is(sc, HK_SWAPCHAIN) ? VK_SUCCESS : VK_ERROR_SURFACE_LOST_KHR; }   /* r221 (02-8) */
VK(vkGetPhysicalDevicePresentRectanglesKHR, VkResult, VkPhysicalDevice pd, VkSurfaceKHR s, uint32_t *n, VkRect2D *r) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *n); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, n, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 n = (__typeof__(n))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(n?r132_bytes(*n,sizeof *r,1<<20):0); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, r, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 r = (__typeof__(r))r132_s1.host;

    (void)pd; if (!n || !handle_kind_is(s, HK_SURFACE)) return VK_ERROR_INITIALIZATION_FAILED;   /* r104 (02-9); r221 (02-8); r115 (02-3): sin superficie contestaba un rectangulo */
    if (!r) { *n = 1; return VK_SUCCESS; }
    if (!*n) return VK_INCOMPLETE;
    *n = 1; r[0] = (VkRect2D){{0, 0}, surf_ext()}; return VK_SUCCESS;
}
VK(vkGetDeviceGroupSurfacePresentModesKHR, VkResult, VkDevice d, VkSurfaceKHR s, VkDeviceGroupPresentModeFlagsKHR *m) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *m); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, m, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 m = (__typeof__(m))r132_s0.host;

    (void)d; if (!m || !handle_kind_is(s, HK_SURFACE)) return VK_ERROR_INITIALIZATION_FAILED;   /* r115 (02-4); r221 (02-8) */
    *m = VK_DEVICE_GROUP_PRESENT_MODE_LOCAL_BIT_KHR; return VK_SUCCESS;
}
VK(vkGetDeviceGroupPresentCapabilitiesKHR, VkResult, VkDevice d, VkDeviceGroupPresentCapabilitiesKHR *c) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *c); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, c, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 c = (__typeof__(c))r132_s0.host;
 if (!(!c||(r132_list_add_chain(&r132_l,(void**)&(c->pNext),1)))) return VK_ERROR_INITIALIZATION_FAILED;
   /* r68: swapchain anunciado, gemelo ausente */
    (void)d; if (!c) return VK_ERROR_INITIALIZATION_FAILED; memset(c->presentMask, 0, sizeof c->presentMask); c->presentMask[0] = 1;
    c->modes = VK_DEVICE_GROUP_PRESENT_MODE_LOCAL_BIT_KHR; return VK_SUCCESS;
}
VKB(vkCreateSharedSwapchainsKHR, VkResult, VkDevice d, uint32_t n, const VkSwapchainCreateInfoKHR *ci, const VkAllocationCallbacks *a, VkSwapchainKHR *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(r132_bytes(n,sizeof *ci,1<<20)); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(r132_bytes(n,sizeof *out,1<<20)); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 for (uint32_t r132_i=0;ci&&r132_i<n;r132_i++) if (!r132_list_add_chain(&r132_l,(void**)&(ci[r132_i].pNext),0)) return VK_ERROR_INITIALIZATION_FAILED;
 for (uint32_t r132_i=0;ci&&r132_i<n;r132_i++) if (!((ci[r132_i].queueFamilyIndexCount<=64)&&r132_list_add(&r132_l,(void**)&(ci[r132_i].pQueueFamilyIndices),(size_t)ci[r132_i].queueFamilyIndexCount*sizeof(uint32_t),0))) /* r134: idem, parentesis invertido */ return VK_ERROR_INITIALIZATION_FAILED;

    if (!n || !ci || !out) return VK_ERROR_INITIALIZATION_FAILED;   /* r105 (02-2); r114 (02-6): n=0 devolvia SUCCESS sin crear ninguno */
    /* r126 (02-10): n sin cota leia ci[]/escribia out[] sin fin, y
     * si la i-esima fallaba las siguientes quedaban con lo que el
     * guest hubiera dejado en out[] (handles basura que luego
     * destruye). Cota como el resto de arrays guest y out[] a nulo
     * antes de crear ninguna. */
    if (n > 64) return VK_ERROR_OUT_OF_HOST_MEMORY;
    for (uint32_t i = 0; i < n; i++) out[i] = VK_NULL_HANDLE;
    VkResult r = VK_SUCCESS;
    for (uint32_t i = 0; i < n && r == VK_SUCCESS; i++) r = h_vkCreateSwapchainKHR(d, &ci[i], a, &out[i]);
    return r;
}
VK(vkCmdSetLogicOpEXT, void, VkCommandBuffer cb, VkLogicOp op) { if (!cb) { RED1("vkCmdSetLogicOpEXT with no command buffer"); return; }   /* r108 (02-1) */
    (void)cb; if (op != VK_LOGIC_OP_COPY) RED1("vkCmdSetLogicOpEXT(%d): logic op is not implemented (feature reported off)", op);
}
VK(vkCmdSetPatchControlPointsEXT, void, VkCommandBuffer cb, uint32_t n) { if (!cb) { RED1("vkCmdSetPatchControlPointsEXT with no command buffer"); return; }   /* r108 (02-1) */
    (void)cb; RED1("vkCmdSetPatchControlPointsEXT(%u): tessellation is not implemented (feature reported off)", n);
}
/* r67: core 1.0/1.1 anunciado sin función (salto a nulo). */
VK(vkGetDeviceMemoryCommitment, void, VkDevice d, VkDeviceMemory m, VkDeviceSize *bytes) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *bytes); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, bytes, (size_t)r132_n0)) return; }
 bytes = (__typeof__(bytes))r132_s0.host;
 (void)d; if (bytes) *bytes = handle_kind_is(m, HK_MEMORY) ? m->size : 0;   /* r221 (02-2) */ }   /* r105 (02-3) */
VK(vkGetPhysicalDeviceSparseImageFormatProperties, void, VkPhysicalDevice pd, VkFormat fmt, VkImageType type, VkSampleCountFlagBits samples,
VkImageUsageFlags usage, VkImageTiling tiling, uint32_t *n, VkSparseImageFormatProperties *props) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *n); if (r132_n0 < 0 || !r132_snap_out(&r132_s0, n, (size_t)r132_n0)) return; }
 n = (__typeof__(n))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(n?r132_bytes(*n,sizeof *props,1<<20):0); if (r132_n1 < 0 || !r132_snap_outz(&r132_s1, props, (size_t)r132_n1)) return; }
 props = (__typeof__(props))r132_s1.host;

(void)pd; (void)fmt; (void)type; (void)samples; (void)usage; (void)tiling; (void)props; if (n) *n = 0;   // sin sparse, como la forma 2; r105 (02-3)
}
VK(vkCreateSamplerYcbcrConversion, VkResult, VkDevice d, const VkSamplerYcbcrConversionCreateInfo *ci, const VkAllocationCallbacks *a, VkSamplerYcbcrConversion *out) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_snap_t r132_s1 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 { int64_t r132_n0 = (int64_t)(sizeof *ci); if (r132_n0 < 0 || !r132_snap_in(&r132_s0, ci, (size_t)r132_n0)) return VK_ERROR_INITIALIZATION_FAILED; }
 ci = (__typeof__(ci))r132_s0.host;
 { int64_t r132_n1 = (int64_t)(sizeof *out); if (r132_n1 < 0 || !r132_snap_out(&r132_s1, out, (size_t)r132_n1)) return VK_ERROR_INITIALIZATION_FAILED; }
 out = (__typeof__(out))r132_s1.host;
 if (!(!ci||(r132_list_add_chain(&r132_l,(void**)&(ci->pNext),0)))) return VK_ERROR_INITIALIZATION_FAILED;

(void)d; (void)a; if (!out || !ci) return VK_ERROR_INITIALIZATION_FAILED;   /* r105 (02-3); r115 (02-5): ci nulo nacia «creada» */
/* r115 (02-5): sin conversion implementada no nace un handle de
 * relleno con SUCCESS; el guest sigue como si la tuviera. */
RED1("vkCreateSamplerYcbcrConversion(format %d): ycbcr conversion not implemented", (int)ci->format);
*out = VK_NULL_HANDLE;
return VK_ERROR_FEATURE_NOT_PRESENT;
}
VK(vkDestroySamplerYcbcrConversion, void, VkDevice d, VkSamplerYcbcrConversion c, const VkAllocationCallbacks *a) { (void)d; (void)a; (void)handle_claim((void *)(uintptr_t)c, HK_YCBCR);   /* r221 (02-1): nunca nace, el reclamo sin tipo robaba cualquier handle vivo */ }   /* r155 (02-5): nunca nace (create da error), destruirla liberaba un puntero artesanal */
VK(vkGetInstanceProcAddr, PFN_vkVoidFunction, VkInstance i, const char *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 if (!r132_snap_str(&r132_s0, name, 4096)) return NULL;
 name = (__typeof__(name))r132_s0.host;
 (void)i; return (PFN_vkVoidFunction)vk_lookup(name); }
VK(vkGetDeviceProcAddr, PFN_vkVoidFunction, VkDevice d, const char *name) { /*r132 guest-en-sitio*/
 r132_snap_t r132_s0 __attribute__((cleanup(r132_snap_done))) = {0};
 r132_list_t r132_l __attribute__((cleanup(r132_list_done))) = {0};
 if (!r132_snap_str(&r132_s0, name, 4096)) return NULL;
 name = (__typeof__(name))r132_s0.host;
 (void)d; return (PFN_vkVoidFunction)vk_lookup(name); }

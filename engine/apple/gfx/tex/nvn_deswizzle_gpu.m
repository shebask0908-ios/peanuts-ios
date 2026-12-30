#import <Foundation/Foundation.h>   /* r130 (02-8): NSError/NSString propios, no de rebote por la cabecera reunida */
#import <Metal/Metal.h>   /* r130 (02-8): id<MTLComputePipelineState> y demas MTL* propios */
#import "nvn_deswizzle_gpu.h"
#import "../nvn/host_msl.h"
#include <os/lock.h>
#include <objc/message.h>   /* r127 (03-9): device de encoder/tabla MTL4 sin asumir la propiedad en el protocolo */
#include <stdio.h>   /* r124 (03-5): fprintf del fallo de init */
/* r182 (02-10): variante de geom con el layout ya calculado
 * (nvn_deswizzle.h); declarada aqui tambien por si la cabecera
 * staged de este TU no la trae todavia: la declaracion identica
 * duplicada es legal y el simbolo es el mismo. */
int nvn_deswizzle_geom_gobs_layout(const nvn_texdesc *d, const nvn_texlayout *layout, unsigned level, unsigned layer,
                                   uint32_t *row_bytes, uint32_t *rows, uint32_t *slices,
                                   uint64_t *base, unsigned *tileH, unsigned *tileD, uint32_t *bpb, uint32_t *gobs);

/* r102: los tres pipelines eran globales sin lock: un segundo hilo
 * podía ver g_nvn_deswz_pipeline ya asignado antes que direct/sparse
 * y volver con éxito usando pipelines nulos, y tras recrear el
 * MTLDevice se seguían usando pipelines del device anterior.
 * Publicación atómica bajo lock, atados al device (puntero +
 * registryID, como la caché de host_msl_lib), y cada uso toma una
 * foto bajo el mismo lock. */
static os_unfair_lock g_nvn_deswz_lk = OS_UNFAIR_LOCK_INIT;
static id<MTLComputePipelineState> g_nvn_deswz_pipeline, g_nvn_deswz_direct, g_nvn_deswz_sparse;
static void *g_nvn_deswz_dev;
static uint64_t g_nvn_deswz_registry;
static uint64_t g_nvn_deswz_failed_registry;   /* r151 (02-8): device cuyo pipeline principal ya fallo */
/* r127 (03-9): deswz_snapshot sin device retirado; toda foto compara registryID. */
/* r124 (03-5): la foto no comprobaba el device del encoder/buffers:
 * codificar con un pipeline de otro MTLDevice es error de validacion
 * Metal (abort con validacion puesta). El registryID viaja con la
 * foto y cada encode lo compara con el de sus recursos. */
static id<MTLComputePipelineState> deswz_snapshot_dev(int which, uint64_t registry) {
    os_unfair_lock_lock(&g_nvn_deswz_lk);
    id<MTLComputePipelineState> p = g_nvn_deswz_registry && g_nvn_deswz_registry == registry
        ? (which == 1 ? g_nvn_deswz_direct : which == 2 ? g_nvn_deswz_sparse : g_nvn_deswz_pipeline) : nil;
    os_unfair_lock_unlock(&g_nvn_deswz_lk);
    return p;
}
static os_unfair_lock g_nvn_deswz_init_lk = OS_UNFAIR_LOCK_INIT;   /* r124 (03-5): serializa init sin bloquear las fotos */

typedef struct {
    uint64_t src_off, dst_off, base, pitch, layer_stride, dst_img_stride;
    uint32_t row_bytes, rows, slices, th, td, gobs_x, gob2, layers;
} deswz_params_t;

// The kernels deswz, deswz_sparse and deswz_direct: dm/gfx/msl/deswz.metal

/* r104 (02-7) contrato: 0 = los tres pipelines; 1 = parcial usable
 * (deswz sí, direct/sparse según *_supported, no error total);
 * -1 = sin pipeline principal. Sin llamador en este árbol: el
 * llamador real del árbol reunido debe tratar 1 así (CI). */
int nvn_deswz_gpu_init(id<MTLDevice> dev) {
    if (!dev) return -1;
    uint64_t registry = dev.registryID;   /* r164 (02-10): registryID se pedia cuatro veces en init y por recurso en cada encode */
    /* r124 (03-5): la compilacion corria con g_nvn_deswz_lk tomado y
     * toda foto de encode esperaba a que acabara; y si el pipeline
     * principal fallaba se devolvia -1 sin decir el NSError. Init se
     * serializa con su propio lock, compila fuera del de las fotos y
     * publica al final. */
    os_unfair_lock_lock(&g_nvn_deswz_init_lk);
    /* r151 (02-8): sin marca de fallo, un init que falla se
     * reintentaba (libreria y pipeline) y se logueaba en cada
     * llamada para el mismo device. Una vez por device; otro
     * device lo intenta de nuevo. Parcial: un fallo transitorio
     * deja la via GPU apagada para ese device hasta reiniciar. */
    if (g_nvn_deswz_failed_registry && g_nvn_deswz_failed_registry == registry) {   /* r164 (02-10) */
        os_unfair_lock_unlock(&g_nvn_deswz_init_lk);
        return -1;
    }
    os_unfair_lock_lock(&g_nvn_deswz_lk);
    if (g_nvn_deswz_pipeline && g_nvn_deswz_dev == (__bridge void *)dev && g_nvn_deswz_registry == registry) {   /* r164 (02-10) */
        int falta_direct = !g_nvn_deswz_direct, falta_sparse = !g_nvn_deswz_sparse;
        os_unfair_lock_unlock(&g_nvn_deswz_lk);
        /* r218 (02-3): un fallo parcial (direct/sparse, p. ej.
         * OOM transitorio) quedaba para todo el proceso: el
         * re-init del mismo device devolvía 1 sin reintentar
         * nunca los que faltan. Reintentar solo esos, sin tocar
         * el principal que ya sirve. */
        if (falta_direct || falta_sparse) {
            NSError *error = nil;
            id<MTLLibrary> library = host_msl_lib(dev, nil, "deswz", &error);
            id<MTLComputePipelineState> direct_p = nil, sparse_p = nil;
            if (library && falta_direct) {
                id<MTLFunction> fn = [library newFunctionWithName:@"deswz_direct"];
                if (fn) direct_p = [dev newComputePipelineStateWithFunction:fn error:&error];
            }
            if (library && falta_sparse) {
                id<MTLFunction> fn = [library newFunctionWithName:@"deswz_sparse"];
                if (fn) sparse_p = [dev newComputePipelineStateWithFunction:fn error:&error];
            }
            os_unfair_lock_lock(&g_nvn_deswz_lk);
            if (g_nvn_deswz_registry == registry) {
                if (direct_p && !g_nvn_deswz_direct) g_nvn_deswz_direct = direct_p;
                if (sparse_p && !g_nvn_deswz_sparse) g_nvn_deswz_sparse = sparse_p;
            }
            int parcial = !g_nvn_deswz_direct || !g_nvn_deswz_sparse;
            os_unfair_lock_unlock(&g_nvn_deswz_lk);
            os_unfair_lock_unlock(&g_nvn_deswz_init_lk);
            return parcial ? 1 : 0;
        }
        os_unfair_lock_unlock(&g_nvn_deswz_init_lk);
        return 0;
    }
    /* Device distinto (o primer init): fuera los pipelines del anterior
     * antes de construir; si la construcción falla quedan nulos y los
     * encode devuelven -1, no un pipeline de otro device. */
    g_nvn_deswz_pipeline = g_nvn_deswz_direct = g_nvn_deswz_sparse = nil;
    g_nvn_deswz_dev = NULL; g_nvn_deswz_registry = 0;
    os_unfair_lock_unlock(&g_nvn_deswz_lk);
    NSError *error = nil;
    id<MTLLibrary> library = host_msl_lib(dev, nil, "deswz", &error);   // compiled when the host is built (dm/gfx/msl/deswz.metal)
    id<MTLFunction> function = library ? [library newFunctionWithName:@"deswz"] : nil;
    id<MTLComputePipelineState> pipeline = function ? [dev newComputePipelineStateWithFunction:function error:&error] : nil;
    if (!pipeline) {
        fprintf(stderr, "[dm] [RED] deswizzle GPU: no main pipeline (%s)\n",
                error.localizedDescription.UTF8String ?: "no library or function");
        g_nvn_deswz_failed_registry = registry;   /* r151 (02-8); r164 (02-10) */
        os_unfair_lock_unlock(&g_nvn_deswz_init_lk);
        return -1;
    }
    id<MTLFunction> direct = [library newFunctionWithName:@"deswz_direct"];
    id<MTLComputePipelineState> direct_p = direct ? [dev newComputePipelineStateWithFunction:direct error:&error] : nil;
    id<MTLFunction> sparse = [library newFunctionWithName:@"deswz_sparse"];
    id<MTLComputePipelineState> sparse_p = sparse ? [dev newComputePipelineStateWithFunction:sparse error:&error] : nil;
    os_unfair_lock_lock(&g_nvn_deswz_lk);
    g_nvn_deswz_pipeline = pipeline; g_nvn_deswz_direct = direct_p; g_nvn_deswz_sparse = sparse_p;
    g_nvn_deswz_dev = (__bridge void *)dev; g_nvn_deswz_registry = registry;   /* r164 (02-10) */
    os_unfair_lock_unlock(&g_nvn_deswz_lk);
    int parcial = !direct_p || !sparse_p;   /* r103 (02-10): 1 = falta algún pipeline; *_supported manda */
    os_unfair_lock_unlock(&g_nvn_deswz_init_lk);
    return parcial ? 1 : 0;
}

/* r127 (03-9): los *_supported no recibian device: tras recrear el
 * MTLDevice decian «soportado» con pipelines del anterior y el llamante
 * elegia la via que luego fallaba en el encode. RegistryID del device
 * del llamante, como deswz_snapshot_dev.
 * r128 (03-1): ni la cabecera nvn_deswizzle_gpu.h ni ningun llamante
 * estan en este arbol (solo esta TU): la cabecera staged y los
 * llamantes del arbol reunido deben declarar/llamar exactamente
 *   int nvn_deswz_gpu_sparse_supported(uint64_t registry);
 *   int nvn_deswz_gpu_direct_supported(const nvn_texdesc *d, uint64_t registry);
 * en el mismo cambio; el nombre de simbolo C no cambia, asi que un
 * objeto viejo mezclado no lo caza el enlazador, solo la compilacion
 * de cada TU (CI del arbol reunido antes de dar r127 03-9 por cerrado).
 * registry == 0 es «sin device» = no soportado, nunca un comodin:
 * pasar 0 apaga la via GPU en silencio, no significa «cualquiera». */
int nvn_deswz_gpu_sparse_supported(uint64_t registry) { return deswz_snapshot_dev(2, registry) != nil; }
/* RegistryID del device de un encoder/tabla MTL4, 0 si el objeto no
 * expone device. r128 (03-2): sin device verificable no se codifica,
 * ni del encoder ni de la tabla: aceptar el encoder sin selector
 * dejaba codificar con pipeline/tabla/buffers de otro MTLDevice, el
 * error de validacion Metal que r127 queria cerrar (la via no-M4 ya
 * exigia enc.device). Si el SDK no expone device en
 * MTL4ComputeCommandEncoder, el encode devuelve -1 y el llamante
 * cae a su via alternativa, en vez de codificar a ciegas. */
static uint64_t deswz_obj_registry(id obj) {
    if (!obj || ![obj respondsToSelector:@selector(device)]) return 0;
    id<MTLDevice> dev = ((id<MTLDevice> (*)(id, SEL))objc_msgSend)(obj, @selector(device));
    return dev ? dev.registryID : 0;
}
static int deswz_m4_devices_ok(id enc, id table, uint64_t registry) {
    uint64_t er = deswz_obj_registry(enc), tr = deswz_obj_registry(table);
    return er == registry && tr == registry;   /* r128 (03-2): encoder y tabla, device verificable y el mismo */
}

static int deswz_direct_desc_ok(const nvn_texdesc *d) {
    return d && d->format == 0x29 && (d->target == 4 || d->target == 9) &&
        !(d->flags & 0x38) && (d->samples == 0 || d->samples == 1) &&   /* r108: samples negativo pasaba el predicado y geom lo rechazaba */ d->width && d->height && d->width <= 64 && d->height <= 64 && d->depth >= 32;
}
int nvn_deswz_gpu_direct_supported(const nvn_texdesc *d, uint64_t registry) {   /* r127 (03-9) */
    // Prefer retained compression for large images. This path targets many
    // small array layers where per-face dispatch/copy overhead dominates.
    return deswz_snapshot_dev(1, registry) && deswz_direct_desc_ok(d);
}
int nvn_deswz_gpu_direct_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table,
                            id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, uint64_t src_off,
                            const nvn_texdesc *d, unsigned level, id<MTLTexture> view) {
    uint64_t preg = params ? params.device.registryID : 0;   /* r164 (02-10) */
    id<MTLComputePipelineState> direct_p = (enc && params && src && view && preg == src.device.registryID && preg == view.device.registryID) ? deswz_snapshot_dev(1, preg) : nil;   /* r102 foto bajo lock; r124 (03-5) mismo device */
    /* r127 (03-9): params/src/view se comparaban entre si, no el device
     * del encoder ni de la tabla: codificar con otro device es error de
     * validacion Metal. */
    void *params_contents = params ? params.contents : NULL; NSUInteger params_len = params ? params.length : 0, src_len = src ? src.length : 0;   /* r164 (02-10): contents/length repetidos */
    if (!direct_p || !deswz_direct_desc_ok(d) || !enc || !table || !params || !src || !view ||
        !deswz_m4_devices_ok(enc, table, preg) ||
        view.pixelFormat != MTLPixelFormatRGBA16Uint || view.textureType != MTLTextureType2DArray ||
        level >= view.mipmapLevelCount || (src_off & 7) || !params_contents || params_off > params_len   /* r108: storage privado, contents NULL */ || 64 > params_len - params_off) return -1;   /* params_off+64 envolvía */
    nvn_texlayout layout; nvn_tex_layout(d, &layout);
    uint32_t row,rows,slices,bpb,gobs;uint64_t base;unsigned th,td;
    if (nvn_deswizzle_geom_gobs_layout(d,&layout,level,0,&row,&rows,&slices,&base,&th,&td,&bpb,&gobs) || bpb != 8 || slices != 1 || td ||   /* r163 (02-4); r182 (02-10): layout ya calculado arriba, no otra vez dentro de geom */
        layout.size > src_len || src_off > src_len-layout.size || layout.layers != view.arrayLength ||   /* r164 (02-10) */
        view.width < d->width || view.height < d->height) return -1;   /* r99: el kernel escribe d->width×height por nivel; una vista menor recibía escrituras fuera de sus dimensiones y el éxito se daba por subida completa */
    struct {uint64_t src_off,base,layer_stride;uint32_t width,height,layers,level,th,gobs_x,gob2;} p = {
        src_off,base,layout.layer_size,MAX(d->width>>level,1u),MAX(d->height>>level,1u),layout.layers,level,th,MAX(gobs,(row+63u)/64u),(uint32_t)nvn_gob_order(d)};
    memcpy((uint8_t*)params_contents+params_off,&p,sizeof p);   /* r164 (02-10) */
    [enc setArgumentTable:table];[enc setComputePipelineState:direct_p];
    [table setAddress:src.gpuAddress atIndex:0];[table setAddress:params.gpuAddress+params_off atIndex:2];[table setTexture:view.gpuResourceID atIndex:0];
    [enc dispatchThreadgroups:MTLSizeMake((p.width+7)/8,(p.height+3)/4,p.layers) threadsPerThreadgroup:MTLSizeMake(8,4,1)];
    return 0;
}

/* Extensión de una capa/nivel dentro de src y del destino: sin esto el kernel
 * leía/escribía fuera de los buffers con offsets guest sin validar. */
static int deswz_extent_ok(const nvn_texdesc *d, const nvn_texlayout *layout, unsigned level, unsigned first_layer, unsigned layer_count,
                           uint64_t base, uint64_t src_off, uint64_t src_len, int sparse,
                           uint64_t dst_off, uint64_t dst_len, size_t dst_pitch, size_t dst_img_stride,
                           uint32_t row_bytes, uint32_t rows, uint32_t slices) {   /* r182 (02-10): layout del llamante, calculado una vez por encode */
    __auto_type layers = layout->layers; uint64_t layer_size = layout->layer_size;   /* r187 (02-10): layout->layers/layer_size y d->levels releidos en guardas y en los overflow por encode */
    if (!layer_count || first_layer >= layers || layer_count > layers - first_layer) return 0;
    __auto_type d_levels = d->levels;
    uint64_t level_end = (d_levels && level + 1 < d_levels) ? nvn_tex_level_offset(d, level + 1) : layer_size;
    /* base ya incluye first_layer*layer_size: compararlo con level_end
     * (offset dentro de la capa) rechazaba toda capa > 0, y src_need
     * omitía ese término. */
    uint64_t first_off, src_need;
    if (layer_size > (1ull << 62) ||
        __builtin_mul_overflow(layer_size, (uint64_t)first_layer, &first_off) ||
        base < first_off || level_end <= base - first_off) return 0;
    if (__builtin_mul_overflow(layer_size, (uint64_t)(layer_count - 1), &src_need) ||   /* r187 (02-10) */
        __builtin_add_overflow(src_need, first_off, &src_need) ||
        __builtin_add_overflow(src_need, level_end, &src_need)) return 0;
    if (sparse) {
        /* src no es el almacenamiento: es la tabla de páginas y src_off
         * la VA guest (el kernel indexa pt[(so>>12)-(src_off>>12)]).
         * Sumar src_off y comparar con src.length rechazaba siempre
         * el camino sparse. Lo que debe caber en src es la tabla:
         * una entrada de 8 B por página que el nivel toca. */
        uint64_t last;
        if (!src_need || __builtin_add_overflow(src_off, src_need - 1, &last)) return 0;
        uint64_t pages = (last >> 12) - (src_off >> 12) + 1;
        if (pages > src_len / 8) return 0;
    } else if (__builtin_add_overflow(src_need, src_off, &src_need) || src_need > src_len) return 0;
    uint64_t img;
    if (__builtin_mul_overflow((uint64_t)dst_pitch, (uint64_t)rows, &img) ||
        __builtin_mul_overflow(img, (uint64_t)slices, &img)) return 0;   /* envolvía a pequeño y dst_need pasaba */
    uint64_t dst_need;
    if (__builtin_mul_overflow((uint64_t)(layer_count > 1 ? dst_img_stride : 0), (uint64_t)(layer_count - 1), &dst_need) ||
        __builtin_add_overflow(dst_need, img, &dst_need) ||
        __builtin_add_overflow(dst_need, dst_off, &dst_need) || dst_need > dst_len) return 0;
    (void)row_bytes;
    return 1;
}

int nvn_deswz_gpu_encode(id<MTLComputeCommandEncoder> enc, id<MTLBuffer> src, uint64_t src_off,
                         const nvn_texdesc *d, unsigned level, unsigned layer,
                         id<MTLBuffer> dst, uint64_t dst_off, size_t dst_pitch) {
    uint64_t sreg = src ? src.device.registryID : 0;   /* r164 (02-10) */
    uint64_t dst_reg = dst ? dst.device.registryID : 0, enc_reg = enc ? enc.device.registryID : 0;   /* r167 (02-9): registryID de dst/enc y length de src/dst pedidos sueltos, y gobs_x rehecho para el dispatch */
    NSUInteger src_len = src ? src.length : 0, dst_len = dst ? dst.length : 0;
    id<MTLComputePipelineState> pipeline = (enc && src && dst && sreg == dst_reg) ? deswz_snapshot_dev(0, sreg) : nil;   /* r102; r124 (03-5) mismo device que encoder/buffers */
    if (!pipeline || !enc || !src || !dst || !d || enc_reg != sreg) return -1;
    uint32_t row_bytes, rows, slices, bpb, gobs;
    uint64_t base;
    unsigned th, td;
    nvn_texlayout layout; nvn_tex_layout(d, &layout);   /* r182 (02-10): una vez para geom y extent_ok (antes dos) */
    if (nvn_deswizzle_geom_gobs_layout(d, &layout, level, layer, &row_bytes, &rows, &slices, &base, &th, &td, &bpb, &gobs) || dst_pitch < row_bytes ||   /* r163 (02-4) */
        !deswz_extent_ok(d, &layout, level, layer, 1, base, src_off, src_len, 0, dst_off, dst_len, dst_pitch, 0, row_bytes, rows, slices)) return -1;   /* r167 (02-9) */
    NSUInteger gobs_x = (row_bytes + 63u) >> 6;   /* r167 (02-9) */
    deswz_params_t p = {
        src_off, dst_off, base, dst_pitch, 0, 0, row_bytes, rows, slices, th, td,
        MAX(gobs, (uint32_t)gobs_x), (uint32_t)nvn_gob_order(d), 1u   // GOB columns as laid out (nvn_tex_level_gobs)
    };
    [enc setComputePipelineState:pipeline];
    [enc setBuffer:src offset:0 atIndex:0];
    [enc setBuffer:dst offset:0 atIndex:1];
    [enc setBytes:&p length:sizeof p atIndex:2];
    NSUInteger gobs_y = (rows + 7u) >> 3;
    [enc dispatchThreadgroups:MTLSizeMake(gobs_x, gobs_y, slices) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
    return 0;
}

int nvn_deswz_gpu_encode_layers_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table,
                                   id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, size_t src_buf_off, uint64_t src_off, int sparse,
                                   const nvn_texdesc *d, unsigned level, unsigned first_layer, unsigned layer_count,
                                   id<MTLBuffer> dst, uint64_t dst_off, size_t dst_pitch, size_t dst_img_stride) {
    uint64_t preg = params ? params.device.registryID : 0;   /* r164 (02-10) */
    id<MTLComputePipelineState> pipeline = (enc && params && src && dst && preg == src.device.registryID && preg == dst.device.registryID) ? deswz_snapshot_dev(sparse ? 2 : 0, preg) : nil;   /* r102; r124 (03-5) mismo device */
    void *params_contents = params ? params.contents : NULL; NSUInteger params_len = params ? params.length : 0, src_len = src ? src.length : 0, dst_len = dst ? dst.length : 0;   /* r164 (02-10) */
    if (!pipeline || !enc || !table || !params || !params_contents || !src || !dst || !d || !layer_count ||
        !deswz_m4_devices_ok(enc, table, preg) || params_off > params_len   /* r127 (03-9) */   /* r108: idem */ || sizeof(deswz_params_t) > params_len - params_off || src_buf_off > src_len) return -1;   /* sumas que envolvían */
    uint32_t row_bytes, rows, slices, bpb, gobs;
    uint64_t base;
    unsigned th, td;
    nvn_texlayout layout; nvn_tex_layout(d, &layout);   /* r182 (02-10): una vez para geom, layer_stride y extent_ok (antes dos o tres) */
    if (nvn_deswizzle_geom_gobs_layout(d, &layout, level, first_layer, &row_bytes, &rows, &slices, &base, &th, &td, &bpb, &gobs) || dst_pitch < row_bytes) return -1;   /* r163 (02-4) */
    if (layer_count > 1 && slices != 1) return -1;
    uint64_t layer_stride = 0;
    if (layer_count > 1) {
        layer_stride = layout.layer_size;   /* r182 (02-10) */
        if (sparse && (layer_stride & 15)) return -1;
    }
    if (sparse && ((src_off | base) & 15)) return -1;
    if (!deswz_extent_ok(d, &layout, level, first_layer, layer_count, base, src_off, src_len - src_buf_off, sparse,
                         dst_off, dst_len, dst_pitch, dst_img_stride, row_bytes, rows, slices)) return -1;   /* r164 (02-10) */
    deswz_params_t p = {
        src_off, dst_off, base, dst_pitch, layer_stride, dst_img_stride,
        row_bytes, rows, slices, th, td, MAX(gobs, (row_bytes + 63u) >> 6),
        (uint32_t)nvn_gob_order(d), layer_count
    };
    memcpy((uint8_t *)params_contents + params_off, &p, sizeof p);   /* r164 (02-10) */
    [enc setArgumentTable:table];
    [enc setComputePipelineState:pipeline];
    [table setAddress:src.gpuAddress + src_buf_off atIndex:0];
    [table setAddress:dst.gpuAddress atIndex:1];
    [table setAddress:params.gpuAddress + params_off atIndex:2];
    NSUInteger gobs_x = (row_bytes + 63u) >> 6;
    NSUInteger gobs_y = (rows + 7u) >> 3;
    [enc dispatchThreadgroups:MTLSizeMake(gobs_x, gobs_y, layer_count > 1 ? layer_count : slices) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
    return 0;
}

int nvn_deswz_gpu_encode_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table,
                            id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, size_t src_buf_off, uint64_t src_off, int sparse,
                            const nvn_texdesc *d, unsigned level, unsigned layer,
                            id<MTLBuffer> dst, uint64_t dst_off, size_t dst_pitch) {
    return nvn_deswz_gpu_encode_layers_m4(enc, table, params, params_off, src, src_buf_off, src_off, sparse,
                                          d, level, layer, 1u, dst, dst_off, dst_pitch, 0);
}

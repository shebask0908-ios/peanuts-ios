// Shader reflection json (B: produced by translating the original Switch shaders, output of tools/dmsh_build.py) → fixed-length C arrays (nvn_refl.h)
#import "nvn_refl.h"
#include "dmsh_abi.h"   // the binding kinds the build writes (DMSH_KIND_*)
#import <Metal/Metal.h>
#include <limits.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

// Dummy texture type: same prefix rules as the original dummy_tex (an unbound texture slot reads 0 per D3D semantics)
// r104: devuelve 0 ante un tipo/formato no reconocido (antes caía en
// 2D float en silencio) y reconoce los enteros cortos que MSL expresa
// (<short>/<char> SINT, <ushort>/<uchar> UINT, <half> FLOAT).
/* r164 (02-8): t.length/prefix.length por prefijo probado (hasta
 * 18) y rangeOfString:@"<" reescaneando tras casar el prefijo;
 * longitud una vez y el '<' ya localizado por el prefijo. */
static int dummy_type_is(NSString *t, NSUInteger tlen, NSString *prefix, NSUInteger *lt) {
    NSUInteger plen = prefix.length;
    if (![t hasPrefix:prefix] || tlen <= plen || [t characterAtIndex:plen] != '<') return 0;
    *lt = plen; return 1;
}
static int dummy_kind(NSString *t, uint8_t *tt, uint8_t *pf) {
    if (![t isKindOfClass:[NSString class]]) return 0;
    NSUInteger tlen = t.length, lt = 0;   /* r164 (02-8) */
    MTLTextureType y;
    // A multisample slot (texelFetch of a multisample texture: URP's CopyDepth reads its MSAA depth through texture2d_ms) is its own type; read as 2D, the multisample
    // texture bound there was reported as a type mismatch, and the slot's dummy and handle pools took 2D textures, which Metal does not accept in it
    if (dummy_type_is(t, tlen, @"texture2d_ms_array", &lt) || dummy_type_is(t, tlen, @"depth2d_ms_array", &lt)) y = MTLTextureType2DMultisampleArray;
    else if (dummy_type_is(t, tlen, @"texture2d_ms", &lt) || dummy_type_is(t, tlen, @"depth2d_ms", &lt)) y = MTLTextureType2DMultisample;
    else if (dummy_type_is(t, tlen, @"texture2d_array", &lt) || dummy_type_is(t, tlen, @"depth2d_array", &lt)) y = MTLTextureType2DArray;
    else if (dummy_type_is(t, tlen, @"texturecube_array", &lt) || dummy_type_is(t, tlen, @"depthcube_array", &lt)) y = MTLTextureTypeCubeArray;
    else if (dummy_type_is(t, tlen, @"texturecube", &lt) || dummy_type_is(t, tlen, @"depthcube", &lt)) y = MTLTextureTypeCube;
    else if (dummy_type_is(t, tlen, @"texture3d", &lt)) y = MTLTextureType3D;
    else if (dummy_type_is(t, tlen, @"texture1d_array", &lt)) y = MTLTextureType1DArray;
    else if (dummy_type_is(t, tlen, @"texture1d", &lt)) y = MTLTextureType1D;
    else if (dummy_type_is(t, tlen, @"texture_buffer", &lt)) y = MTLTextureTypeTextureBuffer;
    else if (dummy_type_is(t, tlen, @"texture2d", &lt) || dummy_type_is(t, tlen, @"depth2d", &lt)) y = MTLTextureType2D;
    else return 0;
    *tt = (uint8_t)y;
    /* r249 (03-4): el elemento se casaba por prefijo y el resto
     * no se miraba: "texture2d<uintbasura", "texture2d<float>junk"
     * y "depth2d<loquesea>" entraban como tipos validos. Elemento
     * exacto delimitado por ',' o '>', cierre '>' al final y, si
     * hay cualificador, solo ", access::..." como escribe
     * SPIRV-Cross. */
    if ([t characterAtIndex:tlen - 1] != '>') return 0;
    if ([t characterAtIndex:0] == 'd') {
        NSUInteger at = lt + 1;
        int el_ok = (tlen - at > 5 && [t compare:@"float" options:0 range:NSMakeRange(at, 5)] == NSOrderedSame &&
                     ([t characterAtIndex:at + 5] == ',' || [t characterAtIndex:at + 5] == '>')) ||
                    (tlen - at > 4 && [t compare:@"half" options:0 range:NSMakeRange(at, 4)] == NSOrderedSame &&
                     ([t characterAtIndex:at + 4] == ',' || [t characterAtIndex:at + 4] == '>'));
        if (!el_ok) return 0;
        *pf = NVN_DPF_DEPTH;   /* r164 (02-8): solo depth* empieza por d; hasPrefix reescaneaba */
    } else {
        /* r162 (02-8): hasta diez containsString escaneaban el
         * tipo entero (hasta 1024) por binding de textura; el
         * elemento va tras el primer '<' (dummy_type_is ya lo
         * exigio) y se compara ahi, sin escanear el resto.
         * r164 (02-8): ese '<' es lt, sin rangeOfString. */
        NSUInteger at = lt + 1;
        #define EL_IS(w) (tlen - at > sizeof(w) - 1 && [t compare:@w options:0 range:NSMakeRange(at, sizeof(w) - 1)] == NSOrderedSame && \
                          ([t characterAtIndex:at + sizeof(w) - 1] == ',' || [t characterAtIndex:at + sizeof(w) - 1] == '>'))
        if (EL_IS("uint") || EL_IS("ulong") || EL_IS("ushort") || EL_IS("uchar")) *pf = NVN_DPF_UINT;
        else if (EL_IS("int") || EL_IS("long") || EL_IS("short") || EL_IS("char")) *pf = NVN_DPF_SINT;
        else if (EL_IS("float") || EL_IS("half")) *pf = NVN_DPF_FLOAT;
        else return 0;
        #undef EL_IS
    }
    {   /* r249 (03-4): tras el elemento, solo ", access::...".
         * r250 (03-5): aquello solo miraba el primer ", ": un
         * ", access::basura>", ", access::>" o un segundo campo
         * tras el acceso entraban igual. El sufijo entero es
         * ">" o ", access::<sample|read|write|read_write>>",
         * como escribe SPIRV-Cross, hasta el fin. */
        NSUInteger fin = lt + 1;
        while (fin < tlen && [t characterAtIndex:fin] != ',' && [t characterAtIndex:fin] != '>') fin++;
        if (fin >= tlen) return 0;
        if ([t characterAtIndex:fin] == '>') { if (fin != tlen - 1) return 0; }
        else {
            static NSString *const sufijos[] = {@", access::sample>", @", access::read>", @", access::write>", @", access::read_write>"};
            int ok = 0;
            for (int i = 0; i < 4 && !ok; i++)
                ok = tlen - fin == sufijos[i].length &&
                     [t compare:sufijos[i] options:0 range:NSMakeRange(fin, tlen - fin)] == NSOrderedSame;
            if (!ok) return 0;
        }
    }
    return 1;
}

// array<element, n> → n and the element type (0 and the type itself for anything else).
// r105: a malformed array<...> ("array<texture2d<float>, 32abc>", ", 0>", ", >")
// used to parse through intValue (32abc → 32) or as 0, which the TEX_UBO /
// SAMP_UBO callers read as "not an array" and bound one handle instead of n.
// It returns -1 now, and every caller refuses a negative length.
static int arr_len(NSString *ty, NSString **el) {
    *el = ty;
    if (![ty isKindOfClass:[NSString class]] || ![ty hasPrefix:@"array<"] || ![ty hasSuffix:@">"]) return 0;
    NSRange c = [ty rangeOfString:@", " options:NSBackwardsSearch];
    if (c.location == NSNotFound) return -1;
    *el = [ty substringWithRange:NSMakeRange(6, c.location - 6)];
    /* r162 (02-8): el numero se materializaba como substring por
     * binding array<...>; se parsea en el sitio, mismo rechazo. */
    NSUInteger num_at = NSMaxRange(c), num_n = ty.length - 1 - num_at;
    if (!num_n) return -1;
    long v = 0;
    for (NSUInteger i = 0; i < num_n; i++) {
        unichar ch = [ty characterAtIndex:num_at + i];
        if (ch < '0' || ch > '9') return -1;
        v = v * 10 + (ch - '0');
        if (v > 0x10000) return -1;   // far past every caller's limit; no overflow either
    }
    return v ? (int)v : -1;
}

// Whether a storage buffer binding may be written: current B reflection carries the translator's write flag ("rw"); old samples without it fall back to SPIRV-Cross's const device qualifier.
static NSArray *arr_or_empty(id v) { return [v isKindOfClass:[NSArray class]] ? v : @[]; }   /* tipos JSON inesperados: iterar un NSNumber lanzaba excepción */
// r102: en las secciones opcionales (raster/vin/fetch/...) un campo de tipo
// inesperado (NSDictionary/NSArray en vez de número) lanzaba
// NSInvalidArgumentException al pedir intValue/boolValue y tumbaba el
// proceso; ahora vale el defecto y la reflexión sigue o falla por su vía.
/* r108: un NSNumber fraccionario ("reg": 11.9, "off": 0.5) se truncaba
 * en silencio y enlazaba el slot/offset equivocado. Solo enteros
 * exactos; lo demás vale el defecto (opcionales) o se rechaza
 * (bindings, abajo), como el resto de guardas del archivo. */
static int num_es_entero(id v) {
    if (![v isKindOfClass:[NSNumber class]]) return 0;
    double d = [v doubleValue];
    return isfinite(d) && d == trunc(d);
}
/* r163 (02-5): num_int/num_uint/num_bool pedian doubleValue dos
 * veces (una en num_es_entero y otra al convertir) por campo de
 * cada seccion opcional; una sola lectura, mismo defecto. */
static int num_valor(id v, double *out) {
    if (![v isKindOfClass:[NSNumber class]]) return 0;
    double d = [v doubleValue];
    if (!isfinite(d) || d != trunc(d)) return 0;
    *out = d; return 1;
}
static int num_int(id v, int defecto) {
    double d;
    if (!num_valor(v, &d)) return defecto;
    return d < INT_MIN || d > INT_MAX ? defecto : (int)d;
}
static unsigned num_uint(id v) {
    double d;
    if (!num_valor(v, &d)) return 0;
    return d < 0 || d > UINT_MAX ? 0 : (unsigned)d;
}
static int num_bool(id v) { double d; return num_valor(v, &d) ? d != 0 : 0; }
/* r123 (03-7): u32 exacto obligatorio (first_store value): el
 * num_uint de un ausente/fraccionario/negativo daba 0 y se
 * guardaba ese 0 como valor de primera invocacion. */
static int num_u32_exact(id v, uint32_t *out) {
    double d;
    if (!num_valor(v, &d)) return 0;   /* r163 (02-5) */
    if (d < 0 || d > UINT32_MAX) return 0;
    *out = (uint32_t)d;
    return 1;
}
/* r112: clave de diccionario uv_* como location decimal estricta.
 * k.intValue parseaba "3abc" como 3 y "abc" como 0, y "03"/"3"
 * colisionaban en orden de diccionario. -1 si no es 0..31 decimal. */
static int refl_key_loc(id k) {
    if (![k isKindOfClass:[NSString class]]) return -1;
    NSString *s = k;
    NSUInteger slen = s.length;   /* r166 (02-4): s.length pedido cuatro veces por clave */
    if (!slen || slen > 2) return -1;
    if (slen == 2 && [s characterAtIndex:0] == '0') return -1;   /* r123 (03-7): "03" a secas valia 3 */
    int v = 0;
    for (NSUInteger i = 0; i < slen; i++) { unichar c = [s characterAtIndex:i]; if (c < '0' || c > '9') return -1; v = v * 10 + (c - '0'); }
    return v < 32 ? v : -1;
}
/* r163 (02-5): sbuf_rw rebuscaba rw/msl_type en el diccionario
 * aunque el bucle ya los tenia cacheados en nkv[9]/skv[2]. */
static int sbuf_rw(id rw, id ty) { if (rw) return num_bool(rw); return !([ty isKindOfClass:[NSString class]] && [ty hasPrefix:@"const "]); }
/* r182 (02-8): el despacho de kind era una cadena de hasta 44
 * isEqualToString por binding, peores para los kinds del final;
 * tabla nombre->id buscada una vez (diccionario, misma igualdad
 * NSString) y las ramas entran por id. Si dos macros expandieran al
 * mismo nombre, se guarda el primero, como en la cadena. */
enum { RBK_CBUF, RBK_SAMP, RBK_SAMP_TEX, RBK_TEX, RBK_TEX_UBO, RBK_SAMP_UBO, RBK_SAMP_ID, RBK_TEX_POOL, RBK_TEX_QUERY, RBK_TEX_META, RBK_SAMP_POOL, RBK_IMG_POOL, RBK_TEX_HTAB, RBK_SAMP_HTAB, RBK_TEX_C2D, RBK_SAMP_C2D, RBK_TEX_C2A, RBK_SAMP_C2A, RBK_IMG, RBK_TBUF, RBK_IMG_UBO, RBK_IMG_PUSH, RBK_TBUF_UBO, RBK_SBUF, RBK_UBO_PTR, RBK_SBUF_UBO, RBK_SBUF_PUSH, RBK_GEOMETRY, RBK_SUPPORT, RBK_GMEM_MAP, RBK_RT_SCENE, RBK_AS, RBK_RT_PARAMETERS, RBK_RT_ERRORS, RBK_RT_INSTANCE_SBT, RBK_RT_BANK0, RBK_RT_BANK3, RBK_GMEM_LOG, RBK_C1, RBK_CBSIZE, RBK_SBLEN, RBK_TBIAS, RBK_DRVCB, RBK_BORDER };
static int dmsh_kind_id(NSString *k) {
    static NSDictionary<NSString *, NSNumber *> *ids;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        static NSString *const nombres[] = { @DMSH_KIND_CBUF, @DMSH_KIND_SAMP, @DMSH_KIND_SAMP_TEX, @DMSH_KIND_TEX, @DMSH_KIND_TEX_UBO, @DMSH_KIND_SAMP_UBO, @DMSH_KIND_SAMP_ID, @DMSH_KIND_TEX_POOL, @DMSH_KIND_TEX_QUERY, @DMSH_KIND_TEX_META, @DMSH_KIND_SAMP_POOL, @DMSH_KIND_IMG_POOL, @DMSH_KIND_TEX_HTAB, @DMSH_KIND_SAMP_HTAB, @DMSH_KIND_TEX_C2D, @DMSH_KIND_SAMP_C2D, @DMSH_KIND_TEX_C2A, @DMSH_KIND_SAMP_C2A, @DMSH_KIND_IMG, @DMSH_KIND_TBUF, @DMSH_KIND_IMG_UBO, @DMSH_KIND_IMG_PUSH, @DMSH_KIND_TBUF_UBO, @DMSH_KIND_SBUF, @DMSH_KIND_UBO_PTR, @DMSH_KIND_SBUF_UBO, @DMSH_KIND_SBUF_PUSH, @DMSH_KIND_GEOMETRY, @DMSH_KIND_SUPPORT, @DMSH_KIND_GMEM_MAP, @DMSH_KIND_RT_SCENE, @DMSH_KIND_AS, @DMSH_KIND_RT_PARAMETERS, @DMSH_KIND_RT_ERRORS, @DMSH_KIND_RT_INSTANCE_SBT, @DMSH_KIND_RT_BANK0, @DMSH_KIND_RT_BANK3, @DMSH_KIND_GMEM_LOG, @DMSH_KIND_C1, @DMSH_KIND_CBSIZE, @DMSH_KIND_SBLEN, @DMSH_KIND_TBIAS, @DMSH_KIND_DRVCB, @DMSH_KIND_BORDER };
        NSMutableDictionary<NSString *, NSNumber *> *d = [NSMutableDictionary dictionaryWithCapacity:sizeof nombres / sizeof *nombres];
        for (size_t i = 0; i < sizeof nombres / sizeof *nombres; i++) if (!d[nombres[i]]) d[nombres[i]] = @((int)i);
        ids = [d copy];
    });
    NSNumber *n = ids[k];
    return n ? n.intValue : -1;
}
int nvn_refl_from_json(NSDictionary *j, nvn_refl *o, char *err, int errlen) {
    if (!o || !err || errlen <= 0) return 1;
    memset(o, 0, sizeof *o);
    if (![j isKindOfClass:[NSDictionary class]]) { snprintf(err, errlen, "reflection is not a dictionary"); return 1; }
    #define FAIL(...) do { snprintf(err, errlen, __VA_ARGS__); nvn_refl_free(o); return 1; } while (0)
    if (![j[@"route"] isEqual:@"B"]) FAIL("not a B reflection (route ≠ B; route A / PC-chain reflection is retired)");
    {   // Translated original Switch shaders: kind and NVN slot number are already parsed from the MSL member names by dmsh_build.py
        NSArray *bs = j[@"bindings"];
        if (![bs isKindOfClass:[NSArray class]]) FAIL("missing bindings");
        NSUInteger bs_n = bs.count;   /* r165 (02-1): count cuatro veces al abrir y por vuelta al emparejar */
        if (bs_n > NVN_REFL_MAXB) FAIL("%lu bindings, over the limit %d", (unsigned long)bs_n, NVN_REFL_MAXB);
        if (bs_n) {
            o->b = calloc(bs_n, sizeof(nvn_rbind));
            if (!o->b) FAIL("out of memory");
            o->b_cap = (uint16_t)bs_n;
        }
        o->route_b = 1; o->abi = 0;   // spirv-cross set 0 → [[buffer(0)]]
        int sbx_sized = 0, sbx_unsized = 0;
        /* r147 (02-2): duplicados y emparejado eran O(nb^2) con
         * comparaciones de nombres de hasta 1024 (r144 acoto el
         * nombre, no la cuadratica): una reflexion artesanal con
         * prefijo comun costaba cientos de millones de
         * comparaciones por shader. Conjuntos/diccionario con la
         * misma semantica y el mismo orden de FAIL: se inserta en
         * el mismo punto del bucle donde antes se escaneaba. */
        NSMutableSet<NSNumber *> *seen_aid = [NSMutableSet set];
        NSMutableSet<NSString *> *seen_nm = [NSMutableSet set];
        NSMutableIndexSet *seen_tbx = [NSMutableIndexSet indexSet];
        NSMutableSet<NSNumber *> *seen_sbx = [NSMutableSet set];
        NSMutableSet<NSNumber *> *seen_bw = [NSMutableSet set];
        /* r161 (02-10): las listas de claves y su dispatch_once
         * vivian dentro del bucle: una comprobacion atomica y dos
         * lecturas de estaticos por binding; una vez por shader,
         * mismo orden de FAIL dentro del bucle. */
        /* r162 (02-6): dispatch_once y dos lecturas de estaticos
         * por shader para unas claves constantes; arrays C de
         * literales, sin inicializacion en runtime. */
        static NSString *const sks[] = {@"kind", @"msl_name", @"msl_type", @"elem"};
        static NSString *const nks[] = {@"arg_id", @"off", @"soff", @"sreg", @"reg", @"raw_id", @"fixed", @"fetch1d", @"atomic", @"rw", @"n", @"bank", @"tbx", @"sbx", @"border_bit"};
        for (NSDictionary *b in bs) {
            if (![b isKindOfClass:[NSDictionary class]]) FAIL("a binding is not a dictionary");
            NSString *k = b[@"kind"]; nvn_rbind *r = &o->b[o->nb];
            /* r102: los tipos se asumían: kind/msl_name/msl_type/elem que no
             * fueran NSString, o fixed/rw/fetch1d/atomic/n/bank/tbx/sbx/
             * border_bit/raw_id que no fueran NSNumber, lanzaban excepción
             * ObjC sin atrapar (proceso muerto) en vez de devolver el error
             * que la firma promete. Una caché corrupta o de otra versión de
             * la cadena debe dar «shader no disponible», no tumbar la app. */
            /* r150 (02-4): los arrays literales se creaban por binding
             * (tres veces el de strings) y b[nk] se rebuscaba en el
             * diccionario en cada chequeo; estaticos y valor cacheado,
             * mismo orden de FAIL. */
            /* r151 (02-6): b[sk] se rebuscaba en el diccionario en
             * cada uno de los tres chequeos (12 busquedas por
             * binding); valores una vez, mismo orden de FAIL. */
            id skv[4]; for (int i = 0; i < 4; i++) skv[i] = b[sks[i]];
            for (int i = 0; i < 4; i++) { id sv = skv[i];   /* r168 (02-1): skv[i] dos veces por chequeo en los tres bucles, mismo orden de FAIL */
                if (sv && ![sv isKindOfClass:[NSString class]]) FAIL("B binding: %s is not a string", sks[i].UTF8String); }
            /* r144 (02-2): nombre/tipo artesanal enorme se
             * convertia a UTF-8 entero y el chequeo de
             * duplicados lo comparaba contra cada binding;
             * ningun identificador/tipo MSL llega a 1024. */
            for (int i = 0; i < 4; i++) { id sv = skv[i];   /* r168 (02-1) */
                if (sv && [sv length] > 1024) FAIL("B binding: %s is over 1024 characters", sks[i].UTF8String); }   /* r151 (02-6) */
            /* r135 (03-1): msl_name ausente daba [nil UTF8String]=NULL a
             * los %s de los FAIL tempranos (UB/crash en snprintf), y una
             * NSString con surrogate solitario da UTF8String NULL igual.
             * nm desde el principio y strings sin UTF-8 = corrupta. */
            for (int i = 0; i < 4; i++) { id sv = skv[i];   /* r168 (02-1) */
                const char *su = sv ? [sv UTF8String] : NULL;
                if (sv && !su) FAIL("B binding: a string field is not valid UTF-8");   /* r151 (02-6) */
                /* r270 (03-4): reaplicada r267 (03-3), ausente en el arbol
                 * vivo: un control o ESC se ecoaba crudo en los FAIL. */
                if (su) for (const unsigned char *q = (const unsigned char *)su; *q; q++)
                    if (*q < 0x20 || *q == 0x7f) FAIL("B binding: a string field holds a control character"); }
            NSString *nm = skv[1] ?: @"";   /* r152 (02-6) */
            const char *nm_utf8 = nm.UTF8String;   /* r167 (02-1): UTF8String pedido en cada FAIL del binding (60 sitios); nm vive todo el binding */
            if (![k isKindOfClass:[NSString class]]) FAIL("B binding: missing kind");
            /* r152 (02-6): r151 (02-6) cacheo los strings; los
             * numericos se rebuscaban en el diccionario en cada uso
             * de abajo (off/soff/sreg/arg_id... hasta cinco veces
             * por binding) y el chequeo booleano comparaba el
             * nombre contra cuatro strings por campo. Valores una
             * vez en nkv/nki (orden de nks), mismo orden de FAIL. */
            id nkv[15]; int nki[15];
            for (int i = 0; i < 15; i++) {
                NSString *nk = nks[i];
                const char *nk_utf8 = nk.UTF8String;   /* r168 (02-2): nk.UTF8String en cada FAIL del campo numerico (cuatro sitios) */
                id nv = b[nk];   /* r150 (02-4) */
                nkv[i] = nv; nki[i] = 0;
                if (nv && ![nv isKindOfClass:[NSNumber class]]) FAIL("B binding %s: %s is not a number", nm_utf8, nk_utf8);
                if (nv && !num_es_entero(nv)) FAIL("B binding %s: %s is not an integer", nm_utf8, nk_utf8);   /* r108 */
                /* r112: entero fuera de int truncaba en intValue antes
                 * de los rangos de abajo y podia caer en un slot/offset
                 * valido (reg=2^32+11 -> 11). Fuera de int: corrupta.
                 * Los campos booleanos solo admiten 0/1 (rw=2 era rw). */
                if (nv) {
                    double dv = [nv doubleValue];
                    if (dv < INT_MIN || dv > INT_MAX)
                        FAIL("B binding %s: %s is outside int range", nm_utf8, nk_utf8);
                    nki[i] = [nv intValue];
                    if ((i == 5 || i == 7 || i == 8 || i == 9) && nki[i] != 0 && nki[i] != 1)   /* raw_id/fetch1d/atomic/rw */
                        FAIL("B binding %s: %s is not 0/1", nm_utf8, nk_utf8);
                }
            }
            /* r102: arg_id duplicado (no nulo: el 0 es el defecto de los
             * bindings sin argument buffer) se pisaba en el argument buffer
             * y enlazaba la textura/buffer equivocado en silencio. */
            if (nki[0]) {
                NSNumber *aid_key = @((uint16_t)nki[0]);   /* r147 (02-2): misma truncacion que el escaneo */
                if ([seen_aid containsObject:aid_key]) FAIL("B binding %s: duplicate arg_id %d", nm_utf8, nki[0]);
                [seen_aid addObject:aid_key];
            }
            id rg = nkv[4]; int reg = [rg isKindOfClass:[NSNumber class]] ? [rg intValue] : -1, aid = nki[0];
            if (rg && reg < -1) FAIL("B binding %s: reg %d out of range", nm_utf8, reg);   /* r133 (03-1): reg=-2.. se guardaba como 0 en los kinds sin reg obligatorio */
            /* Los campos se guardan en uint16/uint8: sin rango truncaban a otro slot/offset
             * (una caché corrupta enlazaba la textura equivocada o leía handles de más). */
            if (reg > 0xffff || aid < 0 || aid > 0xffff) FAIL("B binding %s: reg %d / arg_id %d out of range", nm_utf8, reg, aid);
            if (nkv[1] && (nki[1] < 0 || nki[1] > 0xffff)) FAIL("B binding %s: off %d out of range", nm_utf8, nki[1]);
            if (nkv[2] && (nki[2] < 0 || nki[2] > 0xfffe)) FAIL("B binding %s: soff %d out of range", nm_utf8, nki[2]);
            if (nkv[3] && (nki[3] < 0 || nki[3] > 0xff)) FAIL("B binding %s: sreg %d out of range", nm_utf8, nki[3]);
            r->aid = (uint16_t)aid; r->reg = reg < 0 ? 0 : (uint16_t)reg; r->raw_id = nki[5];
            NSString *ty = skv[2];   /* r135 (03-1): nm ya esta definido arriba */
            /* r111: dos bindings con el mismo msl_name no vacio no se
             * rechazaban (arg_id/tbx/sbx/border si): el emparejado
             * sampler/textura por nombre (...Smplr, abajo) tomaba la
             * primera coincidencia y dos miembros MSL colisionaban en
             * el argument buffer. Reflexion corrupta: se rechaza. */
            if (nm.length) {
                if ([seen_nm containsObject:nm]) FAIL("B binding %s: duplicate msl_name", nm_utf8);   /* r147 (02-2) */
                [seen_nm addObject:nm];
            }
            NSString *el; int n = arr_len(ty, &el); if (!el) el = @"";   /* r133 (03-1): idem el en los FAIL */
            int ty_str = [ty isKindOfClass:[NSString class]];   /* r168 (02-3): isKindOfClass de ty en cada rama del kind y su UTF8String en cada FAIL de tipo */
            const char *ty_utf8 = ty_str ? [ty UTF8String] : "(missing)";   /* r168 (02-3) */
            int kind_samp = 0, kind_tex_c2a = 0;   /* r165 (02-2): la rama HTAB/C2D/C2A recomparaba el kind ya casado */
            int kind_id = dmsh_kind_id(k);   /* r182 (02-8): una busqueda en la tabla en vez de la cadena de isEqualToString */
            if (kind_id == RBK_CBUF) { int fx = nki[6]; if (fx < 0 || fx > 65536 || fx % 4) FAIL("B binding %s: %d bytes read at fixed offsets", nm_utf8, fx);
                r->kind = NVN_RB_CBUF; r->fixw = (uint16_t)(fx / 4); }
            else if (kind_id == RBK_SAMP) r->kind = NVN_RB_SAMP;
            else if (kind_id == RBK_SAMP_TEX) r->kind = NVN_RB_SAMPT;
            else if (kind_id == RBK_TEX) { r->kind = NVN_RB_TEX; if (!dummy_kind(ty, &r->dtt, &r->dpf)) FAIL("B binding %s: unknown texture type %s", nm_utf8, ty_utf8); r->f1d = nki[7]; }
            // An array of them (array<element, n>): the handles of a uniform buffer the shader indexes at run time (Ryujinx's texture array from a buffer, handle 0: the index is the handle's
            // byte offset ÷ 8, an NVN handle being 64-bit). Paper Mario: The Thousand-Year Door's reflection shaders: array<texture2d<float>, 32> fp_t2d_cb14_0, the handles of uniform slot 11
            else if (kind_id == RBK_TEX_UBO) { r->kind = NVN_RB_TEXU; if (!dummy_kind(el, &r->dtt, &r->dpf)) FAIL("B binding %s: unknown texture type %s", nm_utf8, [el isKindOfClass:[NSString class]] ? [el UTF8String] : "(missing)"); /* r128 (03-10): off obligatorio, alineado a 4 y handle entero en el bloque (como SBUF_PUSH) */ if (!nkv[1] || (nki[1] & 3) || nki[1] > 0xfff8) FAIL("B binding %s: uniform-buffer handle offset %#x out of range", nm_utf8, nki[1]); r->off = (uint16_t)nki[1]; o->bindless = 1;
                if (nkv[2]) { r->soff = (uint16_t)(nki[2] + 1); r->sreg = (uint8_t)nki[3]; }
                if (n) { if (n < 0 || n > 32) FAIL("B binding %s: array of %d", nm_utf8, n); r->n = (uint16_t)n; } }
            else if (kind_id == RBK_SAMP_UBO) { r->kind = NVN_RB_SAMPU; if (n > 0 && ![el isEqualToString:@"sampler"]) FAIL("B binding %s: sampler array of %s", nm_utf8, el.UTF8String);   /* r133 (03-2): array<, n> o de textura se aceptaba como samplers */ /* r128 (03-10): off obligatorio, alineado a 4 y handle entero en el bloque (como SBUF_PUSH) */ if (!nkv[1] || (nki[1] & 3) || nki[1] > 0xfff8) FAIL("B binding %s: uniform-buffer handle offset %#x out of range", nm_utf8, nki[1]); r->off = (uint16_t)nki[1]; o->bindless = 1;
                if (nkv[2]) { r->soff = (uint16_t)(nki[2] + 1); r->sreg = (uint8_t)nki[3]; }
                if (n) { if (n < 0 || n > 32) FAIL("B binding %s: array of %d", nm_utf8, n); r->n = (uint16_t)n; } }
            else if (kind_id == RBK_SAMP_ID) r->kind = NVN_RB_SAMPI;
            // The pools, indexed by the handle's IDs (nvn_refl.h TEXP / SAMPP): which texture is read is known only when the GPU runs the draw
            else if (kind_id == RBK_TEX_POOL) { r->kind = NVN_RB_TEXP; if (!dummy_kind(skv[3], &r->dtt, &r->dpf)) FAIL("B binding %s: unknown texture type %s", nm_utf8, [skv[3] isKindOfClass:[NSString class]] ? [skv[3] UTF8String] : "(missing)"); r->f1d = nki[7]; o->bindless = o->pool = o->tex_pool = 1; }
            else if (kind_id == RBK_TEX_QUERY) r->kind = NVN_RB_TEXQUERY;
            else if (kind_id == RBK_TEX_META) { if (reg < 0 || reg >= DMSH_SEPTEX_SLOT0 + DMSH_C2_SEP_SLOTS) FAIL("B binding %s: texture metadata slot %d out of range", nm_utf8, reg); r->kind = NVN_RB_TEXMETA; }
            else if (kind_id == RBK_SAMP_POOL) { r->kind = NVN_RB_SAMPP; o->bindless = o->pool = 1; }
            else if (kind_id == RBK_IMG_POOL) { NSString *el_p = skv[3]; r->kind = NVN_RB_IMGP; if (!dummy_kind(el_p, &r->dtt, &r->dpf)) FAIL("B binding %s: unknown texture type %s", nm_utf8, [el_p isKindOfClass:[NSString class]] ? [el_p UTF8String] : "(missing)");
                r->img_rd = [el_p isKindOfClass:[NSString class]] && [el_p containsString:@"access::read_write"];
                r->atom = nki[8] ? ([el_p containsString:@"<ulong"] ? 2 : 1) : 0;
                r->rw = r->atom || r->img_rd || ([el_p isKindOfClass:[NSString class]] && [el_p containsString:@"access::write"]);
                if (r->rw && r->dtt != MTLTextureTypeTextureBuffer) o->img_pool_rw = 1;
                o->bindless = o->pool = 1; }   // images indexed by the IDs the shader loads (img_pool_gpu)
            // A table of the handles in a uniform buffer (nvn_refl.h TEXH / SAMPH)
            else if (kind_id == RBK_TEX_HTAB || (kind_samp = kind_id == RBK_SAMP_HTAB)) { int samp = kind_samp;   /* r165 (02-2) */
                r->kind = samp ? NVN_RB_SAMPH : NVN_RB_TEXH; if (!samp) if (!dummy_kind(skv[3], &r->dtt, &r->dpf)) FAIL("B binding %s: unknown texture type %s", nm_utf8, [skv[3] isKindOfClass:[NSString class]] ? [skv[3] UTF8String] : "(missing)"); /* r128 (03-10): off obligatorio, alineado a 4 y handle entero en el bloque (como SBUF_PUSH) */ if (!nkv[1] || (nki[1] & 3) || nki[1] > 0xfff8) FAIL("B binding %s: uniform-buffer handle offset %#x out of range", nm_utf8, nki[1]); r->off = (uint16_t)nki[1]; o->bindless = o->htab = 1;
                if (nkv[2]) { r->soff = (uint16_t)(nki[2] + 1); r->sreg = (uint8_t)nki[3]; } }
            else if (kind_id == RBK_TEX_C2D || (kind_samp = kind_id == RBK_SAMP_C2D)) {   // proven c2-only dynamic slot array (BindlessElimination.IsC2SlotHandle)
                int samp = kind_samp;   /* r165 (02-2) */
                if (n < 1 || n > 32) FAIL("B binding %s: array of %d", nm_utf8, n);
                if (samp) {
                    if (![el isEqualToString:@"sampler"]) FAIL("B binding %s: dynamic slot sampler array of %s", nm_utf8, el.UTF8String);
                    r->kind = NVN_RB_SAMPD;
                } else if ([el hasPrefix:@"texture_buffer"]) {
                    r->kind = NVN_RB_TEXD; r->dtt = (uint8_t)MTLTextureTypeTextureBuffer; uint8_t tt; if (!dummy_kind(el, &tt, &r->dpf)) FAIL("B binding %s: unknown texture type %s", nm_utf8, [el isKindOfClass:[NSString class]] ? [el UTF8String] : "(missing)");
                } else if ([el hasPrefix:@"texture"] || [el hasPrefix:@"depth"]) {
                    r->kind = NVN_RB_TEXD; if (!dummy_kind(el, &r->dtt, &r->dpf)) FAIL("B binding %s: unknown texture type %s", nm_utf8, [el isKindOfClass:[NSString class]] ? [el UTF8String] : "(missing)");
                } else FAIL("B binding %s: dynamic slot texture array of %s", nm_utf8, el.UTF8String);
                r->f1d = nki[7];
                r->n = (uint16_t)n; o->dyn = 1;
            }
            else if ((kind_tex_c2a = kind_id == RBK_TEX_C2A) || kind_id == RBK_SAMP_C2A) {   // driver-table handles (nvn_refl.h TEXA / SAMPA); r165 (02-2)
                int words = (DMSH_C2_SAMP + DMSH_C2_ROW * DMSH_C2_SEP_SLOTS) / DMSH_C2_ROW, soff = nki[2];   // one element per c2 handle word (Program.cs C2HandleWords)
                int off = nki[1];
                if (!n && kind_tex_c2a && ty_str &&   /* r165 (02-2) */
                    ([ty hasPrefix:@"texture"] || [ty hasPrefix:@"depth"]) &&
                    off >= DMSH_C2_SAMP && off < DMSH_C2_SAMP + DMSH_C2_ROW * DMSH_C2_SEP_SLOTS && off % DMSH_C2_ROW == 0) n = 1;
                if (n < 1 || n > words) FAIL("B binding %s: array of %d", nm_utf8, n);
                if (soff < 0 || soff % DMSH_C2_ROW || soff >= DMSH_C2_SAMP + DMSH_C2_ROW * DMSH_C2_SEP_SLOTS) FAIL("B binding %s: sampler word at c2 byte %#x", nm_utf8, soff);
                r->kind = kind_tex_c2a ? NVN_RB_TEXA : NVN_RB_SAMPA; r->n = (uint16_t)n; r->off = (uint16_t)off; r->soff = (uint16_t)soff;   /* r165 (02-2) */
                if (r->kind == NVN_RB_TEXA) { if (!dummy_kind(el, &r->dtt, &r->dpf)) FAIL("B binding %s: unknown texture type %s", nm_utf8, [el isKindOfClass:[NSString class]] ? [el UTF8String] : "(missing)"); }
                else if (![el isEqualToString:@"sampler"]) FAIL("B binding %s: sampler array of %s", nm_utf8, el.UTF8String);   /* r133 (03-2) */
            }
            else if (kind_id == RBK_IMG) { r->kind = NVN_RB_IMG; if (!dummy_kind(ty, &r->dtt, &r->dpf)) FAIL("B binding %s: unknown texture type %s", nm_utf8, ty_utf8);   // rw: the shader writes it (access::write / read_write; a load-only view of the slot is not)
                r->img_rd = ty_str && [ty containsString:@"access::read_write"];
                r->rw = r->img_rd || (ty_str && [ty containsString:@"access::write"]); r->atom = nki[8] ? (ty_str && [ty containsString:@"<ulong"] ? 2 : 1) : 0; }   // 2: 64-bit atomics (texture2d<ulong>)
            else if (kind_id == RBK_TBUF) { r->kind = NVN_RB_TBUF; uint8_t tt; if (!dummy_kind(ty, &tt, &r->dpf)) FAIL("B binding %s: unknown texture type %s", nm_utf8, ty_utf8); }
            else if (kind_id == RBK_IMG_UBO) { r->kind = NVN_RB_IMGU; if (!dummy_kind(ty, &r->dtt, &r->dpf)) FAIL("B binding %s: unknown texture type %s", nm_utf8, ty_utf8); /* r128 (03-10): off obligatorio, alineado a 4 y handle entero en el bloque (como SBUF_PUSH) */ if (!nkv[1] || (nki[1] & 3) || nki[1] > 0xfff8) FAIL("B binding %s: uniform-buffer handle offset %#x out of range", nm_utf8, nki[1]); r->off = (uint16_t)nki[1]; o->bindless = 1;
                r->img_rd = ty_str && [ty containsString:@"access::read_write"];
                r->rw = r->img_rd || (ty_str && [ty containsString:@"access::write"]); r->atom = nki[8] ? (ty_str && [ty containsString:@"<ulong"] ? 2 : 1) : 0; }   // 2: 64-bit atomics (texture2d<ulong>)
            else if (kind_id == RBK_IMG_PUSH) {
                /* r128 (03-10): como SBUF_PUSH en r127: off presente,
                 * alineado a 4 y el handle entero (8 B) dentro del
                 * bloque push; antes off ausente valia 0 y uno
                 * desalineado enlazaba el handle desplazado. */
                int off = nki[1];
                if (!nkv[1] || off < 0 || (off & 3) || off + 8 > DMSH_PUSH_BLOCKS * DMSH_PUSH_SIZE) FAIL("B binding %s: push constant image offset %#x out of range", nm_utf8, off);
                r->kind = NVN_RB_IMGQ; if (!dummy_kind(ty, &r->dtt, &r->dpf)) FAIL("B binding %s: unknown texture type %s", nm_utf8, ty_utf8); r->off = (uint16_t)off; o->bindless = 1;
                r->img_rd = ty_str && [ty containsString:@"access::read_write"];
                r->rw = r->img_rd || (ty_str && [ty containsString:@"access::write"]); r->atom = nki[8] ? (ty_str && [ty containsString:@"<ulong"] ? 2 : 1) : 0; }
            else if (kind_id == RBK_TBUF_UBO) { r->kind = NVN_RB_TBUFU; uint8_t tt; if (!dummy_kind(ty, &tt, &r->dpf)) FAIL("B binding %s: unknown texture type %s", nm_utf8, ty_utf8); /* r128 (03-10): off obligatorio, alineado a 4 y handle entero en el bloque (como SBUF_PUSH) */ if (!nkv[1] || (nki[1] & 3) || nki[1] > 0xfff8) FAIL("B binding %s: uniform-buffer handle offset %#x out of range", nm_utf8, nki[1]); r->off = (uint16_t)nki[1]; o->bindless = 1;
                if (nkv[2]) { r->soff = (uint16_t)(nki[2] + 1); r->sreg = (uint8_t)nki[3]; } }
            else if (kind_id == RBK_SBUF) { r->kind = NVN_RB_SBUFP; r->rw = sbuf_rw(nkv[9], skv[2]); }
            else if (kind_id == RBK_UBO_PTR) r->kind = NVN_RB_UBOP;
            else if (kind_id == RBK_SBUF_UBO) { r->kind = NVN_RB_SBUFU; r->rw = sbuf_rw(nkv[9], skv[2]); /* r128 (03-10): off obligatorio, alineado a 4 y handle entero en el bloque (como SBUF_PUSH) */ if (!nkv[1] || (nki[1] & 3) || nki[1] > 0xfff8) FAIL("B binding %s: uniform-buffer handle offset %#x out of range", nm_utf8, nki[1]); r->off = (uint16_t)nki[1]; }
            else if (kind_id == RBK_SBUF_PUSH) {
                /* r127 (03-8): como IMG_PUSH; antes solo la cota generica
                 * uint16 y off ausente valia 0: una reflexion corrupta
                 * enlazaba el storage buffer fuera del bloque push. */
                int off = nki[1];
                if (!nkv[1] || off < 0 || (off & 3) || off + 8 > DMSH_PUSH_BLOCKS * DMSH_PUSH_SIZE) FAIL("B binding %s: push constant storage buffer offset %#x out of range", nm_utf8, off);
                r->kind = NVN_RB_SBUFQ; r->rw = sbuf_rw(nkv[9], skv[2]); r->off = (uint16_t)off; }
            else if (kind_id == RBK_GEOMETRY) { if (reg < 0 || reg > 4) FAIL("invalid geometry helper slot"); r->kind = NVN_RB_GEOMETRY; }
            else if (kind_id == RBK_SUPPORT) r->kind = NVN_RB_SUPPORT;
            else if (kind_id == RBK_GMEM_MAP) {
                r->kind = NVN_RB_GMEM; r->rw = nki[9];
                _Static_assert(DMSH_GPTR_MAX <= UINT8_MAX, "nvn_refl.gptr_cap must hold DMSH_GPTR_MAX sources");
                id sources = b[@"pointers"];
                int sources_arr = [sources isKindOfClass:[NSArray class]];   /* r167 (02-10): isKindOfClass y count de sources pedidos dos veces */
                NSUInteger scnt = sources_arr ? [sources count] : 0;
                if (sources && (!sources_arr || scnt > DMSH_GPTR_MAX || o->ngptr || o->gptr)) FAIL("B binding %s: invalid or duplicate raw pointer sources", nm_utf8);
                if (scnt) {
                    o->gptr = calloc(scnt, sizeof *o->gptr);
                    if (!o->gptr) FAIL("out of memory");
                    o->gptr_cap = (uint8_t)scnt;
                    for (id e in sources) {
                        if (![e isKindOfClass:[NSArray class]] || [e count] != 2 || !num_es_entero(e[0]) || !num_es_entero(e[1])) FAIL("B binding %s: a raw pointer source is not [slot, byte]", nm_utf8);   /* r108: fraccionario truncaba */
                        int sreg = num_int(e[0], -1), soff = num_int(e[1], -1);   /* r112: intValue truncaba fuera de int */
                        if (sreg < 0 || sreg >= 16 || soff < 0 || soff > 0xfff8 || o->ngptr >= o->gptr_cap) FAIL("B binding %s: raw pointer slot %d byte %d out of range", nm_utf8, sreg, soff);
                        for (int q = 0; q < o->ngptr; q++) if (o->gptr[q].reg == sreg && o->gptr[q].off == soff) FAIL("B binding %s: raw pointer source %d/%d duplicated", nm_utf8, sreg, soff);   /* r112 */
                        o->gptr[o->ngptr].reg = (uint8_t)sreg; o->gptr[o->ngptr].off = (uint16_t)soff; o->ngptr++;
                    }
                }
            }
            else if (kind_id == RBK_RT_SCENE) r->kind = NVN_RB_RT_SCENE;
            else if (kind_id == RBK_AS) { if (reg < 0 || reg >= DMSH_C0_AS_SLOTS) FAIL("B binding %s: acceleration structure slot %d out of range", nm_utf8, reg); r->kind = NVN_RB_AS; o->has_as = 1; }
            else if (kind_id == RBK_RT_PARAMETERS) r->kind = NVN_RB_RT_PARAMETERS;
            else if (kind_id == RBK_RT_ERRORS) r->kind = NVN_RB_RT_ERRORS;
            else if (kind_id == RBK_RT_INSTANCE_SBT) r->kind = NVN_RB_RT_INSTANCE_SBT;
            else if (kind_id == RBK_RT_BANK0) r->kind = NVN_RB_RT_BANK0;
            else if (kind_id == RBK_RT_BANK3) r->kind = NVN_RB_RT_BANK3;
            else if (kind_id == RBK_GMEM_LOG) { r->kind = NVN_RB_GMEML; r->rw = 1; }
            else if (kind_id == RBK_C1) r->kind = NVN_RB_C1;
            else if (kind_id == RBK_CBSIZE) r->kind = NVN_RB_CBSIZE;
            else if (kind_id == RBK_SBLEN) { if (o->sblen) FAIL("B binding %s: a second length table", nm_utf8); r->kind = NVN_RB_SBLEN; o->sblen = 1; }
            else if (kind_id == RBK_TBIAS) { int tn = nki[10];   // the offset table: its length in entries, as the shader declares it
                if (tn < 4 || tn > DMSH_TBIAS_SLOTS || tn % 4 || o->tbias_n) FAIL("B binding %s: offset table of %d entries", nm_utf8, tn);
                r->kind = NVN_RB_TBIAS; o->tbias_n = (uint16_t)tn; }
            else if (kind_id == RBK_DRVCB) { int bank = nki[11];   // r103: banco inválido era DRV0 en silencio
                if (bank != 0 && bank != 2 && bank != DMSH_PUSH_BANK) FAIL("B binding %s: driver-cb bank %d out of range", nm_utf8, bank);
                r->kind = bank == DMSH_PUSH_BANK ? NVN_RB_PUSH : bank == 2 ? NVN_RB_DRV2 : NVN_RB_DRV0; }
            else if (kind_id == RBK_BORDER) { if (o->border) FAIL("two border colour blocks"); if (o->nb >= 255) FAIL("B binding %s: too many bindings for the border colour index", nm_utf8);   /* r135: cierre r134 (03-9), border uint8 truncaba */ r->kind = NVN_RB_BORDER; o->border = (uint8_t)(o->nb + 1); }
            else FAIL("B binding kind %s not implemented (%s)", k.UTF8String, nm_utf8);
            int kind = r->kind;   /* r181 (02-1): r->kind comparado decenas de veces por binding en las guardas de abajo */
            if (kind == NVN_RB_TEXU || kind == NVN_RB_TEXA) r->f1d = nki[7];
            id tx = nkv[12];   // a buffer image's or buffer texture's index; rows also take a logical-width group after their leads
            if (tx) { int x = [tx intValue], arr = kind == NVN_RB_TEXA || kind == NVN_RB_TEXD, rows = r->f1d && r->dtt == MTLTextureType2D;
                int count = (r->n ? r->n : 1) * (rows ? 2 : 1);
                if (x < 0 || x > DMSH_TBIAS_SLOTS - count ||   /* r134 (03-2): x cerca de INT_MAX desbordaba x+count (UB) y el tbx truncaba a 0 en uint16 */ (kind != NVN_RB_IMG && kind != NVN_RB_IMGU && kind != NVN_RB_IMGQ && kind != NVN_RB_TBUF && kind != NVN_RB_TBUFU &&
                                                                            !(arr && r->dtt == (uint8_t)MTLTextureTypeTextureBuffer) && !rows))
                    FAIL("B binding %s: offset table index %d of a binding that is not an image or buffer texture, nor buffer rows", nm_utf8, x);
                /* r105: two bindings could claim overlapping offset-table
                 * spans (arg_id duplicates were refused in r102, these were
                 * not): the second one's offsets overwrote the first's. */
                if ([seen_tbx intersectsIndexesInRange:NSMakeRange((NSUInteger)x, (NSUInteger)count)]) FAIL("B binding %s: offset table entries %d..%d already taken", nm_utf8, x, x + count - 1);   /* r147 (02-2) */
                [seen_tbx addIndexesInRange:NSMakeRange((NSUInteger)x, (NSUInteger)count)];
                r->tbx = (uint16_t)(x + 1); }
            id sx = nkv[13];   // a bounded storage buffer's slot in the length table (dmsh_reflect.py; Ryujinx TranslationFlags.MetalStorageBounds)
            if (sx) { int x = [sx intValue];
                if (x < 0 || x >= DMSH_SBLEN_SLOTS || (kind != NVN_RB_SBUFP && kind != NVN_RB_UBOP && kind != NVN_RB_SBUFU && kind != NVN_RB_SBUFQ)) FAIL("B binding %s: length table slot %d of a binding that is not a storage buffer", nm_utf8, x);
                if ([seen_sbx containsObject:@(x)]) FAIL("B binding %s: length table slot %d already taken", nm_utf8, x);   // r105; r147 (02-2)
                [seen_sbx addObject:@(x)];
                r->sbx = (uint8_t)(x + 1);
                if (kind == NVN_RB_SBUFP || kind == NVN_RB_UBOP) sbx_sized = 1; else sbx_unsized = 1; }
            id bb = nkv[14];   // a twin sampler (dmsh_rewrite.py border_emu)
            if (bb) { int bit = [bb intValue]; if (bit < 0 || bit >= DMSH_BORDER_SAMPLERS || (kind != NVN_RB_SAMP && kind != NVN_RB_SAMPT && kind != NVN_RB_SAMPU && kind != NVN_RB_SAMPI) || r->n)
                    FAIL("B binding %s: border colour twin %d of a binding that is not one sampler", nm_utf8, bit);
                if ([seen_bw containsObject:@(bit)]) FAIL("B binding %s: border colour twin %d already taken", nm_utf8, bit);   // r105; r147 (02-2)
                [seen_bw addObject:@(bit)];
                r->bw = (uint8_t)(bit + 1); }
            if ((kind == NVN_RB_CBUF || kind == NVN_RB_SAMP || kind == NVN_RB_SAMPT || kind == NVN_RB_TEX || kind == NVN_RB_IMG || kind == NVN_RB_TBUF || kind == NVN_RB_SBUFP || kind == NVN_RB_UBOP || kind == NVN_RB_SBUFU || kind == NVN_RB_TEXU || kind == NVN_RB_SAMPU || kind == NVN_RB_SAMPI || kind == NVN_RB_IMGU || kind == NVN_RB_TBUFU || kind == NVN_RB_TEXH || kind == NVN_RB_SAMPH || kind == NVN_RB_TEXMETA) && reg < 0)
                FAIL("B binding %s has no resolved slot number", nm_utf8);
            o->nb++;
        }
        o->sblen_fits = (o->sblen && (sbx_sized || sbx_unsized)) ? 1 : 0;
        // Each sampler binding's paired texture: SPIRV-Cross splits a combined image sampler into <texture> and <texture>Smplr (and border_emu adds <texture>Smplr_w).
        // Every binding above took one entry of o->b, in order.
        /* r147 (02-2): emparejado por diccionario nombre->indice
         * (nombres no vacios unicos: duplicados rechazados arriba).
         * Nombre vacio puede repetirse: se precalcula el primer
         * compatible de cada clase para conservar el primero que
         * el escaneo encontraba, sin reescanear por sampler. */
        NSMutableDictionary<NSString *, NSNumber *> *by_nm = [NSMutableDictionary dictionary];
        NSMutableDictionary<NSNumber *, NSNumber *> *empty_texu = [NSMutableDictionary dictionary];
        int empty_tex = -1, empty_texa = -1;
        /* r153 (02-7): el emparejado releia msl_name de bs[k] en
         * los dos bucles y boxeaba @(k)/@(t->n) por binding;
         * nombres guardados en el primer bucle y NSNumber
         * pequenos cacheados (indices y n caben en 0..255 en
         * este camino; fuera de ahi, boxeo de siempre). */
        static NSNumber *small_num[256];
        /* r162 (02-6): dos hilos parseando reflexiones a la vez
         * escribian small_num sin sincronizar en la primera
         * llamada; una sola vez, como las claves de arriba. */
        static dispatch_once_t small_once;
        dispatch_once(&small_once, ^{ for (int i = 0; i < 256; i++) small_num[i] = @(i); });
        #define NUM256(v) ((int)(v) >= 0 && (int)(v) < 256 ? small_num[(int)(v)] : @((int)(v)))
        int pair_lim = o->nb < 0 ? 0 : o->nb < (int)bs_n ? o->nb : (int)bs_n;   /* r165 (02-1): bs.count/pair_names.count por vuelta */
        NSMutableArray *pair_names = [NSMutableArray arrayWithCapacity:(NSUInteger)pair_lim];
        for (int k = 0; k < pair_lim; k++) {
            NSString *kn = bs[k][@"msl_name"];
            [pair_names addObject:[kn isKindOfClass:[NSString class]] ? kn : NSNull.null];
            if (![kn isKindOfClass:[NSString class]]) continue;
            if (kn.length) { if (!by_nm[kn]) by_nm[kn] = NUM256(k); continue; }
            const nvn_rbind *t = &o->b[k]; int tkind = t->kind;   /* r181 (02-1) */
            if (tkind == NVN_RB_TEX && empty_tex < 0) empty_tex = k;
            else if (tkind == NVN_RB_TEXA && t->n == 1 && empty_texa < 0) empty_texa = k;
            else if (tkind == NVN_RB_TEXU && !empty_texu[NUM256(t->n)]) empty_texu[NUM256(t->n)] = NUM256(k);
        }
        for (int i = 0; i < pair_lim; i++) {   /* r165 (02-1) */
            nvn_rbind *r = &o->b[i]; id nm_obj = pair_names[i];
            NSString *nm = [nm_obj isKindOfClass:[NSString class]] ? nm_obj : nil;
            int rkind = r->kind;   /* r181 (02-1) */
            if ((rkind != NVN_RB_SAMP && rkind != NVN_RB_SAMPU && rkind != NVN_RB_SAMPI) || ![nm isKindOfClass:[NSString class]]) continue;
            if (r->bw && [nm hasSuffix:@DMSH_BORDER_TWIN]) nm = [nm substringToIndex:nm.length - (sizeof DMSH_BORDER_TWIN - 1)];
            if (![nm hasSuffix:@"Smplr"]) continue;
            NSString *tn = [nm substringToIndex:nm.length - 5];
            int k = -1;
            if (tn.length) {
                NSNumber *hit = by_nm[tn];
                if (hit) {
                    int cand = hit.intValue; const nvn_rbind *t = &o->b[cand];
                    int tkind = t->kind;   /* r181 (02-1) */
                    if ((tkind == NVN_RB_TEX && !r->n) || (tkind == NVN_RB_TEXU && t->n == r->n) || (tkind == NVN_RB_TEXA && !r->n && t->n == 1)) k = cand;
                }
            } else {
                if (!r->n && empty_tex >= 0) k = empty_tex;
                if (!r->n && empty_texa >= 0 && (k < 0 || empty_texa < k)) k = empty_texa;
                NSNumber *hit = empty_texu[NUM256(r->n)];
                if (hit && (k < 0 || hit.intValue < k)) k = hit.intValue;
            }
            if (k >= 0) { if (k >= 255) FAIL("B binding %d: too many bindings for the paired texture index", i);   /* r135: cierre r134 (03-9), ptex uint8 truncaba al binding equivocado */ r->ptex = (uint8_t)(k + 1); }
        }
        #undef NUM256
        for (int i = 0; i < o->nb; i++) {   // every offset table entry a binding takes lies in the table the shader declares
            const nvn_rbind *r = &o->b[i]; int count = (r->n ? r->n : 1) * (r->f1d && r->dtt == MTLTextureType2D ? 2 : 1);
            if (r->tbx && r->tbx - 1 + count > o->tbias_n) FAIL("B binding %d: offset table entries %d + %d past the table's %d", i, r->tbx - 1, count, o->tbias_n);
            if (r->sbx && !o->sblen) FAIL("B binding %d: a bounded storage buffer in a shader with no length table", i);
        }
        if (o->dyn) {   // DRV2 fills c2's texture/sampler tables with slot indices for TEXD/SAMPD, which would corrupt pooled texture/sampler handles read from c2
            for (int i = 0; i < o->nb; i++) { int kind = o->b[i].kind;   /* r171 (02-10): o->b[i].kind leido en cada rama de los dos barridos */
                if (kind == NVN_RB_TEXP || kind == NVN_RB_SAMPP)   /* r171 (02-10) */
                    FAIL("dynamic c2 slot array conflicts with pooled texture/sampler handles in the same shader");
            }   /* r171 (02-10) */
        }
        NSDictionary *dr = j[@"drv_reads"];
        if ([dr isKindOfClass:[NSDictionary class]]) { o->drv_read[0] = num_bool(dr[@"0"]); o->drv_read[2] = num_bool(dr[@"2"]); }   /* r123 (03-7): la clave presente con false contaba como leido */
        // A declared driver-segment binding means the shader reads it: the build's drv_reads scan (dmsh_build.py) matches only fragment-shader names (fp_c0 / fp_c2), so vertex and compute
        // shaders reading c0 got an all-zero segment (Link's Awakening's light culling multiplied the tile row by a zero workgroup count: every row's lights landed in row 0)
        for (int i = 0; i < o->nb; i++) { int kind = o->b[i].kind; if (kind == NVN_RB_DRV0) o->drv_read[0] = 1; else if (kind == NVN_RB_DRV2) o->drv_read[2] = 1; }   /* r171 (02-10) */
        NSArray *uf = j[@"drv_unfillable"];
        NSUInteger uf_n = [uf isKindOfClass:[NSArray class]] ? uf.count : 0;   /* r165 (02-1): uf.count cuatro veces */
        if (uf_n) {
            /* r145 (02-4): se recorria/convertia la lista entera
             * antes de fallar; solo los 8 que se nombran necesitan
             * ser strings, el resto solo cuenta. */
            /* r146 (02-4): cada uno de los 8 podia tener megabytes:
             * UTF8String los convertia enteros y el join los copiaba
             * para un error que snprintf recorta; como los campos
             * de binding (r144), pasado 1024 se falla sin nombrar. */
            /* r162 (02-7): el subarray de los 8 se creaba dos veces
             * (validar y unir) y j[@"c1"]/j[@"vertex_inputs"] se
             * rebuscaban tres veces cada uno por shader. */
            NSArray *uf8 = [uf subarrayWithRange:NSMakeRange(0, MIN(uf_n, (NSUInteger)8))];   /* r165 (02-1) */
            for (id e in uf8) {
                if (![e isKindOfClass:[NSString class]]) FAIL("drv_unfillable holds a non-string");
                if ([e length] > 1024) FAIL("reads driver-bank locations at run time that the replay layer cannot fill (%lu locations)", (unsigned long)uf_n);   /* r165 (02-1) */
                const char *eu = [e UTF8String];
                if (!eu) FAIL("drv_unfillable holds a non-string");   /* r102: componentsJoinedByString lanzaba; r135 (03-1): surrogate solitario, UTF8String NULL al %s */
                for (const unsigned char *q = (const unsigned char *)eu; *q; q++)   /* r270 (03-4): reaplicada r267 (03-3): el join de abajo lo ecoaba */
                    if (*q < 0x20 || *q == 0x7f) FAIL("reads driver-bank locations at run time that the replay layer cannot fill (%lu locations)", (unsigned long)uf_n);
            }
            /* r143 (02-2): unir la lista entera para un error que
             * snprintf recorta a errlen duplicaba en memoria una
             * reflexion corrupta enorme; los primeros y la cuenta. */
            FAIL("reads driver-bank locations at run time that the replay layer cannot fill: %s%s (%lu locations)",
                 [[uf8 componentsJoinedByString:@" "] UTF8String],
                 uf_n > 8 ? " ..." : "", (unsigned long)uf_n);   /* r165 (02-1) */
        }
        id c1v = j[@"c1"];   /* r162 (02-7) */
        NSString *c1 = [c1v isKindOfClass:[NSString class]] ? c1v : nil;
        if (c1v && !c1) FAIL("c1 is not a string");
        /* r164 (02-9): c1.length se pedia seis veces y
         * characterAtIndex por nibble; longitud una vez y
         * lectura por bloques con getCharacters. */
        NSUInteger c1_chars = c1.length;
        if (c1_chars % 2 || c1_chars / 2 > 0xffff) FAIL("c1 is %lu bytes: over the limit or an odd hex length", (unsigned long)c1_chars / 2);
        if (c1_chars && !(o->c1 = malloc(c1_chars / 2))) FAIL("c1 allocation of %lu bytes failed", (unsigned long)c1_chars / 2);
        if (c1_chars) { o->has_c1 = 1; o->c1_len = (uint16_t)(c1_chars / 2);
            /* r96: strtoul sin validar convertía "zz" en 0 y "1z" en 1: una
             * caché corrupta entraba con constantes c1 a cero en silencio
             * (y un sustituto suelto daba UTF8String nil a strtoul). */
            unichar chunk[512]; NSUInteger chunk_at = NSUIntegerMax;   /* r164 (02-9) */
            for (unsigned i = 0; i < o->c1_len; i++) { unsigned v = 0;
                for (unsigned q = 0; q < 2; q++) { NSUInteger pos = 2 * i + q;
                    if (pos < chunk_at || pos >= chunk_at + 512) { chunk_at = pos; [c1 getCharacters:chunk range:NSMakeRange(pos, MIN((NSUInteger)512, c1_chars - pos))]; }
                    unichar ch = chunk[pos - chunk_at];
                    unsigned d = ch >= '0' && ch <= '9' ? ch - '0' : ch >= 'a' && ch <= 'f' ? ch - 'a' + 10 : ch >= 'A' && ch <= 'F' ? ch - 'A' + 10 : 16;
                    if (d > 15) FAIL("c1 is not hex at byte %u", i);
                    v = v * 16 + d; }
                o->c1[i] = (uint8_t)v; } }
        id vin_list = j[@"vertex_inputs"];   /* r162 (02-7) */
        if (vin_list && ![vin_list isKindOfClass:[NSArray class]]) FAIL("vertex_inputs is not an array");
        for (NSDictionary *v in vin_list) {   // [[attribute(n)]]: n is the NVN vertex attribute number
            if (![v isKindOfClass:[NSDictionary class]]) FAIL("a vertex input is not a dictionary");
            id loc_v = v[@"location"], ty_v = v[@"msl_type"];   /* r163 (02-6): location/msl_type se rebuscaban en el diccionario por entrada */
            if (!num_es_entero(loc_v)) FAIL("a vertex input has no numeric location");   /* r108 */
            int loc = num_int(loc_v, -1);   /* r112: intValue truncaba fuera de int a una location valida */ NSString *t = [ty_v isKindOfClass:[NSString class]] ? ty_v : @"";
            /* r182 (02-9): o->nv leido en la cota, en cada vuelta de
             * duplicados y cinco veces al escribir o->v[o->nv]; local
             * y puntero a la entrada. */
            __auto_type nv = o->nv;
            if (loc < 0 || loc >= NVN_REFL_MAXV || nv >= NVN_REFL_MAXV) FAIL("B vertex input %d out of range", loc);
            for (int q = 0; q < nv; q++) if (o->v[q].loc == loc) FAIL("B vertex input %d duplicated", loc);   /* r102 */
            __auto_type vin = &o->v[nv];   /* r182 (02-9) */
            vin->loc = vin->nvn = (uint8_t)loc;
            /* r135 (03-2): short/char/ushort/uchar caian en FLOAT (solo
             * uint/int se reconocian): el atributo entero se declaraba
             * float. Mismos tipos cortos que dummy_kind (r104).
             * r182 (02-9): hasta seis hasPrefix sobre la misma cadena;
             * el primer caracter elige los prefijos a probar (mismos
             * tipos aceptados: un "ulong"/"sampler" sigue en FLOAT). */
            unichar c0 = t.length ? [t characterAtIndex:0] : 0;
            vin->ct = c0 == 'u' ? ([t hasPrefix:@"uint"] || [t hasPrefix:@"ushort"] || [t hasPrefix:@"uchar"] ? NVN_CT_UINT : NVN_CT_FLOAT)
                    : c0 == 'i' ? ([t hasPrefix:@"int"] ? NVN_CT_INT : NVN_CT_FLOAT)
                    : c0 == 's' ? ([t hasPrefix:@"short"] ? NVN_CT_INT : NVN_CT_FLOAT)
                    : c0 == 'c' ? ([t hasPrefix:@"char"] ? NVN_CT_INT : NVN_CT_FLOAT)
                    : NVN_CT_FLOAT;
            memset(vin->sh, 0xff, sizeof vin->sh);
            o->nv = nv + 1;   /* r182 (02-9) */
        }
        NSDictionary *vin = j[@"vin"];   // shadow inputs of the <key>_bv library (dmsh_vin.py): per input, the Metal attribute index of its float / other-sign declaration
        if ([vin isKindOfClass:[NSDictionary class]]) {
            uint32_t used = 0, sh_used = 0, loc_seen = 0;
            for (int i = 0; i < o->nv; i++) if (o->v[i].loc < 31) used |= 1u << o->v[i].loc;
            for (NSDictionary *e in arr_or_empty(vin[@"shadow"])) { if (![e isKindOfClass:[NSDictionary class]]) FAIL("shadow input is not a dictionary");
                int loc = num_int(e[@"location"], -1), v = 0;
                while (v < o->nv && o->v[v].loc != loc) v++;
                if (v == o->nv || loc >= 31) FAIL("shadow input for location %d, which is not a 0-30 input", loc);
                /* r111: dos entradas shadow para la misma location
                 * pisaban sh[ct] con indices distintos y el bit del
                 * primero quedaba consumido: reflexion corrupta. */
                if (loc_seen >> loc & 1) FAIL("shadow input for location %d duplicated", loc);
                loc_seen |= 1u << loc;
                const struct { NSString *k; int ct; } T[3] = { { @"float", NVN_CT_FLOAT }, { @"sint", NVN_CT_INT }, { @"uint", NVN_CT_UINT } };
                for (int q = 0; q < 3; q++) { id x = e[T[q].k]; if (!x) continue; int idx = num_int(x, -1);
                    if (idx < 0 || idx > 30 || used >> idx & 1 || T[q].ct == o->v[v].ct) FAIL("shadow input %s of location %d at attribute %d: out of 0-30, collides or of the input's own type", T[q].k.UTF8String, loc, idx);
                    used |= 1u << idx; sh_used |= 1u << idx; o->v[v].sh[T[q].ct] = (uint8_t)idx; }
            }
            o->has_vin = sh_used != 0;
        }
        NSDictionary *ra = j[@"raster"];
        o->pos_attr = -1; o->may_discard = 1; o->writes_smask = 1;
        if ([ra isKindOfClass:[NSDictionary class]]) {
            if (ra[@"pos_attr"]) { int pa = num_int(ra[@"pos_attr"], -1); o->pos_attr = (int8_t)(pa >= 0 && pa < 16 ? pa : -1); o->pos_w1 = [ra[@"pos_w"] isEqual:@"one"]; }
            if (ra[@"discard"]) o->may_discard = num_int(ra[@"discard"], 1) != 0;
            if (ra[@"sample_mask"]) o->writes_smask = num_int(ra[@"sample_mask"], 1) != 0;
            o->reads_prim_id = num_int(ra[@"primitive_id"], 0) != 0;
            o->early_z = num_int(ra[@"early_z"], 0) != 0;
            o->writes_depth = num_int(ra[@"writes_depth"], 0) != 0;
            o->pos_far = num_int(ra[@"far"], 0) != 0;
            /* r112: colors con entradas invalidas (9, "0", 1.5) se
             * ignoraban y la mascara parcial se marcaba conocida. */
            id colors_v = ra[@"colors"];   /* r163 (02-6): colors se rebuscaba tres veces */
            if ([colors_v isKindOfClass:[NSArray class]]) {
                /* r145 (02-5): una lista enorme de colores validos
                 * repetidos se recorria entera; hay 8 colores. */
                int ok = [colors_v count] <= 8;
                for (id c in ok ? colors_v : @[]) { int ci = num_int(c, -1); if (ci < 0 || ci >= 8) { ok = 0; break; } o->color_mask |= (uint8_t)(1u << ci); }
                o->color_known = ok;
                if (!ok) o->color_mask = 0;
            }
            /* r102: fcols/ucols/scols son uint8: 256 truncaba a 0. Fuera de
             * 0..255 no se marca conocido (no se inventa el valor).
             * r111: num_uint de un ausente/negativo da 0, asi que con
             * solo float_colors (o float_colors=-1) se marcaba
             * conocido con ceros inventados. Los tres, enteros
             * 0..255, o no se marca. */
            { int fc = num_int(ra[@"float_colors"], -1), uc = num_int(ra[@"uint_colors"], -1), sc = num_int(ra[@"sint_colors"], -1);
              if (fc >= 0 && fc <= 255 && uc >= 0 && uc <= 255 && sc >= 0 && sc <= 255) {
                o->fcols = (uint8_t)fc; o->fcols_known = 1;
                o->ucols = (uint8_t)uc; o->scols = (uint8_t)sc; } }
            /* r111: omap=-1 o >32 bits truncaba a un valor "conocido"
             * inventado (unsignedLongLongValue a uint32). */
            { double omap_d; id omap_v = ra[@"omap"];   /* r163 (02-6): omap se rebuscaba cuatro veces y doubleValue dos */
              if (num_valor(omap_v, &omap_d) && omap_d >= 0 && omap_d <= 4294967295.0) {
                o->omap = (uint32_t)omap_d; o->omap_known = 1; } }   /* r108, r111 */
        }
        int ra_dict = [ra isKindOfClass:[NSDictionary class]];   /* r167 (02-2): isKindOfClass de ra/ua/uv/fe y count de ua/uv repetidos en cada chequeo */
        NSDictionary *ua = ra_dict ? ra[@"uv_affine"] : nil;
        NSDictionary *uv = ra_dict ? ra[@"uv_from_attr"] : nil;
        /* r146 (02-3): diccionarios artesanales con millones de
         * claves invalidas se recorrian enteros saltandolas; las
         * locations validas son 0..31, pasado 1024 es corrupto y
         * se ignora el diccionario, como si no viniera. */
        NSUInteger ua_n = [ua isKindOfClass:[NSDictionary class]] ? ua.count : 0;
        NSUInteger uv_n = [uv isKindOfClass:[NSDictionary class]] ? uv.count : 0;
        if (ua_n > 1024) { ua = nil; ua_n = 0; }
        if (uv_n > 1024) { uv = nil; uv_n = 0; }
        NSArray *scr = ra_dict ? ra[@"screen"] : nil;
        if ([scr isKindOfClass:[NSArray class]]) { NSUInteger sn = MIN(scr.count, (NSUInteger)32); for (NSUInteger si = 0; si < sn; si++) { int ki = num_int(scr[si], -1); if (ki >= 0 && ki < 32) o->scr_locn |= 1u << ki; } }   /* r145 (02-5): 32 locations, el resto no aporta; r163 (02-6): subarray nuevo por shader solo para acotar (idem mixed_regs/per_vertex) */
        NSDictionary *fe = j[@"fetch"];
        int fe_dict = [fe isKindOfClass:[NSDictionary class]];   /* r167 (02-2) */
        int need_bf = ua_n || uv_n || fe_dict;
        if (need_bf) {
            o->bf = calloc(1, sizeof *o->bf);
            if (!o->bf) FAIL("out of memory");
            o->bf_owned = 1;
            memset(o->bf->uv_attr, -1, sizeof o->bf->uv_attr); memset(o->bf->uv_aff_attr, -1, sizeof o->bf->uv_aff_attr);
        }
        if (o->bf && ua_n) {   /* r167 (02-2) */ uint32_t seen = 0; for (NSString *k in ua) { int l = refl_key_loc(k); NSDictionary *e = ua[k]; if (l < 0 || ![e isKindOfClass:[NSDictionary class]]) continue;   /* r112 */
            if (seen >> l & 1) { o->bf->uv_aff_attr[l] = -1; continue; } seen |= 1u << l;
            int a = num_int(e[@"attr"], -1);
            if (l < 0 || l >= 32 || a < 0 || a >= 16) continue;
            NSArray *refs[4] = {e[@"sx"], e[@"ox"], e[@"sy"], e[@"oy"]}; int ok = 1;
            for (int q = 0; q < 4; q++) { NSArray *r = refs[q]; if (![r isKindOfClass:[NSArray class]] || r.count != 3) { ok = 0; break; }
                int sl = num_int(r[0], -1), vec = num_int(r[1], -1), cmp = num_int(r[2], -1); if (sl < 0 || sl > 15 || vec < 0 || vec > 4095 || cmp < 0 || cmp > 3) { ok = 0; break; }
                o->bf->uv_aff[l][q] = (uint32_t)(sl << 16 | vec << 2 | cmp); }
            if (ok) o->bf->uv_aff_attr[l] = (int8_t)a; } }
        if (o->bf && uv_n) {   /* r167 (02-2) */ uint32_t seen = 0; for (NSString *k in uv) { int l = refl_key_loc(k), a = num_int(uv[k], -1);   /* r112 */
            if (l < 0) continue;
            if (seen >> l & 1) { o->bf->uv_attr[l] = -1; continue; } seen |= 1u << l;
            if (a >= 0 && a < 16) o->bf->uv_attr[l] = (int8_t)a; } }
        if (o->bf && fe_dict) {   /* r167 (02-2) */
            for (NSDictionary *c in arr_or_empty(fe[@"calls"])) { if (![c isKindOfClass:[NSDictionary class]]) FAIL("fetch call is not a dictionary"); int i = num_int(c[@"fc"], -1), r = num_int(c[@"tex_reg"], -1), l = num_int(c[@"varying_locn"], -1); NSArray *fp = c[@"frag_pos"];
                if ([fp isKindOfClass:[NSArray class]]) {   // a pixel-position sample: two uniform references, no interpolated output
                    if (fp.count != 2 || i < 0 || i >= 32) FAIL("fetch call %d: frag_pos is not two uniform references", i);   /* i negativo: fc_scale[i] y 1u<<i UB */
                    /* r105: faltaba la cabecera del bucle (x/q sin declarar):
                     * el archivo no compilaba. Dos referencias, fc_scale[i][0..1]. */
                    for (int q = 0; q < 2; q++) { id x = fp[q];
                        int sl = [x isKindOfClass:[NSArray class]] && x.count == 3 ? num_int(x[0], -1) : -1, vec = sl >= 0 ? num_int(x[1], -1) : -1, cmp = sl >= 0 ? num_int(x[2], -1) : -1;
                        if (sl < 0 || sl > 15 || vec < 0 || vec > 4095 || cmp < 0 || cmp > 3) FAIL("fetch call %d: frag_pos uniform reference out of range", i);
                        o->bf->fc_scale[i][q] = (uint32_t)(sl << 16 | vec << 2 | cmp); }
                    o->fc_fpos |= 1u << i; l = 0xff; }
                else if (num_int(c[@"tiled"], 0)) { if (i < 0 || i >= 32) FAIL("fetch call %d out of range", i); o->fc_tiled |= 1u << i; l = 0xfe; }
                else if (l < 0 || l >= 32) l = -1;
                if (i != o->nfc || i >= 32 || r < 0 || r >= 256 || l < 0) FAIL("fetch call table not contiguous or out of range (entry %d)", i);
                if (num_int(c[@"proj"], 0)) o->fc_proj |= 1u << i;
                o->bf->fc_reg[o->nfc] = (uint8_t)r; o->bf->fc_locn[o->nfc] = (uint8_t)l; o->nfc++; }
            { NSArray *mr = arr_or_empty(fe[@"mixed_regs"]); NSUInteger mn = MIN(mr.count, (NSUInteger)256); for (NSUInteger mi = 0; mi < mn; mi++) { int ri = num_int(mr[mi], -1); if (ri >= 0 && ri < 256) o->bf->fc_mixed[ri >> 6] |= 1ull << (ri & 63); } }   /* r145 (02-5): 256 regs; r163 (02-6) */
            for (NSDictionary *u in arr_or_empty(fe[@"outputs"])) { if (![u isKindOfClass:[NSDictionary class]]) FAIL("fetch output is not a dictionary"); if (o->nfo >= 8) FAIL("more than 8 fetch outputs");
                int fo = num_int(u[@"color"], -1); if (fo < 0 || fo >= 8) FAIL("fetch output color %d out of range", fo);   /* r102: 256 truncaba a 0 */
                for (int q = 0; q < o->nfo; q++) if (o->bf->fo_color[q] == fo) FAIL("fetch output color %d duplicated", fo);   /* r112 */
                o->bf->fo_color[o->nfo++] = (uint8_t)fo; }
        }
        NSArray *tg = j[@"threadgroup_size"];
        /* r102: se clampaba a 1024 (un tamaño mayor se convertía en otro
         * dispatch en silencio) y un elemento no numérico lanzaba. Un
         * workgroup de más de 1024 hilos no existe en Maxwell/Metal:
         * fuera de rango es reflexión corrupta y se rechaza. */
        if (tg) {
            if (![tg isKindOfClass:[NSArray class]] || tg.count != 3) FAIL("threadgroup_size is not three numbers");
            // r104: cada eje en rango no basta: [0,1,1] o [1024,1024,1]
            // pasaban; un workgroup de 0 o de más de 1024 hilos en
            // total no existe en Maxwell ni en Metal (como el gemelo
            // VK, que valida el producto).
            int tv[3];
            for (int i = 0; i < 3; i++) { tv[i] = num_int(tg[i], -1); if (tv[i] < 1 || tv[i] > 1024) FAIL("threadgroup_size[%d] %d out of range", i, tv[i]); }
            if ((int64_t)tv[0] * tv[1] * tv[2] > 1024) FAIL("threadgroup_size %dx%dx%d over 1024 threads", tv[0], tv[1], tv[2]);
            for (int i = 0; i < 3; i++) o->tg[i] = (uint16_t)tv[i];
        }
        o->tg_spill = (uint32_t)num_uint(j[@"tg_spill"]);
        o->loop_sites = (uint32_t)MIN(arr_or_empty(j[@"loop_sites"]).count, (NSUInteger)UINT32_MAX);   /* r145 (02-5): el conteo truncaba a uint32 */
        o->mesh_spill = num_bool(j[@"mesh_spill"]);
        NSArray *pv = j[@"per_vertex"];
        if ([pv isKindOfClass:[NSArray class]]) { NSUInteger pn = MIN(pv.count, (NSUInteger)32); for (NSUInteger pi = 0; pi < pn; pi++) { int li = num_int(pv[pi], -1); if (li >= 0 && li < 32) o->pv_mask |= 1u << li; } }   /* r145 (02-5); r163 (02-6) */
        o->pv_lib = num_bool(j[@"per_vertex_lib"]);
        NSDictionary *pvm = j[@"pvm"];
        if ([pvm isKindOfClass:[NSDictionary class]]) {
            NSArray *locs = pvm[@"locs"];
            if ([locs isKindOfClass:[NSArray class]]) { NSUInteger ln = MIN(locs.count, (NSUInteger)32); for (NSUInteger li2 = 0; li2 < ln; li2++) { int li = num_int(locs[li2], -1); if (li >= 0 && li < 32) o->pvm_mask |= 1u << li; } }   /* r145 (02-5); r170 (02-8): subarray nuevo por shader solo para acotar, como mixed_regs/per_vertex en r163 (02-6) */
            int pr = num_int(pvm[@"prims"], 0);
            o->pvm_prims = (uint8_t)(pr > 0 && pr <= 32 ? pr : 0);
            o->pvm_pull = num_bool(pvm[@"pull"]) ? 1 : 0;
        }
        for (NSDictionary *u in arr_or_empty(j[@"first_store"])) { if (![u isKindOfClass:[NSDictionary class]]) FAIL("first-invocation store is not a dictionary"); if (o->nfirst >= 4) FAIL("more than 4 first-invocation stores");
            int reg = num_int(u[@"reg"], -1); if (reg < 0 || reg >= 16) FAIL("first-invocation store to storage slot %d", reg);
            int word = num_int(u[@"word"], -1); if (word < 0 || word > 0xffff) FAIL("first-invocation store word %d out of range", word);   /* r102: truncaba a uint16 */
            for (int q = 0; q < o->nfirst; q++) if (o->first[q].reg == reg && o->first[q].word == word) FAIL("first-invocation store %d/%d duplicated", reg, word);   /* r112 */
            uint32_t fval = 0; if (!num_u32_exact(u[@"value"], &fval)) FAIL("first-invocation store value missing or not a u32");   /* r123 (03-7) */
            o->first[o->nfirst].reg = (uint8_t)reg; o->first[o->nfirst].word = (uint16_t)word; o->first[o->nfirst++].value = fval; }
        return 0;
    }
    #undef FAIL
}

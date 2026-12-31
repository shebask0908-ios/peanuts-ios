#import <Foundation/Foundation.h>   /* r130 (02-8): NSString/NSDictionary/NSError propios, no de rebote por host_msl.h reunida */
#import <Metal/Metal.h>   /* r130 (02-8): id<MTLDevice>/MTL4LibraryDescriptor propios */
#import "host_msl.h"
#include "host_msl_gen.h"
#include <os/lock.h>
#include <stdio.h>   /* r127 (02-8): fprintf/stderr/fputc de HLOG, no de rebote por la cabecera reunida */
#include <stdatomic.h>   /* r163 (02-10): longitudes de fuente cacheadas */
#include <string.h>
#include <time.h>

#define HLOG(...) do { fprintf(stderr, "[dm] [msl] " __VA_ARGS__); fputc('\n', stderr); } while (0)

/* r151 (02-4): la cache negativa de r150 (02-3) no tenia cota:
 * nombres distintos sin fin (cada uno corto y valido) la hacian
 * crecer para siempre en un device vivo, que la poda de devices
 * no toca. Al llenarse se tiran los caducados y, si sigue llena,
 * todos: es solo una optimizacion. Llamante con el lock tomado. */
/* r236 (02-1): los plazos de esta cache (fallo 60 s, visto
 * 60 s, poda 600 s, anillo 60 s) iban con reloj de pared:
 * un salto de hora hacia atras dejaba el fallo sin
 * reintentar hasta que la pared lo alcanzara (la libreria
 * de shaders ausente horas) y uno hacia delante podaba
 * devices vivos y expiraba fallos al instante. Reloj
 * monotónico, como el de la compilacion de abajo. */
static double ahora_mono(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9; }   /* r267 (02-3): continuo; con uptime el fallo/poda/anillo no caducaban en suspension y al volver seguian vigentes su plazo despierto entero */
static void registrar_fallo(NSMutableDictionary<NSString *, NSNumber *> *fallos, NSString *key) {   /* r219 (02-4): la hora es la de publicar el fallo, no la de empezar la llamada: una compilacion fallida de mas de 60 s nacia caducada y la siguiente llamada recompilaba al instante */
    double ahora = ahora_mono();   /* r236 (02-1) */
    if (fallos.count >= 256 && !fallos[key]) {
        /* r153 (02-6): purgar copiaba allKeys (256) y luego otro
         * array para firstObject, en cada fallo nuevo con la
         * cache llena. Iterar sin copiar buscando un caducado o
         * el primero y retirar una sola entrada basta para la
         * cota (r152 (02-3): una, no todas). */
        /* r163 (02-2): fallos[k] rebuscaba en el diccionario por
         * entrada y timeIntervalSinceNow creaba la hora otra vez
         * teniendo ahora; claves y valores en una pasada. */
        /* r266 (03-3): sin caducado salia la primera clave enumerada,
         * que podia ser el fallo mas reciente y volver a compilar en
         * la siguiente llamada. Sale el fallo mas viejo. */
        __block NSString *victim = nil; __block double victim_hora = 0;
        [fallos enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSNumber *v, BOOL *stop) { /* r236 (02-1) */
            double hora = v.doubleValue;
            if (!victim || hora < victim_hora) { victim = k; victim_hora = hora; }
            if (ahora - hora > 60) /* r236 (02-1) */ { victim = k; *stop = YES; }
        }];
        if (victim) [fallos removeObjectForKey:victim];
    }
    fallos[key] = @(ahora);   /* r236 (02-1) */
}

id<MTLLibrary> host_msl_lib(id<MTLDevice> dev, id<MTL4Compiler> comp, const char *name, NSError **e) {
    static os_unfair_lock lk = OS_UNFAIR_LOCK_INIT; static NSMutableDictionary<NSString *, id<MTLLibrary>> *libs;
    static NSMutableDictionary<NSNumber *, NSNumber *> *vistos; /* r236 (02-1) */ static int said;   /* r104 (02-6) */
    static NSMutableDictionary<NSString *, NSNumber *> *fallos;   /* r150 (02-3): fallo reciente por clave, sin recompilar por llamada */
    /* r83: todo nil salía con *e intacto (nil del llamante): quien
     * loguea e.localizedDescription.UTF8String con %s recibía NULL.
     * Error propio en los fallos que no son del compilador. */
    if (e) *e = nil;
    if (!dev || !name) {
        if (e) *e = [NSError errorWithDomain:@"host_msl" code:1 userInfo:@{NSLocalizedDescriptionKey: @"host shader library asked without device or name"}];
        return nil;
    }
    /* r124 (03-6): el nombre se recorria con strcmp sin cota, entraba
     * entero en la clave y se logueaba entero en el fallo (un salto de
     * linea forjaba lineas del log). Los nombres reales son basenames
     * cortos [a-z0-9_]; lo demas se rechaza sin loguearlo entero. */
    size_t name_len = 0; int name_ok = 1;
    for (const char *q = name; *q; q++, name_len++) {
        char c = *q;
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-')) name_ok = 0;
        if (name_len > 64) { name_ok = 0; break; }   /* r192 (03-7): 64 exactos se rechazaban aqui y host_msl_bytes los aceptaba */
    }
    if (name_len > 64) name_ok = 0;
    if (!name_ok || !name_len) {
        if (e) *e = [NSError errorWithDomain:@"host_msl" code:4 userInfo:@{NSLocalizedDescriptionKey: @"host shader library name is not a short basename"}];
        return nil;
    }
    /* registryID, no el puntero: un MTLDevice liberado y otro nuevo en la
     * misma dirección heredaba las librerías del anterior (ABA). */
    /* r104 (02-6): origen solo si hará falta compilar de fuente (la
     * precompilada no depende de comp) y poda solo de devices no
     * vistos hace 10 min, no de todo device ajeno vivo. */
    int idx = 0, nn = (int)(sizeof k_host_msl / sizeof *k_host_msl);
    /* r107 (03-6): origen con tres valores, no dos: 0 = precompilada,
     * 1 = de fuente con el device, 2 = de fuente con MTL4Compiler.
     * Con dos, el fallback de fuente sin comp se guardaba bajo la
     * clave /0/ de la precompilada y una llamada posterior con comp
     * recibia esa libreria de device sin compilar la suya; y al
     * reves se recompilaba. */
    /* r151 (02-5): en cache hit cada llamada formateaba la clave,
     * creaba un NSDate y boxeaba el registryID para vistos, bajo
     * el lock, tambien por draw. Ultimo acierto (device, comp o
     * no, nombre) valido un minuto: despues se pasa por el camino
     * entero, que refresca el visto y poda como antes. */
    /* r153 (02-5): un solo ultimo acierto: alternar dos
     * librerias por draw perdia siempre el atajo y pagaba clave
     * formateada, diccionarios y vistos bajo el lock. Anillo de
     * 4 aciertos con la misma validez de un minuto. */
    static uint64_t last_reg[4]; static int last_comp[4]; static char last_name[4][65]; static size_t last_name_len[4];   /* r163 (02-1) */
    static id<MTLLibrary> last_lib[4]; static double last_until[4]; static int last_next;
    double ahora = ahora_mono(); /* r236 (02-1) */
    /* r163 (02-1): dev.registryID y (comp != nil) se pedian en cada
     * ranura del anillo y en cada clave del camino entero; una vez.
     * Y el nombre del anillo se comparaba con strcmp aunque su
     * longitud ya se midio al validar: memcmp con la guardada. */
    uint64_t reg = dev.registryID; int has_comp = comp != nil;
    /* r160 (02-4): insertar en el anillo no deduplicaba: repetir
     * la misma libreria (device/comp/nombre) ocupaba otra ranura
     * y expulsaba aciertos utiles. Actualizar la existente.
     * Con lk tomado, como los tres sitios de insercion. */
    void (^ring_put)(id<MTLLibrary>) = ^(id<MTLLibrary> lib) {
        double hasta = ahora_mono() + 60; /* r236 (02-1) */   /* r219 (02-4): validez desde la insercion, no desde el inicio de una compilacion larga */
        for (int i = 0; i < 4; i++)
            if (last_lib[i] && last_reg[i] == reg && last_comp[i] == has_comp && last_name_len[i] == name_len && !memcmp(last_name[i], name, name_len)) {
                last_lib[i] = lib; last_until[i] = hasta; return;
            }
        int j = last_next; last_next = (last_next + 1) & 3;
        last_reg[j] = reg; last_comp[j] = has_comp;
        memcpy(last_name[j], name, name_len); last_name[j][name_len] = 0; last_name_len[j] = name_len; last_lib[j] = lib; last_until[j] = hasta;
    };
    os_unfair_lock_lock(&lk);
    for (int i = 0; i < 4; i++) if (last_lib[i] && last_reg[i] == reg && last_comp[i] == has_comp && ahora < last_until[i] && last_name_len[i] == name_len && !memcmp(last_name[i], name, name_len)) {   /* r163 (02-1) */
        id<MTLLibrary> lib = last_lib[i];
        os_unfair_lock_unlock(&lk);
        return lib;
    }
    os_unfair_lock_unlock(&lk);
    /* r154 (02-2): el escaneo strcmp de la tabla iba antes del
     * anillo de aciertos, asi que ni el acierto lo evitaba por
     * draw. La tabla solo hace falta en el camino entero. */
    /* r164 (02-1): strcmp reescaneaba el nombre ya medido al
     * validar (idem host_msl_bytes); strncmp acotado a name_len (memcmp leeria tras el NUL de un nombre corto). */
    while (idx < nn && (strncmp(k_host_msl[idx].name, name, name_len) || k_host_msl[idx].name[name_len])) idx++;
    int de_fuente = idx < nn && !k_host_msl[idx].lib_len;
    os_unfair_lock_lock(&lk);
    NSString *key = [NSString stringWithFormat:@"%llu/%d/%s", (unsigned long long)reg, de_fuente ? (has_comp ? 2 : 1) : 0, name];   /* r163 (02-1) */
    if (!libs) libs = [NSMutableDictionary dictionary];
    if (!vistos) vistos = [NSMutableDictionary dictionary];
    if (!fallos) fallos = [NSMutableDictionary dictionary];
    /* r149 (02-1): cada llamada, tambien en cache hit, creaba un
     * NSDate, reescribia vistos y copiaba allKeys de vistos (y de
     * libs por device viejo) bajo el lock. La poda es de devices
     * no vistos en 10 min: basta mirar una vez por minuto y
     * refrescar el visto si falta o tiene mas de un minuto. */
    static double ultima_poda;
    NSNumber *reg_key = @(reg);   /* r162 (02-9): el registryID se boxeaba dos veces por camino entero; r163 (02-1) */
    NSNumber *visto = vistos[reg_key]; /* r236 (02-1) */   /* r151 (02-5): ahora ya viene sin crear NSDate */
    if (!visto || ahora - visto.doubleValue > 60) vistos[reg_key] = @(ahora); /* r236 (02-1) */
    if (ahora - ultima_poda > 60) {
        ultima_poda = ahora;
        /* r163 (02-2): la poda copiaba allKeys de vistos y, por
         * device caducado, de libs y fallos enteros, y rebuscaba
         * vistos[reg] y unsignedLongLongValue por entrada. Una
         * pasada recoge los caducados y otra por diccionario
         * recoge sus claves, sin copiar los diccionarios. */
        NSMutableArray<NSNumber *> *caducados = nil;
        [vistos enumerateKeysAndObjectsUsingBlock:^(NSNumber *r, NSNumber *v, BOOL *stop) { /* r236 (02-1) */
            (void)stop;
            if (r.unsignedLongLongValue != reg && ahora - v.doubleValue > 600 /* r236 (02-1) */) {
                if (!caducados) caducados = [NSMutableArray array];
                [caducados addObject:r];
            }
        }];
        for (NSNumber *r in caducados) {
            NSString *prefijo = [NSString stringWithFormat:@"%llu/", r.unsignedLongLongValue];
            /* r164 (02-2): el literal @[libs, fallos] se creaba por
             * device caducado y removeObjectsForKeys:@[] asignaba
             * un array vacio cuando no habia nada que retirar. */
            NSMutableDictionary *ds[2] = {libs, fallos};
            for (int di = 0; di < 2; di++) {
                NSMutableArray<NSString *> *fuera = nil;
                for (NSString *k in ds[di]) if ([k hasPrefix:prefijo]) { if (!fuera) fuera = [NSMutableArray array]; [fuera addObject:k]; }
                if (fuera) [ds[di] removeObjectsForKeys:fuera];
            }
            [vistos removeObjectForKey:r];
            /* r205 (02-5): la poda soltaba las librerías del
             * device caducado de los diccionarios, pero el anillo
             * last_lib seguía reteniendo hasta 4 suyas hasta ser
             * reemplazadas. Fuera también del anillo. */
            for (int i = 0; i < 4; i++)
                if (last_lib[i] && last_reg[i] == r.unsignedLongLongValue) {
                    last_lib[i] = nil; last_until[i] = 0; last_name_len[i] = 0;
                }
        }
    }
    id<MTLLibrary> lib = libs[key];
    if (!said) { said = 1; HLOG("host shader libraries: %lu, compiled for %s by %s", sizeof k_host_msl / sizeof *k_host_msl, HOST_MSL_SDK, HOST_MSL_COMPILER); }
    if (lib) ring_put(lib);   /* r151 (02-5), r153 (02-5), r160 (02-4) */
    os_unfair_lock_unlock(&lk);
    if (lib) return lib;
    int i = idx;   /* r124 (03-6): el indice ya se busco arriba; no repetir el strcmp */
    /* r150 (02-2): si la precompilada no cargo una vez y la de
     * fuente ya esta en cache, cada llamada reintentaba cargar la
     * precompilada antes de mirar esa cache. La de fuente primero:
     * es la misma libreria. r150 (02-3): un fallo reciente (nombre
     * desconocido o compilacion) tampoco se repite por llamada:
     * compilar de fuente por draw colgaba el frame y logueaba sin
     * cota; se reintenta pasado un minuto, como la poda. */
    NSString *src_key = de_fuente || i == nn ? key
        : [NSString stringWithFormat:@"%llu/%d/%s", (unsigned long long)reg, has_comp ? 2 : 1, name];   /* r163 (02-1) */
    os_unfair_lock_lock(&lk);
    id<MTLLibrary> de_fuente_cache = libs[src_key];
    NSNumber *fallo = fallos[src_key]; /* r236 (02-1) */
    os_unfair_lock_unlock(&lk);
    if (de_fuente_cache) {
        os_unfair_lock_lock(&lk);   /* r151 (02-5); r154 (02-1): r153 (02-5) paso last_* a arrays y este sitio (y el de abajo) seguia asignando al array: no compilaba */
        ring_put(de_fuente_cache);   /* r160 (02-4) */
        os_unfair_lock_unlock(&lk);
        return de_fuente_cache;
    }
    if (fallo && ahora - fallo.doubleValue < 60) /* r236 (02-1) */ {   /* r163 (02-2): timeIntervalSinceNow creaba la hora teniendo ahora */
        if (e) *e = [NSError errorWithDomain:@"host_msl" code:i == nn ? 2 : 5 userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"host shader library %s did not load (recent failure, not retried yet)", name]}];
        return nil;
    }
    if (i == nn) {
        HLOG("[RED] no host shader library %s (dm/gfx/msl/%s.metal)", name, name);
        os_unfair_lock_lock(&lk); registrar_fallo(fallos, src_key);   /* r151 (02-4) */ os_unfair_lock_unlock(&lk);   /* r150 (02-3) */
        if (e) *e = [NSError errorWithDomain:@"host_msl" code:2 userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"no host shader library %s", name]}];
        return nil;
    }
    NSError *le = nil;
    __auto_type ent = &k_host_msl[i];   /* r170 (02-1): k_host_msl[i].lib_len/lib/src releidos en cada rama de carga/compilacion */
    size_t lib_len = ent->lib_len;   /* r186 (02-10): residual de r170 (02-1), ent->lib_len en la carga, la guarda de fuente y el log */
    if (lib_len) {
        dispatch_data_t d = dispatch_data_create(ent->lib, lib_len, NULL, ^{});   // static bytes: nothing to free
        lib = [dev newLibraryWithData:d error:&le];
    }
    if (!lib && lib_len) {
        /* r105 (02-1): la precompilada no cargo y se compilara de
         * fuente: esa libreria si depende de comp, asi que no va
         * bajo la clave sin origen de la precompilada (r104). */
        key = src_key;   /* r107 (03-6): clave con el origen real de fuente; r150 (02-2): ya se miro su cache arriba */
    }
    if (!lib) {   // the build had no Metal compiler, or this system does not take the library: compile its source (through the MTLDevice, also from MTL4Compiler)
        uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        NSString *src = ent->src ? @(ent->src) : nil;   /* r170 (02-1) */
        if (!src) {
            os_unfair_lock_lock(&lk); registrar_fallo(fallos, src_key);   /* r151 (02-4) */ os_unfair_lock_unlock(&lk);   /* r150 (02-3) */
            if (e) *e = le ?: [NSError errorWithDomain:@"host_msl" code:3 userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"host shader library %s has no source", name]}];
            return nil;
        }
        /* r129 (03-9): Metal puede devolver nil sin poner *e, y el
         * llamante leia un error nil (o el log un %s nulo si le era
         * nil). Error local y garantia de *e al fallar. */
        NSError *se = nil;
        if (comp) { MTL4LibraryDescriptor *ld = [MTL4LibraryDescriptor new]; ld.source = src; lib = [comp newLibraryWithDescriptor:ld error:&se]; }
        else {
            /* r240 (r238 03-4): options:nil dejaba el modo matematico
             * al defecto del sistema de turno. Explicito el defecto
             * documentado de MTLCompileOptions (math relajado / fast
             * math, sin preserveInvariance), el mismo con el que
             * xcrun metal precompila la libreria en construccion
             * (host_msl.py sin -ffast-math ni -fno-fast-math): la via
             * de fuente ya no cambia si un iOS futuro mueve su
             * defecto. La version de lenguaje se deja en la del
             * sistema a proposito: fijarla podria dejar fuera
             * shaders del host que usen lo nuevo, y la precompilada
             * tambien se hace con la del SDK de construccion. La via
             * MTL4Compiler sigue con su descriptor por defecto: sus
             * opciones no constan en el arbol y fijarlas a ciegas
             * arriesga la compilacion en CI (residual declarado). */
            MTLCompileOptions *opts = [MTLCompileOptions new];
            opts.preserveInvariance = NO;
            if (@available(macOS 15.0, iOS 18.0, *)) opts.mathMode = MTLMathModeRelaxed;
            else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                opts.fastMathEnabled = YES;
#pragma clang diagnostic pop
            }
            lib = [dev newLibraryWithSource:src options:opts error:&se];
        }
        HLOG("[RED] host shader library %s %s: compiled from its source in %.1f ms%s", name,
             lib_len ? [NSString stringWithFormat:@"did not load (%@)", le.localizedDescription ?: @"no error given"].UTF8String : "was not compiled when the host was built (no Metal toolchain)",   /* r170 (02-1) */
             (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6, lib ? "" : " and failed");
        if (!lib) {
            os_unfair_lock_lock(&lk); registrar_fallo(fallos, src_key);   /* r151 (02-4) */ os_unfair_lock_unlock(&lk);   /* r150 (02-3) */
            if (e) *e = se ?: le ?: [NSError errorWithDomain:@"host_msl" code:5 userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"host shader library %s did not compile", name]}];
            return nil;
        }
    }
    lib.label = @(name);
    os_unfair_lock_lock(&lk);
    id<MTLLibrary> had = libs[key]; if (had) lib = had; else libs[key] = lib;   // another thread made it meanwhile: one library per name
    [fallos removeObjectForKey:src_key]; [fallos removeObjectForKey:key];   /* r150 (02-3): exito limpia el fallo */
    ring_put(lib);   /* r151 (02-5); r154 (02-1): idem, al anillo; r160 (02-4) */
    os_unfair_lock_unlock(&lk);
    return lib;
}

const void *host_msl_bytes(const char *name, size_t *len) {
    if (len) *len = 0;   /* r113: en el fallo len quedaba como lo traia el llamante */
    /* r126 (03-9): el strlen inicial recorria sin cota un nombre sin
     * NUL antes de aplicar el limite de 64. Recorrido acotado, como
     * host_msl_lib. */
    if (!name) return NULL;
    size_t nl = 0; while (nl <= 64 && name[nl]) nl++; if (nl > 64 || !nl) return NULL;   /* r164 (02-1) */
    int i = 0, n = (int)(sizeof k_host_msl / sizeof *k_host_msl);
    while (i < n && (strncmp(k_host_msl[i].name, name, nl) || k_host_msl[i].name[nl])) i++;   /* r164 (02-1) */
    if (i == n) return NULL;
    __auto_type ent = &k_host_msl[i];   /* r170 (02-2): k_host_msl[i] recalculado en lib_len/lib y dos veces en src */
    size_t lib_len = ent->lib_len; const char *src = ent->src;   /* r186 (02-10): residual de r170 (02-2), ent->lib_len/src releidos */
    if (lib_len) { if (len) *len = lib_len; return ent->lib; }
    /* r163 (02-10): strlen de la fuente entera (KB) en cada llamada
     * para una tabla constante; longitud+1 cacheada por indice
     * (dos hilos calculan y guardan lo mismo). */
    if (len) {
        static _Atomic size_t src_lens[512];
        size_t got = i < 512 ? atomic_load_explicit(&src_lens[i], memory_order_relaxed) : 0;
        if (!got) {
            got = (src ? strlen(src) : 0) + 1;   /* r170 (02-2); r186 (02-10) */
            if (i < 512) atomic_store_explicit(&src_lens[i], got, memory_order_relaxed);
        }
        *len = got - 1;
    }
    return src;   /* r170 (02-2); r186 (02-10) */
}

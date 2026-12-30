// Constructor de juegos en el iPhone: máquina de estados, cola,
// permiso de kit, cancelación y progreso (ver ConstructorJuego.h).
// El trabajo pesado (importador C, CPython embebido con
// patch_nso.py --target apple, traductor C# NativeAOT, SPIRV-Cross)
// entra por el backend registrado; sin backend, cada etapa para el
// build con el motivo en español. Nada aquí toca la red ni ejecuta
// código del juego: construir no necesita JIT.

#include "ConstructorJuego.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/resource.h>

// Símbolos débiles de las piezas reales: presentes solo cuando CI las
// enlace en PeanutsMotor. pn_constructor_capacidades() dice la verdad
// en runtime (dirección NULL = pieza ausente).
// OJO Mach-O (CI #108 y #110): __attribute__((weak)) en una
// declaración externa NO crea una referencia débil en Darwin; ld64
// lo trata como indefinido fuerte y el enlace final cae. Y
// weak_import SOLO tampoco basta cuando el símbolo no está en
// ninguna librería enlazada (tanda 39 lo creyó y la CI #110 lo
// tumbó igual): con two-level namespace ld64 no sabe de qué dylib
// vendría y -undefined error manda. weak_import cubre «la dylib
// enlazada no trae el símbolo en esta versión» (bind débil ->
// NULL); el «nadie lo define» lo cubre -Wl,-U,_simbolo en
// OTHER_LDFLAGS (tools/generar_proyecto_motor.py, tanda 40):
// dynamic lookup por símbolo, NULL si no aparece, y la definición
// real gana en cuanto la pieza se enlace. En ELF weak sí basta.
// Mismo par weak_import + -U en probe.c/peanuts_graph.c/
// peanuts_shaderwatch.c.
// - nximport_keys: importador C (engine/peanuts/peanuts/import).
// - dmsh_xlate_main: traductor C# NativeAOT ios-arm64
//   (engine/traductor/, mismo export que libdmsh_xlate.so en Android).
// - Py_InitializeFromConfig: CPython embebido (XCFramework iOS).
#if defined(__APPLE__)
#define PN_DEBIL __attribute__((weak_import))
#else
#define PN_DEBIL __attribute__((weak))
#endif
extern int nximport_keys(const char *prod_keys_path) PN_DEBIL;
extern int dmsh_xlate_main(int argc, char **argv, const char *log)
    PN_DEBIL;
/* Py_InitializeFromConfig no devuelve int: devuelve PyStatus por
 * valor (Python.h; pack_worker.c lo usa así). Solo se toma su
 * dirección, pero la declaración debe ser la real: con int(void *)
 * cualquier llamada futura leería basura y un LTO que viera las dos
 * firmas lo marcaría. Espejo exacto de PyStatus sin arrastrar
 * Python.h (que no está en HEADER_SEARCH_PATHS). */
typedef struct {
    int type;
    const char *func;
    const char *err_msg;
    int exitcode;
} pn_py_status;
extern pn_py_status Py_InitializeFromConfig(const void *config)
    PN_DEBIL;

#define PN_COLA_MAX 16

struct pn_constructor_contexto {
    atomic_int *cancelado;
    pn_constructor_etapa_t etapa;
    void *trabajo;   /* trabajo_t dueño: un ctx viejo no escribe en el trabajo nuevo */
    int trabajo_id;  /* y su id: el puntero solo no basta (ABA: un
                      * trabajo liberado y otro nuevo en la misma
                      * dirección hacían casar un ctx viejo) */
};

typedef struct {
    int id;
    pn_constructor_estado_t estado;
    pn_constructor_etapa_t etapa;
    int etapa_porcentaje; // -1 sin cuenta
    char *title_id, *nombre, *ruta_juego, *ruta_claves, *ruta_firmware;
    char *directorio_pack, *directorio_trabajo, *ruta_kit_local;
    pn_constructor_permiso_kit_t permiso_kit;
    char detalle[256];
    char error[256];
    atomic_int cancelado;
    // Respuesta al permiso de kit: -1 sin responder, 0 no, 1 sí.
    atomic_int respuesta_permiso;
} trabajo_t;

static pthread_mutex_t g_mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_cond = PTHREAD_COND_INITIALIZER;
static trabajo_t *g_cola[PN_COLA_MAX];
static int g_en_cola = 0;
static trabajo_t *g_actual = NULL;   // en marcha o esperando permiso
static trabajo_t *g_ultimo = NULL;   // último terminado (para la foto)
static int g_siguiente_id = 1;
static int g_hilo_vivo = 0;
static pn_constructor_backend_t g_backend;
static int g_hay_backend = 0;

static const char *const kEtapaTexto[PN_CONSTRUCTOR_ETAPAS] = {
    "Comprobando el kit de construcción",
    "Importando el juego",
    "Convirtiendo el código del juego",
    "Encontrando los shaders",
    "Haciendo los shaders para este iPhone",
    "Terminando",
};
static const char *const kEtapaClave[PN_CONSTRUCTOR_ETAPAS] = {
    "kit", "importar", "reescribir", "encontrar", "shaders", "terminar",
};
// Peso de cada etapa en el porcentaje total (referencia del original:
// rewrite y shaders dominan; con reuse todo baja a ~1 min).
static const int kEtapaPeso[PN_CONSTRUCTOR_ETAPAS] = {2, 18, 30, 10, 35, 5};

const char *pn_constructor_etapa_texto(pn_constructor_etapa_t etapa) {
    if (etapa < 0 || etapa >= PN_CONSTRUCTOR_ETAPAS) return "";
    return kEtapaTexto[etapa];
}

static char *duplicar(const char *s) {
    if (!s) return NULL;
    size_t n = strlen(s) + 1;
    char *p = malloc(n);
    if (p) memcpy(p, s, n);
    return p;
}

static void liberar_trabajo(trabajo_t *t) {
    if (!t) return;
    free(t->title_id); free(t->nombre); free(t->ruta_juego);
    free(t->ruta_claves); free(t->ruta_firmware);
    free(t->directorio_pack); free(t->directorio_trabajo);
    free(t->ruta_kit_local);
    free(t);
}

static int con_controles(const char *s) {
    for (const unsigned char *p = (const unsigned char *)s; *p; p++)
        if (*p < 0x20 || *p == 0x7f) return 1;
    return 0;
}

static void poner_error(char *error, size_t capacidad, const char *texto) {
    if (error && capacidad > 0)
        snprintf(error, capacidad, "%s", texto ? texto : "");
}

void pn_constructor_progreso(pn_constructor_contexto_t *ctx,
                             long long hechos, long long total,
                             const char *detalle_es) {
    if (!ctx) return;
    pthread_mutex_lock(&g_mutex);
    if (g_actual && ctx->trabajo == (void *)g_actual &&
        ctx->trabajo_id == g_actual->id) {
        if (total > 0) {
            if (hechos > total) hechos = total;   /* hechos*100 desbordaba con cuentas enormes */
            if (hechos < 0) hechos = 0;
            long long pct = (long long)((__int128)hechos * 100 / total);   /* hechos<=total pero hechos*100 desbordaba con total cercano a LLONG_MAX */
            if (pct < 0) pct = 0;
            if (pct > 100) pct = 100;
            g_actual->etapa_porcentaje = (int)pct;
        } else {
            g_actual->etapa_porcentaje = -1;
        }
        if (detalle_es)
            snprintf(g_actual->detalle, sizeof g_actual->detalle, "%s",
                     detalle_es);
    }
    pthread_mutex_unlock(&g_mutex);
}

int pn_constructor_cancelado(const pn_constructor_contexto_t *ctx) {
    return ctx && ctx->cancelado && atomic_load(ctx->cancelado) != 0;
}

void pn_constructor_registrar_backend(const pn_constructor_backend_t *backend) {
    pthread_mutex_lock(&g_mutex);
    if (backend) {
        g_backend = *backend;
        g_hay_backend = 1;
    } else {
        memset(&g_backend, 0, sizeof g_backend);
        g_hay_backend = 0;
    }
    pthread_mutex_unlock(&g_mutex);
}

uint32_t pn_constructor_capacidades(void) {
    uint32_t bits = 0;
    if (&nximport_keys) bits |= 1u << 0;
    if (&dmsh_xlate_main) bits |= 1u << 1;
    if (&Py_InitializeFromConfig) bits |= 1u << 2;
    pthread_mutex_lock(&g_mutex);
    if (g_hay_backend && g_backend.comprobar_kit && g_backend.importar &&
        g_backend.reescribir && g_backend.encontrar && g_backend.shaders &&
        g_backend.terminar)
        bits |= 1u << 3;
    pthread_mutex_unlock(&g_mutex);
    return bits;
}

static pn_constructor_etapa_fn fn_de_etapa(const pn_constructor_backend_t *b,
                                           pn_constructor_etapa_t etapa) {
    switch (etapa) {
    case PN_CONSTRUCTOR_ETAPA_KIT: return b->comprobar_kit;
    case PN_CONSTRUCTOR_ETAPA_IMPORTAR: return b->importar;
    case PN_CONSTRUCTOR_ETAPA_REESCRIBIR: return b->reescribir;
    case PN_CONSTRUCTOR_ETAPA_ENCONTRAR: return b->encontrar;
    case PN_CONSTRUCTOR_ETAPA_SHADERS: return b->shaders;
    case PN_CONSTRUCTOR_ETAPA_TERMINAR: return b->terminar;
    default: return NULL;
    }
}

static const char *falta_de_etapa(pn_constructor_etapa_t etapa) {
    switch (etapa) {
    case PN_CONSTRUCTOR_ETAPA_KIT:
        return "El comprobador de kits de construcción aún no está "
               "enlazado en la app, así que no se ha descargado ni "
               "escrito nada.";
    case PN_CONSTRUCTOR_ETAPA_IMPORTAR:
        return "El importador de juegos aún no está cableado en la "
               "app (importador C sin llamante); no se ha importado nada.";
    case PN_CONSTRUCTOR_ETAPA_REESCRIBIR:
        return "El reescritor de código aún no está en la app: falta "
               "el Python embebido que corre patch_nso.py para Apple.";
    case PN_CONSTRUCTOR_ETAPA_ENCONTRAR:
        return "El buscador de shaders aún no está en la app: falta "
               "el Python embebido que corre shader_split.py.";
    case PN_CONSTRUCTOR_ETAPA_SHADERS:
        return "El traductor de shaders aún no está enlazado en la "
               "app (traductor C# NativeAOT para iOS sin probar en CI).";
    case PN_CONSTRUCTOR_ETAPA_TERMINAR:
        return "El empaquetador final aún no está en la app "
               "(pack_ios, gemelo del pack_android del original).";
    default:
        return "Etapa desconocida.";
    }
}

// Ejecuta un trabajo entero en el hilo constructor. Con el mutex
// soltado durante cada etapa; solo se toma para publicar estado.
static void ejecutar(trabajo_t *t) {
    pn_constructor_peticion_t peticion = {
        .title_id = t->title_id,
        .nombre = t->nombre,
        .ruta_juego = t->ruta_juego,
        .ruta_claves = t->ruta_claves,
        .ruta_firmware = t->ruta_firmware,
        .directorio_pack = t->directorio_pack,
        .directorio_trabajo = t->directorio_trabajo,
        .permiso_kit = t->permiso_kit,
        .ruta_kit_local = t->ruta_kit_local,
    };

    for (int e = 0; e < PN_CONSTRUCTOR_ETAPAS; e++) {
        pn_constructor_etapa_t etapa = (pn_constructor_etapa_t)e;
        if (atomic_load(&t->cancelado)) {
            pthread_mutex_lock(&g_mutex);
            t->estado = PN_CONSTRUCTOR_CANCELADO;
            snprintf(t->detalle, sizeof t->detalle,
                     "Cancelado. Lo ya construido queda guardado: al "
                     "volver a construir se reutiliza y sigue donde iba.");
            pthread_mutex_unlock(&g_mutex);
            return;
        }

        pthread_mutex_lock(&g_mutex);
        t->etapa = etapa;
        t->estado = PN_CONSTRUCTOR_EN_MARCHA;
        t->etapa_porcentaje = -1;
        snprintf(t->detalle, sizeof t->detalle, "%s", kEtapaTexto[e]);
        pn_constructor_backend_t backend = g_backend;
        int hay_backend = g_hay_backend;
        pthread_mutex_unlock(&g_mutex);

        pn_constructor_etapa_fn fn =
            hay_backend ? fn_de_etapa(&backend, etapa) : NULL;
        char error[256] = "";
        pn_constructor_resultado_t r;
        if (!fn) {
            r = PN_CONSTRUCTOR_SIN_BACKEND;
            poner_error(error, sizeof error, falta_de_etapa(etapa));
        } else {
            pn_constructor_contexto_t ctx = {&t->cancelado, etapa, t, t->id};
            r = fn(backend.usuario, &peticion, &ctx, error, sizeof error);
        }

        // La etapa del kit pide permiso: parar antes de escribir
        // nada y esperar la respuesta del jugador (sin descargar).
        if (etapa == PN_CONSTRUCTOR_ETAPA_KIT &&
            r == (pn_constructor_resultado_t)PN_CONSTRUCTOR_ESPERANDO_PERMISO_KIT &&
            t->permiso_kit == PN_CONSTRUCTOR_KIT_SIN_PERMISO) {
            pthread_mutex_lock(&g_mutex);
            t->estado = PN_CONSTRUCTOR_ESPERANDO_PERMISO_KIT;
            snprintf(t->detalle, sizeof t->detalle,
                     "No se ha descargado nada, así que no se ha "
                     "empezado. Toca «Permitir descargar kits de "
                     "construcción» o usa un archivo de kit.");
            atomic_store(&t->respuesta_permiso, -1);
            while (atomic_load(&t->respuesta_permiso) < 0 &&
                   !atomic_load(&t->cancelado))
                pthread_cond_wait(&g_cond, &g_mutex);
            int respuesta = atomic_load(&t->respuesta_permiso);
            pthread_mutex_unlock(&g_mutex);
            if (respuesta == 1 && !atomic_load(&t->cancelado)) {
                // Permiso dado: reintentar la etapa del kit, ahora
                // con descarga permitida y el kit fijado al bajar.
                t->permiso_kit = PN_CONSTRUCTOR_KIT_DESCARGA_PERMITIDA;
                peticion.permiso_kit = t->permiso_kit;
                e = -1;
                continue;
            }
            pthread_mutex_lock(&g_mutex);
            t->estado = PN_CONSTRUCTOR_CANCELADO;
            snprintf(t->detalle, sizeof t->detalle,
                     "Sin permiso de descarga no se construye: no se "
                     "ha descargado ni escrito nada.");
            pthread_mutex_unlock(&g_mutex);
            return;
        }

        if (r == (pn_constructor_resultado_t)
                     PN_CONSTRUCTOR_ESPERANDO_PERMISO_KIT &&
            !error[0])
            poner_error(error, sizeof error,
                        "La etapa del kit pidió permiso teniendo ya "
                        "permiso o kit local: no se ha construido nada.");
        if (r != PN_CONSTRUCTOR_OK) {
            pthread_mutex_lock(&g_mutex);
            if (atomic_load(&t->cancelado)) {
                t->estado = PN_CONSTRUCTOR_CANCELADO;
                snprintf(t->detalle, sizeof t->detalle,
                         "Cancelado. Lo ya construido queda guardado "
                         "para reanudar.");
            } else {
                t->estado = PN_CONSTRUCTOR_ERROR;
                snprintf(t->error, sizeof t->error, "%s",
                         error[0] ? error : falta_de_etapa(etapa));
                snprintf(t->detalle, sizeof t->detalle, "%s", t->error);
            }
            pthread_mutex_unlock(&g_mutex);
            return;
        }
    }

    pthread_mutex_lock(&g_mutex);
    if (atomic_load(&t->cancelado)) {
        t->estado = PN_CONSTRUCTOR_CANCELADO;
        snprintf(t->detalle, sizeof t->detalle,
                 "Cancelado. Lo ya construido queda guardado para reanudar.");
        pthread_mutex_unlock(&g_mutex);
        return;
    }
    t->estado = PN_CONSTRUCTOR_LISTO;
    t->etapa_porcentaje = 100;
    snprintf(t->detalle, sizeof t->detalle,
             "Listo: el juego quedó construido en este iPhone.");
    pthread_mutex_unlock(&g_mutex);
}

static void *hilo_constructor(void *arg) {
    (void)arg;
    /* iOS arranca con RLIMIT_NOFILE=256 y solo el arranque del
     * juego lo subía a 4096: construir antes de jugar compartía
     * esos 256 con la biblioteca, y borrar/sincronizar un árbol
     * de 120 niveles (un DIR abierto por nivel, tope 128) moría
     * EMFILE dejando el staging a medias. Mismo tope que el host,
     * desde la primera etapa; si el duro es menor, manda el duro. */
    struct rlimit rl;
    if (!getrlimit(RLIMIT_NOFILE, &rl) && rl.rlim_cur < 4096) {
        rl.rlim_cur = rl.rlim_max < 4096 ? rl.rlim_max : 4096;
        setrlimit(RLIMIT_NOFILE, &rl);
    }
    for (;;) {
        pthread_mutex_lock(&g_mutex);
        if (g_en_cola == 0) {
            g_hilo_vivo = 0;
            pthread_mutex_unlock(&g_mutex);
            return NULL;
        }
        trabajo_t *t = g_cola[0];
        memmove(&g_cola[0], &g_cola[1],
                sizeof g_cola[0] * (size_t)(g_en_cola - 1));
        g_en_cola--;
        g_actual = t;
        pthread_mutex_unlock(&g_mutex);

        ejecutar(t);

        pthread_mutex_lock(&g_mutex);
        g_actual = NULL;
        liberar_trabajo(g_ultimo);
        g_ultimo = t;
        pthread_mutex_unlock(&g_mutex);
    }
}

/* Clave de ruta en APFS: sin caso y sin normalización Unicode.
 * strncasecmp solo pliega ASCII: pack=/…/café (NFC) y
 * trabajo=/…/cafe+U+0301 (NFD), o Α/α, pasaban como carpetas
 * distintas y al crearlas eran la misma y se pisaban. Se
 * decodifica UTF-8, se pliega el caso (latino, griego,
 * cirílico) y la letra latina acentuada se descompone en
 * base+marca, como clave_ruta de oldkit.rs. Lo que no es
 * UTF-8 válido pasa tal cual. */
static unsigned long decodificar_utf8(const unsigned char **pp) {
    const unsigned char *p = *pp;
    if (*p < 0x80) { *pp = p + 1; return *p; }
    int n = *p >= 0xF0 ? 4 : *p >= 0xE0 ? 3 : *p >= 0xC2 ? 2 : 0;
    if (!n) { *pp = p + 1; return *p; }
    unsigned long cp = *p & (0x7F >> n);
    for (int i = 1; i < n; i++) {
        if ((p[i] & 0xC0) != 0x80) { *pp = p + 1; return *p; }
        cp = (cp << 6) | (p[i] & 0x3F);
    }
    *pp = p + n;
    return cp;
}
static size_t codificar_utf8(char *dst, unsigned long cp) {
    if (cp < 0x80) { dst[0] = (char)cp; return 1; }
    if (cp < 0x800) {
        dst[0] = (char)(0xC0 | (cp >> 6));
        dst[1] = (char)(0x80 | (cp & 0x3F));
        return 2;
    }
    if (cp < 0x10000) {
        dst[0] = (char)(0xE0 | (cp >> 12));
        dst[1] = (char)(0x80 | ((cp >> 6) & 0x3F));
        dst[2] = (char)(0x80 | (cp & 0x3F));
        return 3;
    }
    /* Sin esto, un codepoint >U+FFFF (emoji, deseret, adlam)
     * salía como UTF-8 de 3 bytes truncado y dos carpetas
     * distintas daban la misma clave (o la misma, dos). */
    dst[0] = (char)(0xF0 | (cp >> 18));
    dst[1] = (char)(0x80 | ((cp >> 12) & 0x3F));
    dst[2] = (char)(0x80 | ((cp >> 6) & 0x3F));
    dst[3] = (char)(0x80 | (cp & 0x3F));
    return 4;
}
static char *clave_ruta_apfs(const char *ruta) {
    char *clave = malloc(strlen(ruta) * 3 + 1);
    if (!clave) return NULL;
    size_t n = 0;
    const unsigned char *p = (const unsigned char *)ruta;
    while (*p) {
        unsigned long cp = decodificar_utf8(&p);
        /* Pliegue de caso. */
        if (cp >= 'A' && cp <= 'Z') cp += 32;
        else if (cp >= 0xC0 && cp <= 0xDE && cp != 0xD7) cp += 32;
        else if (cp == 0x130) { /* İ -> i + punto combinante */
            n += codificar_utf8(clave + n, 'i');
            cp = 0x307;
        }
        /* Latin Extended-A cambia de paridad en U+0139: con
         * solo pares, Ń (U+0143) y ń (U+0144) daban claves
         * distintas y pack/trabajo se pisaban en APFS. */
        else if (cp >= 0x100 && cp <= 0x12E && !(cp & 1)) cp += 1;
        else if (cp >= 0x132 && cp <= 0x136 && !(cp & 1)) cp += 1;
        else if (cp >= 0x139 && cp <= 0x148 && (cp & 1)) cp += 1;
        else if (cp >= 0x14A && cp <= 0x176 && !(cp & 1)) cp += 1;
        else if (cp == 0x178) cp = 0xFF;
        else if (cp >= 0x179 && cp <= 0x17E && (cp & 1)) cp += 1;
        /* Griego con tonos: ΆΈΉΊΌΎΏ no caen en el rango
         * Α-Ϋ y Ώ/ώ pasaban como carpetas distintas. */
        else if (cp == 0x386) cp = 0x3AC;
        else if (cp >= 0x388 && cp <= 0x38A) cp += 0x25;
        else if (cp == 0x38C) cp = 0x3CC;
        else if (cp >= 0x38E && cp <= 0x38F) cp += 0x3F;
        else if ((cp >= 0x391 && cp <= 0x3A1) ||
                 (cp >= 0x3A3 && cp <= 0x3AB)) cp += 32;
        else if (cp >= 0x410 && cp <= 0x42F) cp += 32;
        else if (cp >= 0x400 && cp <= 0x40F) cp += 80;
        /* APFS tambien pliega estos: Kelvin/angstrom, fullwidth,
         * armenio, sigma final, micro y s larga pasaban como
         * carpetas distintas y al crearlas eran la misma. */
        else if (cp == 0x212A) cp = 'k';
        else if (cp == 0x212B) cp = 0xE5;
        else if (cp >= 0xFF21 && cp <= 0xFF3A) cp += 32;
        else if (cp >= 0x531 && cp <= 0x556) cp += 0x30;
        else if (cp == 0x3C2) cp = 0x3C3;
        else if (cp == 0xB5) cp = 0x3BC;
        else if (cp == 0x17F) cp = 's';
        /* Georgiano, cherokee y los alfabetos de 4 bytes que
         * APFS también pliega: pasaban como carpetas distintas. */
        else if (cp >= 0x10A0 && cp <= 0x10C5) cp += 0x1C60;
        else if (cp >= 0x1C90 && cp <= 0x1CBA) cp -= 0xBC0;
        else if (cp >= 0x13A0 && cp <= 0x13F4) cp += 0x97D0;
        else if (cp >= 0x10400 && cp <= 0x10427) cp += 0x28;
        else if (cp >= 0x104B0 && cp <= 0x104D3) cp += 0x28;
        else if (cp >= 0x118A0 && cp <= 0x118BF) cp += 0x20;
        else if (cp >= 0x16E40 && cp <= 0x16E5F) cp += 0x20;
        else if (cp >= 0x1E900 && cp <= 0x1E921) cp += 0x22;
        else if (cp >= 0x1E00 && cp <= 0x1E94 && !(cp & 1)) cp += 1;
        else if (cp >= 0x1EA0 && cp <= 0x1EFE && !(cp & 1)) cp += 1;
        /* Descomposición canónica (APFS es insensible a la
         * normalización): latina, griega con tonos/diéresis y
         * cirílica compuesta; ώ, ω+U+0301 y Ώ son la misma
         * carpeta y la clave solo descomponía latinas. */
        unsigned long marca = 0, marca2 = 0;
        switch (cp) {
        case 0x3AC: cp = 0x3B1; marca = 0x301; break;
        case 0x3AD: cp = 0x3B5; marca = 0x301; break;
        case 0x3AE: cp = 0x3B7; marca = 0x301; break;
        case 0x3AF: cp = 0x3B9; marca = 0x301; break;
        case 0x3CC: cp = 0x3BF; marca = 0x301; break;
        case 0x3CD: cp = 0x3C5; marca = 0x301; break;
        case 0x3CE: cp = 0x3C9; marca = 0x301; break;
        case 0x3CA: cp = 0x3B9; marca = 0x308; break;
        case 0x3CB: cp = 0x3C5; marca = 0x308; break;
        case 0x390: cp = 0x3B9; marca = 0x308; marca2 = 0x301; break;
        case 0x3B0: cp = 0x3C5; marca = 0x308; marca2 = 0x301; break;
        case 0x450: cp = 0x435; marca = 0x300; break;
        case 0x451: cp = 0x435; marca = 0x308; break;
        case 0x453: cp = 0x433; marca = 0x301; break;
        case 0x457: cp = 0x456; marca = 0x308; break;
        case 0x45C: cp = 0x43A; marca = 0x301; break;
        case 0x45D: cp = 0x438; marca = 0x300; break;
        case 0x45E: cp = 0x443; marca = 0x306; break;
        case 0x439: cp = 0x438; marca = 0x306; break;
        default: break;
        }
        switch (cp) {
        case 0xE0: case 0xE1: case 0xE2: case 0xE3: case 0xE4:
        case 0xE5: case 0x101: case 0x103: case 0x105:
            marca = cp == 0xE0 ? 0x300 : cp == 0xE1 ? 0x301 :
                    cp == 0xE2 ? 0x302 : cp == 0xE3 ? 0x303 :
                    cp == 0xE4 ? 0x308 : cp == 0xE5 ? 0x30A :
                    cp == 0x101 ? 0x304 : cp == 0x103 ? 0x306 : 0x328;
            cp = 'a'; break;
        case 0xE7: case 0x107: case 0x109: case 0x10B: case 0x10D:
            marca = cp == 0xE7 ? 0x327 : cp == 0x107 ? 0x301 :
                    cp == 0x109 ? 0x302 : cp == 0x10B ? 0x307 : 0x30C;
            cp = 'c'; break;
        case 0x10F: marca = 0x30C; cp = 'd'; break;
        case 0xE8: case 0xE9: case 0xEA: case 0xEB: case 0x113:
        case 0x115: case 0x117: case 0x119: case 0x11B:
            marca = cp == 0xE8 ? 0x300 : cp == 0xE9 ? 0x301 :
                    cp == 0xEA ? 0x302 : cp == 0xEB ? 0x308 :
                    cp == 0x113 ? 0x304 : cp == 0x115 ? 0x306 :
                    cp == 0x117 ? 0x307 : cp == 0x119 ? 0x328 : 0x30C;
            cp = 'e'; break;
        case 0x11D: case 0x11F: case 0x121: case 0x123:
            marca = cp == 0x11D ? 0x302 : cp == 0x11F ? 0x306 :
                    cp == 0x121 ? 0x307 : 0x327;
            cp = 'g'; break;
        case 0x125: marca = 0x302; cp = 'h'; break;
        case 0xEC: case 0xED: case 0xEE: case 0xEF: case 0x129:
        case 0x12B: case 0x12D: case 0x12F:
            marca = cp == 0xEC ? 0x300 : cp == 0xED ? 0x301 :
                    cp == 0xEE ? 0x302 : cp == 0xEF ? 0x308 :
                    cp == 0x129 ? 0x303 : cp == 0x12B ? 0x304 :
                    cp == 0x12D ? 0x306 : 0x328;
            cp = 'i'; break;
        case 0x135: marca = 0x302; cp = 'j'; break;
        case 0x13A: case 0x13C: case 0x13E:
            marca = cp == 0x13A ? 0x301 : cp == 0x13C ? 0x327 : 0x30C;
            cp = 'l'; break;
        case 0xF1: case 0x144: case 0x146: case 0x148:
            marca = cp == 0xF1 ? 0x303 : cp == 0x144 ? 0x301 :
                    cp == 0x146 ? 0x327 : 0x30C;
            cp = 'n'; break;
        case 0xF2: case 0xF3: case 0xF4: case 0xF5: case 0xF6:
        case 0xF8: case 0x14D: case 0x14F: case 0x151:
            marca = cp == 0xF2 ? 0x300 : cp == 0xF3 ? 0x301 :
                    cp == 0xF4 ? 0x302 : cp == 0xF5 ? 0x303 :
                    cp == 0xF6 ? 0x308 : cp == 0xF8 ? 0x338 :
                    cp == 0x14D ? 0x304 : cp == 0x14F ? 0x306 : 0x30B;
            cp = 'o'; break;
        case 0x155: case 0x157: case 0x159:
            marca = cp == 0x155 ? 0x301 : cp == 0x157 ? 0x327 : 0x30C;
            cp = 'r'; break;
        case 0x15B: case 0x15D: case 0x15F: case 0x161:
            marca = cp == 0x15B ? 0x301 : cp == 0x15D ? 0x302 :
                    cp == 0x15F ? 0x327 : 0x30C;
            cp = 's'; break;
        case 0x163: case 0x165:
            marca = cp == 0x163 ? 0x327 : 0x30C; cp = 't'; break;
        case 0xF9: case 0xFA: case 0xFB: case 0xFC: case 0x169:
        case 0x16B: case 0x16D: case 0x16F: case 0x171: case 0x173:
            marca = cp == 0xF9 ? 0x300 : cp == 0xFA ? 0x301 :
                    cp == 0xFB ? 0x302 : cp == 0xFC ? 0x308 :
                    cp == 0x169 ? 0x303 : cp == 0x16B ? 0x304 :
                    cp == 0x16D ? 0x306 : cp == 0x16F ? 0x30A :
                    cp == 0x171 ? 0x30B : 0x328;
            cp = 'u'; break;
        case 0x175: marca = 0x302; cp = 'w'; break;
        case 0xFD: case 0xFF: case 0x177:
            marca = cp == 0xFD ? 0x301 : cp == 0xFF ? 0x308 : 0x302;
            cp = 'y'; break;
        case 0x17A: case 0x17C: case 0x17E:
            marca = cp == 0x17A ? 0x301 : cp == 0x17C ? 0x307 : 0x30C;
            cp = 'z'; break;
        default: break;
        }
        /* Hangul: sílaba y jamo sueltos son la misma carpeta
         * en APFS; descomposición algorítmica U+AC00..D7A3.
         * La salida nunca pasa de 3x la entrada (sílaba de
         * 3 bytes -> 3 jamo de 3; ΐ de 2 -> 6), que es el
         * tamaño reservado arriba. */
        if (cp >= 0xAC00 && cp <= 0xD7A3) {
            unsigned long sidx = cp - 0xAC00;
            n += codificar_utf8(clave + n, 0x1100 + sidx / 588);
            n += codificar_utf8(clave + n,
                                0x1161 + (sidx % 588) / 28);
            if (sidx % 28)
                n += codificar_utf8(clave + n, 0x11A7 + sidx % 28);
            continue;
        }
        n += codificar_utf8(clave + n, cp);
        if (marca) n += codificar_utf8(clave + n, marca);
        if (marca2) n += codificar_utf8(clave + n, marca2);
    }
    clave[n] = '\0';
    return clave;
}

// ¿Son la misma carpeta, o una dentro de la otra? Sin barras
// finales y con la clave APFS: "/a/b" y "/a/b/" pasaban el
// strcmp y pack == trabajo se pisaban entre etapas.
static int rutas_se_pisan_lexicas(const char *a, const char *b) {
    char *ca = clave_ruta_apfs(a), *cb = clave_ruta_apfs(b);
    const char *x = ca ? ca : a, *y = cb ? cb : b;
    size_t na = strlen(x), nb = strlen(y);
    while (na > 1 && x[na - 1] == '/') na--;
    while (nb > 1 && y[nb - 1] == '/') nb--;
    size_t corta = na < nb ? na : nb;
    int r = 0;
    if (strncmp(x, y, corta) == 0) {
        if (na == nb) r = 1;
        else if (corta == 1 && x[0] == '/' && y[0] == '/') r = 1;
        else r = (na > nb ? x[nb] : y[na]) == '/';
    }
    free(ca); free(cb);
    return r;
}
/* Canoniza aunque la ruta aún no exista: realpath del ancestro más
 * largo que sí existe y el resto resuelto a mano (. y ..). Sin esto,
 * pack = enlace/sub (sin crear) y trabajo = real/sub, o pack con
 * ".." hacia trabajo, pasaban la comparación y se pisaban al crear
 * las carpetas siguiendo el enlace. */
static char *canonizar(const char *ruta) {
    char *real = realpath(ruta, NULL);
    if (real) return real;
    char *copia = duplicar(ruta);
    if (!copia) return NULL;
    /* Sin tope de componentes: con 64, una ruta profunda sin crear
     * bajo un enlace no canonizaba y la comparación léxica dejaba
     * pasar pack dentro de trabajo (o al revés). */
    size_t max_faltan = 2;
    for (const char *p = ruta; *p; p++) if (*p == '/') max_faltan++;
    char **faltan = malloc(max_faltan * sizeof *faltan);
    if (!faltan) { free(copia); return NULL; }
    size_t n_faltan = 0;
    char *base = NULL;
    for (;;) {
        char *barra = strrchr(copia, '/');
        if (!barra) {
            base = realpath(".", NULL);
            if (base) faltan[n_faltan++] = copia;
            break;
        }
        if (barra == copia) {
            base = duplicar("/");
            if (barra[1]) faltan[n_faltan++] = barra + 1;
            break;
        }
        *barra = '\0';
        faltan[n_faltan++] = barra + 1;
        base = realpath(copia[0] ? copia : "/", NULL);
        if (base) break;
    }
    if (!base) { free(faltan); free(copia); return NULL; }
    size_t capacidad = strlen(base) + strlen(ruta) + 2;
    char *salida = malloc(capacidad);
    if (!salida) { free(base); free(faltan); free(copia); return NULL; }
    snprintf(salida, capacidad, "%s", base);
    for (size_t i = n_faltan; i-- > 0;) {
        const char *comp = faltan[i];
        if (!comp[0] || !strcmp(comp, ".")) continue;
        if (!strcmp(comp, "..")) {
            char *barra = strrchr(salida, '/');
            /* "/a" + ".." es "/", no "/a": con la barra en
             * salida no se truncaba y /no-existe/../trabajo
             * canonizaba a /no-existe/trabajo, así que pack y
             * trabajo siendo la misma carpeta pasaban el
             * control de pisarse (r51). */
            if (barra && barra != salida) *barra = '\0';
            else if (barra == salida) salida[1] = '\0';
            continue;
        }
        size_t n = strlen(salida);
        snprintf(salida + n, capacidad - n, "%s%s", n > 1 ? "/" : "", comp);
    }
    free(base);
    free(faltan);
    free(copia);
    return salida;
}
static int rutas_se_pisan(const char *a, const char *b) {
    char *ca = canonizar(a), *cb = canonizar(b);
    int r = rutas_se_pisan_lexicas(ca ? ca : a, cb ? cb : b);
    free(ca); free(cb);
    return r;
}

int pn_constructor_encolar(const pn_constructor_peticion_t *peticion,
                           char *error, size_t capacidad_error) {
    // title_id es componente de ruta en el backend (importado/<id>,
    // trabajo/<id>): un "../../x" borraba/escribía fuera. Solo 16 hex,
    // permiso dentro del enum y rutas no vacías.
    int title_ok = peticion && peticion->title_id &&
                   strlen(peticion->title_id) == 16;
    if (title_ok)
        for (int i = 0; i < 16; i++) {
            char c = peticion->title_id[i];
            if (!((c >= '0' && c <= '9') || (c >= 'A' && c <= 'F') ||
                  (c >= 'a' && c <= 'f')))
                title_ok = 0;
        }
    if (!peticion || !title_ok || !peticion->ruta_juego || !peticion->ruta_juego[0] ||
        !peticion->directorio_pack || !peticion->directorio_pack[0] ||
        !peticion->directorio_trabajo || !peticion->directorio_trabajo[0] ||
        peticion->permiso_kit < PN_CONSTRUCTOR_KIT_SIN_PERMISO ||
        peticion->permiso_kit > PN_CONSTRUCTOR_KIT_LOCAL ||
        /* Kit local con otro permiso (o permiso local sin
         * archivo): el backend lo rechazaba ya en la etapa
         * del kit, tras esperar en cola, con el motivo
         * genérico; la frontera es aquí, como en Swift. */
        (peticion->permiso_kit == PN_CONSTRUCTOR_KIT_LOCAL) !=
            (peticion->ruta_kit_local != NULL)) {
        poner_error(error, capacidad_error,
                    "Faltan datos para construir: juego, carpeta del "
                    "pack o carpeta de trabajo.");
        return PN_CONSTRUCTOR_ARGUMENTO_INVALIDO;
    }
    /* Rutas que caben en los buffers del backend: una de más
     * de 1024 se truncaba en silencio en PackerBackend.c
     * (base/herramientas de 2048, log/importado de 4096 con
     * sufijos) y el build escribía en otra carpeta. */
    {
        const char *rutas[] = {peticion->ruta_juego,
                               peticion->ruta_claves,
                               peticion->ruta_firmware,
                               peticion->directorio_pack,
                               peticion->directorio_trabajo,
                               peticion->ruta_kit_local};
        /* Nombre sin tope: se copiaba entero y estado_json
         * lo escaneaba bajo el mutex en cada sondeo (500 ms),
         * bloqueando progreso/cancelar; Swift y el backend
         * ya exigen <512 y sin controles. Rutas con
         * controles igual: morían en la etapa, no al encolar. */
        if (peticion->nombre &&
            (strlen(peticion->nombre) >= 512 ||
             con_controles(peticion->nombre))) {
            poner_error(error, capacidad_error,
                        "El nombre del juego no es válido para "
                        "construir.");
            return PN_CONSTRUCTOR_ARGUMENTO_INVALIDO;
        }
        for (size_t i = 0; i < sizeof rutas / sizeof *rutas; i++) {
            if (rutas[i] &&
                con_controles(rutas[i])) {
                poner_error(error, capacidad_error,
                            "Una ruta de la construcción trae "
                            "caracteres de control.");
                return PN_CONSTRUCTOR_ARGUMENTO_INVALIDO;
            }
            if (rutas[i] && strlen(rutas[i]) >= 1024) {
                poner_error(error, capacidad_error,
                            "Una ruta de la construcción es "
                            "demasiado larga para el packer.");
                return PN_CONSTRUCTOR_ARGUMENTO_INVALIDO;
            }
        }
    }
    /* Rutas absolutas: una relativa se canonizaba contra el cwd
     * de encolar y se ejecutaba contra el cwd de cada etapa
     * (el runner lo restaura, las herramientas lo cambian), así
     * que el control de pisarse y la carpeta real divergían. */
    if (peticion->ruta_juego[0] != '/' ||
        peticion->directorio_pack[0] != '/' ||
        peticion->directorio_trabajo[0] != '/' ||
        (peticion->ruta_claves && peticion->ruta_claves[0] != '/') ||
        (peticion->ruta_firmware && peticion->ruta_firmware[0] != '/') ||
        (peticion->ruta_kit_local && peticion->ruta_kit_local[0] != '/') ||
        rutas_se_pisan(peticion->directorio_pack,
                       peticion->directorio_trabajo)) {
        poner_error(error, capacidad_error,
                    "Faltan datos para construir: rutas vacías o la "
                    "carpeta del pack y la de trabajo se pisan.");
        return PN_CONSTRUCTOR_ARGUMENTO_INVALIDO;
    }
    /* Las fuentes no viven dentro del pack ni del trabajo (ni los
     * contienen): las etapas limpian staging/importado/kit-nuevo y
     * un juego/claves/kit ahí dentro se borraba o se pisaba a mitad
     * de su propio build. */
    {
        const char *fuentes[] = {peticion->ruta_juego,
                                 peticion->ruta_claves,
                                 peticion->ruta_firmware,
                                 peticion->ruta_kit_local};
        for (size_t i = 0; i < sizeof fuentes / sizeof *fuentes; i++) {
            if (fuentes[i] &&
                (rutas_se_pisan(fuentes[i], peticion->directorio_pack) ||
                 rutas_se_pisan(fuentes[i],
                                peticion->directorio_trabajo))) {
                poner_error(error, capacidad_error,
                            "El juego, las claves, el firmware o el kit "
                            "no pueden estar dentro de la carpeta del "
                            "pack o de la de trabajo.");
                return PN_CONSTRUCTOR_ARGUMENTO_INVALIDO;
            }
        }
    }
    if (peticion->permiso_kit == PN_CONSTRUCTOR_KIT_LOCAL &&
        !peticion->ruta_kit_local) {
        poner_error(error, capacidad_error,
                    "Elegiste usar un archivo de kit, pero no hay "
                    "ningún archivo elegido.");
        return PN_CONSTRUCTOR_ARGUMENTO_INVALIDO;
    }
    trabajo_t *t = calloc(1, sizeof *t);
    if (!t) {
        poner_error(error, capacidad_error, "Sin memoria para encolar.");
        return PN_CONSTRUCTOR_ARGUMENTO_INVALIDO;
    }
    t->title_id = duplicar(peticion->title_id);
    t->nombre = duplicar(peticion->nombre);
    t->ruta_juego = duplicar(peticion->ruta_juego);
    t->ruta_claves = duplicar(peticion->ruta_claves);
    t->ruta_firmware = duplicar(peticion->ruta_firmware);
    t->directorio_pack = duplicar(peticion->directorio_pack);
    t->directorio_trabajo = duplicar(peticion->directorio_trabajo);
    t->ruta_kit_local = duplicar(peticion->ruta_kit_local);
    if (!t->title_id || !t->ruta_juego || !t->directorio_pack ||
        !t->directorio_trabajo ||
        (peticion->nombre && !t->nombre) ||
        (peticion->ruta_claves && !t->ruta_claves) ||
        (peticion->ruta_firmware && !t->ruta_firmware) ||
        (peticion->ruta_kit_local && !t->ruta_kit_local)) {
        liberar_trabajo(t);
        poner_error(error, capacidad_error, "Sin memoria para encolar.");
        return PN_CONSTRUCTOR_ARGUMENTO_INVALIDO;
    }
    // Title ID canónico en mayúsculas: en minúsculas, importado/<id>
    // del backend y <id>-completo de pack_ios eran la misma carpeta
    // en APFS y se pisaban.
    for (char *c = t->title_id; *c; c++)
        if (*c >= 'a' && *c <= 'f') *c = (char)(*c - 'a' + 'A');
    t->permiso_kit = peticion->permiso_kit;
    t->estado = PN_CONSTRUCTOR_EN_COLA;
    t->etapa_porcentaje = -1;
    atomic_init(&t->cancelado, 0);
    atomic_init(&t->respuesta_permiso, -1);
    snprintf(t->detalle, sizeof t->detalle, "En cola.");

    pthread_mutex_lock(&g_mutex);
    /* El mismo juego (o la misma carpeta de pack/trabajo) dos
     * veces en cola/en marcha: el segundo pisaba entradas.tsv y
     * el kit fijado del primero mientras este construía, y al
     * terminar se reconstruía encima. Swift lo dedupaba por
     * title ID, pero el puente es quien manda en la cola. */
    for (int i = -1; i < g_en_cola; i++) {
        trabajo_t *otro = i < 0 ? g_actual : g_cola[i];
        if (otro && (!strcmp(otro->title_id, t->title_id) ||
                     rutas_se_pisan(otro->directorio_pack,
                                    t->directorio_pack) ||
                     rutas_se_pisan(otro->directorio_trabajo,
                                    t->directorio_trabajo) ||
                     /* Cruzado también: el pack del segundo
                      * sobre el trabajo del primero (o al revés)
                      * pisaba su kit/entradas al arrancar. */
                     rutas_se_pisan(otro->directorio_pack,
                                    t->directorio_trabajo) ||
                     rutas_se_pisan(otro->directorio_trabajo,
                                    t->directorio_pack))) {
            pthread_mutex_unlock(&g_mutex);
            liberar_trabajo(t);
            poner_error(error, capacidad_error,
                        "Ese juego ya está en la cola de construcción.");
            return PN_CONSTRUCTOR_ARGUMENTO_INVALIDO;
        }
    }
    if (g_en_cola >= PN_COLA_MAX) {
        pthread_mutex_unlock(&g_mutex);
        liberar_trabajo(t);
        poner_error(error, capacidad_error,
                    "La cola de construcción está llena (16 juegos).");
        return PN_CONSTRUCTOR_COLA_LLENA;
    }
    t->id = g_siguiente_id++;
    g_cola[g_en_cola++] = t;
    if (!g_hilo_vivo) {
        /* Pila explícita de 64 MiB, como el hilo del host: el
         * secundario de iOS nace con 512K y este corre CPython
         * entero (json C anidado segfaultaba antes del
         * RecursionError) sobre marcos C de decenas de KB
         * (etapa_python ~83K, sello_arbol_rec 12,6K x 65 niveles
         * permitidos = 820K). Virtual: se compromete al usarla.
         * Sin pila grande no se construye a medias: error veraz. */
        pthread_t hilo;
        pthread_attr_t attr;
        int rc = pthread_attr_init(&attr);
        if (!rc) {
            rc = pthread_attr_setstacksize(&attr, 64u << 20);
            if (!rc)
                rc = pthread_create(&hilo, &attr, hilo_constructor, NULL);
            pthread_attr_destroy(&attr);
        }
        if (rc == 0) {
            pthread_detach(hilo);
            g_hilo_vivo = 1;
        } else {
            // Sin hilo no hay build: fuera de la cola y error veraz,
            // no un trabajo encolado para siempre.
            g_en_cola--;
            pthread_mutex_unlock(&g_mutex);
            liberar_trabajo(t);
            poner_error(error, capacidad_error,
                        "No se pudo arrancar el hilo de construcción.");
            return PN_CONSTRUCTOR_ARGUMENTO_INVALIDO;
        }
    }
    int id = t->id;
    pthread_mutex_unlock(&g_mutex);
    return id;
}

pn_constructor_resultado_t pn_constructor_responder_permiso_kit(int id,
                                                               int permitir) {
    pthread_mutex_lock(&g_mutex);
    /* Identidad, no «el de ahora»: entre la comprobación de
     * Swift y esta llamada el trabajo mostrado puede terminar
     * y el siguiente de la cola ponerse a esperar permiso, y
     * sin id el permiso pensado para el primero se lo quedaba
     * el segundo. La comparación va bajo el mismo mutex que
     * publica g_actual, así que no hay ventana. */
    if (!g_actual || g_actual->id != id ||
        g_actual->estado != PN_CONSTRUCTOR_ESPERANDO_PERMISO_KIT ||
        atomic_load(&g_actual->cancelado)) {
        pthread_mutex_unlock(&g_mutex);
        return PN_CONSTRUCTOR_SIN_TRABAJO;
    }
    /* La primera respuesta manda: el estado sigue
     * ESPERANDO hasta que el hilo constructor despierta, y
     * una segunda respuesta con el mismo id (doble toque en
     * el otro botón) sobrescribía la primera antes de que
     * el hilo la leyera — «no descargar» acababa descargando
     * y «permitir» acababa cancelado. Repetir la misma es
     * idempotente; la contraria ya no es trabajo al que
     * responder. */
    int previa = atomic_load(&g_actual->respuesta_permiso);
    if (previa >= 0) {
        pthread_mutex_unlock(&g_mutex);
        return previa == (permitir ? 1 : 0)
                   ? PN_CONSTRUCTOR_OK
                   : PN_CONSTRUCTOR_SIN_TRABAJO;
    }
    atomic_store(&g_actual->respuesta_permiso, permitir ? 1 : 0);
    pthread_cond_broadcast(&g_cond);
    pthread_mutex_unlock(&g_mutex);
    return PN_CONSTRUCTOR_OK;
}

pn_constructor_resultado_t pn_constructor_cancelar(int id) {
    pthread_mutex_lock(&g_mutex);
    /* Igual que el permiso: cancelar el trabajo mostrado no
     * puede cancelar al siguiente si este arrancó entre la
     * comprobación y la llamada. */
    if (!g_actual || g_actual->id != id) {
        pthread_mutex_unlock(&g_mutex);
        return PN_CONSTRUCTOR_SIN_TRABAJO;
    }
    atomic_store(&g_actual->cancelado, 1);
    pthread_cond_broadcast(&g_cond);
    pthread_mutex_unlock(&g_mutex);
    return PN_CONSTRUCTOR_OK;
}

void pn_constructor_vaciar_cola(void) {
    pthread_mutex_lock(&g_mutex);
    for (int i = 0; i < g_en_cola; i++) liberar_trabajo(g_cola[i]);
    g_en_cola = 0;
    pthread_mutex_unlock(&g_mutex);
}

static int porcentaje_total(const trabajo_t *t) {
    if (t->estado == PN_CONSTRUCTOR_LISTO) return 100;
    int suma = 0;
    for (int e = 0; e < (int)t->etapa && e < PN_CONSTRUCTOR_ETAPAS; e++)
        suma += kEtapaPeso[e];
    if (t->etapa_porcentaje > 0)
        suma += kEtapaPeso[t->etapa] * t->etapa_porcentaje / 100;
    return suma > 100 ? 100 : suma;
}

static const char *estado_clave(pn_constructor_estado_t estado) {
    switch (estado) {
    case PN_CONSTRUCTOR_EN_COLA: return "en_cola";
    case PN_CONSTRUCTOR_EN_MARCHA: return "en_marcha";
    case PN_CONSTRUCTOR_ESPERANDO_PERMISO_KIT: return "esperando_permiso_kit";
    case PN_CONSTRUCTOR_LISTO: return "listo";
    case PN_CONSTRUCTOR_CANCELADO: return "cancelado";
    case PN_CONSTRUCTOR_ERROR: return "error";
    }
    return "error";
}

// Escapa una cadena para JSON (UTF-8 pasa tal cual; se escapan
// comillas, barra y controles). Devuelve bytes escritos sin NUL.
static size_t json_escapar(char *dst, size_t capacidad, const char *src) {
    size_t n = 0, escrito = 0;
    if (!src) src = "";
    for (const unsigned char *p = (const unsigned char *)src; *p; p++) {
        char tmp[8];
        const char *s = tmp;
        if (*p == '"' || *p == '\\') snprintf(tmp, sizeof tmp, "\\%c", *p);
        else if (*p == '\n') s = "\\n";
        else if (*p < 0x20) snprintf(tmp, sizeof tmp, "\\u%04x", *p);
        else if (*p < 0x80) snprintf(tmp, sizeof tmp, "%c", *p);
        else {
            /* UTF-8 inválido (detalle de un backend con bytes de una
             * ruta, p. ej.) pasaba tal cual y Swift leía el JSON
             * vacío. Validación estricta: overlong (C0/C1, E0 80..,
             * F0 80..), surrogates (ED A0..) y >U+10FFFF (F4 90..,
             * F5..) también son inválidos y Swift los rechaza. */
            size_t espera = *p >= 0xF0 ? 4 : *p >= 0xE0 ? 3 : *p >= 0xC2 ? 2 : 0;
            int valida = espera > 0 && *p <= 0xF4;
            if (valida && espera > 2) {
                unsigned char lo = *p == 0xE0 ? 0xA0 : *p == 0xF0 ? 0x90 : 0x80;
                unsigned char hi = *p == 0xED ? 0x9F : *p == 0xF4 ? 0x8F : 0xBF;
                if (p[1] < lo || p[1] > hi) valida = 0;
            }
            for (size_t k = 1; valida && k < espera; k++)
                if ((p[k] & 0xC0) != 0x80) valida = 0;
            if (valida) {
                memcpy(tmp, p, espera); tmp[espera] = '\0';
                p += espera - 1;
            } else {
                memcpy(tmp, "\xef\xbf\xbd", 4);   /* U+FFFD */
            }
        }
        size_t len = strlen(s);
        /* Solo unidades completas que quepan con su NUL, y en
         * contiguo: antes una unidad que no cabía dejaba un hueco
         * sin inicializar y el truncado cerraba tras él, con basura
         * de pila dentro del JSON (clang-analyzer: garbage value). */
        if (dst && escrito == n && escrito + len < capacidad) {   /* tras truncar, nada más: si no, lo posterior rellenaba tras lo saltado */
            memcpy(dst + escrito, s, len);
            escrito += len;
        }
        n += len;
    }
    if (dst && capacidad > 0) dst[escrito] = '\0';
    return n;
}

size_t pn_constructor_estado_json(char *buffer, size_t capacidad) {
    char json[4096];
    uint32_t capacidades = pn_constructor_capacidades();
    pthread_mutex_lock(&g_mutex);
    trabajo_t *t = g_actual ? g_actual : g_ultimo;
    if (!t && g_en_cola > 0) t = g_cola[0];
    if (!t) {
        snprintf(json, sizeof json,
                 "{\"ok\":true,\"estado\":\"sin_trabajo\",\"en_cola\":0,"
                 "\"capacidades\":%u}",
                 capacidades);
    } else {
        char title[128], nombre[384], detalle[768], error[768];
        json_escapar(title, sizeof title, t->title_id);
        json_escapar(nombre, sizeof nombre, t->nombre);
        json_escapar(detalle, sizeof detalle, t->detalle);
        json_escapar(error, sizeof error, t->error);
        char etapas[1024] = "";
        size_t usado = 0;
        for (int e = 0; e < PN_CONSTRUCTOR_ETAPAS; e++) {
            const char *estado = "pendiente";
            if (t->estado == PN_CONSTRUCTOR_LISTO || e < (int)t->etapa)
                estado = "listo";
            else if (e == (int)t->etapa &&
                     t->estado == PN_CONSTRUCTOR_ERROR)
                estado = "error";
            else if (e == (int)t->etapa &&
                     t->estado == PN_CONSTRUCTOR_CANCELADO)
                /* r241-08.5: la etapa en curso al
                 * cancelar salía «pendiente», como
                 * si aún fuera a hacerse. */
                estado = "cancelado";
            else if (e == (int)t->etapa &&
                     (t->estado == PN_CONSTRUCTOR_EN_MARCHA ||
                      t->estado == PN_CONSTRUCTOR_ESPERANDO_PERMISO_KIT))
                estado = "en_marcha";
            int w = snprintf(etapas + usado, sizeof etapas - usado,
                             "%s{\"clave\":\"%s\",\"texto\":\"%s\","
                             "\"estado\":\"%s\"}",
                             e ? "," : "", kEtapaClave[e], kEtapaTexto[e],
                             estado);
            if (w < 0 || (size_t)w >= sizeof etapas - usado) break;
            usado += (size_t)w;
        }
        snprintf(json, sizeof json,
                 "{\"ok\":true,\"id\":%d,\"estado\":\"%s\",\"etapa\":\"%s\","
                 "\"etapa_texto\":\"%s\",\"porcentaje\":%d,"
                 "\"etapa_porcentaje\":%d,\"title_id\":\"%s\","
                 "\"nombre\":\"%s\",\"detalle\":\"%s\",\"error\":\"%s\","
                 "\"en_cola\":%d,\"capacidades\":%u,\"etapas\":[%s]}",
                 t->id, estado_clave(t->estado), kEtapaClave[t->etapa],
                 kEtapaTexto[t->etapa], porcentaje_total(t),
                 t->etapa_porcentaje, title, nombre, detalle, error,
                 g_en_cola, capacidades, etapas);
    }
    pthread_mutex_unlock(&g_mutex);

    size_t necesarios = strlen(json);
    if (buffer && capacidad > 0) {
        size_t copiar = necesarios < capacidad - 1 ? necesarios
                                                   : capacidad - 1;
        memcpy(buffer, json, copiar);
        buffer[copiar] = '\0';
    }
    return necesarios;
}

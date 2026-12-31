// Backend del packer en dispositivo (ver PackerBackend.h).
//
// Piezas, todas del original o espejo suyo:
// - CPython 3.14 embebido (XCFramework oficial de python.org, enlazado
//   por CI): el runner es el de packer/android/dm_pack.c (runpy, sin
//   fork/exec, argv/env/cwd restaurados, módulos de herramientas
//   fuera tras cada corrida, interrupción por excepción asíncrona).
// - tools.zip + python.zip en Resources/pack/ del bundle (como
//   assets/pack/ del APK), desempaquetados al primer uso a
//   Application Support con version.txt como marca (PackNative).
// - importar: nximport C (claves, fuentes, directo NSP/XCI o .nup).
// - El resto: scripts/pack_ios.py de tools.zip (gemelo iOS de
//   pack_android.py --in-process, --target apple).
//
// Sin Python.h en el árbol: CI pone las cabeceras del XCFramework en
// HEADER_SEARCH_PATHS y afirma que existen; en Linux se compila
// contra el Python del sistema para probar la sintaxis y el runner.

#include "PackerBackend.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <sys/mman.h>
#include <sys/statvfs.h>
#include <sys/file.h>
#include <limits.h>
#include <unistd.h>
#include <zlib.h>

#if defined(__APPLE__)
#include <mach-o/dyld.h>
#define PN_DEBIL __attribute__((weak_import))
#else
#define PN_DEBIL __attribute__((weak))
#endif

#if __has_include(<Python.h>)
#include <Python.h>
#define PN_CON_PYTHON 1
#else
#define PN_CON_PYTHON 0
#endif

// Fallo de etapa con motivo en `error` (el enum de resultado no
// tiene un genérico: cualquier código != OK/ESPERANDO para el build).
#define PN_FALLO_ETAPA ((pn_constructor_resultado_t)-5)

// Importador del original (engine/peanuts/peanuts/import/nximport.h;
// débil para poder compilar/probar este archivo suelto en Linux).
// nximport_probe no se declara: nadie lo llama ni lo resuelve
// por ctypes/dlsym, y una declaración débil sin uso no mantiene
// nada — solo fingía una entrada que el binario no tiene.
extern int nximport_keys(const char *) PN_DEBIL;
extern int nximport_write_nup(const char *, const char **, int, const char *,
                              void (*)(void *, const char *, long long, long long),
                              void *) PN_DEBIL;
extern int nximport_extract_exefs(const char *, const char **, int, const char *,
                                  void (*)(void *, const char *, long long, long long),
                                  void *) PN_DEBIL;
extern int nximport_firmware_fonts(const char *, const char *) PN_DEBIL;
extern int nximport_verify_nup(const char *,
                               int (*)(void *, const char *, unsigned long long,
                                       unsigned long long, int),
                               void *) PN_DEBIL;
extern void nximport_cancel(int) PN_DEBIL;
extern const char *nximport_last_error(void) PN_DEBIL;
/* Una sola llamada: comprobar no-NULL y volver a llamar
 * dejaba un %s con NULL si el importador lo cambiaba. */
static const char *error_importador(void) {
    const char *e = &nximport_last_error ? nximport_last_error() : NULL;
    return e && e[0] ? e : "?";
}
extern int dmsh_xlate_main(int, char **, const char *) PN_DEBIL;
/* SPIR-V -> MSL/GLSL en proceso (SPIRV-Cross enlazado en la app),
 * la entrada que pack_ios.py llama por ctypes en la etapa de
 * shaders. Débil: si aún no está enlazada, el packer lo dice y
 * deja marca pendiente en vez de fingir la librería Metal.
 * ABI exacta:
 *   int pn_spv_msl_main(const char *job_json, const char *out_dir,
 *                       const char *log_path);
 * job_json nombra un archivo JSON con una lista de trabajos
 * {"key","spv","output","mode","options"}: mode "msl" convierte
 * con CompilerMSL y las options de spirv-cross dadas (--msl
 * --msl-version 30200 --msl-argument-buffers
 * --msl-texture-buffer-native --msl-pad-fragment-output) y mode
 * "glsl" con CompilerGLSL (--version 450, solo gs_slice).
 * Escribe cada output (atómico no hace falta: el packer valida
 * y borra parciales) y líneas "key: motivo" en log_path;
 * devuelve 0 solo si todos los trabajos salieron. Sin
 * subprocesos ni xcrun, sin callbacks a Python/CPython, sin
 * retener punteros tras volver y llamable repetida desde
 * cualquier hilo (el packer serializa las llamadas): la
 * inicialización de SPIRV-Cross, si la hay, perezosa, idempotente
 * y sin estado TLS entre llamadas — el hilo que llama puede ser
 * otro en la etapa siguiente y CPython puede cancelar al volver
 * a bytecode, no dentro de esta llamada. */
extern int pn_spv_msl_main(const char *, const char *,
                           const char *) PN_DEBIL;
/* Verificador Rust de kits (engine/kits/include/PeanutsKits.h):
 * pack_ios.py lo llama por ctypes al construir para reverificar
 * el tier de un .pnk instalado bajo la confianza activa (el
 * .installed.json no lleva época: una delegación revocada o
 * caducada tras instalar no debe seguir firmando packs). ABI:
 *   char *pnk_verificar(const char *ruta_pnk);  // JSON, liberar
 *   void pnk_liberar(char *json);
 * Débiles como el resto: sin la librería enlazada el packer cae
 * a tier 2, nunca finge el nivel firmado. */
extern char *pnk_verificar(const char *) PN_DEBIL;
extern void pnk_liberar(char *) PN_DEBIL;

/* Referencias reales, no solo declaraciones: una declaración
 * débil sin uso no mantiene el símbolo en el binario (dead-strip
 * se lo llevaba y ctypes no lo encontraba aunque el motor y el
 * verificador estuvieran enlazados). La tabla used obliga al
 * enlazador a conservar las entradas que pack_ios.py resuelve
 * por ctypes sobre PN_BINARIO_APP; la exportación dinámica
 * (-Wl,-u + -exported_symbol de las cuatro) ya la pone el
 * generador/CI desde r24 (85 exportados/75 raíces, afirmados
 * en la trie). Dirección de un weak_import ausente: NULL. */
__attribute__((used))
static void *const pn_simbolos_packer[] = {
    (void *)dmsh_xlate_main,
    (void *)pn_spv_msl_main,
    (void *)pnk_verificar,
    (void *)pnk_liberar,
};

// ------------------------------------------------------------ utilidades

/* Núcleo base64/base64url largo desde `inicio` (sin pasar de
 * `limite`, o del NUL si es NULL): devuelve su fin si hay que
 * redactarlo, NULL si no. Con la puntuación pegada fuera
 * («clave <b64>.», «clave:<b64>.», basename de ruta) el token
 * entero no era base64 y salía entero, mientras pack_ios
 * redacta el núcleo con su regex (r48). Mismo criterio:
 * 40+ sin el relleno y especial, relleno final o
 * mayúsculas+minúsculas+dígitos. */
static const char *b64_largo_en(const char *inicio,
                                const char *limite) {
    const char *j = inicio;
    int especial = 0, may = 0, min = 0, dig = 0;
    while ((!limite || j < limite) && *j &&
           ((*j >= 'a' && *j <= 'z') || (*j >= 'A' && *j <= 'Z') ||
            (*j >= '0' && *j <= '9') || *j == '+' || *j == '/' ||
            *j == '-' || *j == '_' || *j == '=')) {
        if (*j >= 'A' && *j <= 'Z') may = 1;
        else if (*j >= 'a' && *j <= 'z') min = 1;
        else if (*j >= '0' && *j <= '9') dig = 1;
        else if (*j != '=') especial = 1;
        j++;
    }
    const char *nucleo = j;
    while (nucleo > inicio && nucleo[-1] == '=') nucleo--;
    if (nucleo - inicio >= 40 &&
        (especial || (j > inicio && j[-1] == '=') ||
         (may && min && dig)))
        return j;
    return NULL;
}

/* Invisible/bidi en UTF-8 (bytes guía c y continuación
 * c1-c3): controles C1, bidi U+202A-E/2066-9/061C, formato
 * U+200B-200F/2060-2064/206A-206F/00AD/180B-180E/FEFF,
 * CGJ U+034F, rellenos hangul/khmer, anotación interlineal
 * U+FFF9-B y tags U+E0001/E0020-E007F (texto ASCII
 * invisible). r50: la lista común escapaba ALM, tags y
 * U+2061-2064/206A-206F en Python/Rust/C/Swift, y
 * poner_error solo saneaba U+0085 de los C1. */
static int es_invisible_utf8(unsigned char c, unsigned char c1,
                             unsigned char c2, unsigned char c3) {
    return (c == 0xC2 && ((c1 >= 0x80 && c1 <= 0x9F) ||
                          c1 == 0xAD)) ||
           (c == 0xCC && c1 == 0x8F) ||
           (c == 0xD8 && c1 == 0x9C) ||
           (c == 0xE1 && c1 == 0x85 &&
            (c2 == 0x9F || c2 == 0xA0)) ||
           (c == 0xE1 && c1 == 0x9E &&
            (c2 == 0xB4 || c2 == 0xB5)) ||
           (c == 0xE1 && c1 == 0xA0 && c2 >= 0x8B &&
            c2 <= 0x8E) ||
           (c == 0xE2 && c1 == 0x80 &&
            ((c2 >= 0x8B && c2 <= 0x8F) ||
             c2 == 0xA8 || c2 == 0xA9 ||
             (c2 >= 0xAA && c2 <= 0xAE))) ||
           (c == 0xE2 && c1 == 0x81 &&
            (c2 == 0xA0 || (c2 >= 0xA1 && c2 <= 0xA4) ||
             (c2 >= 0xA6 && c2 <= 0xAF))) ||
           (c == 0xE3 && c1 == 0x85 && c2 == 0xA4) ||
           (c == 0xEF && c1 == 0xBB && c2 == 0xBF) ||
           (c == 0xEF && c1 == 0xBE && c2 == 0xA0) ||
           (c == 0xEF && c1 == 0xBF && c2 >= 0xB9 &&
            c2 <= 0xBB) ||
           (c == 0xF3 && c1 == 0xA0 &&
            ((c2 == 0x80 &&
              (c3 == 0x81 || (c3 >= 0xA0 && c3 <= 0xBF))) ||
             (c2 == 0x81 && c3 >= 0x80 && c3 <= 0xBF)));
}

/* Codepoint UTF-8 en s (válido y no sobre-largo) y su
 * longitud; un byte suelto o inválido vale como token propio
 * (0x110000+byte) de un byte, para que el separador de la
 * huella agrupada se compare sin leer tras el NUL. */
static uint32_t leer_cp_utf8(const char *s, size_t *len) {
    const unsigned char *u = (const unsigned char *)s;
    unsigned char c = u[0];
    *len = 1;
    if (c < 0x80) return c;
    int cont = (c >= 0xC2 && c <= 0xDF) ? 1
               : (c >= 0xE0 && c <= 0xEF) ? 2
               : (c >= 0xF0 && c <= 0xF4) ? 3 : 0;
    if (!cont) return 0x110000u + c;
    for (int k = 1; k <= cont; k++)
        if ((u[k] & 0xC0) != 0x80) return 0x110000u + c;
    if (cont == 2 &&
        ((c == 0xE0 && u[1] < 0xA0) || (c == 0xED && u[1] > 0x9F)))
        return 0x110000u + c;
    if (cont == 3 &&
        ((c == 0xF0 && u[1] < 0x90) || (c == 0xF4 && u[1] > 0x8F)))
        return 0x110000u + c;
    uint32_t cp = c & (cont == 1 ? 0x1F : cont == 2 ? 0x0F : 0x07);
    for (int k = 1; k <= cont; k++) cp = (cp << 6) | (u[k] & 0x3F);
    *len = (size_t)cont + 1;
    return cp;
}

/* Invisible o espacio Unicode de la lista común: pack_ios
 * colapsa cada racha de estos a un espacio antes de buscar
 * la huella agrupada, y Rust hace lo mismo (r65). */
static int es_colapsable_cp(uint32_t cp) {
    return cp <= 0x1F || (cp >= 0x7F && cp <= 0x9F) ||
           cp == 0xA0 || cp == 0xAD || cp == 0x1680 ||
           cp == 0x180E || (cp >= 0x2000 && cp <= 0x200F) ||
           cp == 0x2028 || cp == 0x2029 ||
           (cp >= 0x202A && cp <= 0x202E) || cp == 0x202F ||
           cp == 0x205F || cp == 0x2060 ||
           (cp >= 0x2066 && cp <= 0x2069) || cp == 0x3000 ||
           cp == 0xFEFF || cp == 0x034F || cp == 0x061C ||
           cp == 0x115F || cp == 0x1160 || cp == 0x17B4 ||
           cp == 0x17B5 || (cp >= 0x180B && cp <= 0x180D) ||
           (cp >= 0x2061 && cp <= 0x2064) ||
           (cp >= 0x206A && cp <= 0x206F) || cp == 0x3164 ||
           cp == 0xFFA0 || (cp >= 0xFFF9 && cp <= 0xFFFB) ||
           cp == 0xE0001 || (cp >= 0xE0020 && cp <= 0xE007F);
}

/* Un token normalizado del separador en texto[*pos]: la
 * racha entera de invisibles vale un espacio (como el
 * colapso de pack_ios/Rust, r65) y cualquier otro carácter
 * no alfanumérico ASCII vale él mismo. 0 si el separador
 * acabó (NUL o alfanumérico ASCII). Avanza *pos tras el
 * token; la racha se recorre una vez, sin O(n²). */
static uint32_t token_separador(const char *texto, size_t *pos) {
    unsigned char c = (unsigned char)texto[*pos];
    if (!c || (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') ||
        (c >= 'A' && c <= 'Z'))
        return 0;
    size_t len;
    uint32_t cp = leer_cp_utf8(texto + *pos, &len);
    if (!es_colapsable_cp(cp)) {
        *pos += len;
        return cp;
    }
    while (texto[*pos]) {
        cp = leer_cp_utf8(texto + *pos, &len);
        if (!es_colapsable_cp(cp)) break;
        *pos += len;
    }
    return ' ';
}

static int es_hex(char c) {
    return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') ||
           (c >= 'A' && c <= 'F');
}

/* Fin de la huella hex agrupada que empieza en texto[i]
 * (grupos de 2 a 32, mismo separador de 1 a 32 tokens
 * normalizados, 32+ hex en total, como pack_ios/Rust) o 0
 * si no hay huella ahí. Lo usan el texto suelto y el
 * basename de una ruta: el basename solo saneaba hex
 * corrido y base64, y «a/b/<16>:<16>» salía entero en la
 * tarjeta mientras pack_ios/Rust lo redactaban (r66). */
static size_t fin_hex_agrupado(const char *texto, size_t i) {
    if (i && es_hex(texto[i - 1])) return 0;
    size_t fin = i;
    while (es_hex(texto[fin])) fin++;
    if (fin - i < 2 || fin - i > 32) return 0;
    uint32_t sep_tokens[32];
    size_t sep_n = 0, sep_fin = fin;
    uint32_t token;
    while ((token = token_separador(texto, &sep_fin)) != 0) {
        if (sep_n == 32) { sep_n = 33; break; }
        sep_tokens[sep_n++] = token;
    }
    if (sep_n < 1 || sep_n > 32 || !es_hex(texto[sep_fin]))
        return 0;
    size_t j = fin, total = fin - i;
    int grupos = 1;
    for (;;) {
        size_t k = j, s = 0;
        while (s < sep_n &&
               token_separador(texto, &k) == sep_tokens[s])
            s++;
        if (s < sep_n) break;
        size_t grupo = 0;
        while (es_hex(texto[k + grupo])) grupo++;
        if (grupo < 2 || grupo > 32) break;
        total += grupo;
        grupos++;
        j = k + grupo;
    }
    return grupos >= 2 && total >= 32 ? j : 0;
}

/* Huella agrupada que empieza en un segmento de la ruta
 * texto[i..fin) y llega hasta el fin del token o más allá
 * («<16>/<16>», «~/<16>/<16>», «/a/b/<16>;<16>»): la ruta
 * se quedaba con el basename y enseñaba la última mitad,
 * o la huella entera si el separador era un delimitador
 * del token, mientras Rust redacta la huella antes que la
 * ruta (r66). Devuelve su fin o 0. */
static size_t fin_grupo_en_ruta(const char *texto, size_t i,
                                size_t fin) {
    for (size_t s = i; s < fin; s++) {
        if (s > i && texto[s - 1] != '/' && texto[s - 1] != '\\')
            continue;
        size_t fg = fin_hex_agrupado(texto, s);
        if (fg >= fin && fg) return fg;
    }
    return 0;
}

/* El error va a la tarjeta y puede enseñarse/compartirse: sin
 * controles que forjen líneas, sin rutas absolutas (contenedor,
 * carpeta de las claves; el importador las ecoa) y sin hex
 * largo que pueda ser material de clave. Queda el basename. */
static void poner_error(char *error, size_t capacidad, const char *texto) {
    if (!error || capacidad == 0) return;
    if (!texto) texto = "";
    size_t o = 0;
    for (size_t i = 0; texto[i] && o + 1 < capacidad;) {
        unsigned char c = (unsigned char)texto[i];
        /* Ruta tras cualquier separador (=, [, {, ;, coma):
         * solo tras espacio/comilla/:/paren se redactaba y
         * una ruta tras = ensenaba el contenedor entero. */
        unsigned char antes = i ? (unsigned char)texto[i - 1] : ' ';
        int inicio_token = !(antes >= '0' && antes <= '9') &&
                           !(antes >= 'a' && antes <= 'z') &&
                           !(antes >= 'A' && antes <= 'Z') &&
                           antes != '.' && antes != '~' &&
                           antes != '/' && antes != '_' &&
                           antes != '-';
        /* Token con carpetas sin barra inicial (relativa,
         * ~/…, C:\\Users\\…) o base64 largo: solo la ruta
         * absoluta se recortaba y el resto salía entero,
         * como ya redactan Python y Rust. */
        if (inicio_token && c != '/' &&
            ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
             (c >= '0' && c <= '9') || c == '.' || c == '~')) {
            size_t fin = i;
            int barras = 0;
            while (texto[fin] && (unsigned char)texto[fin] > ' ' &&
                   texto[fin] != 0x7f && texto[fin] != '\'' &&
                   texto[fin] != '"' && texto[fin] != ')' &&
                   texto[fin] != ']' && texto[fin] != '}' &&
                   texto[fin] != ';' && texto[fin] != ',' &&
                   texto[fin] != '<' && texto[fin] != '>') {
                if (texto[fin] == '/' || texto[fin] == '\\')
                    barras++;
                fin++;
            }
            if (barras >= 2) {
                size_t fg = fin_grupo_en_ruta(texto, i, fin);
                if (fg) {
                    const char *marca = "[redactado]";
                    for (size_t j = 0; marca[j] &&
                         o + 1 < capacidad; j++)
                        error[o++] = marca[j];
                    i = fg;
                    continue;
                }
                const char *base = texto + i;
                for (size_t j = i; j < fin; j++)
                    if (texto[j] == '/' || texto[j] == '\\')
                        base = texto + j + 1;
                /* El basename también saneado: a/b/<64 hex>
                 * se copiaba crudo, como ya redactaba la
                 * ruta absoluta. Y a/b/<base64> igual (r48).
                 * La huella agrupada del basename también
                 * (a/b/clave=<16>:<16>, r66): solo hex corrido
                 * y base64 se miraban y salía entera. */
                for (const char *q = base; q < texto + fin &&
                     o + 1 < capacidad;) {
                    size_t fgq = es_hex(*q)
                        ? fin_hex_agrupado(
                              texto, (size_t)(q - texto))
                        : 0;
                    if (fgq) {
                        const char *marca = "[redactado]";
                        for (size_t j = 0; marca[j] &&
                             o + 1 < capacidad; j++)
                            error[o++] = marca[j];
                        if (fgq > fin) fin = fgq;
                        q = texto + fgq;
                        continue;
                    }
                    const char *fin_b64 =
                        ((*q >= 'a' && *q <= 'z') ||
                         (*q >= 'A' && *q <= 'Z') ||
                         (*q >= '0' && *q <= '9')) &&
                                (q == base ||
                                 !((q[-1] >= 'a' && q[-1] <= 'z') ||
                                   (q[-1] >= 'A' && q[-1] <= 'Z') ||
                                   (q[-1] >= '0' && q[-1] <= '9')))
                            ? b64_largo_en(q, texto + fin)
                            : NULL;
                    if (fin_b64) {
                        const char *marca = "[redactado]";
                        for (size_t j = 0; marca[j] &&
                             o + 1 < capacidad; j++)
                            error[o++] = marca[j];
                        q = fin_b64;
                        continue;
                    }
                    const char *r = q;
                    while (r < texto + fin &&
                           ((*r >= '0' && *r <= '9') ||
                            (*r >= 'a' && *r <= 'f') ||
                            (*r >= 'A' && *r <= 'F')))
                        r++;
                    if (r - q >= 32) {
                        const char *marca = "[redactado]";
                        for (size_t j = 0; marca[j] &&
                             o + 1 < capacidad; j++)
                            error[o++] = marca[j];
                        q = r;
                    } else {
                        error[o++] = *q++;
                    }
                }
                i = fin;
                continue;
            }
            /* Base64/base64url largo ecoado (firma/clave). */
            size_t n_tok = fin - i;
            if (n_tok >= 40) {
                int b64 = 1, especial = 0, may = 0, min = 0, dig = 0;
                for (size_t j = i; j < fin; j++) {
                    unsigned char t = (unsigned char)texto[j];
                    if (t >= 'A' && t <= 'Z') may = 1;
                    else if (t >= 'a' && t <= 'z') min = 1;
                    else if (t >= '0' && t <= '9') dig = 1;
                    else if (t == '+' || t == '/' || t == '-' ||
                             t == '_' || t == '=') especial = 1;
                    else { b64 = 0; break; }
                }
                if (b64 && (especial || (may && min && dig))) {
                    const char *marca = "[redactado]";
                    for (size_t j = 0; marca[j] && o + 1 < capacidad; j++)
                        error[o++] = marca[j];
                    i = fin;
                    continue;
                }
            }
        }
        if (c == '/' && inicio_token) {
            size_t fin = i;
            /* Fin tambien en controles y delimitadores: un
             * salto dentro de la ruta se copiaba crudo en el
             * basename y forjaba lineas en la tarjeta, y un
             * } ; , < > pegado al final viajaba con el nombre. */
            while (texto[fin] && (unsigned char)texto[fin] > ' ' &&
                   texto[fin] != 0x7f && texto[fin] != '\'' &&
                   texto[fin] != '"' && texto[fin] != ')' &&
                   texto[fin] != ']' && texto[fin] != ':' &&
                   texto[fin] != '}' && texto[fin] != ';' &&
                   texto[fin] != ',' && texto[fin] != '<' &&
                   texto[fin] != '>')
                fin++;
            const char *base = texto + i;
            for (size_t j = i; j < fin; j++)
                if (texto[j] == '/') base = texto + j + 1;
            if (base > texto + i + 1) {   /* ruta con carpeta */
                size_t fg = fin_grupo_en_ruta(texto, i, fin);
                if (fg) {
                    const char *marca = "[redactado]";
                    for (size_t j = 0; marca[j] &&
                         o + 1 < capacidad; j++)
                        error[o++] = marca[j];
                    i = fg;
                    continue;
                }
                for (const char *p = base; p < texto + fin &&
                     o + 1 < capacidad;) {
                    /* El basename puede ser material de clave
                     * (hex corrido, huella agrupada o base64
                     * largo): copiarlo crudo lo saltaba; la
                     * agrupada salía entera (r66). */
                    size_t fgp = es_hex(*p)
                        ? fin_hex_agrupado(
                              texto, (size_t)(p - texto))
                        : 0;
                    if (fgp) {
                        const char *marca = "[redactado]";
                        for (size_t j = 0; marca[j] &&
                             o + 1 < capacidad; j++)
                            error[o++] = marca[j];
                        if (fgp > fin) fin = fgp;
                        p = texto + fgp;
                        continue;
                    }
                    const char *fin_b64 =
                        ((*p >= 'a' && *p <= 'z') ||
                         (*p >= 'A' && *p <= 'Z') ||
                         (*p >= '0' && *p <= '9')) &&
                                (p == base ||
                                 !((p[-1] >= 'a' && p[-1] <= 'z') ||
                                   (p[-1] >= 'A' && p[-1] <= 'Z') ||
                                   (p[-1] >= '0' && p[-1] <= '9')))
                            ? b64_largo_en(p, texto + fin)
                            : NULL;
                    if (fin_b64) {
                        const char *marca = "[redactado]";
                        for (size_t j = 0; marca[j] &&
                             o + 1 < capacidad; j++)
                            error[o++] = marca[j];
                        p = fin_b64;
                        continue;
                    }
                    const char *q = p;
                    while (q < texto + fin &&
                           ((*q >= '0' && *q <= '9') ||
                            (*q >= 'a' && *q <= 'f') ||
                            (*q >= 'A' && *q <= 'F')))
                        q++;
                    if (q - p >= 32) {
                        const char *marca = "[redactado]";
                        for (size_t j = 0; marca[j] &&
                             o + 1 < capacidad; j++)
                            error[o++] = marca[j];
                        p = q;
                    } else {
                        error[o++] = *p++;
                    }
                }
                i = fin;
                continue;
            }
        }
        /* Núcleo base64 largo con puntuación pegada: el
         * token entero de arriba no lo cazaba con el punto
         * final de frase o tras «clave:» (r48). */
        if (((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
             (c >= '0' && c <= '9')) &&
            !(antes >= 'a' && antes <= 'z') &&
            !(antes >= 'A' && antes <= 'Z') &&
            !(antes >= '0' && antes <= '9')) {
            const char *fin_b64 = b64_largo_en(texto + i, NULL);
            if (fin_b64) {
                const char *marca = "[redactado]";
                for (size_t j = 0; marca[j] && o + 1 < capacidad; j++)
                    error[o++] = marca[j];
                i = (size_t)(fin_b64 - texto);
                continue;
            }
        }
        if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') ||
            (c >= 'A' && c <= 'F')) {
            size_t fin = i;
            while ((texto[fin] >= '0' && texto[fin] <= '9') ||
                   (texto[fin] >= 'a' && texto[fin] <= 'f') ||
                   (texto[fin] >= 'A' && texto[fin] <= 'F'))
                fin++;
            if (fin - i >= 32) {
                const char *marca = "[redactado]";
                for (size_t j = 0; marca[j] && o + 1 < capacidad; j++)
                    error[o++] = marca[j];
                i = fin;
                continue;
            }
            /* Huella con separadores (aa:bb:... / abcd:ef01:...
             * / grupos mezclados): cada grupo corto escapaba a
             * la racha y cerrar solo 2/4/8 dejaba la misma
             * huella con otra agrupación entera, cerrar solo
             * una lista de separadores la dejaba con # @ % ~
             * = ^ (r45), cerrar solo un signo la dejaba con
             * «aa: bb:...», «aa::bb», NBSP o separadores
             * Unicode (·, –) y cerrar la racha a 4 la dejaba
             * con «aa:::::bb» o cinco espacios (r47). El
             * separador es una racha de 1 a 32 caracteres no
             * alfanuméricos ASCII, la misma en toda la
             * huella, como pack_ios/Rust. Caracteres, no
             * bytes (r64): 17 «é» son 34 bytes y contar
             * bytes dejaba esa huella entera aquí y en Rust
             * mientras pack_ios la redactaba. Y la racha de
             * invisibles/espacios Unicode vale un espacio
             * (r65): pack_ios la colapsa antes de su regex
             * y 33 NBSP o 100 ZWSP redactaban allí y salían
             * enteros aquí y en Rust contando cada
             * invisible; los tokens normalizados (32 como
             * mucho) se comparan sin reescanear el primer
             * separador en cada grupo. */
            size_t fg = fin_hex_agrupado(texto, i);
            if (fg) {
                const char *marca = "[redactado]";
                for (size_t k = 0; marca[k] &&
                     o + 1 < capacidad; k++)
                    error[o++] = marca[k];
                i = fg;
                continue;
            }
        }
        /* Bidi/C1/invisibles en UTF-8: Python y Rust ya
         * los saneaban y aquí forjaban dirección/líneas
         * en la tarjeta (es_invisible_utf8, r50). */
        unsigned char c1 = (unsigned char)texto[i + 1];
        unsigned char c2 = c1 ? (unsigned char)texto[i + 2] : 0;
        unsigned char c3 = c2 ? (unsigned char)texto[i + 3] : 0;
        if (es_invisible_utf8(c, c1, c2, c3)) {
            error[o++] = ' ';
            i += c < 0xE0 ? 2 : c == 0xF3 ? 4 : 3;
            continue;
        }
        error[o++] = (c < 0x20 || c == 0x7f) ? ' ' : (char)c;
        i++;
    }
    /* Sin partir UTF-8 al truncar: la cola a medias se
     * enseñaba como caracteres de reemplazo. Solo se retira
     * la secuencia incompleta: un carácter multibyte entero
     * justo al final del buffer también se borraba. */
    if (o > 0) {
        size_t k = o;
        while (k > 0 &&
               ((unsigned char)error[k - 1] & 0xC0) == 0x80)
            k--;
        if (k > 0 && (unsigned char)error[k - 1] >= 0xC2) {
            unsigned char guia = (unsigned char)error[k - 1];
            size_t esperado = guia >= 0xF0 ? 4
                              : guia >= 0xE0 ? 3 : 2;
            if (o - (k - 1) < esperado) o = k - 1;
        } else if (k < o) {
            o = k;
        }
    }
    error[o] = '\0';
}

/* La petición es frontera: title_id entra en rutas
 * (importado/<id>) y las rutas en buffers fijos con snprintf,
 * donde una ruta larga se truncaba a OTRA ruta en silencio.
 * Se valida aquí aunque Swift y el constructor ya miren. */
static int texto_sin_controles(const char *texto) {
    for (size_t i = 0; texto[i]; i++) {
        unsigned char c = (unsigned char)texto[i];
        if (c < 0x20 || c == 0x7f) return 0;
        /* C1/bidi/invisibles en UTF-8: forjaban
         * líneas/dirección en estado y logs igual que
         * un salto (es_invisible_utf8, r50). */
        unsigned char c1 = (unsigned char)texto[i + 1];
        unsigned char c2 = c1 ? (unsigned char)texto[i + 2] : 0;
        unsigned char c3 = c2 ? (unsigned char)texto[i + 3] : 0;
        if (es_invisible_utf8(c, c1, c2, c3))
            return 0;
    }
    return 1;
}

static int ruta_valida(const char *ruta, int obligatoria) {
    if (!ruta) return !obligatoria;
    size_t n = strlen(ruta);
    if (n == 0 || n >= 1800) return 0;
    return texto_sin_controles(ruta);
}

static int peticion_valida(const pn_constructor_peticion_t *peticion,
                           char *error, size_t capacidad) {
    int ok = peticion && peticion->title_id &&
             strlen(peticion->title_id) == 16;
    if (ok)
        for (int i = 0; i < 16; i++) {
            char c = peticion->title_id[i];
            if (!((c >= '0' && c <= '9') || (c >= 'A' && c <= 'F') ||
                  (c >= 'a' && c <= 'f')))
                ok = 0;
        }
    /* permiso_kit fuera de 0-2 llegaba a argparse, que sale
     * con 2, y la etapa kit lo leia como ESPERANDO_PERMISO:
     * una espera fingida sin permiso que responder. */
    ok = ok && peticion->permiso_kit >= 0 &&
         peticion->permiso_kit <= 2 &&
         ruta_valida(peticion->ruta_juego, 1) &&
         ruta_valida(peticion->directorio_pack, 1) &&
         ruta_valida(peticion->directorio_trabajo, 1) &&
         ruta_valida(peticion->ruta_claves, 0) &&
         ruta_valida(peticion->ruta_firmware, 0) &&
         ruta_valida(peticion->ruta_kit_local, 0) &&
         /* Pack/trabajo relativos escribian contra el cwd del
          * proceso y preparar derivaba peanuts/packer de un
          * padre que no era el de la app. Juego/claves/
          * firmware/kit relativos leían contra el cwd igual:
          * todas absolutas, como Swift siempre manda. Y el
          * permiso 2 sin kit (o kit con otro permiso) se
          * ignoraba en silencio y construía con otro kit. */
         peticion->ruta_juego[0] == '/' &&
         peticion->directorio_pack[0] == '/' &&
         peticion->directorio_trabajo[0] == '/' &&
         (!peticion->ruta_claves ||
          peticion->ruta_claves[0] == '/') &&
         (!peticion->ruta_firmware ||
          peticion->ruta_firmware[0] == '/') &&
         (!peticion->ruta_kit_local ||
          peticion->ruta_kit_local[0] == '/') &&
         ((peticion->permiso_kit == 2) ==
          (peticion->ruta_kit_local != NULL)) &&
         (!peticion->nombre || strlen(peticion->nombre) < 512);
    /* Nombre con controles: viajaba al estado y a los logs y
     * forjaba lineas; las rutas ya los rechazaban y el nombre
     * solo tenia tope de longitud. */
    if (ok && peticion->nombre &&
        !texto_sin_controles(peticion->nombre))
        ok = 0;
    if (!ok)
        poner_error(error, capacidad,
                    "La petición de construcción trae un title ID "
                    "o una ruta no válidos: no se construye.");
    return ok;
}

static int existe(const char *ruta) {
    struct stat st;
    return ruta && stat(ruta, &st) == 0;
}

static int existe_no_vacio(const char *ruta) {
    struct stat st;
    return ruta && stat(ruta, &st) == 0 && S_ISREG(st.st_mode) &&
           st.st_size > 0;
}

static int es_enlace(const char *ruta) {
    struct stat st;
    return ruta && lstat(ruta, &st) == 0 && S_ISLNK(st.st_mode);
}

/* Ningún componente de base/rel es un enlace: comprobar solo la
 * raíz dejaba scripts/pack_android.py (o scripts/ entero)
 * enlazado fuera y se ejecutaba como si fuera el del bundle. */
static int sin_enlaces(const char *base, const char *rel) {
    char ruta[4096];
    if (snprintf(ruta, sizeof ruta, "%s", base) >= (int)sizeof ruta)
        return 0;
    size_t n = strlen(ruta);
    const char *p = rel;
    while (*p) {
        const char *barra = strchr(p, '/');
        size_t len = barra ? (size_t)(barra - p) : strlen(p);
        if (n + 1 + len >= sizeof ruta) return 0;
        ruta[n++] = '/';
        memcpy(ruta + n, p, len);
        n += len;
        ruta[n] = '\0';
        if (es_enlace(ruta)) return 0;
        if (!barra) break;
        p = barra + 1;
    }
    return 1;
}

static int es_directorio(const char *ruta) {
    struct stat st;
    return ruta && stat(ruta, &st) == 0 && S_ISDIR(st.st_mode);
}

static int crear_directorios(const char *ruta) {
    char tmp[2048];
    if (!ruta || strlen(ruta) >= sizeof tmp) return -1;
    snprintf(tmp, sizeof tmp, "%s", ruta);
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            mkdir(tmp, 0755);
            *p = '/';
        }
    }
    return mkdir(tmp, 0755) == 0 || es_directorio(tmp) ? 0 : -1;
}

static void directorio_padre(const char *ruta, char *salida,
                             size_t capacidad);

/* Cerrojo entre procesos sobre un archivo .lock: la cola C
 * serializa dentro del proceso, pero dos sesiones/procesos
 * sobre el mismo trabajo o el mismo packer desempaquetado se
 * pisaban staging, kit y herramientas entre etapas. Devuelve
 * el fd (cerrarlo suelta) o -1; con esperar=0, -2 si otro lo
 * tiene. Si el proceso muere, el sistema lo suelta solo. */
static int tomar_cerrojo(const char *ruta, int esperar) {
    char padre[2048];
    directorio_padre(ruta, padre, sizeof padre);
    if (crear_directorios(padre) != 0) return -1;
    int fd = open(ruta, O_RDWR | O_CREAT | O_NONBLOCK
#ifdef O_NOFOLLOW
                  | O_NOFOLLOW
#endif
                  , 0644);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        close(fd);
        return -1;
    }
    if (flock(fd, LOCK_EX | (esperar ? 0 : LOCK_NB)) != 0) {
        int ocupado = errno == EWOULDBLOCK;
        close(fd);
        return ocupado ? -2 : -1;
    }
    return fd;
}

static void directorio_padre(const char *ruta, char *salida, size_t capacidad) {
    snprintf(salida, capacidad, "%s", ruta);
    char *barra = strrchr(salida, '/');
    /* "/archivo" -> "/" (no ""), "archivo" -> ".": el padre
     * vacio hacia crear/sincronizar el cwd como si fuera el
     * padre de verdad. */
    if (!barra) snprintf(salida, capacidad, ".");
    else if (barra == salida) salida[1] = '\0';
    else *barra = '\0';
}

static int leer_archivo(const char *ruta, char *salida, size_t capacidad) {
    if (!capacidad) return -1;
    salida[0] = '\0';
    /* Sin bloquear y solo regular: un version.txt FIFO colgaba
     * preparar para siempre, y uno más largo que el buffer se
     * truncaba y casaba con el truncado del otro lado. */
    /* Sin seguir enlaces: un version.txt enlazado al del bundle
     * casaba la marca aunque las herramientas puestas fueran de
     * otra versión, y al_dia no re-desempaquetaba nunca. */
    int fd = open(ruta, O_RDONLY | O_NONBLOCK
#ifdef O_NOFOLLOW
                  | O_NOFOLLOW
#endif
                  );
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        close(fd);
        return -1;
    }
    FILE *f = fdopen(fd, "rb");
    if (!f) { close(fd); return -1; }
    size_t n = fread(salida, 1, capacidad - 1, f);
    int sobra = fgetc(f);
    /* EOF por error de lectura no es archivo corto: casaba
     * una marca truncada por error con la buena. */
    int error_lectura = ferror(f);
    fclose(f);
    if (sobra != EOF || error_lectura) {
        salida[0] = '\0'; return -1;
    }
    salida[n] = '\0';
    return 0;
}

static int escribir_archivo(const char *ruta, const char *texto) {
    // Atómico (.parcial + rename): importado.tsv/version.txt a
    // medias tras un corte se leían como buenos en el siguiente build.
    char padre[2048], parcial[4096];
    directorio_padre(ruta, padre, sizeof padre);
    crear_directorios(padre);
    /* Parcial único por proceso y llamada, como escribir_lf:
     * el fijo compartido se lo borraban/renombraban entre dos
     * sesiones sobre el mismo registro. */
    static unsigned long secuencia_parcial;
    unsigned long seq = __sync_fetch_and_add(&secuencia_parcial, 1);
    if (snprintf(parcial, sizeof parcial, "%s.parcial-%ld-%lu",
                 ruta, (long)getpid(), seq) >= (int)sizeof parcial)
        return -1;
    /* Un .parcial enlace plantado se seguía al abrir: se escribía
     * fuera y el registro quedaba como enlace a ese archivo. Un
     * FIFO plantado colgaba el fopen para siempre. Se abre sin
     * seguir enlaces y sin bloquear, y lo que no es regular se
     * retira y se reintenta una vez. */
    int fd = -1;
    for (int intento = 0; intento < 2 && fd < 0; intento++) {
        /* Retirar antes de abrir: O_TRUNC sobre un hardlink ya
         * truncaba el otro nombre antes de mirar nlink. */
        remove(parcial);
        fd = open(parcial, O_WRONLY | O_CREAT | O_EXCL | O_NONBLOCK
#ifdef O_NOFOLLOW
                  | O_NOFOLLOW
#endif
                  , 0644);
        struct stat st;
        if (fd >= 0 && (fstat(fd, &st) != 0 ||
                        !S_ISREG(st.st_mode) || st.st_nlink != 1)) {
            close(fd);
            fd = -1;
        }
    }
    if (fd < 0) return -1;
    FILE *f = fdopen(fd, "wb");
    if (!f) { close(fd); return -1; }
    /* fsync del parcial y del directorio tras el rename: sin
     * ellos un corte de energía resucitaba el registro anterior
     * (version.txt/importado.tsv) aunque el rename hubiera vuelto. */
    /* Sin cortocircuito que salte fclose: si fflush/fsync
     * fallaba, el fd quedaba filtrado en cada registro. */
    int ok = fputs(texto, f) >= 0;
    if (fflush(f) != 0) ok = 0;
    if (ok && fsync(fileno(f)) != 0) ok = 0;
    if (fclose(f) != 0) ok = 0;
    if (!ok || rename(parcial, ruta) != 0) { remove(parcial); return -1; }
    int fd_dir = open(padre[0] ? padre : ".", O_RDONLY);
    if (fd_dir >= 0) { fsync(fd_dir); close(fd_dir); }
    return 0;
}

// Ruta del ejecutable de la app (el .app en iOS; para Resources/pack
// y para PN_BINARIO_APP, sobre el que ctypes resuelve los helpers C
// enlazados estáticos: zbic, cra, rwspin, dmsh_xlate_main,
// pn_spv_msl_main).
static void ruta_ejecutable(char *salida, size_t capacidad) {
#if defined(__APPLE__)
    uint32_t n = (uint32_t)capacidad;
    if (_NSGetExecutablePath(salida, &n) != 0)
        snprintf(salida, capacidad, "%s", "");
#else
    ssize_t n = readlink("/proc/self/exe", salida, capacidad - 1);
    if (n < 0) snprintf(salida, capacidad, "%s", "");
    else salida[n] = '\0';
#endif
}

// ------------------------------------------------- desempaquetar zips
// Lector ZIP mínimo (stored + deflate, sin ZIP64: tools.zip y
// python.zip los hacemos nosotros en CI y caben de sobra). Rutas
// inseguras (absolutas o con ..) = rechazo, como el kit.

static uint16_t u16(const unsigned char *p) { return p[0] | (p[1] << 8); }
static uint32_t u32(const unsigned char *p) {
    return p[0] | (p[1] << 8) | (p[2] << 16) | ((uint32_t)p[3] << 24);
}

/* Salida del zip sin seguir un enlace/FIFO ya plantado en el
 * destino: fopen("wb") escribía fuera o colgaba para siempre. */
static FILE *abrir_salida_zip(const char *destino) {
    struct stat st;
    /* Retirar y crear exclusivo: O_TRUNC sobre un hardlink ya
     * truncaba el otro nombre antes de mirar nlink, y un enlace
     * plantado entre el lstat y el open se seguía igual. */
    remove(destino);
    int fd = open(destino, O_WRONLY | O_CREAT | O_EXCL | O_NONBLOCK
#ifdef O_NOFOLLOW
                  | O_NOFOLLOW
#endif
                  , 0644);
    if (fd < 0) return NULL;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) ||
        st.st_nlink != 1) {
        close(fd);
        return NULL;
    }
    FILE *f = fdopen(fd, "wb");
    if (!f) close(fd);
    return f;
}

static int inflar(const unsigned char *entrada, size_t n_entrada,
                  const char *destino, size_t esperado, uint32_t crc_esperado,
                  pn_constructor_contexto_t *ctx) {
    FILE *f = abrir_salida_zip(destino);
    if (!f) return -1;
    z_stream zs;
    memset(&zs, 0, sizeof zs);
    if (inflateInit2(&zs, -15) != Z_OK) { fclose(f); return -1; }
    zs.next_in = (Bytef *)entrada;
    zs.avail_in = (uInt)n_entrada;
    unsigned char buffer[65536];
    size_t total = 0;
    uLong crc = crc32(0L, Z_NULL, 0);
    int rc;
    do {
        /* Cancelar dentro de una entrada grande: mirar solo
         * entre entradas dejaba una entrada de cientos de MB
         * inflándose y fsyncando tras cancelar. -2 es el código
         * de parar; quien llama distingue cancelar de disco. */
        if (ctx && pn_constructor_cancelado(ctx)) {
            inflateEnd(&zs);
            fclose(f);
            return -2;
        }
        zs.next_out = buffer;
        zs.avail_out = sizeof buffer;
        rc = inflate(&zs, 0);
        size_t hecho = sizeof buffer - zs.avail_out;
        /* r98: el exceso se escribía antes de parar: cada entrada podía
         * dejar hasta 64 KiB sobre su tamaño declarado (20000 entradas
         * declaradas 0 = >1 GiB escritos pese al chequeo de espacio,
         * que suma lo declarado + 4096 por entrada). Nunca escribir
         * más de lo declarado; el exceso es bomba y se para. */
        int bomba = hecho > esperado - total;
        if (bomba) hecho = esperado - total;
        if (hecho) crc = crc32(crc, buffer, (uInt)hecho);
        if (hecho && fwrite(buffer, 1, hecho, f) != hecho)
            rc = (errno == ENOSPC || errno == EDQUOT) ? -2 : Z_DATA_ERROR;
        total += hecho;
        if (bomba && rc != -2) rc = Z_DATA_ERROR;
    } while (rc == Z_OK);
    inflateEnd(&zs);
    /* fsync antes de cerrar: version.txt se marca con fsync tras
     * el swap y un corte podía dejar el .py truncado con la
     * marca nueva casando (centinela no vacío, código a medias). */
    int cierre = fflush(f) != 0 || fsync(fileno(f)) != 0;
    if (cierre && (errno == ENOSPC || errno == EDQUOT)) cierre = 2;
    if (fclose(f) != 0 && cierre == 0) cierre = 1;
    // Sin CRC, un tools.zip corrupto desempaquetaba un .py torcido
    // y version.txt lo daba por bueno para siempre.
    if (rc == -2 || cierre == 2) return -2;   // disco lleno
    return (rc == Z_STREAM_END && total == esperado &&
            (uint32_t)crc == crc_esperado && cierre == 0) ? 0 : -1;
}

static int desempaquetar_zip(const char *zip, const char *destino,
                             pn_constructor_contexto_t *ctx) {
    int fd_zip = open(zip, O_RDONLY | O_NONBLOCK
#ifdef O_NOFOLLOW
                      | O_NOFOLLOW
#endif
                      );
    if (fd_zip < 0) return -1;
    struct stat st_zip;
    if (fstat(fd_zip, &st_zip) != 0 || !S_ISREG(st_zip.st_mode)) {
        close(fd_zip);
        return -1;
    }
    FILE *f = fdopen(fd_zip, "rb");
    if (!f) { close(fd_zip); return -1; }
    long tamano = (long)st_zip.st_size;
    if (tamano < 22) { fclose(f); return -1; }
    /* El total descomprimido se acota a 1 GiB, pero el zip
     * entero se leía a RAM antes de mirarlo: un tools.zip de
     * cientos de MB era esa RAM ocupada durante todo el
     * desempaquetado, junto a CPython y NativeAOT. Mapeado: el
     * sistema pagina lo que se lee y lo suelta bajo presión.
     * Comprimido no puede pasar de lo descomprimido más
     * cabeceras. */
    if (tamano > (1L << 30) + (64L << 20)) { fclose(f); return -1; }
    unsigned char *datos = mmap(NULL, (size_t)tamano, PROT_READ,
                                MAP_PRIVATE, fd_zip, 0);
    fclose(f);
    if (datos == MAP_FAILED) return -1;
    int resultado = -1;
    int32_t *tabla_vistos = NULL;
    // Directorio central al final (EOCD), con su comentario exacto:
    // una firma dentro del comentario no es el EOCD.
    long eocd = -1;
    for (long i = tamano - 22; i >= 0 && i >= tamano - 22 - 65536; i--) {
        if (u32(datos + i) == 0x06054b50 &&
            i + 22 + u16(datos + i + 20) == tamano) { eocd = i; break; }
    }
    if (eocd < 0) goto fin;
    uint32_t entradas = u16(datos + eocd + 10);
    uint64_t offset = u32(datos + eocd + 16);
    // El directorio central vive antes del EOCD y su tamaño declarado
    // casa: sin esto se parseaban entradas desde los datos/EOCD.
    if (entradas > 20000 || offset > (uint64_t)eocd ||
        offset + u32(datos + eocd + 12) != (uint64_t)eocd ||
        u16(datos + eocd + 4) || u16(datos + eocd + 6) ||
        u16(datos + eocd + 8) != entradas) goto fin;
    /* Multi-disco declarado: los offsets no son de este
     * archivo y se parseaba otra cosa como directorio. */
    resultado = 0;
    /* Espacio antes de escribir (r82): tools.zip bundled
     * desempaqueta ~675 MiB (282 perfiles con sus tablas) y el
     * mínimo de 512 MiB al encolar no lo cubría: se llenaba el
     * disco a mitad y el error llegaba tras escribir cientos de
     * MB. Primera pasada solo sumando el directorio central; si
     * no cabe (con un bloque por entrada), -2 sin tocar destino.
     * El staging convive con el tools anterior hasta el swap, así
     * que el total entero tiene que caber en el libre de ahora. */
    {
        uint64_t off_pre = offset, suma_pre = 0;
        for (uint32_t i = 0; i < entradas; i++) {
            if (off_pre + 46 > (uint64_t)eocd ||
                u32(datos + off_pre) != 0x02014b50) {
                resultado = -1; break;
            }
            suma_pre += u32(datos + off_pre + 24);
            if (suma_pre > (1ull << 30)) { resultado = -1; break; }
            off_pre += 46 + u16(datos + off_pre + 28) +
                       u16(datos + off_pre + 30) +
                       u16(datos + off_pre + 32);
            if (off_pre > (uint64_t)eocd) { resultado = -1; break; }
        }
        if (resultado == 0 && off_pre != (uint64_t)eocd)
            resultado = -1;
        if (resultado == 0) {
            struct statvfs st_libre;
            if (statvfs(destino, &st_libre) == 0) {
                uint64_t libre = (uint64_t)st_libre.f_bavail *
                                 (uint64_t)st_libre.f_frsize;
                if (libre < suma_pre + (uint64_t)entradas * 4096)
                    resultado = -2;
            }
        }
        if (resultado != 0) goto fin;
    }
    uint64_t total_crudo = 0;
    // Duplicados (también de caso: APFS) sin pisarse en silencio.
    /* r135 (06-9): malloc; cada visto se escribe con snprintf
     * antes de que la tabla lo lea, sin poner a cero 1 KiB
     * por entrada. */
    char (*vistos)[1024] = malloc((entradas ? entradas : 1) * sizeof *vistos);
    /* Duplicados por hash, no comparando contra todos los
     * anteriores: 20000 entradas eran 200 millones de
     * strcasecmp en el iPhone antes de desempaquetar nada. */
    tabla_vistos = malloc(65536 * sizeof *tabla_vistos);
    if (!vistos || !tabla_vistos) { free(vistos); goto fin; }
    for (int i = 0; i < 65536; i++) tabla_vistos[i] = -1;
    for (uint32_t i = 0; i < entradas && resultado == 0; i++) {
        /* Cancelar también desempaquetando: preparar ignoraba el
         * cancelar hasta arrancar Python y el build seguía
         * escribiendo cientos de MB tras cancelar. */
        if (ctx && pn_constructor_cancelado(ctx)) {
            resultado = -2; break;
        }
        if (offset + 46 > (uint64_t)tamano) { resultado = -1; break; }
        const unsigned char *cd = datos + offset;
        if (u32(cd) != 0x02014b50) { resultado = -1; break; }
        uint16_t banderas = u16(cd + 8);
        uint16_t metodo = u16(cd + 10);
        uint32_t crc = u32(cd + 16);
        uint32_t comprimido = u32(cd + 20), crudo = u32(cd + 24);
        uint16_t n_nombre = u16(cd + 28), n_extra = u16(cd + 30),
                 n_comentario = u16(cd + 32);
        uint32_t atributos = u32(cd + 38);
        uint64_t local = u32(cd + 42);
        char nombre[1024];
        if (n_nombre == 0 || n_nombre >= sizeof nombre ||
            offset + 46 + n_nombre > (uint64_t)tamano) {
            resultado = -1; break;
        }
        memcpy(nombre, cd + 46, n_nombre);
        nombre[n_nombre] = '\0';
        offset += 46 + n_nombre + n_extra + n_comentario;
        // Ruta insegura = rechazo, no salto silencioso: un zip del
        // bundle así no es el nuestro. Symlink/dispositivo igual.
        uint32_t tipo = (atributos >> 16) & 0170000;
        int no_ascii = 0;
        for (uint16_t k = 0; k < n_nombre; k++)
            if ((unsigned char)nombre[k] >= 0x80 ||
                (unsigned char)nombre[k] < 0x20 ||
                nombre[k] == 0x7f)
                no_ascii = 1;   /* controles: forjan líneas de log */
        /* Componente de más de 255 bytes: APFS no lo crea y el
         * fallo llegaba como zip dañado sin nombrar la entrada. */
        for (uint16_t k = 0, inicio = 0; k <= n_nombre; k++) {
            if (k == n_nombre || nombre[k] == '/') {
                if (k - inicio > 255) no_ascii = 1;
                inicio = k + 1;
            }
        }
        if (nombre[0] == '/' || strchr(nombre, '\\') || no_ascii ||
            strstr(nombre, "../") || !strcmp(nombre, "..") ||
            !strcmp(nombre, ".") || !strncmp(nombre, "./", 2) ||
            (n_nombre >= 2 && !strcmp(nombre + n_nombre - 2, "/.")) ||
            strstr(nombre, "//") || strstr(nombre, "/./") ||
            (n_nombre >= 3 && !strcmp(nombre + n_nombre - 3, "/..")) ||
            strlen(nombre) != n_nombre ||
            (banderas & 0x41) ||   /* cifrada: sus bytes no son el archivo */
            (tipo && tipo != 0100000 && tipo != 0040000)) {
            resultado = -1; break;
        }
        /* "a" y "a/" son el mismo destino: sin normalizar, la
         * carpeta pisaba el archivo ya desempaquetado (o al
         * revés) sin contar como duplicado. */
        char nombre_norm[1024];
        snprintf(nombre_norm, sizeof nombre_norm, "%s", nombre);
        size_t n_norm = strlen(nombre_norm);
        while (n_norm > 1 && nombre_norm[n_norm - 1] == '/')
            nombre_norm[--n_norm] = '\0';
        {
            uint32_t h = 2166136261u;
            for (const unsigned char *q =
                     (const unsigned char *)nombre_norm; *q; q++) {
                unsigned char c = *q;
                if (c >= 'A' && c <= 'Z') c += 32;
                h = (h ^ c) * 16777619u;
            }
            uint32_t ranura = h & 65535;
            while (tabla_vistos[ranura] >= 0 &&
                   strcasecmp(vistos[tabla_vistos[ranura]],
                              nombre_norm))
                ranura = (ranura + 1) & 65535;
            if (tabla_vistos[ranura] >= 0) { resultado = -1; break; }
            tabla_vistos[ranura] = (int32_t)i;
        }
        snprintf(vistos[i], sizeof vistos[i], "%s", nombre_norm);
        total_crudo += crudo;
        if (total_crudo > (1ull << 30)) { resultado = -1; break; }
        char salida[2048];
        if (snprintf(salida, sizeof salida, "%s/%s", destino, nombre)
                >= (int)sizeof salida) { resultado = -1; break; }
        if (nombre[n_nombre - 1] == '/') {
            /* Una carpeta bajo un padre enlace se creaba fuera
             * del destino: el control de padre solo corría para
             * archivos. */
            char parcial[2048];
            snprintf(parcial, sizeof parcial, "%s", destino);
            size_t base_n = strlen(parcial);
            const char *comp = nombre;
            int padre_enlace = 0;
            while (1) {
                const char *barra = strchr(comp, '/');
                if (!barra || !barra[1]) break;
                size_t len = (size_t)(barra - comp);
                if (base_n + 1 + len >= sizeof parcial) {
                    padre_enlace = 1;
                    break;
                }
                parcial[base_n++] = '/';
                memcpy(parcial + base_n, comp, len);
                base_n += len;
                parcial[base_n] = '\0';
                if (es_enlace(parcial)) { padre_enlace = 1; break; }
                comp = barra + 1;
            }
            /* El componente final tambien: una carpeta cuyo
             * nombre ya es enlace se aceptaba y crear_directorios
             * seguia el enlace como si fuera la carpeta. */
            if (padre_enlace || es_enlace(salida) ||
                crear_directorios(salida) != 0)
                resultado = -1;
            continue;
        }
        char padre[2048];
        directorio_padre(salida, padre, sizeof padre);
        /* Un componente padre enlace en el destino sacaba la
         * entrada fuera aunque el nombre del zip fuera seguro. */
        {
            char parcial[2048];
            snprintf(parcial, sizeof parcial, "%s", destino);
            size_t base_n = strlen(parcial);
            const char *comp = nombre;
            int padre_enlace = 0;
            while (1) {
                const char *barra = strchr(comp, '/');
                if (!barra) break;
                size_t len = (size_t)(barra - comp);
                if (base_n + 1 + len >= sizeof parcial) {
                    padre_enlace = 1;
                    break;
                }
                parcial[base_n++] = '/';
                memcpy(parcial + base_n, comp, len);
                base_n += len;
                parcial[base_n] = '\0';
                if (es_enlace(parcial)) { padre_enlace = 1; break; }
                comp = barra + 1;
            }
            if (padre_enlace) { resultado = -1; break; }
        }
        if (crear_directorios(padre) != 0) { resultado = -1; break; }
        if (local + 30 > (uint64_t)tamano ||
            u32(datos + local) != 0x04034b50) { resultado = -1; break; }
        uint16_t n_local = u16(datos + local + 26);
        uint64_t datos_off = local + 30 + n_local + u16(datos + local + 28);
        // Nombre, metodo, banderas, CRC y tamanos locales =
        // los del directorio central: si no, los datos leidos
        // no son los de esta entrada (otro metodo/crc tapado).
        if (n_local != n_nombre || datos_off > (uint64_t)eocd ||
            memcmp(datos + local + 30, nombre, n_nombre) != 0 ||
            datos_off + comprimido > (uint64_t)eocd ||
            u16(datos + local + 6) != banderas ||
            u16(datos + local + 8) != metodo ||
            u32(datos + local + 14) != crc ||
            u32(datos + local + 18) != comprimido ||
            u32(datos + local + 22) != crudo) {
            resultado = -1; break;
        }
        if (metodo == 0) {
            if (comprimido != crudo) { resultado = -1; break; }
            FILE *o = abrir_salida_zip(salida);
            if (!o) resultado = -1;
            else {
                /* En trozos con CRC y cancelar: una entrada
                 * stored de cientos de MB se escribía y
                 * fsyncaba entera tras cancelar. */
                int mal = 0, err = 0;
                uLong crc_real = crc32(0L, Z_NULL, 0);
                for (uint32_t hecho = 0; hecho < crudo && !mal; ) {
                    if (ctx && pn_constructor_cancelado(ctx)) {
                        mal = 1; err = EINTR; break;
                    }
                    uint32_t trozo = crudo - hecho > (1u << 20)
                        ? (1u << 20) : crudo - hecho;
                    crc_real = crc32(crc_real,
                                     datos + datos_off + hecho,
                                     trozo);
                    if (fwrite(datos + datos_off + hecho, 1,
                               trozo, o) != trozo) {
                        mal = 1; err = errno;
                    }
                    hecho += trozo;
                }
                if (!mal && (uint32_t)crc_real != crc) mal = 1;
                if (!mal && (fflush(o) != 0 ||
                             fsync(fileno(o)) != 0)) {
                    mal = 1; err = errno;
                }
                if (fclose(o) != 0 && !mal) { mal = 1; err = errno; }
                if (mal)
                    resultado = (err == ENOSPC || err == EDQUOT ||
                                 err == EINTR)
                        ? -2 : -1;
            }
        } else if (metodo == 8) {
            int rc_inflar = inflar(datos + datos_off, comprimido,
                                   salida, crudo, crc, ctx);
            if (rc_inflar != 0) resultado = rc_inflar;
        } else {
            resultado = -1;
        }
    }
    if (resultado == 0 && offset != (uint64_t)eocd) resultado = -1;
    free(vistos);
    free(tabla_vistos);
fin:
    munmap(datos, (size_t)tamano);
    return resultado;
}

// ------------------------------------------------------- Python embebido

#if PN_CON_PYTHON
// Runner espejo de dm_pack.c (ver cabecera del archivo). La
// limpieza restaura también los módulos que la herramienta
// sustituyó o borró de sys.modules (solo quitar los nuevos
// dejaba el sustituto vivo para la siguiente etapa), y un
// flush/close que levante KeyboardInterrupt no la atasca.
// También restaura los atributos que la herramienta cambió
// en módulos ya cargados (json.loads sustituido sin tocar
// sys.modules quedaba vivo para la siguiente etapa).
static const char RUNNER[] =
"import os, runpy, signal, stat, subprocess, sys, traceback\n"
"# Sin fork/exec/subprocesos en dispositivo (LiveContainer: el proceso es la app, con CPython y NativeAOT dentro; un fork con hilos de los dos runtimes es corrupción). El runner del original solo tapaba fork/execv/execve; subprocess/posix_spawn/system/popen quedaban abiertos y pa.commit() (git) los usaba.\n"
"# alarm/setitimer/pthread_kill tambien matan la app entera (SIGALRM/SIGTERM por defecto), no solo la etapa.\n"
"_senales = {k: getattr(signal, k) for k in ('signal', 'raise_signal', 'alarm', 'setitimer', 'pthread_kill') if hasattr(signal, k)}\n"
"# _exit/abort/kill tambien: una herramienta que los llamara mataba la app entera (CPython y NativeAOT dentro), no solo su etapa.\n"
"_execs = {k: getattr(os, k) for k in ('fork', 'forkpty', 'execv', 'execve', 'execl', 'execle', 'execlp', 'execvp', 'execvpe', 'posix_spawn', 'posix_spawnp', 'system', 'popen', 'spawnl', 'spawnle', 'spawnlp', 'spawnlpe', 'spawnv', 'spawnve', 'spawnvp', 'spawnvpe', 'startfile', '_exit', 'abort', 'kill', 'killpg') if hasattr(os, k)}\n"
"_popen = subprocess.Popen\n"
"def _no_signal(s, h):\n"
"    return signal.getsignal(s)\n"
"def _no_exec(*a, **k):\n"
"    raise OSError('sin fork ni exec en el packer (en proceso, como el original)')\n"
"# Copia profunda de contenedores: la superficial dejaba vivo mutar un dict dentro de una lista del modulo (o de una clase) entre etapas.\n"
"def _copia(v, _vistos=None, _en_curso=None):\n"
"# Ciclo tuple->list->tuple: recursion infinita que saltaba la foto entera del modulo; subclases (defaultdict) volvian como dict pelado y bytearray ni se copiaba.\n"
"    if _vistos is None: _vistos = {}; _en_curso = set()\n"
"    if id(v) in _vistos: return _vistos[id(v)]\n"
"    if id(v) in _en_curso: return v\n"
"    if isinstance(v, bytearray): return bytearray(v)\n"
"    if isinstance(v, (list, dict, set, frozenset, tuple)):\n"
"        _en_curso.add(id(v))\n"
"        try:\n"
"            if isinstance(v, list):\n"
"                try: r = type(v)(v)\n"
"                except Exception: r = list(v)\n"
"                _vistos[id(v)] = r; r[:] = [_copia(x, _vistos, _en_curso) for x in v]; return r\n"
"            if isinstance(v, dict):\n"
"# copy() conserva default_factory/orden de subclases; type(v)() lo perdia.\n"
"                try: r = v.copy()\n"
"                except Exception: r = dict(v)\n"
"                _vistos[id(v)] = r; r.clear()\n"
"                for k, x in v.items(): r[_copia(k, _vistos, _en_curso)] = _copia(x, _vistos, _en_curso)\n"
"                return r\n"
"            if isinstance(v, (set, frozenset)):\n"
"                r = type(v)(_copia(x, _vistos, _en_curso) for x in v); _vistos[id(v)] = r; return r\n"
"            r = tuple(_copia(x, _vistos, _en_curso) for x in v)\n"
"# structseq (sys.flags/version_info) no se reconstruye: devolver el original, no una tupla pelada que rompe importlib en la siguiente etapa.\n"
"            if type(v) is not tuple:\n"
"                try: r = type(v)(*r)\n"
"                except Exception: return v\n"
"                if type(r) is not type(v) or r != v: return v\n"
"            _vistos[id(v)] = r; return r\n"
"        finally: _en_curso.discard(id(v))\n"
"    return v\n"
"def run(tool, args, env, log):\n"
"    try: cwd0 = os.getcwd()\n"
"    except OSError: cwd0 = '/'\n"
"    # Foto de los atributos de cada modulo ya cargado: sustituir json.loads (sin tocar sys.modules) quedaba vivo para la siguiente etapa del CPython que persiste.\n"
"    fotos = {}\n"
"    for _m, _mod in list(sys.modules.items()):\n"
"        try:\n"
"            _d = dict(vars(_mod))\n"
"            # Mutables copiados: mutar una lista/dict/set del modulo en sitio (sin sustituir el atributo) quedaba vivo igual que sustituirlo.\n"
"            for _k, _v in list(_d.items()):\n"
"# sys.modules no se copia: restaurarlo desde la copia borraba tambien los modulos binarios/builtin nuevos que la limpieza de abajo decide conservar.\n"
"                if isinstance(_v, (list, dict, set, tuple, bytearray, frozenset)) and not (_m == 'sys' and _k == 'modules'): _d[_k] = _copia(_v)\n"
"            fotos[_m] = _d\n"
"        except Exception: pass\n"
"    # Atributos de las clases de esos modulos: sustituir un metodo (json.JSONEncoder.encode) no toca vars(modulo) y quedaba vivo.\n"
"    fotos_clases = {}\n"
"    for _d in fotos.values():\n"
"        for _v in _d.values():\n"
"            if isinstance(_v, type) and id(_v) not in fotos_clases:\n"
"                try:\n"
"                    _dc = dict(vars(_v))\n"
"                    for _k, _x in list(_dc.items()):\n"
"                        if isinstance(_x, (list, dict, set, tuple, bytearray, frozenset)): _dc[_k] = _copia(_x)\n"
"                    fotos_clases[id(_v)] = (_v, _dc)\n"
"                except Exception: pass\n"
"    saved = (sys.argv, list(sys.path), dict(os.environ), dict(sys.modules), sys.stdout, sys.stderr, cwd0, fotos, fotos_clases)\n"
"    try:\n"
"        # Log por enlace/FIFO plantado: open('a') escribia fuera o colgaba la etapa para siempre.\n"
"        if log:\n"
"            _fd = os.open(log, os.O_WRONLY | os.O_CREAT | os.O_APPEND | getattr(os, 'O_NONBLOCK', 0) | getattr(os, 'O_NOFOLLOW', 0), 0o644)\n"
"            _st = os.fstat(_fd)\n"
"            if not stat.S_ISREG(_st.st_mode) or _st.st_nlink != 1: os.close(_fd); raise OSError('log no regular')\n"
"            f = os.fdopen(_fd, 'a', buffering=1, encoding='utf-8', errors='backslashreplace')\n"
"        else: f = None\n"
"    except OSError:\n"
"        print('[RED] no se pudo abrir el log de la etapa', file=sys.stderr); return 1\n"
"    signal.signal = _no_signal\n"
"    for k in _senales:\n"
"        if k != 'signal': setattr(signal, k, _no_exec)\n"
"    for k in _execs: setattr(os, k, _no_exec)\n"
"    subprocess.Popen = _no_exec\n"
"    if f: sys.stdout = sys.stderr = f\n"
"    code = 0\n"
"    try:\n"
"        for kv in env or ():\n"
"            k, _, v = kv.partition('='); os.environ[k] = v\n"
"        sys.argv = [tool] + list(args)\n"
"        sys.path.insert(0, os.path.dirname(os.path.abspath(tool)))\n"
"        runpy.run_path(tool, run_name='__main__')\n"
"    except SystemExit as e:\n"
"        c = e.code\n"
"        if c is None: code = 0\n"
"        elif isinstance(c, int): code = c\n"
"        else:\n"
"            c = str(c); print(c if c.startswith('[RED] ') else '[RED] ' + c, file=sys.stderr); code = 1\n"
"    except KeyboardInterrupt:\n"
"        print('[packer] interrumpido', file=sys.stderr); code = 130\n"
"    except BaseException as e:\n"
"        code = 1\n"
"        try: traceback.print_exc()\n"
"        except BaseException: pass\n"
"        msg = (str(e).strip().splitlines() or [''])[0]\n"
"        print(f'[RED] {type(e).__name__}: {msg}', file=sys.stderr)\n"
"    finally:\n"
"        # Cancelar puede caer tambien en la limpieza: sin reintento, stdout/env/modulos quedaban del build anterior y la siguiente etapa escribia su progreso en el log viejo.\n"
"        for _intento in range(100):\n"
"            try:\n"
"                try: sys.stdout.flush(); sys.stderr.flush()\n"
"                except BaseException: pass\n"
"                argv, path, environ, mods, out, err, cwd, fotos, fotos_clases = saved\n"
"                sys.argv, sys.path[:], sys.stdout, sys.stderr = argv, path, out, err\n"
"                for k, v in _senales.items(): setattr(signal, k, v)\n"
"                subprocess.Popen = _popen\n"
"                for k, v in _execs.items(): setattr(os, k, v)\n"
"                for k in set(os.environ) - set(environ): del os.environ[k]\n"
"                for k, v in environ.items():\n"
"                    if os.environ.get(k) != v: os.environ[k] = v\n"
"                try: os.chdir(cwd)\n"
"                except OSError: pass\n"
"                base = os.path.realpath(sys.prefix) + os.sep\n"
"                for m in set(sys.modules) - set(mods):\n"
"                    fn = getattr(sys.modules.get(m), '__file__', None) or ''\n"
"# Modulo puro nuevo (stdlib importado por la herramienta y mutado) quedaba vivo con la mutacion como linea base de la siguiente etapa; solo quedan extensiones binarias y builtin.\n"
"# Builtin sin __file__ y extension fuera del prefix (Frameworks/ en iOS) tambien quedan: expulsarlos los reimportaba en la siguiente etapa, con el estado binario duplicado.\n"
"# Sin __file__ (namespace) o .PY en mayusculas tambien fuera: sobrevivian a la limpieza y la siguiente etapa importaba el modulo de la anterior. Builtin de verdad (sys.builtin_module_names) se queda.\n"
"                    _bajo = fn.lower()\n"
"                    if _bajo.endswith(('.py', '.pyc')) or (not fn and m.split('.')[0] not in sys.builtin_module_names) or (fn and not fn.startswith('<') and not _bajo.endswith(('.so', '.dylib')) and not os.path.realpath(fn).startswith(base)): sys.modules.pop(m, None)\n"
"                for m, mod in mods.items():\n"
"                    if sys.modules.get(m) is not mod: sys.modules[m] = mod\n"
"                for m, foto in fotos.items():\n"
"                    try:\n"
"                        d = vars(mods[m])\n"
"                        # Altas tambien fuera: un atributo nuevo en un modulo ya cargado quedaba vivo para la siguiente etapa.\n"
"                        for k in list(d):\n"
"                            if k not in foto: del d[k]\n"
"                        for k, v in foto.items():\n"
"                            actual = d.get(k)\n"
"                            if isinstance(v, (list, dict, set)) and type(actual) is type(v):\n"
"                                if actual != v:\n"
"                                    actual.clear()\n"
"                                    if isinstance(v, dict): actual.update(v)\n"
"                                    elif isinstance(v, set): actual.update(v)\n"
"                                    else: actual.extend(v)\n"
"                            elif actual is not v: d[k] = v\n"
"                    except Exception: pass\n"
"                for _clase, foto in fotos_clases.values():\n"
"                    try:\n"
"                        for k in list(vars(_clase)):\n"
"                            if k not in foto:\n"
"                                try: delattr(_clase, k)\n"
"                                except Exception: pass\n"
"                        for k, v in foto.items():\n"
"                            _actual = vars(_clase).get(k)\n"
"                            try:\n"
"                                if isinstance(v, (list, dict, set)) and type(_actual) is type(v) and _actual != v:\n"
"                                    _actual.clear()\n"
"                                    if isinstance(v, dict): _actual.update(v)\n"
"                                    elif isinstance(v, set): _actual.update(v)\n"
"                                    else: _actual.extend(v)\n"
"                                elif _actual is not v: setattr(_clase, k, v)\n"
"                            except Exception: pass\n"
"                    except Exception: pass\n"
"                try:\n"
"                    if f: f.close()\n"
"                except BaseException: pass\n"
"                break\n"
"            except KeyboardInterrupt:\n"
"                continue\n"
"    return code\n";

static pthread_mutex_t g_py_lock = PTHREAD_MUTEX_INITIALIZER;
// Cerrojo corto solo para hilo/interrumpido: el vigilante no puede
// tomar g_py_lock (lo tiene la corrida entera), pero sin nada la
// interrupción podía caer entre el fin de una etapa y el principio
// de la siguiente y matar la siguiente, o a un hilo que reutilizó
// el identificador.
static pthread_mutex_t g_py_estado_lock = PTHREAD_MUTEX_INITIALIZER;
static atomic_int g_py_arrancado;
static atomic_int g_py_fallado;
static PyObject *g_runner;
static char g_py_home[2048];   /* home con el que arrancó CPython */
static atomic_ulong g_py_hilo;
static atomic_int g_py_interrumpido;
static atomic_ulong g_py_generacion;

static int python_arrancar(const char *home, char *error, size_t capacidad) {
    pthread_mutex_lock(&g_py_lock);
    if (atomic_load(&g_py_arrancado)) {
        /* CPython no se reinicia en proceso: si preparar cambió
         * el home (bundle <-> desempaquetado) tras arrancar,
         * seguir con la stdlib vieja en silencio mezclaba dos
         * versiones. Se dice y se pide reabrir la app. */
        if (strcmp(g_py_home, home) != 0) {
            poner_error(error, capacidad,
                        "El Python embebido ya arrancó con otra "
                        "carpeta de librería en esta sesión; cierra "
                        "y vuelve a abrir la app.");
            pthread_mutex_unlock(&g_py_lock);
            return -1;
        }
        pthread_mutex_unlock(&g_py_lock);
        return 0;
    }
    if (atomic_load(&g_py_fallado)) {
        // Reintentar Py_InitializeFromConfig tras un fallo parcial
        // es comportamiento indefinido: se dice y no se toca más.
        poner_error(error, capacidad,
                    "El Python embebido no arrancó en esta sesión; "
                    "cierra y vuelve a abrir la app.");
        pthread_mutex_unlock(&g_py_lock);
        return -1;
    }
    if (!&Py_InitializeFromConfig) {
        poner_error(error, capacidad,
                    "El Python embebido no está enlazado en esta compilación, "
                    "así que no se ha construido nada.");
        pthread_mutex_unlock(&g_py_lock);
        return -1;
    }
    PyConfig config;
    PyConfig_InitIsolatedConfig(&config);
    config.install_signal_handlers = 0;
    config.site_import = 1;   // site-packages: capstone y lz4
    config.write_bytecode = 0;
    config.buffered_stdio = 0;
    PyStatus estado = PyConfig_SetBytesString(&config, &config.home, home);
    if (!PyStatus_Exception(estado))
        estado = PyConfig_SetBytesString(&config, &config.program_name, "python3");
    /* write_bytecode=0 solo impide ESCRIBIR .pyc: un
     * __pycache__ plantado junto a un .py sellado (el sello
     * de tools lo excluye) se importaba en su lugar si su
     * cabecera casaba mtime/tamaño de la fuente (r86). Con
     * el prefijo de caché en una ruta imposible, la
     * búsqueda de bytecode nunca encuentra el plantado y
     * manda siempre la fuente sellada. */
    if (!PyStatus_Exception(estado))
        estado = PyConfig_SetBytesString(&config, &config.pycache_prefix,
                                         "/dev/null/peanuts-pycache");
    if (!PyStatus_Exception(estado))
        estado = Py_InitializeFromConfig(&config);
    PyConfig_Clear(&config);
    if (PyStatus_Exception(estado)) {
        char texto[512];
        snprintf(texto, sizeof texto, "Python no arrancó (home %s): %s",
                 home, estado.err_msg ? estado.err_msg : "?");
        poner_error(error, capacidad, texto);
        atomic_store(&g_py_fallado, 1);
        pthread_mutex_unlock(&g_py_lock);
        return -1;
    }
    PyObject *modulo = PyImport_AddModule("_pn_pack");
    PyObject *dict = modulo ? PyModule_GetDict(modulo) : NULL;
    PyObject *r = dict ? PyRun_String(RUNNER, Py_file_input, dict, dict) : NULL;
    g_runner = r ? PyDict_GetItemString(dict, "run") : NULL;
    Py_XINCREF(g_runner);
    Py_XDECREF(r);
    if (!g_runner) {
        PyErr_Print();
        poner_error(error, capacidad, "Python arrancó pero el runner del packer no.");
        atomic_store(&g_py_fallado, 1);
        PyEval_SaveThread();
        pthread_mutex_unlock(&g_py_lock);
        return -1;
    }
    PyEval_SaveThread();
    snprintf(g_py_home, sizeof g_py_home, "%s", home);
    atomic_store(&g_py_arrancado, 1);
    pthread_mutex_unlock(&g_py_lock);
    return 0;
}

static void python_interrumpir(void) {
    // Sin g_py_lock: python_correr lo tiene durante toda la corrida
    // y el vigilante se quedaba esperando el cerrojo hasta que la
    // etapa terminaba sola — cancelar no cancelaba nada y tampoco
    // llegaba el nximport_cancel de después. La señal va por
    // excepción asíncrona al hilo del packer (install_signal_handlers
    // =0: las señales del proceso son de la app/NativeAOT, no de
    // Python); si ese hilo está en una llamada nativa (traductor,
    // importador, capstone) llega al volver a bytecode, por eso el
    // vigilante también llama nximport_cancel.
    if (!atomic_load(&g_py_arrancado)) return;
    // Sin retener el cerrojo de estado mientras Ensure espera el
    // GIL: python_correr lo necesita al terminar reteniendo el GIL
    // y los dos se esperaban para siempre (cancelar colgaba el
    // build). La generación distingue la corrida capturada de la
    // siguiente en el mismo hilo.
    pthread_mutex_lock(&g_py_estado_lock);
    unsigned long hilo = atomic_load(&g_py_hilo);
    unsigned long generacion = atomic_load(&g_py_generacion);
    pthread_mutex_unlock(&g_py_estado_lock);
    if (!hilo) return;
    PyGILState_STATE gil = PyGILState_Ensure();
    pthread_mutex_lock(&g_py_estado_lock);
    if (atomic_load(&g_py_hilo) == hilo &&
        atomic_load(&g_py_generacion) == generacion) {
        PyThreadState_SetAsyncExc(hilo, PyExc_KeyboardInterrupt);
        atomic_store(&g_py_interrumpido, 1);
    }
    pthread_mutex_unlock(&g_py_estado_lock);
    PyGILState_Release(gil);
}

// Corre una herramienta .py en proceso. Devuelve su código de salida.
static int python_correr(const char *herramienta, int argc, char **argv,
                         const char *const *env, const char *log) {
    pthread_mutex_lock(&g_py_lock);
    if (!atomic_load(&g_py_arrancado)) { pthread_mutex_unlock(&g_py_lock); return -1; }
    PyGILState_STATE gil = PyGILState_Ensure();
    pthread_mutex_lock(&g_py_estado_lock);
    atomic_store(&g_py_hilo, PyThread_get_thread_ident());
    atomic_store(&g_py_interrumpido, 0);
    atomic_fetch_add(&g_py_generacion, 1);
    pthread_mutex_unlock(&g_py_estado_lock);
    PyObject *args = PyList_New(0), *envl = PyList_New(0);
    int lista_ok = args && envl;
    for (int i = 0; lista_ok && i < argc; i++) {
        PyObject *s = PyUnicode_DecodeFSDefault(argv[i]);
        if (!s || PyList_Append(args, s) != 0) lista_ok = 0;
        Py_XDECREF(s);
    }
    for (const char *const *e = env; lista_ok && e && *e; e++) {
        PyObject *s = PyUnicode_DecodeFSDefault(*e);
        if (!s || PyList_Append(envl, s) != 0) lista_ok = 0;
        Py_XDECREF(s);
    }
    if (!lista_ok) {
        PyErr_Clear();
        Py_XDECREF(args);
        Py_XDECREF(envl);
        pthread_mutex_lock(&g_py_estado_lock);
        atomic_store(&g_py_hilo, 0);
        atomic_fetch_add(&g_py_generacion, 1);
        pthread_mutex_unlock(&g_py_estado_lock);
        PyGILState_Release(gil);
        pthread_mutex_unlock(&g_py_lock);
        return -1;
    }
    PyObject *r = PyObject_CallFunction(g_runner, "(sOOz)", herramienta,
                                        args, envl, log);
    int codigo = 1;
    if (r) {
        long valor = PyLong_AsLong(r);
        if (valor == -1 && PyErr_Occurred()) { PyErr_Clear(); codigo = 1; }
        /* SystemExit(4294967296) envolvia a 0 en el cast a
         * int y contaba como exito: solo codigos de salida
         * de verdad (0-255, con 130 de cancelado). */
        else codigo = valor >= 0 && valor <= 255 ? (int)valor : 1;
        Py_DECREF(r);
    } else PyErr_Print();
    pthread_mutex_lock(&g_py_estado_lock);
    if (atomic_load(&g_py_interrumpido)) {
        PyThreadState_SetAsyncExc(atomic_load(&g_py_hilo), NULL);
        if (codigo != 0) codigo = 130;
    }
    atomic_store(&g_py_hilo, 0);
    atomic_store(&g_py_interrumpido, 0);
    atomic_fetch_add(&g_py_generacion, 1);
    pthread_mutex_unlock(&g_py_estado_lock);
    if (PyErr_Occurred()) PyErr_Clear();
    Py_DECREF(args);
    Py_DECREF(envl);
    PyGILState_Release(gil);
    pthread_mutex_unlock(&g_py_lock);
    return codigo;
}
#endif /* PN_CON_PYTHON */

// ------------------------------------------- preparación de herramientas

static int borrar_directorio(const char *ruta);

typedef struct {
    char base[2048];        // .../peanuts/packer (desempaquetado)
    char herramientas[2048]; // base/tools
    char python_home[2048];  // base/python
    char ejecutable[2048];
} preparacion_t;

/* Sello de árbol puesto (cuenta, bytes y hash de ruta+tamaño,
 * sin games/<title>/ —el kit puesto lo muta en cada etapa— ni
 * __pycache__ y .pyc, que CPython escribe al importar): con solo
 * centinelas, un tools al que le faltaba o se le truncaba un
 * archivo no centinela se daba por bueno para siempre y cada
 * build moría igual sin re-desempaquetar nunca. La marca
 * .pn-version dentro del árbol, escrita en staging antes del
 * swap, también reconoce un swap ya hecho si el proceso murió
 * antes de escribir version.txt: sin ella se re-desempaquetaba
 * entero aunque lo puesto ya fuera lo nuevo, y si el zip ya no
 * estaba, no había recuperación. */
static void sello_hash(unsigned long long *hash, const char *texto) {
    for (const unsigned char *p = (const unsigned char *)texto; *p; p++) {
        *hash ^= *p;
        *hash *= 1099511628211ull;
    }
}
/* Separador de encuadre del sello: con tabulador/salto, un
 * nombre plantado con «\t<tamaño>\n<otro>» incrustaba la
 * línea de otro archivo y el sello casaba con otro árbol
 * (r51, gemelo de _huella_entradas en pack_ios.py). */
static void sello_hash_cero(unsigned long long *hash) {
    *hash ^= 0;
    *hash *= 1099511628211ull;
}
static int cmp_nombres(const void *a, const void *b) {
    return strcmp(*(char *const *)a, *(char *const *)b);
}
static int sello_arbol_rec(const char *base, const char *rel,
                           unsigned long long *cuenta,
                           unsigned long long *bytes,
                           unsigned long long *hash, int profundidad) {
    /* Profundidad y truncamiento: un arbol plantado de cien
     * niveles desbordaba la pila (12 KB por marco) y una ruta
     * truncada por snprintf sellaba otro arbol en silencio. */
    if (profundidad > 64) return -1;
    char ruta[4096];
    if (snprintf(ruta, sizeof ruta, "%s%s%s", base,
                 rel[0] ? "/" : "", rel) >= (int)sizeof ruta)
        return -1;
    DIR *dir = opendir(ruta);
    if (!dir) return -1;
    /* Ordenado: el hash secuencial dependía del orden de
     * readdir y el mismo árbol restaurado/copiado sellaba
     * distinto y se re-desempaquetaba entero sin motivo. */
    char **nombres = NULL;
    size_t n_nombres = 0, cap_nombres = 0;
    struct dirent *entrada;
    int rc = 0;
    while ((entrada = readdir(dir)) != NULL) {
        if (n_nombres == cap_nombres) {
            cap_nombres = cap_nombres ? cap_nombres * 2 : 64;
            char **nuevo = realloc(nombres,
                                   cap_nombres * sizeof *nombres);
            if (!nuevo) { rc = -1; break; }
            nombres = nuevo;
        }
        nombres[n_nombres] = strdup(entrada->d_name);
        if (!nombres[n_nombres]) { rc = -1; break; }
        n_nombres++;
    }
    closedir(dir);
    if (rc == 0 && n_nombres > 1)
        qsort(nombres, n_nombres, sizeof *nombres, cmp_nombres);
    for (size_t idx = 0; rc == 0 && idx < n_nombres; idx++) {
        const char *nombre = nombres[idx];
        if (!strcmp(nombre, ".") || !strcmp(nombre, "..") ||
            !strcmp(nombre, "__pycache__"))
            continue;
        char hijo_rel[4096], hijo[4096];
        if (snprintf(hijo_rel, sizeof hijo_rel, "%s%s%s", rel,
                     rel[0] ? "/" : "", nombre)
                >= (int)sizeof hijo_rel) { rc = -1; break; }
        if (!strcmp(hijo_rel, ".pn-sello")) continue;
        /* El cerrojo por título del packer vive en games/ y no es
         * código de tools: contarlo en el sello hacía que el
         * primer pack invalidara tools y el siguiente build lo
         * re-desempaquetara entero. */
        if (!strncmp(hijo_rel, "games/.pn-lock-", 15)) continue;
        /* games/<title>/… lo pone el kit en cada etapa; los
         * .py sueltos de games/ sí son código de tools. */
        if (!strncmp(hijo_rel, "games/", 6) &&
            strchr(hijo_rel + 6, '/'))
            continue;
        if (snprintf(hijo, sizeof hijo, "%s/%s", base, hijo_rel)
                >= (int)sizeof hijo) { rc = -1; break; }
        struct stat st;
        if (lstat(hijo, &st) != 0) { rc = -1; break; }
        if (S_ISDIR(st.st_mode)) {
            /* games/ sí (sus .py sueltos), games/<title> no */
            if (!strcmp(hijo_rel, "games") ||
                strncmp(hijo_rel, "games/", 6))
                rc = sello_arbol_rec(base, hijo_rel, cuenta, bytes,
                                     hash, profundidad + 1);
        } else if (S_ISREG(st.st_mode)) {
            size_t n = strlen(nombre);
            if (n > 4 && !strcmp(nombre + n - 4, ".pyc")) continue;
            char marca[64];
            if (snprintf(marca, sizeof marca, "%lld",
                         (long long)st.st_size)
                    >= (int)sizeof marca) { rc = -1; break; }
            sello_hash(hash, hijo_rel);
            sello_hash_cero(hash);
            sello_hash(hash, marca);
            sello_hash_cero(hash);
            *cuenta += 1;
            *bytes += (unsigned long long)st.st_size;
        } else {
            rc = -1;
        }
    }
    for (size_t idx = 0; idx < n_nombres; idx++)
        free(nombres[idx]);
    free(nombres);
    return rc;
}
static int sello_arbol(const char *base, char *salida, size_t capacidad) {
    unsigned long long cuenta = 0, bytes = 0;
    unsigned long long hash = 1469598103934665603ull;
    if (sello_arbol_rec(base, "", &cuenta, &bytes, &hash, 0) != 0)
        return -1;
    snprintf(salida, capacidad, "%llu %llu %016llx\n", cuenta, bytes,
             hash);
    return 0;
}
static int sello_casa(const char *base) {
    char ruta[4096], guardado[128] = "", calculado[128] = "";
    snprintf(ruta, sizeof ruta, "%s/.pn-sello", base);
    if (leer_archivo(ruta, guardado, sizeof guardado) != 0 ||
        !guardado[0])
        return 0;
    return sello_arbol(base, calculado, sizeof calculado) == 0 &&
           !strcmp(guardado, calculado);
}
static int poner_marca_sello(const char *base, const char *version) {
    char ruta[4096], sello[128];
    snprintf(ruta, sizeof ruta, "%s/.pn-version", base);
    if (escribir_archivo(ruta, version) != 0) return -1;
    if (sello_arbol(base, sello, sizeof sello) != 0) return -1;
    snprintf(ruta, sizeof ruta, "%s/.pn-sello", base);
    return escribir_archivo(ruta, sello);
}

static int preparar_sin_cerrojo(const pn_constructor_peticion_t *peticion,
                    preparacion_t *prep, char *error, size_t capacidad,
                    pn_constructor_contexto_t *ctx) {
    if (ctx && pn_constructor_cancelado(ctx)) {
        poner_error(error, capacidad, "Cancelado.");
        return -1;
    }
    // trabajo = Application Support/peanuts/trabajo/<title>
    char trabajo_padre[2048], peanuts[2048];
    directorio_padre(peticion->directorio_trabajo, trabajo_padre,
                     sizeof trabajo_padre);
    directorio_padre(trabajo_padre, peanuts, sizeof peanuts);
    snprintf(prep->base, sizeof prep->base, "%s/packer", peanuts);
    snprintf(prep->herramientas, sizeof prep->herramientas, "%s/tools", prep->base);
    snprintf(prep->python_home, sizeof prep->python_home, "%s/python", prep->base);
    ruta_ejecutable(prep->ejecutable, sizeof prep->ejecutable);

    char bundle[2048], version_bundle[64] = "", version_puesta[64] = "";
    directorio_padre(prep->ejecutable, bundle, sizeof bundle);
    char ruta[4096];
    snprintf(ruta, sizeof ruta, "%s/pack/version.txt", bundle);
    leer_archivo(ruta, version_bundle, sizeof version_bundle);
    snprintf(ruta, sizeof ruta, "%s/version.txt", prep->base);
    leer_archivo(ruta, version_puesta, sizeof version_puesta);
    // La stdlib vive en el bundle (python/, puesta por
    // install_python del XCFramework oficial: los módulos binarios
    // van como frameworks en Frameworks/, la única forma que iOS
    // carga sin pelear con la firma). python.zip desempaquetado es
    // solo el respaldo de las pruebas en ordenador.
    char python_bundle[4096], os_py[4096];
    snprintf(python_bundle, sizeof python_bundle, "%s/python", bundle);
    snprintf(os_py, sizeof os_py, "%s/lib/python3.14/os.py", python_bundle);
    int python_en_bundle = existe(os_py);
    if (python_en_bundle)
        snprintf(prep->python_home, sizeof prep->python_home, "%s", python_bundle);
    char pack_ios[4096];
    snprintf(pack_ios, sizeof pack_ios, "%s/scripts/pack_ios.py",
             prep->herramientas);
    // Centinelas de cada pieza que una etapa necesita: con solo
    // pack_ios+pack_android, un tools/python a medias (limpieza,
    // corte) se daba por bueno para siempre y cada build moría
    // igual sin re-desempaquetar nunca.
    /* Los OBLIGATORIOS de tools/empaquetar_tools_ios.py: con solo
     * seis, un tools al que le faltaba dmsh_chain.py o nso.py se
     * daba por bueno para siempre y cada build moría igual sin
     * re-desempaquetar nunca. */
    static const char *const centinelas[] = {
        "scripts/pack_android.py", "scripts/pack_dump.py",
        "scripts/dump_layout.py", "scripts/nsp_extract.py",
        "scripts/nup_meta.py", "scripts/log_digest.py",
        "scripts/packer_env.py", "games/game.py",
        "packer/patch_nso.py", "packer/shader_split.py",
        "packer/dmsh_build.py", "packer/dmsh_chain.py",
        "packer/dmsh_abi.py", "packer/dmsh_ampere.py",
        "packer/dmsh_facts.py", "packer/nso.py",
        /* Imports reales en runtime de esas piezas: sin ellos
         * en la lista, un tools al que le faltaba nso_asm.py o
         * romfs.py se daba por bueno para siempre y cada build
         * moría igual sin re-desempaquetar nunca. */
        "packer/nso_asm.py", "packer/nso_code.py",
        "packer/ue_cvar.py", "packer/ue_malloc.py",
        "packer/ue_region.py", "packer/fps_target.py",
        "packer/loader_census.py", "packer/sdk_patches.py",
        "packer/cnmt.py", "packer/nsp.py", "packer/nup.py",
        "packer/romfs.py", "packer/romfs_image.py",
        "packer/shader_readers.py", "packer/nro_collect.py",
        "packer/xmod.py", "games/profile_guess.py",
        "packer/sdk_patches.tsv",
        /* Imports reales que faltaban: shader_readers importa
         * los ssr_* de formats/ al cargarse, selected_keys
         * vk_android_delta, nro_collect boot_nro/nso_syms/
         * smash_arc, patch_nso nso_match y shader_split
         * uepak y sus lectores de contenedor; sin uno, tools
         * se daba por bueno y cada build moría igual. */
        "packer/nso_match.py", "packer/vk_android_delta.py", "packer/boot_nro.py",
        "packer/nso_syms.py", "packer/smash_arc.py", "packer/env_switches.py",
        "packer/uepak.py", "packer/cpk.py", "packer/mvgl.py",
        "packer/ttdat.py", "packer/d3cpk.py", "packer/cra.py",
        "packer/frostbite.py", "packer/unityfs.py", "packer/eabig.py",
        "packer/ycd.py", "packer/hvp.py", "packer/ue_ondevice.py",
        "packer/formats/ssr_arh.py", "packer/formats/ssr_bdt.py", "packer/formats/ssr_bea.py",
        "packer/formats/ssr_bl.py", "packer/formats/ssr_bnd2.py", "packer/formats/ssr_bnd2_v2.py",
        "packer/formats/ssr_cpk.py", "packer/formats/ssr_cra.py", "packer/formats/ssr_d3cpk.py",
        "packer/formats/ssr_drp.py", "packer/formats/ssr_eabig.py", "packer/formats/ssr_frostbite.py",
        "packer/formats/ssr_fzlc.py", "packer/formats/ssr_gfpak.py", "packer/formats/ssr_heaps.py",
        "packer/formats/ssr_hvp.py", "packer/formats/ssr_idcl.py", "packer/formats/ssr_idrk.py",
        "packer/formats/ssr_iga.py", "packer/formats/ssr_kpka.py", "packer/formats/ssr_kt.py",
        "packer/formats/ssr_linkdata.py", "packer/formats/ssr_mtarc.py", "packer/formats/ssr_mvgl.py",
        "packer/formats/ssr_nlg.py", "packer/formats/ssr_nmpl.py", "packer/formats/ssr_p3a.py",
        "packer/formats/ssr_pdat.py", "packer/formats/ssr_pkd.py", "packer/formats/ssr_pkz.py",
        "packer/formats/ssr_rdhs.py", "packer/formats/ssr_rfrm.py", "packer/formats/ssr_rfx.py",
        "packer/formats/ssr_rpf6.py", "packer/formats/ssr_smash_arc.py", "packer/formats/ssr_snowdrop.py",
        "packer/formats/ssr_telltale.py", "packer/formats/ssr_tiger.py", "packer/formats/ssr_trinity.py",
        "packer/formats/ssr_ttdat.py", "packer/formats/ssr_ue3.py", "packer/formats/ssr_ue_io.py",
        "packer/formats/ssr_ue_legacy.py", "packer/formats/ssr_vbf.py", "packer/formats/ssr_vc2k.py",
        "packer/formats/ssr_vc2k_main.py", "packer/formats/ssr_vfs3.py", "packer/formats/ssr_ycd.py",
        "packer/formats/ssr_zip.py",
        /* Overlays de terminar: su import va antes del try que
         * degrada a sin overlay, así que sin la pieza terminar
         * moría en vez de salir sin scene/ui/variante. */
        "packer/scene_res.py", "packer/ue_ui_aspect.py",
        "packer/romfs_rows.py",
        /* Eslabón Metal: sin la cabecera de cadena del host ni
         * las herramientas Apple dmsh_*, un tools viejo se daba
         * por bueno y pack/msl se sellaba con otra cadena. */
        "engine/apple/gfx/nvn/dmsh_chain.h",
        /* dmsh_abi.py busca ../nvn/dmsh_abi.h desde apple-tools/
         * y finish() importa todos estos dmsh_* en proceso: sin
         * uno, tools se daba por bueno y la conversión MSL moría
         * al importar en cada build. */
        "nvn/dmsh_abi.h",
        "apple-tools/dmsh_abi.py", "apple-tools/dmsh_alpha.py",
        "apple-tools/dmsh_ampere.py", "apple-tools/dmsh_atomic.py",
        "apple-tools/dmsh_build.py", "apple-tools/dmsh_chain.py",
        "apple-tools/dmsh_entry.py", "apple-tools/dmsh_fetch.py",
        "apple-tools/dmsh_geometry.py", "apple-tools/dmsh_logic.py",
        "apple-tools/dmsh_mesh.py", "apple-tools/dmsh_meshstage.py",
        "apple-tools/dmsh_metalwa.py", "apple-tools/dmsh_pull.py",
        "apple-tools/dmsh_pull.metal", "apple-tools/dmsh_pvm.py",
        "apple-tools/dmsh_reflect.py", "apple-tools/dmsh_rewrite.py",
        "apple-tools/dmsh_side.py", "apple-tools/dmsh_tess.py",
        "apple-tools/dmsh_vin.py", "apple-tools/dmsh_wide.py",
        "apple-tools/dmsh_wrap.py",
        "engine/peanuts/profile/gen_runtime_profile.py",
        "engine/peanuts/profile/mod_memory.tsv",
        "kits/signing-key.pub",
    };
    int centinelas_ok = existe_no_vacio(pack_ios) &&
                        sin_enlaces(prep->herramientas,
                                    "scripts/pack_ios.py");
    for (size_t i = 0; centinelas_ok && i < sizeof centinelas / sizeof *centinelas; i++) {
        char centinela[4096];
        snprintf(centinela, sizeof centinela, "%s/%s",
                 prep->herramientas, centinelas[i]);
        centinelas_ok = existe_no_vacio(centinela) &&
                        sin_enlaces(prep->herramientas, centinelas[i]);
    }
    char os_puesto[4096];
    snprintf(os_puesto, sizeof os_puesto, "%s/lib/python3.14/os.py",
             prep->python_home);
    /* Por un enlace, version/centinelas casaban con un árbol de
     * fuera y pack_ios.py se ejecutaba desde ahí como si fuera el
     * del bundle. */
    char marca_tools[64] = "", marca_python[64] = "";
    snprintf(ruta, sizeof ruta, "%s/.pn-version", prep->herramientas);
    leer_archivo(ruta, marca_tools, sizeof marca_tools);
    if (!python_en_bundle) {
        snprintf(ruta, sizeof ruta, "%s/.pn-version", prep->python_home);
        leer_archivo(ruta, marca_python, sizeof marca_python);
    }
    int al_dia = version_bundle[0] &&
                 (!strcmp(version_bundle, version_puesta) ||
                  (!strcmp(version_bundle, marca_tools) &&
                   (python_en_bundle ||
                    !strcmp(version_bundle, marca_python)))) &&
                 centinelas_ok && sello_casa(prep->herramientas) &&
                 (python_en_bundle || sello_casa(prep->python_home)) &&
                 existe_no_vacio(os_puesto) &&
                 (python_en_bundle ||
                  sin_enlaces(prep->python_home,
                              "lib/python3.14/os.py")) &&
                 !es_enlace(prep->base) &&
                 !es_enlace(prep->herramientas) &&
                 (python_en_bundle || !es_enlace(prep->python_home));
    if (al_dia) {
        /* Swap hecho y muerte antes de version.txt: la marca
         * del árbol ya dice que lo puesto es lo nuevo; se
         * reescribe la marca de fuera y no se re-desempaqueta. */
        if (strcmp(version_bundle, version_puesta)) {
            snprintf(ruta, sizeof ruta, "%s/version.txt", prep->base);
            /* r273 (08-2): el retorno se ignoraba y se
             * devolvia exito con la marca sin reescribir;
             * la siguiente sesion repetia el desempaquetado
             * o daba por puesta una version que no consta.
             * Como en el swap de abajo, fallo = error. */
            if (escribir_archivo(ruta, version_bundle) != 0) {
                poner_error(error, capacidad,
                            "No se pudo guardar la marca de versión del packer.");
                return -1;
            }
        }
        /* Residual de una muerte desempaquetando: con las
         * herramientas al día, tools.nuevo/anterior (cientos
         * de MB) no se limpiaban nunca en sesiones siguientes. */
        char resto[4096];
        snprintf(resto, sizeof resto, "%s.nuevo", prep->herramientas);
        borrar_directorio(resto);
        snprintf(resto, sizeof resto, "%s.anterior", prep->herramientas);
        borrar_directorio(resto);
        if (!python_en_bundle) {
            snprintf(resto, sizeof resto, "%s.nuevo", prep->python_home);
            borrar_directorio(resto);
            snprintf(resto, sizeof resto, "%s.anterior", prep->python_home);
            borrar_directorio(resto);
        }
        return 0;
    }
    if (!al_dia) {
        /* Muerte en el swap anterior: lo apartado vuelve a su
         * sitio antes de nada, o el teléfono se quedaba sin
         * herramientas buenas por un corte de un instante. */
        char tools_anterior[4096], python_anterior[4096];
        snprintf(tools_anterior, sizeof tools_anterior, "%s.anterior",
                 prep->herramientas);
        snprintf(python_anterior, sizeof python_anterior, "%s.anterior",
                 prep->python_home);
        if (!existe(prep->herramientas) && existe(tools_anterior))
            rename(tools_anterior, prep->herramientas);
        if (!python_en_bundle && !existe(prep->python_home) &&
            existe(python_anterior))
            rename(python_anterior, prep->python_home);
        char tools_zip[4096], python_zip[4096];
        snprintf(tools_zip, sizeof tools_zip, "%s/pack/tools.zip", bundle);
        snprintf(python_zip, sizeof python_zip, "%s/pack/python.zip", bundle);
        if (!existe(tools_zip) || (!python_en_bundle && !existe(python_zip))) {
            poner_error(error, capacidad,
                        "Esta compilación no trae las herramientas del packer "
                        "(pack/tools.zip y la stdlib python/ en el bundle), así "
                        "que no se ha construido nada.");
            return -1;
        }
        if (!version_bundle[0]) {
            poner_error(error, capacidad,
                        "Esta compilación no trae pack/version.txt, así "
                        "que no se ha construido nada.");
            return -1;
        }
        // A staging y cambio al final: desempaquetar sobre lo
        // anterior dejaba .py que la versión nueva ya no trae
        // (stale) y un corte a mitad mezclaba dos versiones.
        if (es_enlace(prep->base)) {
            /* Solo el enlace, no su destino: el staging nace en la
             * carpeta real de la app. */
            remove(prep->base);
            crear_directorios(prep->base);
        }
        char tools_nuevo[4096], python_nuevo[4096];
        snprintf(tools_nuevo, sizeof tools_nuevo, "%s.nuevo", prep->herramientas);
        snprintf(python_nuevo, sizeof python_nuevo, "%s.nuevo", prep->python_home);
        /* Un borrado a medias mezclaba el staging nuevo con restos
         * del anterior y version.txt lo daba por bueno. */
        if ((borrar_directorio(tools_nuevo) != 0 && existe(tools_nuevo)) ||
            crear_directorios(tools_nuevo) != 0 ||
            (!python_en_bundle &&
             ((borrar_directorio(python_nuevo) != 0 &&
               existe(python_nuevo)) ||
              crear_directorios(python_nuevo) != 0))) {
            poner_error(error, capacidad,
                        "No se pudo limpiar la carpeta temporal de "
                        "las herramientas del packer.");
            return -1;
        }
        int rc_zip = desempaquetar_zip(tools_zip, tools_nuevo, ctx);
        if (rc_zip == 0 && !python_en_bundle)
            rc_zip = desempaquetar_zip(python_zip, python_nuevo, ctx);
        if (rc_zip != 0) {
            borrar_directorio(tools_nuevo);
            if (!python_en_bundle) borrar_directorio(python_nuevo);
            if (ctx && pn_constructor_cancelado(ctx))
                poner_error(error, capacidad, "Cancelado.");
            else if (rc_zip == -2)
                poner_error(error, capacidad,
                            "No hay espacio libre en el iPhone para "
                            "desempaquetar las herramientas del packer: "
                            "libera espacio y vuelve a construir.");
            else
                poner_error(error, capacidad,
                            "No se pudieron desempaquetar las herramientas del "
                            "packer en el iPhone (zip dañado).");
            return -1;
        }
        /* Lo desempaquetado se comprueba en staging, ANTES de
         * tocar lo puesto: comprobarlo tras el swap destruía
         * las herramientas buenas que ya había si el zip nuevo
         * venía incompleto, y cada etapa moría igual sin
         * vuelta atrás. */
        for (size_t i = 0; i < sizeof centinelas / sizeof *centinelas; i++) {
            char centinela[4096];
            snprintf(centinela, sizeof centinela, "%s/%s",
                     tools_nuevo, centinelas[i]);
            if (!existe_no_vacio(centinela) ||
                !sin_enlaces(tools_nuevo, centinelas[i])) {
                char texto[512];
                snprintf(texto, sizeof texto,
                         "tools.zip no trae %s: packer incompleto.",
                         centinelas[i]);
                borrar_directorio(tools_nuevo);
                if (!python_en_bundle) borrar_directorio(python_nuevo);
                poner_error(error, capacidad, texto);
                return -1;
            }
        }
        {
            char pack_nuevo[4096], os_nuevo[4096];
            snprintf(pack_nuevo, sizeof pack_nuevo,
                     "%s/scripts/pack_ios.py", tools_nuevo);
            snprintf(os_nuevo, sizeof os_nuevo,
                     "%s/lib/python3.14/os.py",
                     python_en_bundle ? prep->python_home
                                      : python_nuevo);
            if (!existe_no_vacio(pack_nuevo) ||
                !existe_no_vacio(os_nuevo)) {
                borrar_directorio(tools_nuevo);
                if (!python_en_bundle) borrar_directorio(python_nuevo);
                poner_error(error, capacidad,
                            "El packer desempaquetado está incompleto "
                            "(sin pack_ios.py o sin la stdlib de Python).");
                return -1;
            }
        }
        if (poner_marca_sello(tools_nuevo, version_bundle) != 0 ||
            (!python_en_bundle &&
             poner_marca_sello(python_nuevo, version_bundle) != 0)) {
            borrar_directorio(tools_nuevo);
            if (!python_en_bundle) borrar_directorio(python_nuevo);
            poner_error(error, capacidad,
                        "No se pudo marcar el packer desempaquetado.");
            return -1;
        }
        /* Swap apartando lo anterior, no borrándolo: morir entre
         * borrar y renombrar dejaba sin herramientas, y la
         * recuperación de arriba solo puede si el anterior
         * sigue ahí. Se limpia tras marcar la versión. */
        borrar_directorio(tools_anterior);
        if (!python_en_bundle) borrar_directorio(python_anterior);
        int apartado_tools = 0, apartado_python = 0;
        if (existe(prep->herramientas) &&
            rename(prep->herramientas, tools_anterior) == 0)
            apartado_tools = 1;
        if (!python_en_bundle && existe(prep->python_home) &&
            rename(prep->python_home, python_anterior) == 0)
            apartado_python = 1;
        if ((existe(prep->herramientas) && !apartado_tools) ||
            rename(tools_nuevo, prep->herramientas) != 0 ||
            (!python_en_bundle &&
             ((existe(prep->python_home) && !apartado_python) ||
              rename(python_nuevo, prep->python_home) != 0))) {
            if (apartado_tools && !existe(prep->herramientas))
                rename(tools_anterior, prep->herramientas);
            if (apartado_python && !existe(prep->python_home))
                rename(python_anterior, prep->python_home);
            poner_error(error, capacidad,
                        "No se pudieron poner las herramientas del "
                        "packer en el iPhone (espacio).");
            return -1;
        }
        snprintf(ruta, sizeof ruta, "%s/version.txt", prep->base);
        if (escribir_archivo(ruta, version_bundle) != 0) {
            poner_error(error, capacidad,
                        "No se pudo guardar la marca de versión del packer.");
            return -1;
        }
        borrar_directorio(tools_anterior);
        if (!python_en_bundle) borrar_directorio(python_anterior);
    }
    return 0;
}

/* Preparar serializado entre procesos: dos sesiones
 * desempaquetando tools a la vez compartían tools.nuevo/
 * tools.anterior y el swap de una borraba el staging de la
 * otra. El segundo espera y luego ve las herramientas al día. */
static int preparar(const pn_constructor_peticion_t *peticion,
                    preparacion_t *prep, char *error, size_t capacidad,
                    pn_constructor_contexto_t *ctx) {
    char trabajo_padre[2048], peanuts[2048], base[2048], lock[4096];
    directorio_padre(peticion->directorio_trabajo, trabajo_padre,
                     sizeof trabajo_padre);
    directorio_padre(trabajo_padre, peanuts, sizeof peanuts);
    snprintf(base, sizeof base, "%s/packer", peanuts);
    if (es_enlace(base)) {
        remove(base);
        crear_directorios(base);
    }
    snprintf(lock, sizeof lock, "%s/.preparar.lock", base);
    int fd = tomar_cerrojo(lock, 1);
    if (fd < 0) {
        /* Sin cerrojo no se prepara: dos sesiones se pisaban
         * tools.nuevo/tools.anterior en el swap. */
        poner_error(error, capacidad,
                    "No se pudo tomar el cerrojo del packer: "
                    "vuelve a construir.");
        return -1;
    }
    int rc = preparar_sin_cerrojo(peticion, prep, error, capacidad, ctx);
    close(fd);
    return rc;
}

// Vigilante del log: pasa las líneas «progress h t texto» de
// pack_ios.py al progreso de la etapa y corta Python si cancelan.
typedef struct {
    const char *log;
    pn_constructor_contexto_t *ctx;
    atomic_int parar;   /* lo escribe la etapa y lo lee el hilo */
} vigilante_t;


// Abrir el log sin bloquear: un FIFO plantado en su ruta dejaba
// fopen esperando un escritor para siempre y el join del
// vigilante colgaba la etapa aunque Python hubiera terminado.
static FILE *abrir_log(const char *ruta) {
    /* Sin seguir enlaces y solo regular: un log enlazado fuera
     * inyectaba progreso y el [RED] final de otro archivo. */
    int fd = open(ruta, O_RDONLY | O_NONBLOCK
#ifdef O_NOFOLLOW
                  | O_NOFOLLOW
#endif
                  );
    if (fd < 0) return NULL;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        close(fd);
        return NULL;
    }
    FILE *f = fdopen(fd, "rb");
    if (!f) close(fd);
    return f;
}

static void *vigilar(void *arg) {
    vigilante_t *v = arg;
    long leido = 0;
    int descartando = 0;   // línea más larga que el buffer
    int ultima = 0;
    /* r206 (01-5): ultimo progreso publicado; una herramienta que
     * repite la misma linea progress (o la emite por archivo sin
     * avanzar) hacia sanear+snprintf bajo el mutex del constructor
     * en cada repeticion. El mismo estado ya esta puesto. */
    long long ult_hechos = -1, ult_total = -1;
    char ult_saneado[512] = "";
    for (;;) {
        // Una última pasada tras parar: el progreso final
        // (1/1) se escribía justo antes de parar el vigilante
        // y se perdía si este estaba durmiendo o aún no había
        // arrancado, dejando el porcentaje sin completar.
        if (atomic_load(&v->parar)) ultima = 1;
        if (!ultima && pn_constructor_cancelado(v->ctx)) {
            // nximport primero: python_interrumpir puede esperar el
            // GIL de una llamada nativa larga y el cancel del
            // importador no llegaba nunca. Y en cada vuelta, no
            // una sola vez: una herramienta que captura el
            // KeyboardInterrupt y sigue dejaba el cancelar sin
            // efecto y el vigilante ya no miraba el log.
            if (&nximport_cancel) nximport_cancel(1);
#if PN_CON_PYTHON
            python_interrumpir();
#endif
        }
        FILE *f = abrir_log(v->log);
        if (f) {
            // Log truncado o reemplazado por uno más corto: sin
            // esto el offset quedaba más allá del EOF y el
            // progreso no volvía nunca.
            fseek(f, 0, SEEK_END);
            if (ftell(f) < leido) { leido = 0; descartando = 0; }
            fseek(f, leido, SEEK_SET);
            char linea[1024];
            while (1) {
                long antes = ftell(f);
                if (!fgets(linea, sizeof linea, f)) break;
                // Solo líneas completas: una parcial al final del
                // archivo se relee entera en la siguiente vuelta,
                // no se consume su primera mitad. Una línea que no
                // cabe se descarta entera: antes el vigilante se
                // quedaba releyendo su primera mitad para siempre
                // y el progreso se congelaba. Los bytes leídos
                // mandan, no strlen: un NUL dentro de la línea la
                // hacía parecer parcial y el offset no avanzaba
                // nunca (progreso congelado para siempre).
                long despues = ftell(f);
                size_t n = despues > antes
                               ? (size_t)(despues - antes) : 0;
                if (n && strlen(linea) != n) {
                    if (linea[n - 1] == '\n' ||
                        n == sizeof linea - 1) {
                        descartando = linea[n - 1] != '\n';
                        leido = despues;
                        continue;
                    }
                    break;
                }
                if (!n || linea[n - 1] != '\n') {
                    if (n == sizeof linea - 1) {
                        descartando = 1;
                        leido = ftell(f);
                        continue;
                    }
                    break;
                }
                leido = ftell(f);
                if (descartando) { descartando = 0; continue; }
                /* strtoll acotado: %lld con una cuenta fuera de
                 * rango es UB y una línea forjada en el log no debe
                 * tumbar el vigilante. */
                char *p = linea;
                if (!strncmp(p, "progress ", 9)) {
                    char *fin;
                    long long hechos = strtoll(p + 9, &fin, 10);
                    if (fin != p + 9 && *fin == ' ') {
                        long long total = strtoll(fin + 1, &p, 10);
                        if (p != fin + 1 && *p == ' ' && p[1] &&
                            p[1] != '\n') {
                            char texto[512];
                            snprintf(texto, sizeof texto, "%s", p + 1);
                            texto[strcspn(texto, "\r\n")] = '\0';
                            if (texto[0] && total > 0 &&
                                hechos >= 0) {
                                if (hechos > total) hechos = total;
                                /* El detalle va a la tarjeta
                                 * tal cual y una línea
                                 * progress ajena del log (una
                                 * herramienta que ecoa una
                                 * ruta o una huella) no pasa
                                 * por el saneado de
                                 * pack_ios.progreso: se
                                 * redacta como el error. */
                                char saneado[512];
                                poner_error(saneado,
                                            sizeof saneado,
                                            texto);
                                if (hechos != ult_hechos ||
                                    total != ult_total ||
                                    strcmp(saneado, ult_saneado)) {
                                    ult_hechos = hechos;
                                    ult_total = total;
                                    snprintf(ult_saneado,
                                             sizeof ult_saneado,
                                             "%s", saneado);
                                    pn_constructor_progreso(
                                        v->ctx, hechos, total,
                                        saneado);
                                }
                            }
                        }
                    }
                }
            }
            fclose(f);
        }
        if (ultima) break;
        usleep(200 * 1000);
    }
    return NULL;
}

static void ultimo_red(const char *log, char *error, size_t capacidad) {
    FILE *f = abrir_log(log);
    if (!f) return;
    /* Solo la cola: un log de cientos de MB (progreso/traceback
     * de una etapa larga) se releía entero tras cada fallo. El
     * [RED] final está al final; la primera línea parcial de la
     * cola se descarta. */
    if (fseek(f, 0, SEEK_END) == 0) {
        long tamano = ftell(f);
        long desde = tamano > 262144 ? tamano - 262144 : 0;
        if (desde > 0) {
            // Solo se descarta la primera linea si la cola corta
            // una: si empieza justo en un borde, esa linea esta
            // entera y puede ser el unico [RED] de la cola.
            fseek(f, desde - 1, SEEK_SET);
            int anterior = fgetc(f);
            if (anterior != '\n') {
                int c;
                while ((c = fgetc(f)) != EOF && c != '\n') { }
            }
        } else {
            fseek(f, 0, SEEK_SET);
        }
    }
    char linea[1024], ultimo[1024] = "";
    while (fgets(linea, sizeof linea, f)) {
        // Solo al principio de línea: un [RED] dentro de un
        // traceback o de un nombre de archivo no es el motivo final.
        if (!strncmp(linea, "[RED] ", 6))
            snprintf(ultimo, sizeof ultimo, "%s", linea + 6);
    }
    fclose(f);
    size_t n = strlen(ultimo);
    while (n && (ultimo[n - 1] == '\n' || ultimo[n - 1] == '\r'))
        ultimo[--n] = '\0';
    if (ultimo[0]) poner_error(error, capacidad, ultimo);
}

// Etapa Python genérica: pack_ios.py <etapa> con la petición entera.
static pn_constructor_resultado_t etapa_python_sin_cerrojo(
        const char *etapa, const pn_constructor_peticion_t *peticion,
        pn_constructor_contexto_t *ctx, char *error, size_t capacidad) {
#if !PN_CON_PYTHON
    (void)etapa; (void)peticion; (void)ctx;
    poner_error(error, capacidad,
                "Compilado sin cabeceras de Python: el packer no puede correr.");
    return PN_CONSTRUCTOR_SIN_BACKEND;
#else
    preparacion_t prep;
    if (preparar(peticion, &prep, error, capacidad, ctx) != 0)
        return PN_CONSTRUCTOR_SIN_BACKEND;
    if (python_arrancar(prep.python_home, error, capacidad) != 0)
        return PN_CONSTRUCTOR_SIN_BACKEND;
    char herramienta[4096], log[4096];
    snprintf(herramienta, sizeof herramienta, "%s/scripts/pack_ios.py",
             prep.herramientas);
    if (!existe(herramienta)) {
        poner_error(error, capacidad,
                    "tools.zip no trae scripts/pack_ios.py: packer incompleto.");
        return PN_CONSTRUCTOR_SIN_BACKEND;
    }
    snprintf(log, sizeof log, "%s/pack-%s.log", peticion->directorio_trabajo, etapa);
    if (crear_directorios(peticion->directorio_trabajo) != 0 ||
        crear_directorios(peticion->directorio_pack) != 0) {
        poner_error(error, capacidad,
                    "No se pudieron crear las carpetas de trabajo del packer.");
        return PN_FALLO_ETAPA;
    }
    // Log de esta corrida: el runner abre en append y el vigilante
    // leía desde 0, así que el progreso (y el último [RED]) de la
    // corrida anterior se repetían como si fueran de esta.
    if (escribir_archivo(log, "") != 0) {
        poner_error(error, capacidad,
                    "No se pudo abrir el log de la etapa del packer.");
        return PN_FALLO_ETAPA;
    }
    char permiso[8];
    snprintf(permiso, sizeof permiso, "%d", (int)peticion->permiso_kit);
    char *argv[] = {
        (char *)etapa,
        "--title", (char *)peticion->title_id,
        "--juego", (char *)peticion->ruta_juego,
        "--pack", (char *)peticion->directorio_pack,
        "--trabajo", (char *)peticion->directorio_trabajo,
        "--herramientas", prep.herramientas,
        "--permiso", permiso,
        NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    };
    int argc = 13;
    if (peticion->ruta_claves) {
        argv[argc++] = "--claves";
        argv[argc++] = (char *)peticion->ruta_claves;
    }
    if (peticion->ruta_firmware) {
        argv[argc++] = "--firmware";
        argv[argc++] = (char *)peticion->ruta_firmware;
    }
    if (peticion->ruta_kit_local) {
        argv[argc++] = "--kit-local";
        argv[argc++] = (char *)peticion->ruta_kit_local;
    }
    char env_binario[4096], env_home[4096];
    snprintf(env_binario, sizeof env_binario, "PN_BINARIO_APP=%s", prep.ejecutable);
    snprintf(env_home, sizeof env_home, "PYTHONHOME=%s", prep.python_home);
    const char *env[] = {env_binario, env_home, "DM_REWRITE_J=1",
                         "DM_SPLIT_J=1",
                         "PN_CERROJO_CONSTRUCCION=1", NULL};
    vigilante_t vigilante = {log, ctx, 0};
    atomic_init(&vigilante.parar, 0);
    pthread_t hilo;
    int hay_hilo = pthread_create(&hilo, NULL, vigilar, &vigilante) == 0;
    int codigo = python_correr(herramienta, argc, argv, env, log);
    atomic_store(&vigilante.parar, 1);
    if (hay_hilo) pthread_join(hilo, NULL);
    if (codigo == 0) return PN_CONSTRUCTOR_OK;
    if (codigo == 2 && !strcmp(etapa, "kit"))
        return (pn_constructor_resultado_t)PN_CONSTRUCTOR_ESPERANDO_PERMISO_KIT;
    if (pn_constructor_cancelado(ctx)) {
        poner_error(error, capacidad, "Cancelado.");
        return PN_FALLO_ETAPA;
    }
    char texto[512];
    snprintf(texto, sizeof texto,
             "La etapa %s paró (código %d); el motivo está en pack-%s.log.",
             etapa, codigo, etapa);
    poner_error(error, capacidad, texto);
    ultimo_red(log, error, capacidad);
    return PN_FALLO_ETAPA;
#endif
}

/* Etapa Python con el cerrojo del trabajo: pack_ios.py lo
 * pide también (uso en ordenador), pero aquí ya va tomado y
 * se le dice por entorno para que no falle contra sí mismo. */
static pn_constructor_resultado_t etapa_python(
        const char *etapa, const pn_constructor_peticion_t *peticion,
        pn_constructor_contexto_t *ctx, char *error, size_t capacidad) {
    if (!peticion_valida(peticion, error, capacidad))
        return PN_FALLO_ETAPA;
    char lock[4096];
    snprintf(lock, sizeof lock, "%s/.construccion.lock",
             peticion->directorio_trabajo);
    int fd = tomar_cerrojo(lock, 0);
    if (fd == -2) {
        poner_error(error, capacidad,
                    "Ya hay una construcción en marcha para este "
                    "juego: espera a que termine o cancélala y "
                    "vuelve a construir.");
        return PN_FALLO_ETAPA;
    }
    if (fd < 0) {
        poner_error(error, capacidad,
                    "No se pudo tomar el cerrojo de "
                    "construccion: vuelve a construir.");
        return PN_FALLO_ETAPA;
    }
    pn_constructor_resultado_t rc = etapa_python_sin_cerrojo(
        etapa, peticion, ctx, error, capacidad);
    close(fd);
    return rc;
}

// -------------------------------------------------------------- importar

typedef struct {
    pn_constructor_contexto_t *ctx;
} progreso_import_t;

static void progreso_import(void *usuario, const char *paso,
                            long long hechos, long long total) {
    progreso_import_t *p = usuario;
    // Los pasos de nximport (probe/exefs/base/…) en español, como
    // ya hacía pack_ios.py con los suyos.
    const char *texto = "importando el juego";
    if (paso && !strncmp(paso, "update/", 7)) texto = "importando la actualización";
    else if (paso && !strncmp(paso, "addon/", 6)) texto = "importando un DLC";
    else if (paso && !strncmp(paso, "base/", 5)) texto = "importando el juego base";
    if (total < 0) total = 0;
    if (hechos < 0) hechos = 0;
    if (total > 0 && hechos > total) hechos = total;
    pn_constructor_progreso(p->ctx, hechos, total, texto);
    if (pn_constructor_cancelado(p->ctx) && &nximport_cancel)
        nximport_cancel(1);
}

/* Verificar el .nup también se puede cancelar: con callback
 * NULL, cancelar durante la verificación de un .nup grande no
 * llegaba hasta la etapa siguiente. Devolver 1 para el paseo. */
static int verificar_entrada(void *usuario, const char *ruta,
                             unsigned long long tamano,
                             unsigned long long offset, int codec) {
    (void)ruta; (void)tamano; (void)offset; (void)codec;
    progreso_import_t *p = usuario;
    if (pn_constructor_cancelado(p->ctx)) {
        if (&nximport_cancel) nximport_cancel(1);
        return 1;
    }
    return 0;
}

static int termina_en(const char *ruta, const char *sufijo) {
    size_t a = strlen(ruta), b = strlen(sufijo);
    if (a < b) return 0;
    const char *cola = ruta + a - b;
    for (size_t i = 0; i < b; i++) {
        char x = cola[i], y = sufijo[i];
        if (x >= 'A' && x <= 'Z') x += 32;
        if (x != y) return 0;
    }
    return 1;
}


// Borra un directorio y su contenido (solo rutas nuestras de
// trabajo/importado). -1 si algo queda.
static int borrar_directorio_rec(const char *ruta, int profundidad) {
    /* Un arbol plantado de miles de niveles (nombres de un
     * caracter, ruta bajo 4096) desbordaba la pila y agotaba
     * los fd con un DIR abierto por nivel. */
    if (profundidad > 128) return -1;
    /* Nunca la raiz ni el cwd: una ruta vacia/relativa de un
     * llamante no debe vaciar el disco ni la carpeta actual. */
    /* Solo rutas absolutas nuestras: una relativa vaciaba
     * lo que hubiera bajo el cwd del proceso. */
    if (!ruta || ruta[0] != '/' || !strcmp(ruta, "/"))
        return -1;
    struct stat st;
    if (lstat(ruta, &st) != 0) return -1;
    // Un enlace se borra como enlace: seguirlo borraba el
    // contenido de fuera de trabajo/ (es_directorio sigue enlaces).
    if (!S_ISDIR(st.st_mode)) return remove(ruta);
    DIR *d = opendir(ruta);
    if (!d) return -1;
    struct dirent *e;
    int rc = 0;
    while ((e = readdir(d)) != NULL) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        /* hijo en el montón, no en la pila: con char[4096] por
         * marco, un árbol de cien niveles (RomFS/dump anidado)
         * desbordaba la pila del hilo constructor. */
        char *hijo = malloc(4096);
        if (!hijo) { rc = -1; continue; }
        if (snprintf(hijo, 4096, "%s/%s", ruta, e->d_name)
                >= 4096) { free(hijo); rc = -1; continue; }
        if (borrar_directorio_rec(hijo, profundidad + 1) != 0)
            rc = -1;
        free(hijo);
    }
    closedir(d);
    if (rmdir(ruta) != 0) rc = -1;
    return rc;
}
static int borrar_directorio(const char *ruta) {
    return borrar_directorio_rec(ruta, 0);
}

// Ruta para importado.tsv: con tabulador/salto/retorno va en
// b64: (pack_ios.py la decodifica); cruda partía el registro y
// la siguiente etapa escaneaba una ruta truncada.
static void ruta_registro(const char *ruta, char *salida, size_t capacidad) {
    /* Espacio en un borde también: quien lee el TSV recorta
     * los bordes (como entradas.tsv en Swift) y la ruta
     * efectiva pasaba a ser otra carpeta. */
    size_t n_ruta = strlen(ruta);
    if (!strchr(ruta, '\t') && !strchr(ruta, '\n') && !strchr(ruta, '\r') &&
        ruta[0] != ' ' && (!n_ruta || ruta[n_ruta - 1] != ' ')) {
        snprintf(salida, capacidad, "%s", ruta);
        return;
    }
    static const char b64[] =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    size_t n = strlen(ruta), o = 0;
    o += (size_t)snprintf(salida, capacidad, "b64:");
    for (size_t i = 0; i < n && o + 5 < capacidad; i += 3) {
        unsigned v = (unsigned char)ruta[i] << 16;
        if (i + 1 < n) v |= (unsigned char)ruta[i + 1] << 8;
        if (i + 2 < n) v |= (unsigned char)ruta[i + 2];
        salida[o++] = b64[(v >> 18) & 63];
        salida[o++] = b64[(v >> 12) & 63];
        salida[o++] = i + 1 < n ? b64[(v >> 6) & 63] : '=';
        salida[o++] = i + 2 < n ? b64[v & 63] : '=';
    }
    salida[o] = '\0';
}

/* fsync de un archivo y de su carpeta: el rename del .nup/
 * directo sin fsync podía resucitar la importación anterior tras
 * un corte de energía, con importado.tsv (con fsync) apuntando
 * a la misma ruta: el scan leía el juego viejo en silencio. */
static int sincronizar_archivo(const char *ruta) {
    /* Sin seguir enlaces: un .nup.parcial sustituido por un
     * enlace sincronizaba el destino y el rename dejaba el
     * enlace como .nup puesto. */
    int fd = open(ruta, O_RDONLY | O_NONBLOCK
#ifdef O_NOFOLLOW
                  | O_NOFOLLOW
#endif
                  );
    if (fd < 0) return -1;
    struct stat st;
    int ok = fstat(fd, &st) == 0 && S_ISREG(st.st_mode) &&
             fsync(fd) == 0;
    close(fd);
    return ok ? 0 : -1;
}

static int sincronizar_directorio(const char *ruta) {
    int fd = open(ruta, O_RDONLY);
    if (fd < 0) return -1;
    int ok = fsync(fd) == 0;
    close(fd);
    return ok ? 0 : -1;
}

static int sincronizar_arbol_rec(const char *ruta, int profundidad) {
    if (profundidad > 128) return -1;
    struct stat st;
    if (lstat(ruta, &st) != 0) return -1;
    if (S_ISREG(st.st_mode)) return sincronizar_archivo(ruta);
    if (!S_ISDIR(st.st_mode)) return -1;
    DIR *d = opendir(ruta);
    if (!d) return -1;
    struct dirent *e;
    int rc = 0;
    while ((e = readdir(d)) != NULL) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, ".."))
            continue;
        char *hijo = malloc(4096);
        if (!hijo) { rc = -1; continue; }
        if (snprintf(hijo, 4096, "%s/%s", ruta, e->d_name)
                >= 4096 ||
            sincronizar_arbol_rec(hijo, profundidad + 1) != 0)
            rc = -1;
        free(hijo);
    }
    closedir(d);
    if (sincronizar_directorio(ruta) != 0) rc = -1;
    return rc;
}
static int sincronizar_arbol(const char *ruta) {
    return sincronizar_arbol_rec(ruta, 0);
}

static pn_constructor_resultado_t etapa_importar_sin_cerrojo(
        void *usuario, const pn_constructor_peticion_t *peticion,
        pn_constructor_contexto_t *ctx, char *error, size_t capacidad) {
    (void)usuario;
    if (!&nximport_keys || !&nximport_write_nup) {
        poner_error(error, capacidad,
                    "El importador de juegos no está enlazado en la app.");
        return PN_CONSTRUCTOR_SIN_BACKEND;
    }
    if (crear_directorios(peticion->directorio_trabajo) != 0 ||
        crear_directorios(peticion->directorio_pack) != 0) {
        poner_error(error, capacidad,
                    "No se pudieron crear las carpetas de trabajo del packer.");
        return PN_FALLO_ETAPA;
    }
    // Limpiar el stop de un cancelar anterior (nximport.h: el
    // llamante limpia al empezar); sin esto, tras cancelar una vez
    // toda importación posterior moría al instante.
    if (pn_constructor_cancelado(ctx)) {
        poner_error(error, capacidad, "Cancelado.");
        return PN_FALLO_ETAPA;
    }
    if (&nximport_cancel) nximport_cancel(0);
    if (peticion->ruta_claves) {
        pn_constructor_progreso(ctx, 0, 0, "comprobando tus claves (prod.keys)");
        if (nximport_keys(peticion->ruta_claves) != 0) {
            char texto[512];
            snprintf(texto, sizeof texto, "prod.keys no vale: %s",
                     error_importador());
            poner_error(error, capacidad, texto);
            return PN_FALLO_ETAPA;
        }
    }
    {
        char fuentes[4096], parcial[4096], anterior[4096];
        snprintf(fuentes, sizeof fuentes, "%s/fuentes",
                 peticion->directorio_trabajo);
        snprintf(parcial, sizeof parcial, "%s.parcial", fuentes);
        snprintf(anterior, sizeof anterior, "%s.anterior", fuentes);
        if (!peticion->ruta_firmware) {
            /* Sin firmware en esta construcción, las fuentes
             * de un firmware anterior no se quedan como si
             * fueran de este build. r273 (08-3): el borrado
             * se ignoraba; si fallaba, las fuentes viejas
             * entraban en el build sin decirlo. */
            if (borrar_directorio(fuentes) != 0 && existe(fuentes))
                pn_constructor_progreso(ctx, 0, 0,
                    "no se pudieron retirar las fuentes del firmware anterior (se sigue; pueden faltar o sobrar glifos)");
            borrar_directorio(parcial);
            borrar_directorio(anterior);
        } else if (!&nximport_firmware_fonts) {
            /* Firmware sin extractor enlazado: las fuentes de
             * un firmware anterior no se quedan como de este. */
            borrar_directorio(fuentes);
            borrar_directorio(parcial);
            borrar_directorio(anterior);
            pn_constructor_progreso(ctx, 0, 0,
                "sin fuentes del firmware (se sigue; faltarán glifos del sistema)");
        } else {
            /* Muerte en el swap anterior: las fuentes apartadas
             * vuelven antes de reextraer; sin esto, si la
             * reextracción fallaba se seguía sin fuentes aunque
             * las buenas seguían en fuentes.anterior. */
            if (!existe(fuentes) && existe(anterior) &&
                !es_enlace(anterior))
                rename(anterior, fuentes);
            else if (existe(fuentes) && existe(anterior))
                borrar_directorio(anterior);
            /* A parcial y swap al final: extraer sobre las
             * fuentes anteriores mezclaba glifos de dos
             * firmwares (los que el nuevo ya no trae se
             * quedaban) y un corte dejaba la mezcla puesta. */
            borrar_directorio(parcial);
            if (es_enlace(fuentes)) {
                /* El enlace se retira como enlace: dejarlo
                 * hacia que el host leyera fuentes de fuera. */
                borrar_directorio(fuentes);
                pn_constructor_progreso(ctx, 0, 0,
                    "sin fuentes del firmware (se sigue; faltarán glifos del sistema)");
            } else if (crear_directorios(parcial) != 0) {
                pn_constructor_progreso(ctx, 0, 0,
                    "sin fuentes del firmware (se sigue; faltarán glifos del sistema)");
            } else {
                pn_constructor_progreso(ctx, 0, 0,
                    "sacando las fuentes de tu firmware");
                // Sin fuentes el juego puede seguir (el host
                // degrada); no es motivo para parar el build.
                if (nximport_firmware_fonts(peticion->ruta_firmware,
                                            parcial) != 0) {
                    borrar_directorio(parcial);
                    pn_constructor_progreso(ctx, 0, 0,
                        "sin fuentes del firmware (se sigue; faltarán glifos del sistema)");
                } else {
                    borrar_directorio(anterior);
                    int apartado = existe(fuentes) &&
                                   rename(fuentes, anterior) == 0;
                    if ((!existe(fuentes) || apartado) &&
                        rename(parcial, fuentes) == 0) {
                        borrar_directorio(anterior);
                    } else {
                        borrar_directorio(parcial);
                        if (apartado && !existe(fuentes))
                            rename(anterior, fuentes);
                    }
                }
            }
        }
    }
    if (pn_constructor_cancelado(ctx)) {
        poner_error(error, capacidad, "Cancelado.");
        return PN_FALLO_ETAPA;
    }
    /* importado/ por enlace: el parcial se borraba/creaba y el
     * directo/.nup se escribía fuera de trabajo (pack_ios solo
     * lo miraba ya en la etapa siguiente). */
    {
        char importado[4096];
        snprintf(importado, sizeof importado, "%s/importado",
                 peticion->directorio_trabajo);
        if (es_enlace(importado) ||
            (existe(importado) && !es_directorio(importado))) {
            poner_error(error, capacidad,
                        "La carpeta de importación no es una "
                        "carpeta de trabajo: vuelve a construir.");
            return PN_FALLO_ETAPA;
        }
    }
    const char *juego = peticion->ruta_juego;
    /* Vacío/truncado a cero antes de claves/fuentes/importador:
     * se intentaba en directo y otra vez a .nup para morir con
     * el motivo del importador, sin decir que el archivo no
     * vale. Una carpeta de volcado sí puede ser el juego. */
    if (!es_directorio(juego)) {
        struct stat st_juego;
        if (stat(juego, &st_juego) != 0 ||
            !S_ISREG(st_juego.st_mode) || st_juego.st_size == 0) {
            poner_error(error, capacidad,
                        "El archivo del juego está vacío, truncado "
                        "o ya no está: vuelve a copiarlo y "
                        "construye de nuevo.");
            return PN_FALLO_ETAPA;
        }
    }
    char efectiva[4096];
    snprintf(efectiva, sizeof efectiva, "%s", juego);
    progreso_import_t progreso = {ctx};
    if (es_directorio(juego)) {
        // Carpeta de dump: se usa tal cual (base/, updates/, dlc/).
    } else if (termina_en(juego, ".nup")) {
        /* Sin verificador enlazado el .nup no se usa a ciegas:
         * el símbolo débil ausente saltaba la verificación
         * entera y el scan parseaba un contenedor sin comprobar. */
        if (!&nximport_verify_nup) {
            poner_error(error, capacidad,
                        "El verificador de .nup no está enlazado "
                        "en la app: no se usa sin comprobar.");
            return PN_CONSTRUCTOR_SIN_BACKEND;
        }
        if (nximport_verify_nup(juego, verificar_entrada,
                                &progreso) != 0) {
            if (pn_constructor_cancelado(ctx)) {
                poner_error(error, capacidad, "Cancelado.");
                return PN_FALLO_ETAPA;
            }
            char texto[512];
            snprintf(texto, sizeof texto, "el .nup no verifica: %s",
                     error_importador());
            poner_error(error, capacidad, texto);
            return PN_FALLO_ETAPA;
        }
    } else if (termina_en(juego, ".nsp") || termina_en(juego, ".xci") ||
               termina_en(juego, ".nsz") || termina_en(juego, ".xcz")) {
        if (!peticion->ruta_claves) {
            poner_error(error, capacidad,
                        "Para importar un NSP/XCI hacen falta tus prod.keys.");
            return PN_FALLO_ETAPA;
        }
        const char *entradas[] = {juego};
        int directo = 0;
        if ((termina_en(juego, ".nsp") || termina_en(juego, ".xci")) &&
            &nximport_extract_exefs) {
            // Modo directo: solo ExeFS, el RomFS se lee donde está
            // (cero gigabytes copiados; el defecto en iOS).
            char salida[4096], parcial[4096], manifiesto[4096];
            char anterior[4096], importado_dir[4096];
            snprintf(salida, sizeof salida, "%s/importado/%s",
                     peticion->directorio_trabajo, peticion->title_id);
            snprintf(parcial, sizeof parcial, "%s.parcial", salida);
            snprintf(anterior, sizeof anterior, "%s.anterior", salida);
            snprintf(importado_dir, sizeof importado_dir,
                     "%s/importado", peticion->directorio_trabajo);
            /* Muerte en el swap anterior: el directo apartado
             * vuelve antes de reextraer, no se pierde. */
            if (!existe(salida) && existe(anterior))
                rename(anterior, salida);
            // A un parcial limpio y con manifiesto comprobado: antes
            // se extraía sobre el directo anterior (restos de otra
            // actualización/DLC) y un éxito sin nsp-direct.tsv se
            // daba por bueno hasta que el scan fallaba sin motivo.
            borrar_directorio(parcial);
            crear_directorios(parcial);
            pn_constructor_progreso(ctx, 0, 0,
                                    "importando en modo directo (sin copiar el RomFS)");
            snprintf(manifiesto, sizeof manifiesto, "%s/nsp-direct.tsv", parcial);
            if (nximport_extract_exefs(parcial, entradas, 1, peticion->title_id,
                                       progreso_import, &progreso) == 0 &&
                existe_no_vacio(manifiesto) && !es_enlace(manifiesto) &&
                sincronizar_arbol(parcial) == 0) {
                /* Apartar, no borrar: morir entre borrar el
                 * directo anterior y renombrar el nuevo dejaba
                 * importado.tsv apuntando a nada. */
                borrar_directorio(anterior);
                int apartado = existe(salida) &&
                               rename(salida, anterior) == 0;
                if ((!existe(salida) || apartado) &&
                    rename(parcial, salida) == 0) {
                    /* El directo ya está puesto y comprobado:
                     * que falle el fsync de la carpeta no lo
                     * deshace ni manda a escribir un .nup de
                     * gigabytes que puede no caber. */
                    sincronizar_directorio(importado_dir);
                    snprintf(efectiva, sizeof efectiva, "%s", salida);
                    directo = 1;
                    borrar_directorio(anterior);
                } else if (apartado && !existe(salida)) {
                    rename(anterior, salida);
                }
            }
            if (!directo) borrar_directorio(parcial);
        }
        if (!directo && pn_constructor_cancelado(ctx)) {
            poner_error(error, capacidad, "Cancelado.");
            return PN_FALLO_ETAPA;
        }
        if (!directo) {
            char salida[4096];
            snprintf(salida, sizeof salida, "%s/importado/%s.nup",
                     peticion->directorio_trabajo, peticion->title_id);
            char padre[4096], parcial[4096];
            directorio_padre(salida, padre, sizeof padre);
            crear_directorios(padre);
            snprintf(parcial, sizeof parcial, "%s.parcial", salida);
            // Siempre de nuevo y a parcial: reutilizar el .nup que
            // existiera dejaba el juego anterior si el archivo
            // cambió, y escribir sobre él lo dejaba a medias si
            // se cancelaba. Un parcial que es carpeta (resto de
            // otra vía) no salía con remove().
            borrar_directorio(parcial);
            /* Sin espacio para el .nup no se empieza: escribirlo
             * a medias llenaba el disco y el error del importador
             * no decía que era el espacio. */
            {
                struct stat st_juego;
                struct statvfs st_libre;
                if (stat(juego, &st_juego) == 0 &&
                    statvfs(peticion->directorio_trabajo,
                            &st_libre) == 0) {
                    unsigned long long libre =
                        (unsigned long long)st_libre.f_bavail *
                        (unsigned long long)st_libre.f_frsize;
                    unsigned long long necesario =
                        (unsigned long long)st_juego.st_size +
                        (512ull << 20);
                    if (libre < necesario) {
                        char texto[512];
                        snprintf(texto, sizeof texto,
                                 "No hay espacio libre para importar "
                                 "el juego: hacen falta unos %llu MB "
                                 "y quedan %llu MB. Libera espacio y "
                                 "vuelve a construir.",
                                 /* Necesario al alza (r236-08.2):
                                  * truncado, «512 y quedan 512»
                                  * parecía que cabía. */
                                 (necesario >> 20) +
                                     (necesario &
                                              ((1ull << 20) - 1)
                                          ? 1 : 0),
                                 libre >> 20);
                        poner_error(error, capacidad, texto);
                        return PN_FALLO_ETAPA;
                    }
                }
            }
            pn_constructor_progreso(ctx, 0, 0, "importando el juego a .nup");
            if (nximport_write_nup(parcial, entradas, 1, peticion->title_id,
                                   progreso_import, &progreso) != 0 ||
                sincronizar_archivo(parcial) != 0 ||
                rename(parcial, salida) != 0) {
                remove(parcial);
                char texto[512];
                snprintf(texto, sizeof texto, "no se pudo importar: %s",
                         error_importador());
                poner_error(error, capacidad, texto);
                return PN_FALLO_ETAPA;
            }
            /* Rename hecho: el .nup nuevo ya está puesto; el
             * fsync de la carpeta es durabilidad, no motivo
             * para decir que la importación falló con el
             * registro viejo apuntando a otra cosa. */
            sincronizar_directorio(padre);
            snprintf(efectiva, sizeof efectiva, "%s", salida);
        }
    } else {
        poner_error(error, capacidad,
                    "No reconozco el archivo del juego: se espera NSP, XCI, "
                    "NSZ, XCZ, un .nup o una carpeta de dump.");
        return PN_FALLO_ETAPA;
    }
    char registro[4096], contenido[8192], efectiva_registro[6144];
    ruta_registro(efectiva, efectiva_registro, sizeof efectiva_registro);
    snprintf(registro, sizeof registro, "%s/importado.tsv",
             peticion->directorio_trabajo);
    snprintf(contenido, sizeof contenido, "ruta\t%s\ntitle_id\t%s\n",
             efectiva_registro, peticion->title_id);
    if (escribir_archivo(registro, contenido) != 0) {
        // Sin registro, la siguiente etapa leía el importado.tsv
        // anterior (otro juego) o el NSP crudo: error veraz.
        poner_error(error, capacidad,
                    "No se pudo guardar el registro de la importación.");
        return PN_FALLO_ETAPA;
    }
    pn_constructor_progreso(ctx, 1, 1, "juego importado");
    return PN_CONSTRUCTOR_OK;
}

static pn_constructor_resultado_t etapa_importar(
        void *usuario, const pn_constructor_peticion_t *peticion,
        pn_constructor_contexto_t *ctx, char *error, size_t capacidad) {
    if (!peticion_valida(peticion, error, capacidad))
        return PN_FALLO_ETAPA;
    char lock[4096];
    snprintf(lock, sizeof lock, "%s/.construccion.lock",
             peticion->directorio_trabajo);
    int fd = tomar_cerrojo(lock, 0);
    if (fd == -2) {
        poner_error(error, capacidad,
                    "Ya hay una construcción en marcha para este "
                    "juego: espera a que termine o cancélala y "
                    "vuelve a construir.");
        return PN_FALLO_ETAPA;
    }
    if (fd < 0) {
        poner_error(error, capacidad,
                    "No se pudo tomar el cerrojo de "
                    "construccion: vuelve a construir.");
        return PN_FALLO_ETAPA;
    }
    pn_constructor_resultado_t rc = etapa_importar_sin_cerrojo(
        usuario, peticion, ctx, error, capacidad);
    close(fd);
    return rc;
}

// ---------------------------------------------------------------- etapas

#define ETAPA_PYTHON(nombre, clave)                                     \
    static pn_constructor_resultado_t nombre(                           \
            void *usuario, const pn_constructor_peticion_t *peticion,   \
            pn_constructor_contexto_t *ctx, char *error,                \
            size_t capacidad) {                                         \
        (void)usuario;                                                  \
        return etapa_python(clave, peticion, ctx, error, capacidad);    \
    }

ETAPA_PYTHON(etapa_kit, "kit")
ETAPA_PYTHON(etapa_reescribir, "reescribir")
ETAPA_PYTHON(etapa_encontrar, "encontrar")
ETAPA_PYTHON(etapa_shaders, "shaders")
ETAPA_PYTHON(etapa_terminar, "terminar")

static void pn_packer_registrar_una_vez(void) {
    static const pn_constructor_backend_t backend = {
        .comprobar_kit = etapa_kit,
        .importar = etapa_importar,
        .reescribir = etapa_reescribir,
        .encontrar = etapa_encontrar,
        .shaders = etapa_shaders,
        .terminar = etapa_terminar,
        .usuario = NULL,
    };
    pn_constructor_registrar_backend(&backend);
}

/* Idempotente de verdad, como dice la cabecera: el constructor
 * al cargar y una llamada explícita de Swift/diagnóstico no
 * deben registrar dos veces ni pisar un backend que otro
 * hubiera registrado entre medias. */
void pn_packer_registrar(void) {
    static pthread_once_t una_vez = PTHREAD_ONCE_INIT;
    pthread_once(&una_vez, pn_packer_registrar_una_vez);
}

__attribute__((constructor)) static void pn_packer_al_cargar(void) {
    pn_packer_registrar();
}

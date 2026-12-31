/* Arranque real del host en iOS: ver ArranqueHost.h.
 *
 * Equivalente fundido de dm/ios/Sources/main.m de nxnative (boot_env +
 * front_ios_boot + hilo de pila grande) y de GameActivity.start() +
 * nxlaunch.c de Peanuts Android (env en orden con rutas protegidas,
 * log, cwd, un juego por proceso). GPL-3.0 como el conjunto.
 *
 * También aporta las definiciones fuertes de front_ios_boot /
 * front_ios_boot_ok / front_ios_boot_message que front_ios.m espera
 * de su main.m; las débiles de front_adaptador.m (boot_ok = 0, «ningún
 * juego montado aún») quedan desplazadas por estas en cuanto este
 * archivo entra en el enlace, que es justo el cableado que faltaba.
 * front_ios_device_check sigue siendo la débil del adaptador (NULL =
 * compatible) salvo que VentanaJuego.swift aporte la suya con @_cdecl
 * (chequeo BC real, como main.m); front_ios_hud_enabled_from_saved_
 * choice sigue débil en false: no hay elección guardada de HUD en la
 * biblioteca, DM_METAL_HUD del env.txt manda vía front_hud_env().
 */
#include "ArranqueHost.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/resource.h>  /* RLIMIT_NOFILE: subirlo antes de la precarga */
#include <sys/stat.h>
#include <time.h>   /* nanosleep/struct timespec de hilo_host: en Darwin
                     * ningún otro header de aquí lo declara (pthread/
                     * signal solo traen el tipo) y la declaración
                     * implícita es error con clang de Xcode */
#include <unistd.h>

#include "../apple/gfx/nvn/dmsh_chain.h"   /* DMSH_CHAIN: la librería que nvn_mtl.m busca bajo DM_MSL_DIR/b-<cadena> */

extern char **environ;

/* Símbolos del motor/front que este arranque conecta de verdad.
 * Declarados a mano: incluir front.h aquí chocaría con el front.h de
 * Peanuts (mismo problema que documenta front_adaptador.m). */
int peanuts_host_main(int argc, char **argv);   /* host/main.c con -Dmain=peanuts_host_main */
void dm_host_preload_start(int argc, char **argv); /* host/main.c; front.h */
void dm_host_preload_wait(void);                   /* host/main.c: join idempotente (r20) */
void *front_ios_root(void);                     /* front_ios.m: DmRootVC */
void front_ios_focus_event(int evento);         /* front_ios.m */
void front_ios_audio_session(void);             /* front_ios.m */
int front_screen_max_fps(void);                 /* front_ios.m */
void dm_host_shutdown(const char *why);         /* host/hle_lifecycle.c */

static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static pn_arranque_estado_t g_estado = PN_ARRANQUE_SIN_PREPARAR;
static char g_mensaje[512];
static char *g_argv[3];          /* {"peanuts", <pack>, NULL} */
static int g_codigo_salida;
static int g_ultimo_foco = -1;
static _Atomic int g_hilo_lanzado;
static _Atomic int g_preparando;   /* una preparación a la vez: dos llamadas
                                    * concurrentes pasaban ambas el chequeo de
                                    * estado y precargaban dos veces */
static char *g_pack_precargado;    /* pack cuya precarga ya corre/corrió:
                                    * un reintento con otro pack moría en
                                    * peanuts_host_main («arguments differ»)
                                    * en vez de rechazarse aquí */

static void escribir_error(char *error, size_t capacidad, const char *texto) {
    if (error == NULL || capacidad == 0) return;
    size_t n = strlen(texto);
    if (n >= capacidad) n = capacidad - 1;
    memcpy(error, texto, n);
    error[n] = '\0';
}

static pn_arranque_resultado_t rechazar(pn_arranque_resultado_t codigo,
                                        const char *motivo,
                                        char *error, size_t capacidad) {
    pthread_mutex_lock(&g_mu);
    if (g_estado == PN_ARRANQUE_SIN_PREPARAR) g_estado = PN_ARRANQUE_ERROR;
    /* Con un juego preparado/en marcha el mensaje es suyo: un rechazo
     * posterior no debe convertirse en el aviso de front_ios. */
    if (g_estado == PN_ARRANQUE_ERROR)
        snprintf(g_mensaje, sizeof g_mensaje, "%s", motivo);
    pthread_mutex_unlock(&g_mu);
    fprintf(stderr, "[arranque] rechazado: %s\n", motivo);
    escribir_error(error, capacidad, motivo);
    return codigo;
}

static int vacio(const char *s) { return s == NULL || s[0] == '\0'; }

/* mkdir -p de una ruta absoluta o relativa, sin tocar lo que ya hay. */
static int crear_directorio(const char *ruta) {
    if (vacio(ruta)) return 0;
    char *copia = strdup(ruta);
    if (!copia) return -1;
    int rc = 0;
    for (char *p = copia + 1; *p; p++) {
        if (*p != '/') continue;
        *p = '\0';
        if (mkdir(copia, 0777) != 0 && errno != EEXIST) rc = -1;
        /* EEXIST no basta: si el componente es un archivo, mkdir lo
         * acepta y el env acababa apuntando a un archivo como carpeta,
         * con el fallo lejos y sin motivo. */
        if (!rc) { struct stat st; if (stat(copia, &st) != 0 || !S_ISDIR(st.st_mode)) rc = -1; }
        *p = '/';
        if (rc) break;
    }
    if (!rc && mkdir(copia, 0777) != 0 && errno != EEXIST) rc = -1;
    if (!rc) { struct stat st; if (stat(copia, &st) != 0 || !S_ISDIR(st.st_mode)) rc = -1; }
    free(copia);
    return rc;
}

static int es_directorio(const char *ruta) {
    struct stat st;
    return !vacio(ruta) && stat(ruta, &st) == 0 && S_ISDIR(st.st_mode);
}

/* r200 (01-7): el pack propio enlazado se rechaza en Swift
 * (packSinEnlaces) pero el hermano se descubria con stat, que
 * sigue enlaces: una carpeta packs/<titleID> enlazada a otra
 * parte emitia su fila DM_PROGRAMS como libreria hermana. */
static int es_enlace(const char *ruta) {
    struct stat st;
    return !vacio(ruta) && lstat(ruta, &st) == 0 && S_ISLNK(st.st_mode);
}

static int es_archivo_no_vacio(const char *ruta) {
    struct stat st;
    return !vacio(ruta) && stat(ruta, &st) == 0 && S_ISREG(st.st_mode) && st.st_size > 0;
}

/* ¿Hay módulos reescritos en el pack? El loader lee
 * <pack>/<módulo>.patched.bin (loader.c map_image), o la subcarpeta
 * de la variante (<pack>/<variante>/main.patched.bin, variant_dir).
 * Sin main no hay juego: mejor decirlo en español aquí que morir en
 * die() dentro de la precarga. */
static int pack_tiene_main(const pn_arranque_params_t *p) {
    char ruta[1024];
    /* r201 (01-5): es_archivo_no_vacio sigue enlaces (stat): un
     * main.patched.bin enlazado fuera del pack contaba como main
     * del pack, contra archivoEnPack/packSinEnlaces de Swift,
     * que rechazan todo enlace dentro del pack. */
    if (snprintf(ruta, sizeof ruta, "%s/main.patched.bin", p->directorio_pack)
            < (int)sizeof ruta && !es_enlace(ruta) &&
        es_archivo_no_vacio(ruta))
        return 1;
    /* Un pack.tsv por sí solo no contiene código. Si solo hay main
     * en una variante, tiene que ser la elegida por el launcher. */
    const char *prefijo = "DM_PATCH_VARIANT=";
    const char *v = NULL;
    size_t largo = 0;
    for (const char *l = p->env_txt; l && *l;) {
        const char *fin = l + strcspn(l, "\n");
        l += strspn(l, " \t\r");
        if (!strncmp(l, prefijo, strlen(prefijo))) {
            v = l + strlen(prefijo);
            /* r200 (01-4): env_view del loader recorta
             * tambien la cabeza del valor; sin esto un
             * «DM_PATCH_VARIANT= 60» con main solo en la
             * variante se rechazaba como pack danado
             * aunque el loader la habria cargado. */
            while (v < fin && strchr(" \t\r", *v)) v++;
            largo = (size_t)(fin - v);
            while (largo && strchr(" \t\r", v[largo - 1])) largo--;
        }
        l = *fin ? fin + 1 : NULL;
    }
    if (!v || !largo || largo > 64 || memchr(v, '/', largo) || memchr(v, '.', largo))
        return 0;
    /* r201 (01-5): la carpeta de la variante y su main, igual. */
    char carpeta[1024];
    if (snprintf(carpeta, sizeof carpeta, "%s/%.*s",
                 p->directorio_pack, (int)largo, v) >= (int)sizeof carpeta ||
        es_enlace(carpeta))
        return 0;
    return snprintf(ruta, sizeof ruta, "%s/%.*s/main.patched.bin",
                    p->directorio_pack, (int)largo, v) < (int)sizeof ruta &&
           !es_enlace(ruta) && es_archivo_no_vacio(ruta);
}

/* Rutas que solo pone el launcher: el env.txt del jugador no las pisa
 * (GameActivity.PROTECTED, más las del perfil/shaders/claves que en
 * iOS también son del launcher porque apuntan a archivos del pack y
 * del contenedor). Las claves online tampoco vienen de un archivo:
 * son del launcher o de nadie (nxlaunch.c drop_online_env). */
static int clave_protegida(const char *clave) {
    static const char *const protegidas[] = {
        "DM_SAVE", "DM_ROMFS", "DM_TEMP", "DM_ROOT", "DM_AOC_DIR",
        "DM_GUEST_VULKAN", "HOME",
        "DM_PROFILE_PATH", "DM_PROFILE_SEED", "DM_PROFILE_PAIRS",
        "DM_PROFILE_PROGRAMS", "DM_PROFILE_MANIFEST",
        "DM_NX_KEYS", "DM_MSL_DIR", "DM_NVN_SHMAP", "PN_SPV_DIR",
        /* DM_FONT_DIR no: en el original la línea del jugador gana a
         * la del launcher (GameFonts/GameActivity), y es su vía para
         * poner sus fuentes compartidas. */
        "TMPDIR",
    };
    for (size_t i = 0; i < sizeof protegidas / sizeof *protegidas; i++)
        if (strcmp(clave, protegidas[i]) == 0) return 1;
    return 0;
}

static int clave_online(const char *clave) {
    return strncmp(clave, "PN_ONLINE", 9) == 0 ||
           strncmp(clave, "PN_NEXTENDO_", 12) == 0;
}

/* El registro local tampoco necesita nombres ni IDs de cuenta.
 * r200 (01-2): DM_COOP_JOIN/DM_COOP_RELAY (IP de union y relay),
 * DM_LAN_PEERS (IP de los peers) y DM_SW2_HOST (MAC Bluetooth del
 * anfitrion) se registraban en claro; la redaccion de la hoja de
 * compartir (PuenteMotor) ya los ocultaba, el archivo no. */
static void registrar_env(const char *clave, const char *valor) {
    if (clave_online(clave) || !strcmp(clave, "DM_USERS") ||
        !strcmp(clave, "DM_UID") || !strcmp(clave, "DM_USER") ||
        !strcmp(clave, "DM_COOP_ROOM") ||
        !strcmp(clave, "DM_COOP_JOIN") ||
        !strcmp(clave, "DM_COOP_RELAY") ||
        !strcmp(clave, "DM_LAN_PEERS") ||
        /* r202 (01-1): DM_COOP=join:<IP> se registraba en
         * claro en el archivo; la hoja de compartir ya lo
         * ocultaba (PuenteMotor), el log no. */
        !strcmp(clave, "DM_COOP") ||
        !strcmp(clave, "DM_SW2_HOST"))
        fprintf(stderr, "[arranque] env %s=(oculto)\n", clave);
    else
        fprintf(stderr, "[arranque] env %s=%s\n", clave, valor);
}

/* r204 (01-9): devolvia void y preparar seguia aunque una ruta
 * del launcher no entrara en el entorno: la precarga moria despues
 * (die() sin DM_PROFILE_PATH/DM_ROMFS) en vez de rechazarse aqui
 * en espanol, que es para lo que valida preparar_interno. */
static int fijar_env(const char *clave, const char *valor) {
    if (vacio(valor)) return 1;
    if (setenv(clave, valor, 1) != 0) {
        fprintf(stderr, "[arranque] aviso: no se pudo fijar %s (%s)\n",
                clave, strerror(errno));
        return 0;
    }
    registrar_env(clave, valor);
    return 1;
}

/* Rutas DM_* del launcher: si esta preparación no trae valor, se
 * limpia el que dejara un intento anterior en ERROR. Sin esto, un
 * reintento sin claves/mapa heredaba las rutas del juego anterior
 * (environ residual declarado en la pasada 73). HOME/TMPDIR no van
 * por aquí: sin valor manda el del contenedor. */
static int fijar_env_launcher(const char *clave, const char *valor) {
    if (vacio(valor)) return unsetenv(clave) == 0;
    return fijar_env(clave, valor);
}

/* DM_PROFILE_PROGRAMS: el consumidor del original es el preparing
 * step Vulkan (vka_pso.c pcl_open/plearn_parse/prog_parts: exige
 * vertex, rechaza compute, compila las partes con el estado del
 * registro). r28: el consumidor Metal (nvn_mtl.m, profile_programs.h)
 * toma de cada registro el par vertex/pixel de estado base y lo
 * suma a los pares del prebuild de bases; el resto de estados
 * (fs_variant/alpha/a2c/samples/clamp/poly/vin/tex, geometry/tess/
 * mesh/compute) no tiene equivalencia en la base sin especializar y
 * queda para los draws, dicho en su log. Aquí se valida el formato
 * exacto del original antes de fijar la ruta: PNTPGRP3 (cabecera de
 * 16 bytes, rec_size 144, resto múltiplo de 144) o legacy (múltiplo
 * de 64, sin magic V3). Inválido o ilegible: [RED], no se fija y el
 * arranque sigue (es opcional). */
static void fijar_programas_perfil(const char *ruta) {
    /* r244 (01-2): unsetenv sin mirar: si fallaba y la ruta nueva
     * era vacia/invalida, el programs.bin del intento anterior
     * seguia en el entorno pese al log de «no se fija». */
    if (unsetenv("DM_PROFILE_PROGRAMS") != 0)
        fprintf(stderr, "[arranque] [RED] no se pudo tirar el "
                        "DM_PROFILE_PROGRAMS anterior: si no entra "
                        "una ruta valida seguira el anterior\n");
    if (vacio(ruta)) return;
    int fd = open(ruta, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    /* r28: st sin inicializar si open/fstat fallaba, y la condición
     * de abajo leía st.st_size igual: UB en la ruta de error. */
    struct stat st = {0};
    unsigned char cab[16] = {0};
    ssize_t leido = -1;
    if (fd >= 0 && fstat(fd, &st) == 0 && S_ISREG(st.st_mode) &&
        st.st_size > 0) {
        size_t quiere = st.st_size < (off_t)sizeof cab
                            ? (size_t)st.st_size : sizeof cab;
        size_t hecho = 0;
        while (hecho < quiere) {
            ssize_t k = read(fd, cab + hecho, quiere - hecho);
            if (k < 0 && errno == EINTR) continue;
            if (k <= 0) break;
            hecho += (size_t)k;
        }
        leido = hecho == quiere ? (ssize_t)hecho : -1;
    }
    if (fd >= 0) close(fd);
    unsigned long long registros = 0;
    int v3 = leido >= 8 && !memcmp(cab, "PNTPGRP3", 8);
    /* r241 (04-1): r239 enseno al consumidor (pn_pp_shape) que un
     * PNTPGRP4 no es legacy, pero este validador seguia fijando su
     * ruta como legacy valido si el largo era multiplo de 64 y el
     * prebuild lo rechazaba entero en silencio. Magic de la familia
     * que no es el 3: no se fija, como alli. */
    int familia = leido >= 8 && !memcmp(cab, "PNTPGRP", 7);
    if (leido >= 0 && v3 && st.st_size >= 16) {
        unsigned long long rec = 0;
        for (int i = 7; i >= 0; i--) rec = (rec << 8) | cab[8 + i];
        if (rec == 144 && ((st.st_size - 16) % 144) == 0)
            registros = (unsigned long long)(st.st_size - 16) / 144;
    } else if (leido >= 0 && !familia && (st.st_size % 64) == 0) {   /* r241 (04-1) */
        registros = (unsigned long long)st.st_size / 64;
    }
    /* r29: el consumidor Metal rechaza entero lo que pasa de
     * 32 MiB (memoria LiveContainer); decirlo aquí y no fijar la
     * ruta, en vez de fijarla para que el prebuild la rechace. */
    if (st.st_size > (32 << 20)) {
        fprintf(stderr, "[arranque] [RED] programs.bin (%s) pasa de "
                        "32 MiB: DM_PROFILE_PROGRAMS no se fija\n", ruta);
        return;
    }
    if (!registros && !(v3 && st.st_size == 16)) {
        fprintf(stderr, "[arranque] [RED] programs.bin (%s) no es "
                        "PNTPGRP3 (cabecera 16 + registros de 144) ni "
                        "legacy (registros de 64): DM_PROFILE_PROGRAMS "
                        "no se fija\n", ruta);
        return;
    }
    /* r205 (01-5): fijar_env podía fallar y el log daba la ruta
     * por fijada; sin entrar en el entorno no hay prebuild. */
    if (!fijar_env("DM_PROFILE_PROGRAMS", ruta)) {
        fprintf(stderr, "[arranque] [RED] programs.bin válido pero "
                        "DM_PROFILE_PROGRAMS no entró en el entorno\n");
        return;
    }
    fprintf(stderr, "[arranque] programs.bin válido (%s, %llu "
                    "programas); el prebuild Metal suma sus pares "
                    "vertex/pixel de estado base y deja el resto de "
                    "estados para los draws\n",
            v3 ? "PNTPGRP3" : "legacy", registros);
}

/* Residual entre reintentos (estado ERROR permite preparar de nuevo):
 * las claves que el env.txt de un intento fijó se recuerdan y se tiran
 * antes de aplicar el siguiente, o un título reintentado sin esa línea
 * heredaba el ajuste del intento anterior (DM_FPS_LIMIT, DM_PRESENT_HZ
 * y cualquier DM_* del perfil fusionado). Igual HOME/TMPDIR/cwd: sin
 * valor en el reintento manda el original del proceso, no el del
 * intento en ERROR. */
static char **g_env_claves;
static size_t g_env_n, g_env_cap;
static void registrar_clave_env(const char *clave) {
    for (size_t i = 0; i < g_env_n; i++)
        if (!strcmp(g_env_claves[i], clave)) return;
    if (g_env_n == g_env_cap) {
        size_t cap = g_env_cap ? g_env_cap * 2 : 32;
        char **nuevo = realloc(g_env_claves, cap * sizeof *nuevo);
        /* r205 (01-3): sin memoria la clave quedaba fijada pero
         * fuera de la lista de residuales, y un reintento la
         * heredaba en silencio. */
        if (!nuevo) {
            fprintf(stderr, "[arranque] [RED] sin memoria para "
                            "recordar la clave %s: un reintento "
                            "podría heredarla\n", clave);
            return;
        }
        g_env_claves = nuevo; g_env_cap = cap;
    }
    char *copia = strdup(clave);
    if (copia) g_env_claves[g_env_n++] = copia;
    else fprintf(stderr, "[arranque] [RED] sin memoria para "
                         "recordar la clave %s: un reintento "
                         "podría heredarla\n", clave); /* r205 (01-3) */
}
static void tirar_env_txt_previo(void) {
    /* r244 (01-2): la clave cuyo unsetenv fallaba se liberaba y
     * salia de la lista: el reintento la heredaba sin rastro.
     * Se conserva para reintentarlo y se dice. */
    size_t quedan = 0;
    for (size_t i = 0; i < g_env_n; i++) {
        if (unsetenv(g_env_claves[i]) == 0) free(g_env_claves[i]);
        else {
            fprintf(stderr, "[arranque] [RED] no se pudo tirar %s "
                            "del intento anterior\n", g_env_claves[i]);
            g_env_claves[quedan++] = g_env_claves[i];
        }
    }
    g_env_n = quedan;
}
static char *g_home_original, *g_tmp_original, *g_cwd_original;
static int g_originales_capturados;
/* r205 (01-1): strdup fallido dejaba el original a NULL, igual que
 * ausente, y restaurar hacia unsetenv(HOME/TMPDIR) del contenedor
 * en el reintento sin valor. Capturado y ausente son cosas
 * distintas: si no se pudo capturar, no se toca. */
static int g_home_capturado, g_tmp_capturado;
static void capturar_originales(void) {
    if (g_originales_capturados) return;
    g_originales_capturados = 1;
    const char *home = getenv("HOME"), *tmp = getenv("TMPDIR");
    g_home_original = home ? strdup(home) : NULL;
    g_home_capturado = !home || g_home_original != NULL;
    g_tmp_original = tmp ? strdup(tmp) : NULL;
    g_tmp_capturado = !tmp || g_tmp_original != NULL;
    g_cwd_original = getcwd(NULL, 0);
}
static void restaurar_env_original(const char *clave, const char *valor,
                                   int capturado) {
    if (!capturado) return;   /* r205 (01-1) */
    /* r244 (01-2): restaurar sin mirar dejaba el HOME/TMPDIR del
     * intento en ERROR como si fuera el del contenedor. */
    if ((valor ? setenv(clave, valor, 1) : unsetenv(clave)) != 0)
        fprintf(stderr, "[arranque] [RED] no se pudo restaurar %s "
                        "original (%s)\n", clave, strerror(errno));
}

/* Las claves online que el proceso ya traiga se tiran antes de
 * aplicar las nuestras: solo las del launcher valen (nxlaunch.c). */
static void tirar_env_online_previo(void) {
    for (int encontrado = 1; encontrado;) {
        encontrado = 0;
        for (char **e = environ; e && *e; e++) {
            if (!clave_online(*e)) continue;
            const char *eq = strchr(*e, '=');
            size_t n = eq ? (size_t)(eq - *e) : strlen(*e);
            char *clave = strndup(*e, n);
            /* r205 (01-4): sin memoria se dejaban las claves
             * online previas sin decirlo. */
            if (!clave) {
                fprintf(stderr, "[arranque] [RED] sin memoria para "
                                "tirar las claves online previas\n");
                return;
            }
            fprintf(stderr, "[arranque] env %s ya estaba en el proceso: "
                            "tirado (las claves online son del launcher)\n", clave);
            int rc = unsetenv(clave);
            free(clave);
            if (rc) {   /* r205 (01-4) */
                fprintf(stderr, "[arranque] [RED] no se pudo tirar "
                                "una clave online previa\n");
                return;
            }
            encontrado = 1;
            break;   /* unsetenv mueve environ: buscar de nuevo */
        }
    }
}

/* env.txt del jugador: KEY=VALUE por línea, # comenta, la última
 * gana (setenv con overwrite, como nxlaunch.c). Protegidas y online
 * se saltan con nota en el log, nunca en silencio. */
static void aplicar_env_txt(const char *env_txt) {
    if (vacio(env_txt)) return;
    char *copia = strdup(env_txt);
    /* r205 (01-2): sin memoria no se aplicaba ningún ajuste del
     * jugador y nada lo decía. */
    if (!copia) {
        fprintf(stderr, "[arranque] [RED] sin memoria para aplicar "
                        "el env.txt: ningún ajuste entra\n");
        return;
    }
    /* r204 (01-5): separador CR suelto (editor viejo) pegaba todas
     * las lineas en una y solo entraba la primera clave, con el
     * resto dentro de su valor; pack.tsv ya parte por CR (r203). */
    for (char *q = copia; *q; q++) if (*q == '\r') *q = '\n';
    char *save = NULL;
    for (char *linea = strtok_r(copia, "\n", &save); linea;
         linea = strtok_r(NULL, "\n", &save)) {
        while (*linea == ' ' || *linea == '\t' || *linea == '\r') linea++;
        size_t n = strlen(linea);
        while (n && (linea[n - 1] == '\r' || linea[n - 1] == ' ' || linea[n - 1] == '\t'))
            linea[--n] = '\0';
        if (!*linea || *linea == '#') continue;
        char *eq = strchr(linea, '=');
        if (!eq || eq == linea) {
            /* r201 (01-2): la linea entera iba al log, que se
             * comparte: una linea sin = puede ser un token o un
             * codigo pegado por error y la redaccion de Swift
             * solo cubre patrones conocidos. Sin eco. */
            fprintf(stderr, "[arranque] env.txt: línea sin KEY=VALUE, saltada\n");
            continue;
        }
        *eq = '\0';
        const char *clave = linea, *valor = eq + 1;
        /* Clave con espacios u otros caracteres: setenv fallaba y el
         * log la daba por fijada. Se salta con nota, como el resto. */
        int clave_ok = 1;
        for (const char *c = clave; *c; c++)
            if (!((*c >= 'A' && *c <= 'Z') || (*c >= 'a' && *c <= 'z') ||
                  (*c >= '0' && *c <= '9') || *c == '_'))
                clave_ok = 0;
        if (!clave_ok) {
            /* r201 (01-2): la clave invalida, igual: puede
             * llevar el dato sensible delante del =. */
            fprintf(stderr, "[arranque] env.txt: clave no válida, saltada\n");
            continue;
        }
        if (clave_online(clave)) {
            fprintf(stderr, "[arranque] env.txt: %s no se toma de un archivo "
                            "(las claves online son del launcher)\n", clave);
            continue;
        }
        if (clave_protegida(clave)) {
            fprintf(stderr, "[arranque] env.txt: %s lo pone el launcher, "
                            "la línea del jugador no lo pisa\n", clave);
            continue;
        }
        /* Valor vacío = quitar la clave (r21), como el "env KEY=" de
         * DM_CTL (front_adaptador.c): setenv a "" dejaba la clave
         * puesta para los lectores que miran NULL (DM_FORCE_STRICT=,
         * DM_NVN_CAPTURE= encendían lo que el jugador apagaba),
         * bloqueaba los respaldos guardados (DM_USER, DM_SAVE_SYNC,
         * DM_LAN_PEERS: solo se aplican sin la clave) y convertía
         * DM_OPMODE=/DM_PRESENT_HZ= en handheld/0 Hz en vez de
         * volver al perfil/defecto. Así KEY= borra la línea previa
         * de los ajustes amables, que es lo que el jugador busca. */
        if (!*valor) {
            /* r244 (01-2): KEY= daba por quitada la clave aunque
             * unsetenv fallara, al reves que la rama setenv. */
            int quitada = unsetenv(clave) == 0;
            registrar_clave_env(clave);
            if (quitada)
                fprintf(stderr, "[arranque] env %s=(quitado)\n", clave);
            else
                fprintf(stderr, "[arranque] [RED] env.txt: no se "
                                "pudo quitar %s (%s)\n",
                        clave, strerror(errno));
            continue;
        }
        if (setenv(clave, valor, 1) != 0) {
            fprintf(stderr, "[arranque] env.txt: no se pudo fijar %s (%s)\n",
                    clave, strerror(errno));
            continue;
        }
        registrar_clave_env(clave);
        registrar_env(clave, valor);
    }
    free(copia);
}

/* ---------- pack.tsv: romfs_program y librería de shaders (r22) ----------
 *
 * Hasta r21 nadie en iOS leía las filas romfs_program que el packer
 * escribe (r21 packer, pasada 26): el host monta por índice con
 * DM_ROMFS_PROGRAM_<n> (hle_fs.c MountRomIdx) y sin emisor un juego
 * de programa N≠0 (Kingdom Hearts y hermanas) recibía
 * «target not found» al montar el RomFS del programa 0, o montaba el
 * suyo en su lugar por el fallback de índice 0. El lector va aquí,
 * en el motor, porque es quien ya fija DM_ROMFS y conoce el pack:
 * Swift no tiene que aprender otra fila y el env.txt del jugador,
 * aplicado después, sigue ganando si fija DM_ROMFS_PROGRAM_<n> a mano
 * (interruptor documentado, no protegido, como en Android).
 *
 * Contrato de las filas (pack_android.py --program / pack_ios.py):
 *   program<TAB><n>            n>0: este pack es el programa n
 *   romfs<TAB><spec>           el RomFS propio, relativo al volcado
 *   romfs_program<TAB><i><TAB><spec>   el RomFS del programa i
 * El original escribe dos filas (0 = «conorig», el RomFS del
 * programa 0, y n = el propio); pack_ios escribe hoy solo la de n.
 * Sin fila 0 se deriva el conorig del layout del volcado a partir
 * del DM_ROMFS ya resuelto por Swift (program/<n>/romfs,
 * program<n>/romfs, switch2/…, y el base si el propio vive en una
 * actualización), siempre comprobando que existe: derivar a ciegas
 * montaría otro juego. Si no se encuentra se dice en [RED] y no se
 * fija nada: MountRom(0) cae a DM_ROMFS, que es el comportamiento
 * anterior, pero ya no en silencio. */

#define PN_PROGRAMAS_MAX 16

typedef struct {
    int programa;                    /* fila program; 0 = aplicación */
    int tiene_programa;              /* hay fila program, aunque valga 0 */
    char aplicacion[32];             /* fila application: title ID base */
    int tiene_shaders;               /* fila shaders (librería NVN) */
    char shaders_rel[512];           /* fila shaders: ruta relativa al pack */
    char msl_rel[512];               /* fila msl: msl/b-<cadena host> */
    char cadena[64];                 /* fila chain: cadena SPIR-V del packer */
    char destino[32], titulo[64];   /* filas target/title_id */
    int invalido;                    /* una fila simple no cabía (r27) */
    char romfs_fila[1024];           /* fila romfs, "" si no hay */
    int n_filas;
    int indice[PN_PROGRAMAS_MAX];
    char spec[PN_PROGRAMAS_MAX][1024];
} pn_pack_tsv_t;

static void recortar(char *s) {
    /* r202 (01-10): trim() de Java (<= 0x20), como
     * filasPackTSV/recortarJava de Swift y Pack.read del
     * original; recortar solo espacio/tab/CR dejaba un
     * VT/FF/control pegado a clave o valor que Swift si
     * casaba y el host rechazaba o perdia la fila. */
    size_t inicio = 0;
    while (s[inicio] && (unsigned char)s[inicio] <= 0x20) inicio++;
    if (inicio) memmove(s, s + inicio, strlen(s + inicio) + 1);
    size_t n = strlen(s);
    while (n && (unsigned char)s[n - 1] <= 0x20) s[--n] = '\0';
}

/* r27: snprintf truncaba en silencio las filas simples: un target
 * «ios» + relleno, un title_id con el prefijo correcto o una cadena
 * spv-<12 hex> + basura pasaban la comparación con el prefijo que
 * cabía. Lo que no cabe no se copia a medias: se dice, el campo
 * queda vacío y el pack queda marcado inválido. */
static void copiar_fila_pack(pn_pack_tsv_t *out, char *campo, size_t cap,
                             const char *clave, const char *valor) {
    if (strlen(valor) >= cap) {
        fprintf(stderr, "[arranque] [RED] pack.tsv: fila %s demasiado "
                        "larga (%zu bytes), no se trunca: pack no "
                        "válido\n", clave, strlen(valor));
        campo[0] = '\0';
        out->invalido = 1;
        return;
    }
    snprintf(campo, cap, "%s", valor);
}

/* pack.tsv acotado (1 MiB, como los lectores Swift): vive en
 * Documents visible y un FIFO o un archivo enorme no debe colgar ni
 * tumbar el arranque. El packer publica este archivo al terminar. */
static int leer_pack_tsv(const char *pack, pn_pack_tsv_t *out) {
    memset(out, 0, sizeof *out);
    char ruta[1200];
    if (snprintf(ruta, sizeof ruta, "%s/pack.tsv", pack) >= (int)sizeof ruta)
        return 0;
    int fd = open(ruta, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return 0;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) ||
        st.st_size <= 0 || st.st_size > (1 << 20)) { close(fd); return 0; }
    char *texto = malloc((size_t)st.st_size + 1);
    if (!texto) { close(fd); return 0; }
    size_t leido = 0;
    while (leido < (size_t)st.st_size) {
        ssize_t k = read(fd, texto + leido, (size_t)st.st_size - leido);
        if (k < 0 && errno == EINTR) continue;
        if (k <= 0) break;
        leido += (size_t)k;
    }
    close(fd);
    if (leido != (size_t)st.st_size || memchr(texto, 0, leido)) {
        free(texto);
        return 0;
    }
    texto[leido] = '\0';
    /* r203 (01-9): Pack.read del original (BufferedReader)
     * parte tambien por CR suelto y Swift lineasFisicas
     * igual; strtok solo por LF pegaba dos filas CR en
     * una («target\tios\rromfs\t/x» = destino invalido)
     * y el host rechazaba un pack que Swift daba listo. */
    for (size_t i = 0; i < leido; i++)
        if (texto[i] == '\r') texto[i] = '\n';
    char *save = NULL;
    /* r26: las filas simples duplicadas pisaban en silencio (la clase
     * que r25 cerró en program/romfs_program): target android y luego
     * ios aceptaba el pack, y un shaders vacío tras el válido apagaba
     * tiene_shaders y con él el chequeo de shader_map.tsv y
     * PN_SPV_DIR. Manda la primera, como romfs, y se dice. */
    int visto_destino = 0, visto_titulo = 0, visto_aplicacion = 0,
        visto_shaders = 0, visto_msl = 0, visto_cadena = 0, visto_romfs = 0;
    for (char *linea = strtok_r(texto, "\n", &save); linea;
         linea = strtok_r(NULL, "\n", &save)) {
        /* El separador es el primero de tab/= : con tab primero un
         * romfs_program=1\t<spec> quedaba con clave
         * "romfs_program=1" y la fila se perdía en silencio. */
        char *tab = strchr(linea, '\t');
        char *igual = strchr(linea, '=');
        if (igual && (!tab || igual < tab)) tab = igual;
        if (!tab) continue;
        *tab = '\0';
        char *clave = linea, *valor = tab + 1;
        recortar(clave); recortar(valor);
        /* r200 (01-6): Swift lee las claves sin caja
         * (filasPackTSV lowercased) y los valores target/
         * title_id ya se comparan con strcasecmp; con
         * strcmp un pack de fuera con «Romfs»/«Target»
         * montaba en Swift pero el host lo rechazaba como
         * danado o perdia programa/shaders. */
        if (!strcasecmp(clave, "target")) {
            if (visto_destino) {
                fprintf(stderr, "[arranque] [RED] pack.tsv: fila target "
                                "duplicada (%s), manda la primera\n", valor);
                continue;
            }
            visto_destino = 1;
            copiar_fila_pack(out, out->destino, sizeof out->destino, clave, valor);
        } else if (!strcasecmp(clave, "title_id")) {
            if (visto_titulo) {
                fprintf(stderr, "[arranque] [RED] pack.tsv: fila title_id "
                                "duplicada (%s), manda la primera\n", valor);
                continue;
            }
            visto_titulo = 1;
            copiar_fila_pack(out, out->titulo, sizeof out->titulo, clave, valor);
        } else if (!strcasecmp(clave, "program")) {
            char *fin = NULL;
            long v = strtol(valor, &fin, 10);
            /* r25: una fila program inválida se ignoraba en silencio y
             * el pack pasaba por programa 0 (sin RomFS de hermanos ni
             * descubrimiento por su índice); una duplicada distinta
             * pisaba la primera. Se dice y manda la primera válida. */
            if (!fin || fin == valor || *fin != '\0' || v < 0 || v > 255) {
                fprintf(stderr, "[arranque] [RED] pack.tsv: fila program "
                                "no válida (%s), saltada\n", valor);
            } else if (out->tiene_programa && out->programa != (int)v) {
                fprintf(stderr, "[arranque] [RED] pack.tsv: fila program "
                                "duplicada (%d y %ld): manda la primera\n",
                        out->programa, v);
            } else {
                out->programa = (int)v;
                out->tiene_programa = 1;
            }
        } else if (!strcasecmp(clave, "application")) {
            if (visto_aplicacion) {
                fprintf(stderr, "[arranque] [RED] pack.tsv: fila application "
                                "duplicada (%s), manda la primera\n", valor);
                continue;
            }
            visto_aplicacion = 1;
            copiar_fila_pack(out, out->aplicacion, sizeof out->aplicacion, clave, valor);
        } else if (!strcasecmp(clave, "romfs")) {
            if (visto_romfs) {
                fprintf(stderr, "[arranque] [RED] pack.tsv: fila romfs "
                                "duplicada, manda la primera\n");
                continue;
            }
            visto_romfs = 1;
            if (strlen(valor) < sizeof out->romfs_fila)
                snprintf(out->romfs_fila, sizeof out->romfs_fila, "%s", valor);
            else {
                /* r28: como las filas simples (r27), una que no cabe
                 * invalida: saltarla dejaba al hermano sin RomFS y
                 * al propio con el de Swift sin decir que el pack
                 * declara otro. */
                out->invalido = 1;
                fprintf(stderr, "[arranque] [RED] pack.tsv: fila romfs "
                                "demasiado larga, saltada\n");
            }
        } else if (!strcasecmp(clave, "shaders")) {
            if (visto_shaders) {
                fprintf(stderr, "[arranque] [RED] pack.tsv: fila shaders "
                                "duplicada (%s), manda la primera\n", valor);
                continue;
            }
            visto_shaders = 1;
            out->tiene_shaders = *valor != '\0';
            copiar_fila_pack(out, out->shaders_rel, sizeof out->shaders_rel, clave, valor);
        } else if (!strcasecmp(clave, "msl")) {
            if (visto_msl) {
                fprintf(stderr, "[arranque] [RED] pack.tsv: fila msl "
                                "duplicada (%s), manda la primera\n", valor);
                continue;
            }
            visto_msl = 1;
            copiar_fila_pack(out, out->msl_rel, sizeof out->msl_rel, clave, valor);
        } else if (!strcasecmp(clave, "chain")) {
            if (visto_cadena) {
                fprintf(stderr, "[arranque] [RED] pack.tsv: fila chain "
                                "duplicada (%s), manda la primera\n", valor);
                continue;
            }
            visto_cadena = 1;
            copiar_fila_pack(out, out->cadena, sizeof out->cadena, clave, valor);
        } else if (!strcasecmp(clave, "romfs_program")) {
            char *tab2 = strchr(valor, '\t');
            if (!tab2) continue;
            *tab2 = '\0';
            char *fin = NULL;
            long v = strtol(valor, &fin, 10);
            char *spec = tab2 + 1;
            recortar(spec);
            if (fin == valor || *fin != '\0' || v < 0 || v > 255 ||
                !*spec || strlen(spec) >= sizeof out->spec[0]) {
                if (*spec && strlen(spec) >= sizeof out->spec[0])
                    out->invalido = 1;   // r28: no cabe, como romfs
                fprintf(stderr, "[arranque] [RED] pack.tsv: fila "
                                "romfs_program no válida, saltada\n");
                continue;
            }
            /* r25: dos filas para el mismo índice: la segunda pisaba
             * el DM_ROMFS_PROGRAM_<i> de la primera (o, si no resolvía,
             * el [RED] decía que no existía con la primera puesta).
             * Manda la primera, como la fila romfs. */
            int duplicada = 0;
            for (int i = 0; i < out->n_filas; i++)
                if (out->indice[i] == (int)v) duplicada = 1;
            if (duplicada) {
                fprintf(stderr, "[arranque] [RED] pack.tsv: fila "
                                "romfs_program %ld duplicada, saltada\n", v);
                continue;
            }
            if (out->n_filas >= PN_PROGRAMAS_MAX) {
                fprintf(stderr, "[arranque] [RED] pack.tsv: más de %d filas "
                                "romfs_program, el resto se salta\n",
                        PN_PROGRAMAS_MAX);
                continue;
            }
            out->indice[out->n_filas] = (int)v;
            snprintf(out->spec[out->n_filas],
                     sizeof out->spec[out->n_filas], "%s", spec);
            out->n_filas++;
        }
    }
    free(texto);
    // Aceptar también los packs antiguos sin destino explícito,
    // pero nunca un archivo vacío de metadatos de arranque.
    return out->destino[0] || out->titulo[0] || out->romfs_fila[0];
}

/* ¿La especificación nombra algo que el host puede montar hoy?
 * Carpeta o archivo regular no vacío; las specs nsp:/nup:/xci: y
 * <archivo>.nup:<selector> las valida el host al montar (img_open),
 * aquí solo se exige que el archivo de la spec exista. */
static int spec_romfs_existe(const char *spec) {
    if (vacio(spec)) return 0;
    if (!strncmp(spec, "nsp:", 4)) {
        /* r83: «nsp:» a secas contaba como existente sin mirar el
         * archivo: una fila romfs_program a un volcado borrado marcaba
         * el índice como cubierto, tapaba la derivación del conorig y
         * el fallo llegaba al montar. La spec del lector es
         * nsp:<archivo>[|<actualización>|aoc/<n>] (o fd:<n>/<nombre>):
         * se exige cada archivo, como ya se hacía con
         * <archivo>.nup:<selector>. r204 (01-3): solo se miraba el
         * primero y una actualización borrada pasaba por existente.
         * «nup:»/«xci:» no son specs del host (la forma es
         * <archivo>.nup[:<selector>]) y ya no pasan por el prefijo. */
        const char *parte = spec + 4;
        if (!*parte) return 0;
        for (int primera = 1;; primera = 0) {
            const char *barra = strchr(parte, '|');
            size_t n = barra ? (size_t)(barra - parte) : strlen(parte);
            if (!n || n >= 1024) return 0;
            if (!primera && n > 4 && !strncmp(parte, "aoc/", 4)) {
                long indice = 0;
                for (size_t i = 4; i < n; i++) {
                    if (parte[i] < '0' || parte[i] > '9') return 0;
                    indice = indice * 10 + (parte[i] - '0');
                    if (indice > 0xfff) return 0;
                }
            } else {
                char ruta[1024];
                memcpy(ruta, parte, n); ruta[n] = '\0';
                if (!strncmp(ruta, "fd:", 3) && ruta[3] >= '0' &&
                    ruta[3] <= '9') {
                    char *fin = NULL;
                    long fd = strtol(ruta + 3, &fin, 10);
                    if (!fin || (*fin && *fin != '/') || fd < 0 ||
                        fd > 0x7fffffffL || fcntl((int)fd, F_GETFD) < 0)
                        return 0;
                } else if (!es_archivo_no_vacio(ruta)) return 0;
            }
            if (!barra) return 1;
            parte = barra + 1;
            if (!*parte) return 0;
        }
    }
    /* r201 (01-7): cualquier «<archivo>:<lo que sea>» contaba
     * como existente si el archivo existia, aunque el selector
     * no fuera de los del host (nup_image.h: base, update/<u32>,
     * addon/<16 hex>, aoc/<indice>, program/<1..15>/base|update,
     * con /romfs final opcional) y el montaje muriera despues.
     * Se espeja nup_split: manda la ultima marca .nup:/.nsp:;
     * sin marca, la spec entera es una ruta (con ':' si lo lleva). */
    const char *marca = NULL;
    for (const char *q = spec; *q; q++)
        if (!strncmp(q, ".nup:", 5) || !strncmp(q, ".nsp:", 5)) marca = q;
    if (marca) {
        char archivo[1024];
        size_t n = (size_t)(marca - spec) + 4;
        if (n >= sizeof archivo) return 0;
        memcpy(archivo, spec, n); archivo[n] = '\0';
        const char *sel = marca + 5;
        size_t sn = strlen(sel);
        while (sn && sel[sn - 1] == '/') sn--;
        if (sn >= 6 && !strncmp(sel + sn - 6, "/romfs", 6)) sn -= 6;
        if (sn >= 8 && !strncmp(sel, "program/", 8)) {
            size_t i = 8; long prog = 0;
            /* r202 (01-7): el host lee el programa con
             * strtol (nup_image.h): espacios y '+' delante
             * («program/+1/base») montan alli y aqui la
             * fila se daba por inexistente. */
            while (i < sn && strchr(" \t\r\n\v\f", sel[i])) i++;
            if (i < sn && sel[i] == '+') i++;
            if (i >= sn || sel[i] < '0' || sel[i] > '9') return 0;
            while (i < sn && sel[i] >= '0' && sel[i] <= '9') {
                prog = prog * 10 + (sel[i++] - '0');
                if (prog > 15) return 0;
            }
            if (prog < 1 || i >= sn || sel[i] != '/') return 0;
            sel += i + 1; sn -= i + 1;
            if (!(sn == 4 && !strncmp(sel, "base", 4)) &&
                !(sn > 7 && !strncmp(sel, "update/", 7)))
                return 0;
        }
        int sel_ok = sn == 0 || (sn == 4 && !strncmp(sel, "base", 4));
        if (!sel_ok && sn > 7 && !strncmp(sel, "update/", 7)) {
            sel_ok = sn - 7 <= 10;
            unsigned long long ver = 0;
            for (size_t i = 7; sel_ok && i < sn; i++) {
                if (sel[i] < '0' || sel[i] > '9') sel_ok = 0;
                else ver = ver * 10 + (unsigned)(sel[i] - '0');
            }
            if (ver > 0xffffffffull) sel_ok = 0;
        }
        if (!sel_ok && sn == 22 && !strncmp(sel, "addon/", 6)) {
            sel_ok = 1;
            for (size_t i = 6; i < sn; i++)
                if (!strchr("0123456789abcdefABCDEF", sel[i])) sel_ok = 0;
        }
        if (!sel_ok && sn > 4 && sn <= 8 && !strncmp(sel, "aoc/", 4)) {
            sel_ok = 1; long indice = 0;
            for (size_t i = 4; i < sn; i++) {
                if (sel[i] < '0' || sel[i] > '9') sel_ok = 0;
                else indice = indice * 10 + (sel[i] - '0');
            }
            if (indice > 0xfff) sel_ok = 0;
        }
        /* r203 (01-8): la parte de archivo puede ser
         * fd:<n>/<nombre>.nup (nup_fd_spec del host, como
         * ya se aceptaba en la rama nsp:); es_archivo
         * sobre esa forma fallaba y la fila se daba por
         * inexistente aunque el host la monta. */
        if (!strncmp(archivo, "fd:", 3) && archivo[3] >= '0' &&
            archivo[3] <= '9') {
            char *fin = NULL;
            long fd = strtol(archivo + 3, &fin, 10);
            return sel_ok && fin && (*fin == '/' || !*fin) &&
                   fd >= 0 && fd <= 0x7fffffffL &&
                   fcntl((int)fd, F_GETFD) >= 0;
        }
        return sel_ok && es_archivo_no_vacio(archivo);
    }
    return es_directorio(spec) || es_archivo_no_vacio(spec);
}

static int spec_con_escape(const char *spec) {
    /* «..» como componente: rel() del packer nunca lo escribe; una
     * fila así en un pack.tsv de Documents montaría fuera del
     * volcado (p. ej. la carpeta de partidas) sin que nadie lo pida. */
    const char *p = spec;
    while (*p) {
        const char *fin = strchr(p, '/');
        size_t n = fin ? (size_t)(fin - p) : strlen(p);
        if (n == 2 && p[0] == '.' && p[1] == '.') return 1;
        if (!fin) break;
        p = fin + 1;
    }
    return 0;
}

/* Resuelve la spec de una fila romfs_program a lo que DM_ROMFS_PROGRAM_<i>
 * debe llevar. La fila del programa propio es la misma spec que la
 * fila romfs: vale el DM_ROMFS ya resuelto por Swift (con su rebasing
 * si el contenedor cambió). Una spec relativa se resuelve contra la
 * raíz del volcado, que se deduce quitando la fila romfs del final
 * del DM_ROMFS resuelto; y contra el pack, por si un pack traído de
 * fuera la trae dentro. 0 si nada de eso existe hoy. */
static int resolver_spec_programa(const pn_pack_tsv_t *tsv, const char *spec,
                                  const char *romfs_resuelto,
                                  const char *pack, char *out, size_t cap) {
    if (tsv->romfs_fila[0] && !strcmp(spec, tsv->romfs_fila)) {
        /* Sin RomFS resuelto no hay nada que fijar: devolver éxito con
         * "" marcaba el índice como cubierto y tapaba el respaldo. */
        if (vacio(romfs_resuelto)) return 0;
        return snprintf(out, cap, "%s", romfs_resuelto) < (int)cap;
    }
    if (spec_con_escape(spec)) return 0;
    if (spec[0] == '/' || !strncmp(spec, "nsp:", 4) ||
        !strncmp(spec, "nup:", 4) || !strncmp(spec, "xci:", 4)) {
        if (!spec_romfs_existe(spec)) return 0;
        return snprintf(out, cap, "%s", spec) < (int)cap;
    }
    /* Raíz del volcado desde el RomFS propio resuelto. */
    if (tsv->romfs_fila[0] && romfs_resuelto[0] == '/') {
        size_t lr = strlen(romfs_resuelto), lf = strlen(tsv->romfs_fila);
        if (lr > lf && !strcmp(romfs_resuelto + lr - lf, tsv->romfs_fila) &&
            romfs_resuelto[lr - lf - 1] == '/') {
            if (snprintf(out, cap, "%.*s/%s", (int)(lr - lf - 1),
                         romfs_resuelto, spec) < (int)cap &&
                spec_romfs_existe(out))
                return 1;
        }
    }
    if (snprintf(out, cap, "%s/%s", pack, spec) < (int)cap &&
        spec_romfs_existe(out))
        return 1;
    return 0;
}

/* Candidatos a RomFS del programa 0 desde la ruta del propio:
 * transformaciones de un componente del layout (program/<n> →
 * program/0 o fuera, program<n> → fuera, switch2 → fuera) y, sobre
 * cada resultado, updates/<v> → base (el conorig puede vivir solo
 * en el base mientras el programa n vive en la actualización).
 * Solo vale un candidato que existe y no es el propio. */
static int derivar_conorig(const char *romfs, int programa,
                           char *out, size_t cap) {
    if (vacio(romfs) || romfs[0] != '/') return 0;
    /* Componentes (sin la barra inicial). */
    char copia[1024];
    if (snprintf(copia, sizeof copia, "%s", romfs) >= (int)sizeof copia)
        return 0;
    char *comp[64];
    int nc = 0;
    char *save = NULL;
    for (char *t = strtok_r(copia, "/", &save); t && nc < 64;
         t = strtok_r(NULL, "/", &save))
        comp[nc++] = t;
    if (nc < 2 || strcmp(comp[nc - 1], "romfs")) return 0;
    char num[16];
    snprintf(num, sizeof num, "%d", programa);
    /* Variantes: cada una es la lista de componentes con un cambio. */
    for (int intento = 0; intento < 2; intento++) {
        for (int i = 0; i < nc; i++) {
            const char *sustituto = NULL;   /* reemplaza comp[i] */
            int quitar = 0, quitar2 = 0;    /* quita comp[i] (y comp[i+1]) */
            if (!strcmp(comp[i], "program") && i + 1 < nc &&
                !strcmp(comp[i + 1], num)) {
                if (intento == 0) { sustituto = "program"; quitar2 = 1; }
                /* intento 0: program/<n> → program/0 (se marca abajo) */
                else if (intento == 1) { quitar = 1; quitar2 = 1; }
                else continue;
            } else if (!strncmp(comp[i], "program", 7) && comp[i][7]) {
                const char *d = comp[i] + 7;
                while (*d == '0') d++;
                if (strcmp(d, num)) continue;
                if (intento == 0) sustituto = "program0";
                else if (intento == 1) quitar = 1;
                else continue;
            } else if (!strcmp(comp[i], "switch2") && programa == 1) {
                if (intento != 1) continue;
                quitar = 1;
            } else continue;
            for (int base = 0; base < 2; base++) {
                char cand[1024];
                size_t pos = 0;
                cand[0] = '\0';
                int ok = 1;
                for (int j = 0; j < nc && ok; j++) {
                    const char *c = comp[j];
                    if (j == i) {
                        if (quitar) continue;
                        c = sustituto;
                    } else if (j == i + 1 && quitar2) {
                        if (intento == 0 && !quitar) c = "0";
                        else continue;
                    }
                    if (base && !strcmp(c, "updates") && j + 1 < nc &&
                        j + 1 != i) {
                        /* updates/<v> → base: se emite base y se salta <v> */
                        if (pos + 6 >= sizeof cand) { ok = 0; break; }
                        pos += (size_t)snprintf(cand + pos,
                                                sizeof cand - pos, "/base");
                        j++;
                        continue;
                    }
                    size_t lc = strlen(c);
                    if (pos + 1 + lc >= sizeof cand) { ok = 0; break; }
                    cand[pos++] = '/';
                    memcpy(cand + pos, c, lc + 1);
                    pos += lc;
                }
                if (!ok || !strcmp(cand, romfs)) continue;
                if (spec_romfs_existe(cand))
                    return snprintf(out, cap, "%s", cand) < (int)cap;
            }
        }
    }
    return 0;
}

/* Las DM_ROMFS_PROGRAM_* que el proceso ya traiga (intento anterior
 * en ERROR, o puestas a mano antes de preparar) se tiran: son del
 * pack anterior y montarían el RomFS de otro juego. Las del env.txt
 * de este intento se aplican después y ganan. */
static void tirar_romfs_program_previo(void) {
    for (int encontrado = 1; encontrado;) {
        encontrado = 0;
        for (char **e = environ; e && *e; e++) {
            if (strncmp(*e, "DM_ROMFS_PROGRAM_", 17)) continue;
            const char *eq = strchr(*e, '=');
            size_t n = eq ? (size_t)(eq - *e) : strlen(*e);
            char *clave = strndup(*e, n);
            /* r205 (01-4): sin memoria quedaban DM_ROMFS_PROGRAM_*
             * del intento anterior, en silencio. */
            if (!clave) {
                fprintf(stderr, "[arranque] [RED] sin memoria para "
                                "tirar los DM_ROMFS_PROGRAM_* "
                                "previos\n");
                return;
            }
            int rc = unsetenv(clave);
            free(clave);
            if (rc) {   /* r205 (01-4) */
                fprintf(stderr, "[arranque] [RED] no se pudo tirar "
                                "un DM_ROMFS_PROGRAM_* previo\n");
                return;
            }
            encontrado = 1;
            break;   /* unsetenv mueve environ: buscar de nuevo */
        }
    }
}

static void fijar_romfs_program(int indice, const char *spec) {
    char clave[64];
    snprintf(clave, sizeof clave, "DM_ROMFS_PROGRAM_%d", indice);
    /* r205 (01-6): el fallo de fijar_env se ignoraba y MountRom
     * de ese índice fallaba después sin causa en el log. */
    if (!fijar_env(clave, spec))
        fprintf(stderr, "[arranque] [RED] %s no entró en el "
                        "entorno: MountRom(%d) no encontrará su "
                        "RomFS\n", clave, indice);
    registrar_clave_env(clave);   /* un reintento sin pack de programa lo tira */
}

static void aplicar_romfs_program(const pn_arranque_params_t *p,
                                  const pn_pack_tsv_t *tsv) {
    tirar_romfs_program_previo();
    /* r204 (01-10): con programa propio 0 las filas romfs_program
     * de otros indices se ignoraban en silencio y MountRom(n) no
     * encontraba su RomFS aunque pack.tsv lo declarara. */
    if (!tsv->programa && !tsv->n_filas) return;
    int tiene_propio = 0, tiene_cero = 0;
    for (int i = 0; i < tsv->n_filas; i++) {
        char resuelto[1200];
        if (resolver_spec_programa(tsv, tsv->spec[i], p->romfs,
                                   p->directorio_pack,
                                   resuelto, sizeof resuelto)) {
            fijar_romfs_program(tsv->indice[i], resuelto);
            if (tsv->indice[i] == tsv->programa) tiene_propio = 1;
            if (tsv->indice[i] == 0) tiene_cero = 1;
        } else {
            fprintf(stderr, "[arranque] [RED] pack.tsv: el RomFS del "
                            "programa %d (%s) no se encuentra hoy; "
                            "MountRom de ese índice dirá que no existe\n",
                    tsv->indice[i], tsv->spec[i]);
        }
    }
    if (!tiene_propio && tsv->programa)
        fijar_romfs_program(tsv->programa, p->romfs);
    if (!tiene_cero && tsv->programa) {
        char conorig[1200];
        if (derivar_conorig(p->romfs, tsv->programa,
                            conorig, sizeof conorig)) {
            fprintf(stderr, "[arranque] pack de programa %d sin fila "
                            "romfs_program 0: el RomFS del programa 0 "
                            "se toma del layout del volcado (%s)\n",
                    tsv->programa, conorig);
            fijar_romfs_program(0, conorig);
        } else {
            fprintf(stderr, "[arranque] [RED] pack de programa %d sin "
                            "RomFS del programa 0 (sin fila "
                            "romfs_program 0 y ninguno junto a %s): si "
                            "el juego monta el índice 0 recibirá su "
                            "propio RomFS, no el del programa 0\n",
                    tsv->programa, p->romfs);
        }
    }
}

/* ---------- DM_PROGRAMS: librerías hermanas (r23) ----------
 * El lector existía (programs_tsv.h: hle_fs.c monta el RomFS del
 * hermano por índice y nvn_mtl.m fusiona su mapa de shaders y carga
 * sus librerías), pero nadie en iOS escribía DM_PROGRAMS: un juego
 * multiprograma cuyos shaders viven en el pack del programa hermano
 * arrancaba sin esa librería y cada shader moría por su cuenta.
 * Aquí se emite desde los packs hermanos ya construidos, que viven
 * junto al propio con el índice de programa en el byte bajo del
 * title ID (packs/<titleID>, el layout de la biblioteca; r24 escanea
 * la carpeta, porque un programa 0 no trae filas que lo delaten): no se
 * construye el pack hermano (eso es del packer/UI), se descubre.
 * Solo se emite una fila validada: carpeta presente, shader_map.tsv
 * no vacío, msl/ o shaders/spv-* presentes, y si su pack.tsv declara
 * programa, que sea el índice buscado. Sin hermano se dice en [RED]
 * y no se inventa ninguna ruta. Va antes del env.txt del jugador,
 * que gana si fija DM_PROGRAMS a mano (no es clave protegida, como
 * DM_ROMFS_PROGRAM_*); el residual de un intento anterior se tira. */

static int ruta_spv(const char *pack, const pn_pack_tsv_t *tsv,
                    char *ruta, size_t cap);   /* definida abajo (r27: la usa el hermano) */

static int titulo_hex16(const char *s, unsigned long long *out) {
    if (!s || strlen(s) != 16) return 0;
    unsigned long long v = 0;
    for (int i = 0; i < 16; i++) {
        char c = s[i];
        unsigned d;
        if (c >= '0' && c <= '9') d = (unsigned)(c - '0');
        else if (c >= 'a' && c <= 'f') d = (unsigned)(c - 'a' + 10);
        else if (c >= 'A' && c <= 'F') d = (unsigned)(c - 'A' + 10);
        else return 0;
        v = (v << 4) | d;
    }
    *out = v;
    return 1;
}

static const char *base_ruta(const char *ruta) {
    const char *b = strrchr(ruta, '/');
    return b ? b + 1 : ruta;
}

static int valor_sin_separadores(const char *v) {
    return v && !strchr(v, '\t') && !strchr(v, '\n') && !strchr(v, '\r');
}

/* ¿La carpeta trae algo dentro (aparte de . y ..)? */
static int carpeta_con_algo(const char *ruta) {
    if (es_enlace(ruta)) return 0;   /* r200 (01-7): msl/spv/b- enlazados */
    DIR *d = opendir(ruta);
    if (!d) return 0;
    struct dirent *e;
    int ok = 0;
    while ((e = readdir(d))) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        ok = 1;
        break;
    }
    closedir(d);
    return ok;
}

/* ¿El pack hermano trae librería de shaders cargable? msl/ con algo,
 * o una carpeta shaders/spv-* con algo (fuente runtime/metal o
 * SPIR-V: el fallback de nvn_mtl.m decide). r25: una msl/ o spv-*
 * vacía (construcción a medias) pasaba como librería y la fila se
 * emitía sin que ningún shader pudiera cargar, sin [RED] aquí. */
static int pack_hermano_con_shaders(const char *pack) {
    char ruta[1200];
    if (snprintf(ruta, sizeof ruta, "%s/msl", pack) < (int)sizeof ruta &&
        carpeta_con_algo(ruta))
        return 1;
    if (snprintf(ruta, sizeof ruta, "%s/shaders", pack) >= (int)sizeof ruta)
        return 0;
    /* r202 (01-8): msl/ enlazada se rechaza (r200) pero
     * shaders/ enlazada no: el spv-* real a traves del
     * enlace contaba como libreria del hermano. */
    if (es_enlace(ruta)) return 0;
    DIR *d = opendir(ruta);
    if (!d) return 0;
    struct dirent *e;
    int ok = 0;
    while ((e = readdir(d))) {
        if (strncmp(e->d_name, "spv-", 4) || !e->d_name[4]) continue;
        char cand[1400];
        if (snprintf(cand, sizeof cand, "%s/%s", ruta, e->d_name) <
                (int)sizeof cand && carpeta_con_algo(cand)) { ok = 1; break; }
    }
    closedir(d);
    return ok;
}

typedef struct {
    int indice;
    unsigned long long titulo;
    char ruta[1400];
} pn_hermano_t;

static int cmp_hermanos(const void *a, const void *b) {
    const pn_hermano_t *x = a, *y = b;
    if (x->indice != y->indice) return x->indice < y->indice ? -1 : 1;
    return strcmp(x->ruta, y->ruta);
}

/* Misma aplicación, otro programa: el índice es el byte bajo y el tipo
 * el byte alto (01…8000 frente a 04…8001 en una edición Switch 2). Los
 * bits intermedios deben coincidir: así DLC (+0x1000) y actualización
 * (+0x800) no se confunden con un programa hermano. */
static int misma_aplicacion(unsigned long long a, unsigned long long b) {
    const unsigned long long mascara = 0x00ffffffffffff00ULL;
    return (a & mascara) == (b & mascara);
}

static int resolver_romfs_hermano(const pn_arranque_params_t *p,
                                  const pn_pack_tsv_t *tsv,
                                  const pn_pack_tsv_t *tsv_h,
                                  const char *pack_h, int indice,
                                  char *out, size_t cap) {
    out[0] = '\0';
    for (int j = 0; j < tsv->n_filas; j++) {
        if (tsv->indice[j] != indice) continue;
        if (resolver_spec_programa(tsv, tsv->spec[j], p->romfs,
                                   p->directorio_pack, out, cap) &&
            valor_sin_separadores(out))
            return 1;
        out[0] = '\0';
        break;
    }
    if (tsv_h->romfs_fila[0]) {
        if (resolver_spec_programa(tsv, tsv_h->romfs_fila, p->romfs,
                                   pack_h, out, cap) &&
            valor_sin_separadores(out))
            return 1;
        out[0] = '\0';
        /* Spec relativa al volcado sin fila romfs propia de la que
         * deducir su raíz: se prueba contra los ancestros del RomFS
         * propio, siempre exigiendo que exista. Solo con '/' en la
         * spec: una genérica («romfs») casaría con cualquier ancestro. */
        const char *spec = tsv_h->romfs_fila;
        if (spec[0] != '/' && strchr(spec, '/') && !spec_con_escape(spec) &&
            p->romfs[0] == '/' && !strchr(p->romfs, ':')) {
            char ancestro[1200];
            if (snprintf(ancestro, sizeof ancestro, "%s", p->romfs) <
                    (int)sizeof ancestro) {
                for (int profundidad = 0; profundidad < 16; profundidad++) {
                    char *barra = strrchr(ancestro, '/');
                    if (!barra) break;
                    if (barra == ancestro) ancestro[1] = '\0';
                    else *barra = '\0';
                    int n = ancestro[1]
                        ? snprintf(out, cap, "%s/%s", ancestro, spec)
                        : snprintf(out, cap, "/%s", spec);
                    if (n < (int)cap && spec_romfs_existe(out) &&
                        valor_sin_separadores(out))
                        return 1;
                    out[0] = '\0';
                    if (!ancestro[1]) break;
                }
            }
        }
    }
    if (snprintf(out, cap, "%s/romfs", pack_h) < (int)cap &&
        spec_romfs_existe(out) && valor_sin_separadores(out))
        return 1;
    out[0] = '\0';
    return 0;
}

static void aplicar_programas_hermanos(const pn_arranque_params_t *p,
                                       const pn_pack_tsv_t *tsv) {
    /* Residual de un intento anterior: es de otro juego.
     * r244 (01-2): sin mirar el unsetenv, si fallaba y este juego
     * no emite DM_PROGRAMS el del anterior seguia mandando. */
    if (unsetenv("DM_PROGRAMS") != 0)
        fprintf(stderr, "[arranque] [RED] no se pudo tirar el "
                        "DM_PROGRAMS anterior: si este juego no "
                        "emite uno seguira el anterior\n");
    registrar_clave_env("DM_PROGRAMS");

    const char *pack = p->directorio_pack;
    size_t lpack = strlen(pack);
    while (lpack > 1 && pack[lpack - 1] == '/') lpack--;
    char pack_sin_barra[1200];
    if (lpack >= sizeof pack_sin_barra) return;
    memcpy(pack_sin_barra, pack, lpack);
    pack_sin_barra[lpack] = '\0';

    unsigned long long titulo = 0, carpeta = 0;
    int declarado = tsv->programa != 0 || tsv->n_filas > 0;
    if (!titulo_hex16(p->title_id, &titulo) ||
        !titulo_hex16(base_ruta(pack_sin_barra), &carpeta) ||
        !misma_aplicacion(titulo, carpeta)) {
        if (declarado)
            fprintf(stderr, "[arranque] [RED] juego multiprograma pero el "
                            "pack (%s) no es packs/<titleID> de %s: no se "
                            "pueden descubrir los packs hermanos, "
                            "DM_PROGRAMS no se emite\n",
                    p->directorio_pack, p->title_id ? p->title_id : "?");
        return;
    }
    int propio = tsv->tiene_programa ? tsv->programa : (int)(carpeta & 0xff);
    if (tsv->tiene_programa && tsv->programa != (int)(carpeta & 0xff))
        fprintf(stderr, "[arranque] [RED] pack.tsv declara el programa %d "
                        "pero la carpeta %s es el %d: se descubre por la "
                        "fila y se excluye también el de la carpeta\n",
                tsv->programa, base_ruta(pack_sin_barra),
                (int)(carpeta & 0xff));

    /* Índices que el pack propio declara: si no aparece un hermano
     * válido para uno de ellos se dice en [RED]. El descubrimiento no
     * depende de estas filas (r24): un programa 0 sin filas también
     * encuentra a su hermano 1 escaneando packs/. */
    int declarados[PN_PROGRAMAS_MAX], ndecl = 0;
    for (int i = 0; i < tsv->n_filas; i++) {
        int idx = tsv->indice[i];
        if (idx == propio) continue;
        int repetido = 0;
        for (int j = 0; j < ndecl; j++) if (declarados[j] == idx) repetido = 1;
        if (!repetido && ndecl < PN_PROGRAMAS_MAX) declarados[ndecl++] = idx;
    }
    if (propio != 0) {
        int tiene_cero = 0;
        for (int j = 0; j < ndecl; j++) if (declarados[j] == 0) tiene_cero = 1;
        if (!tiene_cero && ndecl < PN_PROGRAMAS_MAX) declarados[ndecl++] = 0;
    }

    char padre[1200];
    snprintf(padre, sizeof padre, "%s", pack_sin_barra);
    char *barra = strrchr(padre, '/');
    if (!barra) snprintf(padre, sizeof padre, ".");
    else if (barra == padre) padre[1] = '\0';
    else *barra = '\0';

    pn_hermano_t hermanos[PN_PROGRAMAS_MAX * 4];
    int nh = 0, truncado = 0;
    DIR *d = opendir(padre);
    if (!d) {
        if (ndecl)
            fprintf(stderr, "[arranque] [RED] no se pudo leer %s para "
                            "buscar packs hermanos (%s): DM_PROGRAMS no "
                            "se emite\n", padre, strerror(errno));
        return;
    }
    struct dirent *e;
    while ((e = readdir(d))) {
        unsigned long long otro = 0;
        if (!titulo_hex16(e->d_name, &otro) ||
            !misma_aplicacion(carpeta, otro))
            continue;
        int idx = (int)(otro & 0xff);
        if (idx == propio || idx == (int)(carpeta & 0xff)) continue;
        char ruta[1400];
        int n = padre[0] == '/' && !padre[1]
            ? snprintf(ruta, sizeof ruta, "/%s", e->d_name)
            : snprintf(ruta, sizeof ruta, "%s/%s", padre, e->d_name);
        if (n >= (int)sizeof ruta || !es_directorio(ruta)) continue;
        if (es_enlace(ruta)) {   /* r200 (01-7) */
            fprintf(stderr, "[arranque] [RED] el pack hermano %s es "
                            "un enlace: no se emite su fila "
                            "DM_PROGRAMS\n", ruta);
            continue;
        }
        if (nh >= (int)(sizeof hermanos / sizeof *hermanos)) {
            truncado = 1;
            continue;
        }
        hermanos[nh].indice = idx;
        hermanos[nh].titulo = otro;
        snprintf(hermanos[nh].ruta, sizeof hermanos[nh].ruta, "%s", ruta);
        nh++;
    }
    closedir(d);
    if (truncado)
        fprintf(stderr, "[arranque] [RED] demasiadas carpetas hermanas en "
                        "%s: solo se miran las %d primeras\n",
                padre, (int)(sizeof hermanos / sizeof *hermanos));
    if (!nh && !ndecl) return;   /* un solo programa: nada que emitir */
    if (vacio(p->directorio_temporal)) {
        fprintf(stderr, "[arranque] [RED] juego multiprograma sin "
                        "directorio temporal: no se puede emitir "
                        "DM_PROGRAMS, las librerías hermanas no se "
                        "cargarán\n");
        return;
    }
    qsort(hermanos, (size_t)nh, sizeof *hermanos, cmp_hermanos);

    size_t filas_cap = 65536, pos = 0;
    /* r135 (06-7): malloc; snprintf escribe cada fila y solo se
     * leen los pos bytes escritos, nunca el cero de calloc. */
    char *filas = malloc(filas_cap);
    /* r25: el DM_ROMFS_PROGRAM_<i> del hermano se fija solo cuando
     * programs.tsv ya está publicado. Antes se fijaba al emitir la
     * fila: si la escritura/publicación fallaba, el env quedaba
     * montando el RomFS del hermano sin DM_PROGRAMS (y pisando el que
     * aplicar_romfs_program hubiera puesto desde el pack propio). */
    typedef struct { int indice; char romfs[1200]; } pn_romfs_pendiente_t;
    /* r135 (06-8): malloc; solo se leen los npendientes
     * escritos (indice + snprintf), no los 256 a cero. */
    pn_romfs_pendiente_t *pendientes = malloc(256 * sizeof *pendientes);
    int npendientes = 0;
    unsigned char emitido_idx[256] = {0};
    if (!filas || !pendientes) {
        fprintf(stderr, "[arranque] [RED] sin memoria para DM_PROGRAMS\n");
        free(filas);
        free(pendientes);
        return;
    }
    int emitidas = 0;
    for (int i = 0; i < nh;) {
        int idx = hermanos[i].indice;
        int j = i;
        while (j < nh && hermanos[j].indice == idx) j++;
        if (j - i > 1)
            fprintf(stderr, "[arranque] [RED] %d carpetas para el programa "
                            "%d en %s: se prueba en orden y se emite la "
                            "primera válida\n", j - i, idx, padre);
        int hecho = 0;
        for (int k = i; k < j && !hecho; k++) {
            const char *pack_h = hermanos[k].ruta;
            char mapa[1600], msl[1600];
            if (snprintf(mapa, sizeof mapa, "%s/shader_map.tsv", pack_h) >=
                    (int)sizeof mapa ||
                snprintf(msl, sizeof msl, "%s/msl", pack_h) >=
                    (int)sizeof msl ||
                !valor_sin_separadores(mapa) ||
                !valor_sin_separadores(msl)) {
                fprintf(stderr, "[arranque] [RED] el pack hermano %s tiene "
                                "una ruta no emitible en DM_PROGRAMS\n",
                        pack_h);
                continue;
            }
            if (es_enlace(mapa) || es_enlace(msl) ||   /* r200 (01-7) */
                !es_archivo_no_vacio(mapa) ||
                !pack_hermano_con_shaders(pack_h)) {
                fprintf(stderr, "[arranque] [RED] el pack hermano %s no "
                                "trae shader_map.tsv no vacío y librería "
                                "(msl/ o shaders/spv-*): no se emite su "
                                "fila DM_PROGRAMS\n", pack_h);
                continue;
            }
            pn_pack_tsv_t tsv_h;
            /* r26: leer_pack_tsv devuelve 0 si faltan target/title_id/
             * romfs (fail-closed del pack propio), pero el hermano
             * puede declarar program/application sin esas filas: con
             * hay_tsv_h mandando, esa declaración se descartaba
             * (memset abajo) y se emitía la fila de un hermano que se
             * declara de otro programa/aplicación. Los campos
             * parseados mandan aunque el retorno sea 0; si el archivo
             * no se pudo leer, leer_pack_tsv los dejó a cero. */
            (void)leer_pack_tsv(pack_h, &tsv_h);
            if (tsv_h.tiene_programa &&
                tsv_h.programa != idx) {
                fprintf(stderr, "[arranque] [RED] el pack junto al propio "
                                "para el programa %d (%s) declara ser el "
                                "programa %d: no se emite su fila "
                                "DM_PROGRAMS\n", idx, pack_h, tsv_h.programa);
                continue;
            }
            if (tsv_h.aplicacion[0]) {
                unsigned long long aplicacion = 0;
                if (!titulo_hex16(tsv_h.aplicacion, &aplicacion) ||
                    (aplicacion & 0xff) != 0 ||
                    !misma_aplicacion(carpeta, aplicacion)) {
                    fprintf(stderr, "[arranque] [RED] el pack hermano %s "
                                    "declara application=%s, que no es la "
                                    "de %s: no se emite su fila "
                                    "DM_PROGRAMS\n", pack_h,
                            tsv_h.aplicacion, base_ruta(pack_sin_barra));
                    continue;
                }
            }
            /* r27: el espejo del pack propio que faltaba. Un hermano
             * que declara target android u otro title_id emitía su
             * fila igual (solo se miraba program/application), y una
             * fila simple que no cabía se truncaba a un prefijo
             * válido. Si declara destino/título, que sean los de su
             * carpeta; si una fila no cupo, no hay fila. */
            if (tsv_h.invalido ||
                (tsv_h.destino[0] && strcasecmp(tsv_h.destino, "ios")) ||
                (tsv_h.titulo[0] &&
                 strcasecmp(tsv_h.titulo, base_ruta(pack_h)))) {
                fprintf(stderr, "[arranque] [RED] el pack hermano %s "
                                "declara target=%s title_id=%s, que no "
                                "es un pack iOS de su carpeta: no se "
                                "emite su fila DM_PROGRAMS\n", pack_h,
                        tsv_h.destino[0] ? tsv_h.destino : "-",
                        tsv_h.titulo[0] ? tsv_h.titulo : "-");
                continue;
            }
            /* r27: si el hermano declara shaders/chain, la carpeta
             * SPV declarada manda y viaja en la fila (DM_SPV_DIR,
             * nvn_mtl.m): antes cualquier msl/ o spv-* con algo
             * (viejo o ajeno) emitía la fila y Metal escaneaba los
             * spv-* del hermano en orden, pudiendo cargar la fuente
             * stale antes que la declarada. Sin declarada cargable
             * solo vale la librería b-<cadena host> real (carpeta o
             * .img); un spv-* cualquiera ya no basta. Un hermano
             * antiguo sin fila shaders conserva el escaneo. */
            char spv_h[1600] = "";
            int spv_declarado = 0;
            if (tsv_h.tiene_shaders) {
                if (ruta_spv(pack_h, &tsv_h, spv_h, sizeof spv_h) &&
                    carpeta_con_algo(spv_h) &&
                    valor_sin_separadores(spv_h))
                    spv_declarado = 1;
                else {
                    char bdir[1600], bimg[1616];
                    spv_h[0] = '\0';
                    int hay_b = snprintf(bdir, sizeof bdir, "%s/b-%s",
                                         msl, DMSH_CHAIN) <
                                    (int)sizeof bdir &&
                                carpeta_con_algo(bdir);
                    /* r203 (01-5): b-<cadena>.img enlazado
                     * contaba como libreria del hermano
                     * (stat sigue el enlace), contra la
                     * carpeta b- real que carpeta_con_algo
                     * ya exige. */
                    int hay_img = snprintf(bimg, sizeof bimg, "%s/b-%s.img",
                                           msl, DMSH_CHAIN) <
                                      (int)sizeof bimg &&
                                  !es_enlace(bimg) &&
                                  es_archivo_no_vacio(bimg);
                    if (!hay_b && !hay_img) {
                        fprintf(stderr, "[arranque] [RED] el pack "
                                        "hermano %s declara shaders "
                                        "pero su carpeta SPV declarada "
                                        "no existe o está vacía y no "
                                        "hay librería b-%s: no se "
                                        "emite su fila DM_PROGRAMS "
                                        "(un spv-* viejo no basta)\n",
                                pack_h, DMSH_CHAIN);
                        continue;
                    }
                    fprintf(stderr, "[arranque] [RED] el pack hermano "
                                    "%s declara shaders sin carpeta "
                                    "SPV cargable; se emite solo por "
                                    "su librería b-%s\n",
                            pack_h, DMSH_CHAIN);
                }
            }
            char romfs_h[1200] = "";
            resolver_romfs_hermano(p, tsv, &tsv_h, pack_h, idx,
                                   romfs_h, sizeof romfs_h);
            int n = snprintf(filas + pos, filas_cap - pos,
                             "%d%s%s\tDM_NVN_SHMAP=%s\tDM_MSL_DIR=%s%s%s\n",
                             idx,
                             romfs_h[0] ? "\tDM_ROMFS=" : "",
                             romfs_h[0] ? romfs_h : "", mapa, msl,
                             spv_declarado ? "\tDM_SPV_DIR=" : "",
                             spv_declarado ? spv_h : "");
            if (n < 0 || (size_t)n >= filas_cap - pos) {
                fprintf(stderr, "[arranque] [RED] DM_PROGRAMS no cabe: la "
                                "fila del programa %d se salta\n", idx);
                continue;
            }
            pos += (size_t)n;
            emitidas++;
            emitido_idx[idx] = 1;
            if (romfs_h[0] && npendientes < 256) {
                pendientes[npendientes].indice = idx;
                snprintf(pendientes[npendientes].romfs,
                         sizeof pendientes[npendientes].romfs, "%s", romfs_h);
                npendientes++;
            }
            fprintf(stderr, "[arranque] librería hermana: programa %d en %s\n",
                    idx, pack_h);
            hecho = 1;
        }
        i = j;
    }
    for (int i = 0; i < ndecl; i++) {
        int idx = declarados[i];
        /* r25: antes bastaba que la carpeta existiera («visto») para
         * no avisar, aunque su fila se hubiera rechazado por mapa,
         * librería o pack.tsv: el declarado quedaba sin fila y sin
         * resumen. Ahora manda lo emitido. */
        if (idx < 0 || idx > 255 || !emitido_idx[idx])
            fprintf(stderr, "[arranque] [RED] sin fila DM_PROGRAMS para "
                            "el programa %d declarado en %s (se busca una "
                            "carpeta <titleID> de la misma aplicación con "
                            "ese byte bajo, con shader_map.tsv y librería "
                            "con algo dentro): sus shaders no se "
                            "cargarán; construye también ese programa\n",
                    idx, padre);
    }
    if (!emitidas) { free(filas); free(pendientes); return; }
    /* Escritura atómica en el temporal: un programs.tsv a medias no
     * debe leerse si el proceso muere escribiéndolo. O_EXCL tras
     * unlink: un symlink plantado en el temporal no se sigue. */
    char destino[1400], temporal[1440];
    if (snprintf(destino, sizeof destino, "%s/programs.tsv",
                 p->directorio_temporal) >= (int)sizeof destino ||
        snprintf(temporal, sizeof temporal, "%s.tmp", destino) >=
            (int)sizeof temporal) {
        free(filas);
        free(pendientes);
        return;
    }
    unlink(temporal);
    int fd = open(temporal,
                  O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0644);
    if (fd < 0) {
        fprintf(stderr, "[arranque] [RED] no se pudo escribir %s (%s): "
                        "DM_PROGRAMS no se emite\n",
                temporal, strerror(errno));
        free(filas);
        free(pendientes);
        return;
    }
    size_t escrito = 0;
    while (escrito < pos) {
        ssize_t k = write(fd, filas + escrito, pos - escrito);
        if (k < 0 && errno == EINTR) continue;   /* r29: una señal a mitad no es un fallo de escritura */
        if (k <= 0) break;
        escrito += (size_t)k;
    }
    int bien = escrito == pos && fsync(fd) == 0;
    if (close(fd) != 0) bien = 0;
    free(filas);
    if (!bien || rename(temporal, destino) != 0) {
        fprintf(stderr, "[arranque] [RED] no se pudo publicar %s (%s): "
                        "DM_PROGRAMS no se emite\n",
                destino, strerror(errno));
        unlink(temporal);
        free(pendientes);
        return;
    }
    /* r205 (01-6): programs.tsv publicado pero DM_PROGRAMS sin
     * entrar en el entorno se ignoraba. */
    if (!fijar_env("DM_PROGRAMS", destino))
        fprintf(stderr, "[arranque] [RED] DM_PROGRAMS no entró en "
                        "el entorno: las librerías hermanas no se "
                        "cargarán\n");
    for (int i = 0; i < npendientes; i++)
        fijar_romfs_program(pendientes[i].indice, pendientes[i].romfs);
    free(pendientes);
}

/* Frente SPV→MSL, lado motor: el pack deja la librería como SPIR-V
 * (pack/shaders/spv-<cadena>/<clave>.spv + .res.json) y el host
 * Metal busca <DM_MSL_DIR>/b-<cadena>/<clave>_b.metallib (o .metal,
 * que compila en proceso, nvn_mtl.m) + <clave>_b.json. El packer
 * convierte SPIR-V a MSL en proceso (r23); si no dejó librería:
 * sin este aviso el juego arrancaba y cada shader moría con su
 * propio [RED] sobre pantalla negra. Se dice una vez, con las dos
 * rutas y la cadena, antes de precargar. No se rechaza el arranque:
 * un juego guest (sin fila shaders) no pasa por aquí y una librería
 * parcial o de un kit puede llegar por otra vía. */
static int carpeta_con_sufijo(const char *dir, const char *sufijo,
                              int *cuenta) {
    DIR *d = opendir(dir);
    if (!d) return 0;
    size_t ls = strlen(sufijo);
    int n = 0, vistos = 0;
    struct dirent *e;
    while ((e = readdir(d)) && vistos < 200000) {
        vistos++;
        size_t ln = strlen(e->d_name);
        if (ln > ls && !strcmp(e->d_name + ln - ls, sufijo)) n++;
    }
    closedir(d);
    if (cuenta) *cuenta = n;
    return n > 0;
}

/* Cuenta sufijos en una carpeta; devuelve el total. */
static int contar_sufijos(const char *dir, const char *const *sufijos, int nsuf) {
    int total = 0;
    for (int i = 0; i < nsuf; i++) {
        int n = 0;
        carpeta_con_sufijo(dir, sufijos[i], &n);
        total += n;
    }
    return total;
}

/* Las dos cadenas versionan artefactos distintos. No construir
 * nunca una ruta con el valor libre del TSV de Documents. */
static int ruta_spv(const char *pack, const pn_pack_tsv_t *tsv,
                    char *ruta, size_t cap) {
    const char *prefijo = "shaders/spv-";
    const char *v = tsv->cadena;
    if (tsv->shaders_rel[0]) {
        if (strncmp(tsv->shaders_rel, prefijo, strlen(prefijo))) return 0;
        v = tsv->shaders_rel + strlen(prefijo);
        if (*tsv->cadena && strcmp(tsv->cadena, v)) return 0;
    }
    if (strlen(v) != 12 || strspn(v, "0123456789abcdef") != 12) return 0;
    return snprintf(ruta, cap, "%s/%s%s", pack, prefijo, v) < (int)cap;
}

static void preparar_libreria_shaders(const pn_arranque_params_t *p,
                                       const pn_pack_tsv_t *tsv) {
    /* r244 (01-2): idem PN_SPV_DIR sin shaders en este pack. */
    if (unsetenv("PN_SPV_DIR") != 0)
        fprintf(stderr, "[arranque] [RED] no se pudo tirar el "
                        "PN_SPV_DIR anterior: si este pack no fija "
                        "uno seguira el anterior\n");
    if (!tsv->tiene_shaders || vacio(p->directorio_msl)) return;
    char bdir[1200], bimg[1216];
    if (snprintf(bdir, sizeof bdir, "%s/b-%s", p->directorio_msl,
                 DMSH_CHAIN) >= (int)sizeof bdir)
        return;
    char spvdir[1200];
    /* r201 (01-6): PN_SPV_DIR se fijaba a la carpeta declarada
     * sin mirar si existe o es un enlace; en los hermanos ya se
     * exige carpeta real con algo (carpeta_con_algo, r200). */
    if (ruta_spv(p->directorio_pack, tsv, spvdir, sizeof spvdir) &&
        carpeta_con_algo(spvdir)) {
        /* r205 (01-6): idem PN_SPV_DIR. */
        if (!fijar_env("PN_SPV_DIR", spvdir))
            fprintf(stderr, "[arranque] [RED] PN_SPV_DIR no entró "
                            "en el entorno: solo se usará %s\n", bdir);
    } else {
        fprintf(stderr, "[arranque] [RED] shaders: ruta SPIR-V no válida "
                        "o distinta de la fila chain; solo se usará %s\n", bdir);
    }
    snprintf(bimg, sizeof bimg, "%s.img", bdir);
    /* r23: la fila chain de pack.tsv es la cadena SPIR-V del packer y la
     * del host va en la fila msl (msl/b-<cadena host>): comparar chain
     * contra DMSH_CHAIN (r22) avisaba «reconstruir el juego» en packs
     * correctos, porque son dos cadenas distintas por diseño. */
    if (tsv->msl_rel[0]) {
        char esperado[512];
        snprintf(esperado, sizeof esperado, "msl/b-%s", DMSH_CHAIN);
        if (strcmp(tsv->msl_rel, esperado))
            fprintf(stderr, "[arranque] [RED] shaders: el pack declara "
                            "la librería %s y este motor busca %s; "
                            "hay que reconstruir el juego o actualizar "
                            "el motor\n", tsv->msl_rel, esperado);
    }
    static const char *const suf_fuente[] = {
        ".runtime.metal", "_b.metal", "_bp.metal"
    };
    /* r203 (01-5): en el pack propio, b-<cadena>/ o su
     * .img como enlace contaban como libreria presente
     * (opendir/stat siguen el enlace) y no salia el
     * [RED] de sin libreria, contra msl//shaders/
     * enlazadas rechazadas en preparar_interno. */
    if ((!es_enlace(bimg) && es_archivo_no_vacio(bimg)) ||
        (!es_enlace(bdir) &&
         (carpeta_con_sufijo(bdir, "_b.metallib", NULL) ||
          carpeta_con_sufijo(bdir, "_bp.metallib", NULL) ||
          contar_sufijos(bdir, suf_fuente, 3) > 0)))
        return;   /* hay librería que el host puede cargar */
    /* Carpetas SPIR-V del pack: la que declara la fila shaders (ruta
     * relativa validada, sin «..») y cualquier shaders/spv-* presente.
     * Derivar spv-<DMSH_CHAIN> (r22) nombraba una carpeta que ningún
     * pack real tiene: la cadena del packer no es la del host. */
    char dirs[8][1200];
    int ndirs = 0;
    if (tsv->shaders_rel[0] && tsv->shaders_rel[0] != '/' &&
        !spec_con_escape(tsv->shaders_rel) &&
        snprintf(dirs[ndirs], sizeof dirs[0], "%s/%s",
                 p->directorio_pack, tsv->shaders_rel) < (int)sizeof dirs[0] &&
        es_directorio(dirs[ndirs]))
        ndirs++;
    {
        char raiz[1200];
        if (snprintf(raiz, sizeof raiz, "%s/shaders",
                     p->directorio_pack) < (int)sizeof raiz) {
            DIR *d = opendir(raiz);
            struct dirent *e;
            while (d && (e = readdir(d)) && ndirs < 8) {
                if (strncmp(e->d_name, "spv-", 4) || !e->d_name[4])
                    continue;
                char cand[1200];
                if (snprintf(cand, sizeof cand, "%s/%s", raiz, e->d_name) >=
                    (int)sizeof cand || !es_directorio(cand))
                    continue;
                int repetida = 0;
                for (int i = 0; i < ndirs; i++)
                    if (!strcmp(dirs[i], cand)) repetida = 1;
                if (!repetida) snprintf(dirs[ndirs++], sizeof dirs[0], "%s", cand);
            }
            if (d) closedir(d);
        }
    }
    int nspv = 0, nfuente = 0;
    for (int i = 0; i < ndirs; i++) {
        int n = 0;
        carpeta_con_sufijo(dirs[i], ".spv", &n);
        nspv += n;
        nfuente += contar_sufijos(dirs[i], suf_fuente, 3);
    }
    if (nfuente > 0) return;   /* fuente MSL en la carpeta SPV: compila en proceso */
    if (nspv > 0)
        fprintf(stderr, "[arranque] [RED] shaders: el pack trae %d "
                        "shaders en SPIR-V (%s) sin convertir y el host "
                        "Metal busca la librería en %s "
                        "(<clave>_b.metallib o <clave>_b.runtime.metal + "
                        "<clave>_b.json): la conversión SPV→MSL del "
                        "packer no dejó librería, el juego saldrá sin shaders "
                        "NVN\n", nspv, dirs[0], bdir);
    else
        fprintf(stderr, "[arranque] [RED] shaders: no hay librería de "
                        "shaders en %s ni SPIR-V en %s/shaders/spv-*: "
                        "el juego saldrá sin shaders NVN\n",
                bdir, p->directorio_pack);
}

/* Log del host a archivo, como main.m (freopen a Documents/log.txt,
 * line-buffered) y nxlaunch.c (dup2 a 1 y 2): nada se pierde si el
 * proceso muere, y el log sobrevive para compartirlo. Una sola vez. */
static char g_ruta_registro[1200];   /* r200 (01-8) */

const char *pn_arranque_ruta_registro(void) {
    return g_ruta_registro[0] ? g_ruta_registro : NULL;
}

static int abrir_registro(const char *ruta) {
    /* Serializado: el chequeo atómico dejaba pasar a dos hilos a la
     * vez, que renombraban el log el uno bajo el otro y hacían dup2
     * dos veces sobre 1/2. */
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    static int abierto;
    /* r300 (01-1): que flujos (1/2) ya apuntan al log de
     * g_ruta_registro. Con un dup2 dentro y el otro fallido se
     * marcaba abierto y el reintento con la misma ruta volvia 0
     * por la guarda de abajo aunque un flujo nunca se redirigio:
     * media consola fuera del log para todo el proceso, dado por
     * bueno. El reintento completa solo el flujo que falta, en
     * append y sin renombrar ni truncar el log vivo. */
    static int flujo1, flujo2;
    pthread_mutex_lock(&mu);
    /* r239 (01-4): «una sola vez» era por proceso, no por ruta: un
     * intento en ERROR tras abrir el log y un reintento con otro
     * juego (sin precarga, permitido) seguia escribiendo en el log
     * del primer titulo y pn_arranque_ruta_registro apuntaba ahi.
     * Misma ruta, nada que hacer; otra, se redirige 1/2 al nuevo
     * archivo como en la primera apertura. Si la nueva no abre, el
     * log viejo sigue puesto y el aviso de preparar lo dice. */
    if (abierto && !strcmp(g_ruta_registro, ruta)) {
        if (flujo1 && flujo2) {
            pthread_mutex_unlock(&mu); return 0;
        }
        int fd = open(ruta, O_WRONLY | O_APPEND | O_NOFOLLOW |
                            O_CLOEXEC);
        if (fd < 0) { pthread_mutex_unlock(&mu); return -1; }
        fflush(stdout);
        fflush(stderr);
        int d;
        if (!flujo1) {
            do { d = dup2(fd, 1); } while (d < 0 && errno == EINTR);
            flujo1 = d >= 0;
        }
        if (!flujo2) {
            do { d = dup2(fd, 2); } while (d < 0 && errno == EINTR);
            flujo2 = d >= 0;
        }
        if (fd > 2) close(fd);
        if (!flujo1 || !flujo2) {
            pthread_mutex_unlock(&mu); return -1;
        }
        if (setvbuf(stdout, NULL, _IOLBF, 0) != 0 ||
            setvbuf(stderr, NULL, _IOLBF, 0) != 0)
            fprintf(stderr, "[arranque] aviso: el log no quedo con "
                            "buffer por linea\n");
        pthread_mutex_unlock(&mu);
        return 0;
    }
    /* r201 (01-10): prev[1024] truncaba con rutas de 1019+ y el
     * .prev no se guardaba en silencio; y una ruta de 1200+
     * truncaba g_ruta_registro, con lo que compartir el registro
     * leia otra ruta. Ruta que no cabe: no se abre. */
    if (strlen(ruta) >= sizeof g_ruta_registro) {
        pthread_mutex_unlock(&mu);
        return -1;
    }
    /* r204 (01-1): ruta como carpeta se renombraba a .prev (la
     * carpeta del jugador cambiaba de sitio) y como FIFO/socket,
     * si el rename fallaba (.prev es carpeta), el open O_WRONLY
     * colgaba el arranque para siempre. Solo archivo regular o
     * enlace (que el rename aparta, r200) se toca. */
    struct stat st_log;
    int habia_log = lstat(ruta, &st_log) == 0;   /* r244 (01-4) */
    if (habia_log && !S_ISREG(st_log.st_mode) &&
        !S_ISLNK(st_log.st_mode)) {
        pthread_mutex_unlock(&mu);
        return -1;
    }
    /* El anterior se guarda como .prev, como log.prev.txt de main.m. */
    char prev[sizeof g_ruta_registro + 8];
    if (snprintf(prev, sizeof prev, "%s.prev", ruta) < (int)sizeof prev) {
        unlink(prev);
        /* r244 (01-4): rename sin mirar: con .prev como carpeta el
         * log anterior no se guardaba y el open de abajo lo
         * truncaba en silencio, contra el .prev prometido. Aun
         * se puede decir por la consola, antes del dup2. */
        if (habia_log && rename(ruta, prev) != 0)
            fprintf(stderr, "[arranque] aviso: no se pudo guardar "
                            "el log anterior como .prev (%s); se "
                            "sobrescribe\n", strerror(errno));
    }
    /* r200 (01-10): sin O_NOFOLLOW, si el rename a .prev
     * fallaba (p. ej. .prev es una carpeta) y ruta era un
     * enlace, el open lo seguia y truncaba el destino
     * fuera de logs/. Con el enlace apartado por el rename
     * el archivo se crea igual; si no se pudo apartar, el
     * aviso de log no abierto manda. */
    int fd = open(ruta, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND |
                        O_NOFOLLOW | O_CLOEXEC, 0644);
    /* Si open falla no se marca abierto: un reintento tras crear la
     * carpeta del log debe poder abrirlo (antes el primer fallo
     * envenenaba el log para todo el proceso). */
    if (fd < 0) { pthread_mutex_unlock(&mu); return -1; }
    fflush(stdout);
    fflush(stderr);
    /* r205 (01-7): dup2 interrumpido por señal (EINTR) dejaba un
     * solo flujo redirigido y marcado abierto para siempre, sin
     * reintento posible. Reintentar el interrumpido, como las
     * lecturas/escrituras de este archivo. */
    int d1, d2;
    do { d1 = dup2(fd, 1); } while (d1 < 0 && errno == EINTR);
    do { d2 = dup2(fd, 2); } while (d2 < 0 && errno == EINTR);
    if (d1 < 0 || d2 < 0) {
        /* Si uno entró, stdout/stderr ya apunta al log: marcar
         * abierto o el reintento renombra el log bajo el fd vivo,
         * y anotar cual entro para que el reintento con la misma
         * ruta complete el otro en vez de darlo por abierto. */
        if (d1 >= 0 || d2 >= 0) {
            abierto = 1;
            flujo1 = d1 >= 0;
            flujo2 = d2 >= 0;
            snprintf(g_ruta_registro, sizeof g_ruta_registro, "%s", ruta);
        }
        if (fd > 2) close(fd);
        pthread_mutex_unlock(&mu);
        return -1;
    }
    abierto = 1;
    flujo1 = flujo2 = 1;
    snprintf(g_ruta_registro, sizeof g_ruta_registro, "%s", ruta);
    if (fd > 2) close(fd);
    /* r244 (01-4): setvbuf sin mirar: sin line-buffered el log
     * podia quedar en el buffer y perderse al morir el proceso. */
    if (setvbuf(stdout, NULL, _IOLBF, 0) != 0 ||
        setvbuf(stderr, NULL, _IOLBF, 0) != 0)
        fprintf(stderr, "[arranque] aviso: el log no quedo con "
                        "buffer por linea\n");
    pthread_mutex_unlock(&mu);
    return 0;
}

static pn_arranque_resultado_t preparar_interno(const pn_arranque_params_t *p,
                                                char *error, size_t capacidad_error) {
    char motivo[512];
    if (!p)
        return rechazar(PN_ARRANQUE_ARGUMENTO_INVALIDO,
                        "Faltan los datos del juego que se quiere lanzar.",
                        error, capacidad_error);
    pthread_mutex_lock(&g_mu);
    pn_arranque_estado_t estado = g_estado;
    pthread_mutex_unlock(&g_mu);
    /* TERMINADO también: el host no se rearranca en el mismo proceso
     * (estado residual de módulos/env/señales entre títulos); el hilo
     * del host sale del proceso tras terminar, pero entre el retorno
     * y el _exit no debe colarse una segunda preparación. */
    if (estado == PN_ARRANQUE_PREPARADO || estado == PN_ARRANQUE_EN_MARCHA ||
        estado == PN_ARRANQUE_TERMINADO)
        return rechazar(PN_ARRANQUE_YA_PREPARADO,
                        "Ya hay un juego preparado en este proceso: el host "
                        "corre un juego por proceso, como en Android. Cierra "
                        "la app para lanzar otro.",
                        error, capacidad_error);
    if (vacio(p->title_id) || vacio(p->directorio_pack) ||
        vacio(p->romfs) || vacio(p->ruta_perfil))
        return rechazar(PN_ARRANQUE_ARGUMENTO_INVALIDO,
                        "Falta el title ID, la carpeta del pack construido, "
                        "el RomFS o el perfil del juego.",
                        error, capacidad_error);
    /* r204 (01-4): un title ID que no es 16 hex pasaba tal cual al
     * log (con saltos/controles forjaba lineas del registro que se
     * comparte) y solo se comparaba si pack.tsv traia su fila. */
    {
        unsigned long long titulo_num = 0;
        if (!titulo_hex16(p->title_id, &titulo_num))
            return rechazar(PN_ARRANQUE_ARGUMENTO_INVALIDO,
                            "El title ID no es el de 16 dígitos "
                            "hexadecimales de un juego. Vuelve a "
                            "escanear la biblioteca.",
                            error, capacidad_error);
    }
    /* La precarga de un intento anterior ya cargó los módulos de su
     * pack y no se puede deshacer (dm_host_preload_start es una vez por
     * proceso): reintentar con el mismo pack vale, con otro se rechaza
     * aquí en español en vez de morir en el hilo del host. */
    if (g_pack_precargado && strcmp(g_pack_precargado, p->directorio_pack) != 0)
        return rechazar(PN_ARRANQUE_YA_PREPARADO,
                        "Ya se precargó otro juego en este proceso: el host "
                        "corre un juego por proceso, como en Android. Cierra "
                        "la app para lanzar otro.",
                        error, capacidad_error);
    /* Validación antes de comprometer el proceso: lo que falte se
     * dice aquí en español, no con un die() en la precarga. */
    /* r204 (01-2): el pack mismo enlazado pasaba (stat sigue el
     * enlace) y servia el pack de otra carpeta, contra
     * packSinEnlaces de Swift; los enlaces de dentro ya se
     * rechazaban (r201-r203), el de la raiz no. */
    if (es_enlace(p->directorio_pack))
        return rechazar(PN_ARRANQUE_ARGUMENTO_INVALIDO,
                        "La carpeta del pack construido es un enlace "
                        "simbólico: tiene que ser la carpeta de verdad "
                        "dentro de packs/. Quita el enlace o construye "
                        "de nuevo.",
                        error, capacidad_error);
    if (!es_directorio(p->directorio_pack)) {
        snprintf(motivo, sizeof motivo,
                 "La carpeta del pack construido no existe: %s. Construye "
                 "el juego antes de jugar.", p->directorio_pack);
        return rechazar(PN_ARRANQUE_FALTA_ARCHIVO, motivo, error, capacidad_error);
    }
    pn_pack_tsv_t pack_tsv;
    if (!leer_pack_tsv(p->directorio_pack, &pack_tsv) || !pack_tiene_main(p))
        return rechazar(PN_ARRANQUE_FALTA_ARCHIVO,
                        "Falta pack.tsv o main.patched.bin, o el pack está "
                        "dañado. Vuelve a construir el juego.",
                        error, capacidad_error);
    /* r28: el espejo del hermano que faltaba en el pack propio:
     * application/program declarados de otra aplicación/programa
     * pasaban (solo se miraba target/title_id) y el descubrimiento
     * de hermanos y el RomFS por índice trabajaban sobre una
     * declaración que no es la de este título. El packer escribe
     * application = title_id & ~0xff y program = title_id & 0xff
     * (solo con byte bajo != 0); sin fila, no se exige nada. */
    unsigned long long titulo_propio = 0, aplicacion_propia = 0;
    int declaracion_ajena =
        pack_tsv.aplicacion[0] &&
        titulo_hex16(p->title_id, &titulo_propio) &&
        (!titulo_hex16(pack_tsv.aplicacion, &aplicacion_propia) ||
         aplicacion_propia != (titulo_propio & ~0xffULL));
    if (!declaracion_ajena && pack_tsv.tiene_programa &&
        titulo_hex16(p->title_id, &titulo_propio) &&
        pack_tsv.programa != (int)(titulo_propio & 0xff))
        declaracion_ajena = 1;
    if (pack_tsv.invalido || declaracion_ajena ||
        (pack_tsv.destino[0] && strcasecmp(pack_tsv.destino, "ios")) ||
        (pack_tsv.titulo[0] && strcasecmp(pack_tsv.titulo, p->title_id)))
        return rechazar(PN_ARRANQUE_ARGUMENTO_INVALIDO,
                        "El pack es de otra plataforma o de otro juego. "
                        "Vuelve a construirlo para iOS.",
                        error, capacidad_error);
    if (pack_tsv.tiene_shaders && !es_archivo_no_vacio(p->ruta_mapa_shaders))
        return rechazar(PN_ARRANQUE_FALTA_ARCHIVO,
                        "El pack declara shaders pero falta shader_map.tsv. "
                        "Vuelve a construir el juego.",
                        error, capacidad_error);
    /* r202 (01-9): en el hermano msl/ y shaders/spv-*
     * enlazados se rechazan (r200), pero en el pack propio
     * msl/ o shaders/ como enlace servian la libreria de
     * otra carpeta (DM_MSL_DIR/PN_SPV_DIR a traves de el),
     * contra packSinEnlaces de Swift. */
    {
        char ruta_shaders[1200];
        int shaders_enlace =
            snprintf(ruta_shaders, sizeof ruta_shaders, "%s/shaders",
                     p->directorio_pack) < (int)sizeof ruta_shaders &&
            es_enlace(ruta_shaders);
        if (es_enlace(p->directorio_msl) || shaders_enlace)
            return rechazar(PN_ARRANQUE_ARGUMENTO_INVALIDO,
                            "La carpeta msl/ o shaders/ del pack es un "
                            "enlace simbólico: la librería de shaders "
                            "tiene que ser una carpeta de verdad dentro "
                            "del pack. Quita el enlace o construye de "
                            "nuevo.",
                            error, capacidad_error);
    }
    /* r203 (01-4): profile.bin/shader_map.tsv/seed.bin
     * enlazados pasaban es_archivo_no_vacio (stat sigue
     * el enlace) y DM_PROFILE_PATH/DM_NVN_SHMAP/
     * DM_PROFILE_SEED servian el archivo de otra
     * carpeta, contra archivoEnPack de Swift, que los
     * rechaza; programs.bin ya va con O_NOFOLLOW. */
    if (es_enlace(p->ruta_perfil) ||
        es_enlace(p->ruta_mapa_shaders) ||
        es_enlace(p->ruta_semilla))
        return rechazar(PN_ARRANQUE_ARGUMENTO_INVALIDO,
                        "El profile.bin, el shader_map.tsv o el "
                        "seed.bin del pack es un enlace simbólico: "
                        "tienen que ser archivos de verdad dentro "
                        "del pack. Quita el enlace o construye de "
                        "nuevo.",
                        error, capacidad_error);
    if (!es_archivo_no_vacio(p->ruta_perfil)) {
        snprintf(motivo, sizeof motivo,
                 "Falta el perfil del juego (%s): sin DM_PROFILE_PATH el "
                 "host genérico no arranca. Llega con el kit/construcción.",
                 p->ruta_perfil);
        return rechazar(PN_ARRANQUE_FALTA_ARCHIVO, motivo, error, capacidad_error);
    }
    /* DM_ROMFS puede ser especificación (nsp:/<archivo>.nup:…), no
     * ruta. r204 (01-3): cualquier valor con ':' se daba por bueno
     * sin mirar si existia («nsp:/borrado», «basura:x») y el fallo
     * llegaba die() en la precarga; la misma existencia que ya se
     * exige a las filas romfs_program (spec_romfs_existe). */
    if (!spec_romfs_existe(p->romfs)) {
        snprintf(motivo, sizeof motivo,
                 "El RomFS del juego no existe: %s.", p->romfs);
        return rechazar(PN_ARRANQUE_FALTA_ARCHIVO, motivo, error, capacidad_error);
    }
    /* r204 (01-6): prod.keys enlazado servia las claves de otra
     * carpeta (stat sigue el enlace), como profile/seed/mapa ya
     * rechazados en r203. */
    if (es_enlace(p->ruta_claves))
        return rechazar(PN_ARRANQUE_ARGUMENTO_INVALIDO,
                        "El prod.keys es un enlace simbólico: tiene que "
                        "ser el archivo de verdad. Quita el enlace o "
                        "vuelve a importar tus claves.",
                        error, capacidad_error);
    if (!vacio(p->ruta_claves) && !es_archivo_no_vacio(p->ruta_claves)) {
        snprintf(motivo, sizeof motivo,
                 "Las claves (prod.keys) no están en %s.", p->ruta_claves);
        return rechazar(PN_ARRANQUE_FALTA_ARCHIVO, motivo, error, capacidad_error);
    }
    if (!vacio(p->ruta_mapa_shaders) && !es_archivo_no_vacio(p->ruta_mapa_shaders))
        fprintf(stderr, "[arranque] aviso: DM_NVN_SHMAP apunta a un archivo "
                        "que no existe (%s); el backend Metal lo dirá al "
                        "cargar shaders\n", p->ruta_mapa_shaders);

    /* r20: si un intento anterior precargó y quedó en ERROR, su hilo de
     * precarga puede seguir leyendo env/cwd: esperar a que termine antes
     * de mutar el entorno de este intento (la carga ya hecha es del mismo
     * pack, comprobado arriba; dm_host_preload_start no relanzará). */
    if (g_pack_precargado) dm_host_preload_wait();

    /* r204 (01-7): guardado/temporal/raiz/aoc enlazados pasaban
     * crear_directorio (stat sigue el enlace) y la partida, el
     * programs.tsv y los DLC se escribian en la carpeta apuntada,
     * contra las guardas de enlace de Swift. r204 (01-8): HOME/
     * TMPDIR/cwd como archivo o enlace se fijaban sin mirar y el
     * chdir fallido solo avisaba, siguiendo con el cwd anterior. */
    {
        const char *enlazables[] = {p->directorio_guardado,
                                    p->directorio_temporal,
                                    p->directorio_raiz, p->directorio_aoc,
                                    p->directorio_casa, p->directorio_tmp,
                                    p->directorio_trabajo};
        for (size_t i = 0; i < sizeof enlazables / sizeof *enlazables; i++)
            if (es_enlace(enlazables[i]))
                return rechazar(PN_ARRANQUE_ARGUMENTO_INVALIDO,
                                "Una carpeta del juego (partida, "
                                "temporal, raíz, DLC, casa o trabajo) es "
                                "un enlace simbólico: tiene que ser una "
                                "carpeta de verdad. Quita el enlace y "
                                "vuelve a jugar.",
                                error, capacidad_error);
        struct stat st_dir;
        const char *deben_existir[] = {p->directorio_tmp,
                                       p->directorio_trabajo};
        for (size_t i = 0; i < sizeof deben_existir / sizeof *deben_existir;
             i++)
            if (!vacio(deben_existir[i]) &&
                !es_directorio(deben_existir[i]))
                return rechazar(PN_ARRANQUE_FALTA_ARCHIVO,
                                "La carpeta temporal o de trabajo del "
                                "juego no existe o no es una carpeta. "
                                "Cierra la app y vuelve a abrirla.",
                                error, capacidad_error);
        if (!vacio(p->directorio_casa) &&
            lstat(p->directorio_casa, &st_dir) == 0 &&
            !S_ISDIR(st_dir.st_mode))
            return rechazar(PN_ARRANQUE_ARGUMENTO_INVALIDO,
                            "La carpeta casa del juego no es una "
                            "carpeta. Quita lo que haya en su sitio y "
                            "vuelve a jugar.",
                            error, capacidad_error);
    }
    /* Carpetas del juego, como boot_env/GameActivity (mkdirs). */
    const char *carpetas[] = {p->directorio_guardado, p->directorio_temporal,
                              p->directorio_raiz, p->directorio_aoc,
                              p->directorio_msl, p->directorio_casa};
    for (size_t i = 0; i < sizeof carpetas / sizeof *carpetas; i++) {
        if (vacio(carpetas[i])) continue;
        if (crear_directorio(carpetas[i]) != 0) {
            snprintf(motivo, sizeof motivo,
                     "No se pudo crear la carpeta %s (%s).",
                     carpetas[i], strerror(errno));
            return rechazar(PN_ARRANQUE_FALTA_ARCHIVO, motivo, error, capacidad_error);
        }
    }

    /* Límite de descriptores: iOS arranca en 256 y el host lo sube a
     * 4096 en peanuts_host_main, pero la precarga (que abre módulos,
     * RomFS y cachés) corre antes que main: sin esto la precarga y el
     * packer comparten los 256 con la biblioteca. Mismo tope que main. */
    {
        struct rlimit rl;
        if (!getrlimit(RLIMIT_NOFILE, &rl) && rl.rlim_cur < 4096) {
            rl.rlim_cur = rl.rlim_max < 4096 ? rl.rlim_max : 4096;
            if (setrlimit(RLIMIT_NOFILE, &rl) != 0)
                fprintf(stderr, "[arranque] aviso: no se pudo subir el límite de descriptores (%s)\n",
                        strerror(errno));
        }
    }

    /* Log primero: todo lo que sigue queda registrado. */
    if (!vacio(p->ruta_registro) && abrir_registro(p->ruta_registro) != 0)
        fprintf(stderr, "[arranque] aviso: no se pudo abrir el log %s (%s); "
                        "el host escribe en la consola\n",
                p->ruta_registro, strerror(errno));
    fprintf(stderr, "[arranque] juego %s, pack %s\n", p->title_id, p->directorio_pack);

    tirar_env_online_previo();
    /* Antes de las rutas del launcher: tirar el env.txt del intento
     * anterior no debe borrar una clave que este intento acaba de
     * fijar (DM_FONT_DIR puede venir de ambos). */
    capturar_originales();
    tirar_env_txt_previo();

    /* r204 (01-6): fuentes sin validar: directorio_fuentes o la
     * fuente del firmware como enlace/FIFO/archivo vacio se
     * fijaban tal cual y el lector de fuentes leia de otra
     * carpeta o se colgaba; Swift ya los guarda, el host no.
     * Invalidas: [RED] y no se fijan (son opcionales). */
    const char *dir_fuentes = p->directorio_fuentes;
    if (!vacio(dir_fuentes) &&
        (es_enlace(dir_fuentes) || !es_directorio(dir_fuentes))) {
        fprintf(stderr, "[arranque] [RED] la carpeta de fuentes (%s) "
                        "no es una carpeta de verdad: DM_FONT_DIR no "
                        "se fija\n", dir_fuentes);
        dir_fuentes = NULL;
    }
    const char *fuente_fw = p->ruta_fuente_firmware;
    if (!vacio(fuente_fw) &&
        (es_enlace(fuente_fw) || !es_archivo_no_vacio(fuente_fw))) {
        fprintf(stderr, "[arranque] [RED] la fuente del firmware "
                        "(%s) no es un archivo de verdad: "
                        "DM_SHARED_FONT no se fija\n", fuente_fw);
        fuente_fw = NULL;
    }
    const char *fuente_fw_ext = p->ruta_fuente_firmware_ext;
    if (!vacio(fuente_fw_ext) &&
        (es_enlace(fuente_fw_ext) || !es_archivo_no_vacio(fuente_fw_ext))) {
        fprintf(stderr, "[arranque] [RED] la fuente del firmware "
                        "(%s) no es un archivo de verdad: "
                        "DM_SHARED_FONT_EXT no se fija\n", fuente_fw_ext);
        fuente_fw_ext = NULL;
    }
    /* Rutas del launcher primero… r204 (01-9): si una no entra en
     * el entorno se rechaza aqui, sin precargar. */
    int env_ok = 1;
    env_ok &= fijar_env_launcher("DM_ROMFS", p->romfs);
    env_ok &= fijar_env_launcher("DM_SAVE", p->directorio_guardado);
    env_ok &= fijar_env_launcher("DM_TEMP", p->directorio_temporal);
    env_ok &= fijar_env_launcher("DM_ROOT", p->directorio_raiz);
    env_ok &= fijar_env_launcher("DM_AOC_DIR", p->directorio_aoc);
    env_ok &= fijar_env_launcher("DM_PROFILE_PATH", p->ruta_perfil);
    fijar_programas_perfil(p->ruta_programas);
    /* Android pasa DM_PROFILE_SEED="" cuando no hay semilla: el host
     * lo distingue de no fijado solo en el log; se hace igual. */
    if (setenv("DM_PROFILE_SEED", p->ruta_semilla ? p->ruta_semilla : "",
               1) != 0)
        env_ok = 0;
    /* r242 (01-3): se registraba como fijada aunque el setenv
     * hubiera fallado y preparar se rechazara despues: el log
     * compartido decia un entorno que el host nunca vio. */
    else registrar_env("DM_PROFILE_SEED", p->ruta_semilla ? p->ruta_semilla : "");
    env_ok &= fijar_env_launcher("DM_NX_KEYS", p->ruta_claves);
    env_ok &= fijar_env_launcher("DM_MSL_DIR", p->directorio_msl);
    env_ok &= fijar_env_launcher("DM_NVN_SHMAP", p->ruta_mapa_shaders);
    /* launcher, no fijar_env: un reintento sin el dato heredaba el
     * del intento en ERROR (misma clase que R1 tapó en las rutas).
     * DM_FONT_DIR sigue perdiendo contra el env.txt del jugador,
     * que se aplica después y no la protege. */
    env_ok &= fijar_env_launcher("DM_FONT_DIR", dir_fuentes);
    /* Fuentes del firmware del jugador (r102): el constructor las
     * extrae a trabajo/<title>/fuentes y nadie las fijaba, así que
     * el juego degradaba a la de reserva y el "sysfont:" del
     * companion leía ausente. Como DM_FONT_DIR, la línea del
     * jugador en env.txt gana (no van protegidas); sin valor se
     * limpian, no se heredan del intento anterior. */
    env_ok &= fijar_env_launcher("DM_SHARED_FONT", fuente_fw);
    env_ok &= fijar_env_launcher("DM_SHARED_FONT_EXT", fuente_fw_ext);
    if (!env_ok)
        return rechazar(PN_ARRANQUE_ARGUMENTO_INVALIDO,
                        "No se pudo fijar el entorno del juego (sin "
                        "memoria): cierra la app y vuelve a intentarlo.",
                        error, capacidad_error);
    /* Sin valor manda el original del proceso (el contenedor), no el
     * que fijara un intento en ERROR. */
    if (!vacio(p->directorio_casa)) {
        if (!fijar_env("HOME", p->directorio_casa))
            return rechazar(PN_ARRANQUE_ARGUMENTO_INVALIDO,
                            "No se pudo fijar el entorno del juego (sin "
                            "memoria): cierra la app y vuelve a "
                            "intentarlo.",
                            error, capacidad_error);
    } else restaurar_env_original("HOME", g_home_original, g_home_capturado); /* r205 (01-1) */
    if (!vacio(p->directorio_tmp)) {
        if (!fijar_env("TMPDIR", p->directorio_tmp))
            return rechazar(PN_ARRANQUE_ARGUMENTO_INVALIDO,
                            "No se pudo fijar el entorno del juego (sin "
                            "memoria): cierra la app y vuelve a "
                            "intentarlo.",
                            error, capacidad_error);
    } else restaurar_env_original("TMPDIR", g_tmp_original, g_tmp_capturado); /* r205 (01-1) */

    /* …y el env.txt del jugador al final, que gana salvo protegidas.
     * Ahí van los DM_* de ajustes (fps, present, thermal cap del
     * perfil ya fusionado por Swift): 120 Hz solo si el perfil/ajuste
     * lo pide (DM_PRESENT_HZ=120 + DM_VSYNC_HZ=120, como fpsModeEnv
     * de Android), nunca forzado aquí. */
    /* pack.tsv del motor (r22): romfs_program antes del env.txt del
     * jugador, que gana si fija DM_ROMFS_PROGRAM_<n> a mano. */
    aplicar_romfs_program(p, &pack_tsv);
    aplicar_programas_hermanos(p, &pack_tsv);
    aplicar_env_txt(p->env_txt);
    preparar_libreria_shaders(p, &pack_tsv);

    if (p->hz_pantalla > 0) {
        const char *present = getenv("DM_PRESENT_HZ");
        /* r201 (01-3): atoi decia 120 para «120fps» y valores
         * que el lector (nvn_present.c) convierte a 60, y con
         * digitos enormes era UB. Mismo parseo acotado que el
         * lector, solo para el log: vacio/invalido/negativo/
         * >240/basura/1..14 -> 60; 0 y 15..240 tal cual. */
        int hz = 60;
        if (present) {
            const char *s = present;
            while (*s == ' ' || *s == '\t' || *s == '\r' || *s == '\n') s++;
            const char *fin = s + strlen(s);
            while (fin > s && strchr(" \t\r\n", fin[-1])) fin--;
            if (fin > s && fin - s <= 10) {
                char buf[16];
                memcpy(buf, s, (size_t)(fin - s)); buf[fin - s] = '\0';
                char *resto = NULL;
                long v = strtol(buf, &resto, 10);
                if (resto && !*resto && v >= 0 && v <= 240 &&
                    (v == 0 || v >= 15))
                    hz = (int)v;
            }
        }
        fprintf(stderr, "[arranque] pantalla %d Hz, DM_PRESENT_HZ=%d%s\n",
                p->hz_pantalla, hz,
                hz > p->hz_pantalla
                    ? " (por encima de la pantalla: el display link manda)"
                    : "");
    }

    /* r244 (01-1): chdir fallido solo avisaba y preparar devolvia
     * OK: la precarga corria con el cwd anterior (o el del intento
     * en ERROR al restaurar) y las rutas relativas del host iban
     * a otra carpeta con el arranque dado por bueno. Como el env
     * que no entra (r204 (01-9)): se rechaza antes de precargar. */
    if (!vacio(p->directorio_trabajo)) {
        if (chdir(p->directorio_trabajo) != 0) {
            snprintf(motivo, sizeof motivo,
                     "No se pudo entrar en la carpeta de trabajo "
                     "del juego (%s): cierra la app y vuelve a "
                     "intentarlo.", strerror(errno));
            if (g_cwd_original) (void)chdir(g_cwd_original);
            return rechazar(PN_ARRANQUE_FALTA_ARCHIVO, motivo,
                            error, capacidad_error);
        }
    } else if (g_cwd_original && chdir(g_cwd_original) != 0) {
        /* no el cwd del intento anterior */
        snprintf(motivo, sizeof motivo,
                 "No se pudo volver a la carpeta de trabajo "
                 "original (%s): cierra la app y vuelve a "
                 "intentarlo.", strerror(errno));
        return rechazar(PN_ARRANQUE_FALTA_ARCHIVO, motivo,
                        error, capacidad_error);
    }

    /* strdup antes de comprometer el estado: si falla, el estado no
     * debe quedar PREPARADO con argv a NULL (front_ios_boot_ok diría
     * que sí y el host arrancaría con un argumento nulo). */
    char *argv0 = strdup("peanuts"), *argv1 = strdup(p->directorio_pack);
    /* r20: el pack precargado se registra antes de publicar PREPARADO y
     * su strdup se comprueba: antes se hacía tras soltar g_mu y si
     * fallaba quedaba NULL, con lo que un reintento con OTRO pack no se
     * rechazaba y la precarga vieja mandaba sobre el juego nuevo. */
    char *pack = g_pack_precargado ? NULL : strdup(p->directorio_pack);
    if (!argv0 || !argv1 || (!g_pack_precargado && !pack)) {
        free(argv0); free(argv1); free(pack);
        return rechazar(PN_ARRANQUE_ARGUMENTO_INVALIDO,
                        "Sin memoria para preparar el arranque.",
                        error, capacidad_error);
    }
    pthread_mutex_lock(&g_mu);
    if (!g_pack_precargado) g_pack_precargado = pack;
    /* El argv anterior NO se libera: si un intento anterior llegó a
     * precargar y luego quedó en ERROR (p. ej. falló crear el hilo),
     * su hilo de precarga puede seguir leyendo esas cadenas; liberarlas
     * era un use-after-free en el reintento. Son dos cadenas por
     * proceso, como el resto del estado de un juego por proceso. */
    g_argv[0] = argv0;
    g_argv[1] = argv1;
    g_argv[2] = NULL;
    g_estado = PN_ARRANQUE_PREPARADO;
    g_ultimo_foco = -1;   /* r103 (01-2): foco de un arranque anterior no se repite en este */
    g_mensaje[0] = '\0';
    pthread_mutex_unlock(&g_mu);

    /* Precarga en segundo plano con los mismos argumentos que luego
     * recibe peanuts_host_main (main.c lo exige item a item): carga
     * de módulos en paralelo con presentar la ventana, como main.m.
     * El entorno ya está fijado, que es lo que la precarga lee. Si la
     * ventana ya booteó y main reclamó la carga síncrona, esto no
     * relanza nada (r20, g_pre.claimed en main.c). */
    dm_host_preload_start(2, g_argv);
    fprintf(stderr, "[arranque] precarga del host en marcha; "
                    "presenta la ventana del juego\n");
    escribir_error(error, capacidad_error, "");
    return PN_ARRANQUE_OK;
}

pn_arranque_resultado_t pn_arranque_preparar(const pn_arranque_params_t *p,
                                             char *error, size_t capacidad_error) {
    if (atomic_exchange(&g_preparando, 1))
        return rechazar(PN_ARRANQUE_YA_PREPARADO,
                        "Ya se está preparando un juego en este proceso.",
                        error, capacidad_error);
    pn_arranque_resultado_t r = preparar_interno(p, error, capacidad_error);
    atomic_store(&g_preparando, 0);
    return r;
}

pn_arranque_estado_t pn_arranque_estado(void) {
    pthread_mutex_lock(&g_mu);
    pn_arranque_estado_t e = g_estado;
    pthread_mutex_unlock(&g_mu);
    return e;
}

const char *pn_arranque_estado_texto(void) {
    switch (pn_arranque_estado()) {
        case PN_ARRANQUE_SIN_PREPARAR: return "Sin juego preparado";
        case PN_ARRANQUE_PREPARADO:    return "Juego preparado, cargando";
        case PN_ARRANQUE_EN_MARCHA:    return "Juego en marcha";
        case PN_ARRANQUE_TERMINADO:    return "El juego terminó";
        case PN_ARRANQUE_ERROR:        return "No se pudo preparar el juego";
    }
    return "Estado desconocido";
}

const char *pn_arranque_mensaje(void) {
    /* Copia por hilo bajo el mutex: devolver g_mensaje tal cual dejaba
     * al llamante leyendo la cadena mientras rechazar() la reescribe
     * en otro hilo (lectura rasgada). El puntero vale hasta la
     * siguiente llamada en este hilo. */
    static _Thread_local char copia[512];
    pthread_mutex_lock(&g_mu);
    snprintf(copia, sizeof copia, "%s", g_mensaje);
    pthread_mutex_unlock(&g_mu);
    return copia;
}

int pn_arranque_codigo_salida(void) {
    pthread_mutex_lock(&g_mu);
    int rc = g_codigo_salida;
    pthread_mutex_unlock(&g_mu);
    return rc;
}

/* r239 (01-6): ERROR con precarga (fallo al crear el hilo del
 * host) es un juego comprometido sin arrancar, como ya trataba
 * pn_arranque_parar (r105): la ventana debe poder volver a
 * presentarse para reintentar front_ios_boot, no caer a la
 * etiqueta de «no preparado» sin salida. ERROR sin precarga
 * (validacion) sigue sin ventana. */
static int arranque_error_comprometido(void) {
    pthread_mutex_lock(&g_mu);
    int r = g_estado == PN_ARRANQUE_ERROR && g_pack_precargado != NULL;
    pthread_mutex_unlock(&g_mu);
    return r;
}

void *pn_arranque_vista_raiz(void) {
    pn_arranque_estado_t e = pn_arranque_estado();
    if (e == PN_ARRANQUE_SIN_PREPARAR ||
        (e == PN_ARRANQUE_ERROR && !arranque_error_comprometido()))
        return NULL;
    return front_ios_root();
}

void pn_arranque_evento_foco(int evento) {
    pthread_mutex_lock(&g_mu);
    g_ultimo_foco = evento;
    pthread_mutex_unlock(&g_mu);
    /* front_ios_focus_event ignora hasta que hay capa Metal; el
     * evento queda registrado arriba y front_ios_boot lo repite
     * si era resign/fondo (r102, 01-4). */
    front_ios_focus_event(evento);
}

void pn_arranque_nota(const char *linea) {
    if (linea) fprintf(stderr, "[arranque] %s\n", linea);
}

int pn_arranque_hz_pantalla(void) { return front_screen_max_fps(); }

pn_arranque_resultado_t pn_arranque_parar(char *error, size_t capacidad_error) {
    /* r105 (01-5): ERROR tras precargar (p. ej. no se pudo crear
     * el hilo del host) dejaba «Parar» rechazado y la ventana sin
     * salida aunque el proceso ya esta comprometido con el juego;
     * ERROR sin precarga (validacion) sigue sin parar nada. */
    pthread_mutex_lock(&g_mu);
    pn_arranque_estado_t estado = g_estado;
    int precargado = g_pack_precargado != NULL;
    pthread_mutex_unlock(&g_mu);
    if (estado != PN_ARRANQUE_EN_MARCHA &&
        estado != PN_ARRANQUE_PREPARADO &&
        !(estado == PN_ARRANQUE_ERROR && precargado)) {
        escribir_error(error, capacidad_error,
                       "No hay ningún juego en marcha que parar.");
        return PN_ARRANQUE_NO_PREPARADO;
    }
    fprintf(stderr, "[arranque] parada pedida: salida limpia del host\n");
    fflush(stderr);
    dm_host_shutdown("parada desde la biblioteca");   /* no vuelve: _exit(0) */
    return PN_ARRANQUE_OK;                            /* inalcanzable */
}

/* ---- Lo que front_ios.m espera de su main.m (definiciones fuertes) ---- */

int front_ios_boot_ok(void) {
    pn_arranque_estado_t e = pn_arranque_estado();
    /* r239 (01-6): ERROR comprometido tambien: front_ios_boot lo
     * reintenta (g_hilo_lanzado se reseteo al fallar) en vez de
     * que DmRootVC lo trate como «sin archivos» para siempre. */
    return e == PN_ARRANQUE_PREPARADO || e == PN_ARRANQUE_EN_MARCHA ||
           arranque_error_comprometido();
}

const char *front_ios_boot_message(void) {
    const char *m = pn_arranque_mensaje();
    return m[0] ? m : NULL;
}

static void *hilo_host(void *arg) {
    (void)arg;
    /* Pila alterna de señales para que el crash se imprima también
     * en este hilo (main.m boot_thread). */
    static char alt[65536];
    stack_t ss = {.ss_sp = alt, .ss_size = sizeof alt};
    sigaltstack(&ss, NULL);
    fprintf(stderr, "[arranque] peanuts_host_main en su hilo (64 MiB de pila)\n");
    int rc = peanuts_host_main(2, g_argv);
    fprintf(stderr, "[arranque] peanuts_host_main volvió con %d: el juego terminó\n", rc);
    pthread_mutex_lock(&g_mu);
    g_codigo_salida = rc;
    g_estado = PN_ARRANQUE_TERMINADO;
    pthread_mutex_unlock(&g_mu);
    /* Como nxlaunch.c: el host no se puede arrancar dos veces en un
     * proceso; al terminar el juego, el proceso termina con él. Se
     * da un margen al log antes de salir. */
    struct timespec ts = {0, 300000000};
    nanosleep(&ts, NULL);
    _exit(rc);
    return NULL;
}

/* Llamado por DmRootVC.startGame cuando la ventana y la capa Metal ya
 * existen (front_ios.m): sesión de audio corta y a jugar, como
 * main.m. Una sola vez por proceso. */
void front_ios_boot(void) {
    if (!front_ios_boot_ok()) {
        fprintf(stderr, "[arranque] front_ios_boot sin juego preparado: "
                        "el host no arranca\n");
        return;
    }
    if (atomic_exchange(&g_hilo_lanzado, 1)) return;
    /* r102 (01-4): un resign/fondo durante la presentación de la
     * ventana (antes de existir la capa Metal) se descartaba en
     * front_ios_focus_event y nadie lo repetía: el host arrancaba
     * como en primer plano y podía presentar Metal en segundo
     * plano. La capa ya existe aquí (startGame la crea antes de
     * llamar), así que se repite el último foco si era 0/1, antes
     * de crear el hilo guest. dm_focus_set es idempotente en el
     * mismo estado y los eventos llegan por el hilo principal,
     * como esta llamada, así que no hay carrera con un evento
     * nuevo entre la lectura y la repetición.
     * r246 (01-5): la sesión de audio se activaba antes de la
     * repetición, también naciendo en fondo: setActive en
     * segundo plano puede fallar o interrumpir el audio de otra
     * app con el juego aún sin verse, y la repetición solo
     * suspendía la salida, no la sesión ya activada. Repetir
     * primero y activar solo fuera de fondo; al volver, el
     * foco 2 ya reactiva la sesión (front_ios.m). */
    pthread_mutex_lock(&g_mu);
    int ultimo_foco = g_ultimo_foco;
    pthread_mutex_unlock(&g_mu);
    if (ultimo_foco == 0 || ultimo_foco == 1)
        front_ios_focus_event(ultimo_foco);
    if (ultimo_foco != 1) front_ios_audio_session();
    /* EN_MARCHA antes de crear el hilo: un host que terminara al
     * instante ponía TERMINADO y este hilo lo pisaba a EN_MARCHA. */
    pthread_mutex_lock(&g_mu);
    g_estado = PN_ARRANQUE_EN_MARCHA;
    pthread_mutex_unlock(&g_mu);
    pthread_attr_t a;
    pthread_t t;
    int rc = pthread_attr_init(&a);
    if (!rc) {
        // El guest necesita la pila grande. Con la predeterminada
        // el hilo arrancaría y podría desbordarla antes del menú.
        rc = pthread_attr_setstacksize(&a, 64u << 20);
        if (!rc) rc = pthread_create(&t, &a, hilo_host, NULL);
        pthread_attr_destroy(&a);
    }
    if (rc != 0) {
        fprintf(stderr, "[arranque] no se pudo crear el hilo del host: %s\n",
                strerror(rc));
        pthread_mutex_lock(&g_mu);
        g_estado = PN_ARRANQUE_ERROR;
        snprintf(g_mensaje, sizeof g_mensaje,
                 "No se pudo crear el hilo del juego (%s).", strerror(rc));
        pthread_mutex_unlock(&g_mu);
        /* Sin esto, un reintento que preparara bien nunca arrancaba:
         * g_hilo_lanzado quedaba a 1 y front_ios_boot volvía en
         * silencio con el juego preparado para siempre. */
        atomic_store(&g_hilo_lanzado, 0);
        return;
    }
    pthread_detach(t);
}

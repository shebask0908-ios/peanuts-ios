#ifndef PEANUTS_ARRANQUE_HOST_H
#define PEANUTS_ARRANQUE_HOST_H

#include <stddef.h>
/* r247: _Nullable/_Nonnull son de clang; con gcc (test local) se
 * definen vacíos para que la cabecera compile igual. */
#if !defined(__clang__) && !defined(__OBJC__)
#ifndef _Nullable
#define _Nullable
#endif
#ifndef _Nonnull
#define _Nonnull
#endif
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* r208 (05-2): estas funciones son raices -Wl,-u/-exported_symbol
 * del generador, pero sin visibilidad por defecto quedaban
 * private-extern con -fvisibility=hidden y el enlazador no las
 * exportaba (como los nxhost_peanuts_* de r207). */
#ifndef PN_PUENTE_API
#define PN_PUENTE_API __attribute__((visibility("default")))
#endif

/// Arranque real del host de Peanuts Native en iOS (frente 1/5).
///
/// Es el equivalente iOS de las dos piezas que arrancan el host en los
/// originales, fundidas en una porque aquí la app es biblioteca (muchos
/// juegos) y no una app por juego ni un proceso `:game` aparte:
///
/// - nxnative `dm/ios/Sources/main.m`: `boot_env()` fija el entorno
///   (DM_ROMFS/DM_SAVE/DM_TEMP/…, log a Documents/log.txt, cwd), llama a
///   `dm_host_preload_start(argc, argv)` y, cuando la ventana Metal ya
///   existe, `front_ios_boot()` lanza `dm_main` en un hilo de pila
///   grande (64 MiB). `front_ios.m` (DmRootVC/DmGameView) es la ventana:
///   CAMetalLayer, mando táctil, layout, foco, thermal y Hz de pantalla.
/// - Peanuts Android `GameActivity.start()` + `nxlaunch.c`:
///   `Native.start({"nxhost", packDir}, env, log, cwd)` aplica las
///   líneas KEY=VALUE con `setenv(…, 1)` en orden (la última gana),
///   protege las rutas que solo pone el launcher (PROTECTED), tira las
///   claves online que no vengan del launcher, redirige stdout/stderr
///   al log y corre `nxhost_main` en su hilo. Un juego por proceso:
///   al volver `nxhost_main`, el proceso termina (`_exit(rc)`).
///
/// Aquí `peanuts_host_main` es `engine/peanuts/host/main.c` compilado
/// con `-Dmain=peanuts_host_main` (tools/generar_proyecto_motor.py).
/// Su contrato: `argv[1]` es la carpeta del pack construido
/// (`<pack>/main.patched.bin`, `pack.tsv`, tablas del rewriter) y el
/// entorno ya debe traer DM_PROFILE_PATH (host genérico: sin él,
/// `host_preload` hace `die()`), DM_ROMFS, DM_SAVE y demás rutas.
/// `front_run(guest_main)` de front_ios.m corre el guest en el hilo
/// que llama, así que ese hilo es el de pila grande de aquí.
///
/// Un juego por proceso, como en los dos originales: preparar un
/// segundo juego, o volver a la biblioteca y lanzar otro sin cerrar la
/// app, no está soportado por el host (perfil cargado una vez,
/// `dm_host_preload_start` una vez, `front_ios_boot` una vez, globales
/// del guest). Parar es la salida limpia del host
/// (`dm_host_shutdown`, la misma de front_ios_quit), que termina el
/// proceso; no se finge un «volver a la biblioteca» que el host no da.
///
/// Convenciones como PeanutsMotor.h: cadenas UTF-8 con NUL, `error`
/// recibe el motivo en español, ningún puntero se retiene tras volver
/// (todo se copia al preparar).

typedef enum {
    PN_ARRANQUE_SIN_PREPARAR = 0,  ///< aún no se ha preparado ningún juego
    PN_ARRANQUE_PREPARADO = 1,     ///< env/log/cwd fijados y preload en marcha; falta presentar la ventana
    PN_ARRANQUE_EN_MARCHA = 2,     ///< front_ios_boot lanzó el hilo host
    PN_ARRANQUE_TERMINADO = 3,     ///< peanuts_host_main volvió (el proceso debe terminar)
    PN_ARRANQUE_ERROR = 4          ///< preparación rechazada; ver pn_arranque_mensaje()
} pn_arranque_estado_t;

typedef enum {
    PN_ARRANQUE_OK = 0,
    PN_ARRANQUE_ARGUMENTO_INVALIDO = -1,
    PN_ARRANQUE_YA_PREPARADO = -2,   ///< un juego por proceso: ya hay uno preparado/en marcha
    PN_ARRANQUE_NO_PREPARADO = -3,
    PN_ARRANQUE_FALTA_ARCHIVO = -4   ///< pack/perfil/romfs no están donde se dijo
} pn_arranque_resultado_t;

/// Todo lo que el launcher (Swift) sabe del juego construido y el host
/// necesita antes de cargar módulos. NULL = no fijar esa variable
/// (salvo los obligatorios). Las rutas son absolutas salvo
/// `romfs`, que es la especificación DM_ROMFS tal cual la acepta el
/// host: carpeta, imagen .img, o `nup:`/`nsp:` (hle_fs.c).
typedef struct {
    const char *_Nullable title_id;            ///< obligatorio, p. ej. "0100…"
    const char *_Nullable directorio_pack;     ///< obligatorio: argv[1] (main.patched.bin, pack.tsv…)
    const char *_Nullable romfs;               ///< obligatorio: DM_ROMFS
    const char *_Nullable ruta_perfil;         ///< obligatorio: DM_PROFILE_PATH (<titleID>.profile.bin)
    const char *_Nullable ruta_programas;      ///< DM_PROFILE_PROGRAMS (programs.bin opcional)
    const char *_Nullable ruta_semilla;        ///< DM_PROFILE_SEED ("" si no hay, como Android)
    const char *_Nullable directorio_guardado; ///< DM_SAVE (se crea si falta)
    const char *_Nullable directorio_temporal; ///< DM_TEMP (se crea si falta)
    const char *_Nullable directorio_raiz;     ///< DM_ROOT (se crea si falta)
    const char *_Nullable directorio_aoc;      ///< DM_AOC_DIR (DLC; se crea si falta)
    const char *_Nullable ruta_claves;         ///< DM_NX_KEYS (prod.keys; solo arranque directo NSP/XCI)
    const char *_Nullable directorio_msl;      ///< DM_MSL_DIR (caché de librerías Metal del juego)
    const char *_Nullable ruta_mapa_shaders;   ///< DM_NVN_SHMAP (shader_map.tsv del pack/kit)
    const char *_Nullable directorio_fuentes;  ///< DM_FONT_DIR (fuentes compartidas de reserva)
    const char *_Nullable ruta_fuente_firmware;     ///< DM_SHARED_FONT (standard.ttf del firmware del jugador; NULL si no se extrajo)
    const char *_Nullable ruta_fuente_firmware_ext; ///< DM_SHARED_FONT_EXT (nintendo_ext.ttf del firmware; NULL si no se extrajo)
    const char *_Nullable directorio_casa;     ///< HOME
    const char *_Nullable directorio_tmp;      ///< TMPDIR
    const char *_Nullable ruta_registro;       ///< log del host (stdout+stderr); NULL = no redirigir
    const char *_Nullable directorio_trabajo;  ///< cwd del proceso; NULL = no cambiar
    const char *_Nullable env_txt;             ///< líneas KEY=VALUE del jugador (global+juego+extra ya fusionadas); se aplican al final y ganan, salvo rutas protegidas y claves online
    int hz_pantalla;                 ///< Hz máximos de la pantalla (maximumFramesPerSecond); 0 = desconocido. Solo se registra y se avisa si DM_PRESENT_HZ lo supera: el ritmo lo manda el env/perfil, como en Android
} pn_arranque_params_t;

/// Valida, copia, fija entorno/log/cwd y arranca la precarga del host
/// (`dm_host_preload_start` con los mismos argumentos que luego recibe
/// `peanuts_host_main`, como exige main.c). Desde que devuelve OK el
/// proceso queda comprometido con ese juego: la precarga ya carga
/// módulos en segundo plano y un fallo ahí es `die()` del host, con su
/// línea en el log. Por eso la validación de archivos va antes.
/// Llamar una sola vez por proceso, desde el hilo principal, justo
/// antes de presentar la ventana del juego.
/* r247 (01-4): nullability explicita en la frontera Swift: sin
 * ella todo puntero entraba en Swift como IUO y un NULL real
 * (vista_raiz/ruta_registro) se leia como no-nulo. Los valores
 * son los que las definiciones ya cumplen. */
PN_PUENTE_API pn_arranque_resultado_t pn_arranque_preparar(const pn_arranque_params_t *_Nullable params,
                                             char *_Nullable error, size_t capacidad_error);

PN_PUENTE_API pn_arranque_estado_t pn_arranque_estado(void);

/// Estado en palabras, en español, listo para mostrar.
PN_PUENTE_API const char *_Nonnull pn_arranque_estado_texto(void);

/// Último motivo de rechazo/error en español ("" si no hay).
PN_PUENTE_API const char *_Nonnull pn_arranque_mensaje(void);

/// Código con el que volvió peanuts_host_main (válido en TERMINADO).
PN_PUENTE_API int pn_arranque_codigo_salida(void);

/// La ventana del juego: el DmRootVC de front_ios.m (CAMetalLayer +
/// mando táctil + layout del original). Devuelve el UIViewController*
/// como puntero opaco para no arrastrar UIKit a esta cabecera C; en
/// Swift se recupera con Unmanaged. NULL si aún no está preparado
/// (front_ios_boot_ok() sería 0 y DmRootVC mostraría el aviso de
/// «sin archivos» en inglés del original en vez del juego).
/// r270 (01-5): verificacion de r269 (01-1), ausente en el
/// arbol vivo: no crea uno nuevo por llamada, front_ios_root
/// cachea un unico DmRootVC en un strong estatico y devuelve
/// ese mismo puntero (+0, sin transferir propiedad; Swift lo
/// recupera con takeUnretainedValue). El presentado es el
/// dueño de la capa Metal (g_layer) y no debe descartarse
/// en marcha.
PN_PUENTE_API void *_Nullable pn_arranque_vista_raiz(void);

/// Ciclo de vida de la escena, como el SceneDelegate de main.m:
/// 0 resign active, 1 segundo plano, 2 primer plano, 3 activa.
/// Va a front_ios_focus_event: foco Horizon (dm_focus_set), audio
/// suspendido, reloj guest congelado, dm_gfx_suspend y guardado en la
/// nube antes de que iOS suspenda. Sin ventana aún, front_ios lo
/// ignora (g_layer NULL) y aquí queda registrado el último evento.
PN_PUENTE_API void pn_arranque_evento_foco(int evento);

/// Batería para el companion (@device.battery_pct/charging), como
/// Bridge.battery en Android: percent 0..100 o -1 sin batería.
PN_PUENTE_API void pn_host_battery_set(int percent, int charging);

/// Nota del launcher en el log del host, como Native.note de Android.
PN_PUENTE_API void pn_arranque_nota(const char *_Nullable linea);

/// Hz que front_ios ha leído de la pantalla del juego
/// (front_screen_max_fps; 60 en Low Power Mode, 0 hasta que la
/// ventana existe). Es el dato que el display link de nvn_mtl.m usa
/// para su preferredFrameRateRange (120 solo si la pantalla da 120).
PN_PUENTE_API int pn_arranque_hz_pantalla(void);

/// Parada segura: la salida limpia del host (dm_host_shutdown:
/// suspende audio/gráficos, drena GPU y _exit(0) con red de 1,5 s).
/// No vuelve. Sin juego en marcha devuelve PN_ARRANQUE_NO_PREPARADO
/// y no mata nada. La confirmación «se pierde lo no guardado» es de
/// la UI, como el diálogo del original.
PN_PUENTE_API pn_arranque_resultado_t pn_arranque_parar(char *_Nullable error, size_t capacidad_error);

/// r205 (01-10): ruta del log del host ya abierto, o NULL si aún no
/// se abrió. Uso interno puente<->arranque; declarada aquí, junto a
/// su definición, y no a mano en PeanutsMotor.c: si la firma
/// derivara, ningún archivo lo notaba al compilar.
PN_PUENTE_API const char *_Nullable pn_arranque_ruta_registro(void);

#ifdef __cplusplus
}
#endif

#endif /* PEANUTS_ARRANQUE_HOST_H */

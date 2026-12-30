#ifndef PEANUTS_KITS_H
#define PEANUTS_KITS_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Kits `.pnk` de Peanuts Native para iOS: la C ABI que sustituye al JNI de
/// Android (`PnkNative`), implementada en Rust (`engine/kits/ios-pack-ffi`,
/// fork sin JNI de `crates/android-pack-jni` de 0.2.3-1 sobre los crates
/// `pnk` GPL-3.0). Mismas operaciones que el original y sus JSON salvo
/// las desviaciones declaradas en `engine/kits/README.md`.
///
/// Reglas del original, intactas:
/// - Un kit es solo datos, nunca código: un `.py` dentro = kit rechazado,
///   aunque venga firmado. `patches.tsv` solo lo cambia un kit firmado.
/// - Nada se descarga aquí: ninguna función toca la red. Trabajan sobre
///   archivos locales que el jugador ya permitió bajar o importó a mano.
/// - Un kit sin firmar (tier 2) solo se instala con el «sí» explícito del
///   jugador (`permitir_sin_firmar`); sin confianza cargada, todo kit es
///   tier 2, como en el original.
///
/// Convenciones:
/// - Las cadenas son UTF-8 terminadas en NUL; NULL donde se indica es un
///   error JSON, nunca un crash.
/// - Cada función que devuelve `char *` entrega un JSON
///   (`{"ok":true,…}` o `{"ok":false,"code":…,"error":…}`) que el llamante
///   libera con `pnk_liberar`. La excepción es `pnk_version`: texto
///   estático, no se libera.
/// - Ninguna función retiene los punteros recibidos tras volver.

/// Versión de la librería de kits (texto estático, no liberar).
const char *pnk_version(void);

/// Qué declara esta app: versión, ventana de baselines y FEATURES iOS
/// (`kit.options`, `kit.recommend`, `gfx.metal`, `companion.panel`; sin
/// Vulkan/Turnip/LSFG ni segunda pantalla).
char *pnk_caracteristicas(void);

/// Qué es este `.pnk` y si se puede usar (confianza, capacidades, módulos,
/// baseline y `missing` contra las FEATURES iOS), sin instalarlo.
char *pnk_verificar(const char *ruta_pnk);

/// Comprueba y desempaqueta el kit en `directorio_destino` y compila su
/// `profile.bin`. `permitir_sin_firmar` != 0 es el «sí» del jugador a un
/// kit tier 2. Un kit que pida una característica que iOS no tiene
/// (Vulkan/Turnip/LSFG/segunda pantalla) no se instala.
char *pnk_instalar(const char *ruta_pnk,
                   const char *directorio_destino,
                   int permitir_sin_firmar);

/// Compila el `profile/runtime.toml` de un kit a `profile.bin`.
char *pnk_compilar_perfil(const char *ruta_runtime_toml,
                          const char *ruta_profile_bin);

/// Qué cambia este kit sobre el pack ya desempaquetado en
/// `directorio_pack_actual`: solo jugar, o shaders/código a reconstruir.
char *pnk_diferencia(const char *ruta_pnk,
                     const char *directorio_pack_actual);

/// Un kit zip viejo ya desempaquetado -> `.pnk` sin firmar, en el propio
/// dispositivo.
char *pnk_desde_carpeta(const char *directorio, const char *ruta_salida);

/// Carga claves raíz y documentos firmados de delegaciones/revocaciones
/// (cada uno NULL = ausente, máximo 4 MiB). Sin esto todo kit es tier 2.
char *pnk_fijar_confianza(const unsigned char *claves_raiz,
                          size_t claves_raiz_len,
                          const unsigned char *delegaciones,
                          size_t delegaciones_len,
                          const unsigned char *revocaciones,
                          size_t revocaciones_len,
                          long long min_serial_delegaciones,
                          long long min_serial_revocaciones);

/// Verifica la firma del feed ya descargado con permiso del jugador y lo
/// filtra contra las FEATURES iOS. `clave_publica_hex` vacía = claves de
/// feed de confianza activas. No descarga nada.
char *pnk_verificar_feed(const char *feed_json,
                         const char *firma_hex,
                         const char *clave_publica_hex,
                         const char *instalados_json);

/// Verifica el feed contra una confianza candidata sin
/// activarla: los documentos se juzgan contra los suelos y
/// lo ya aceptado, pero la confianza vigente no se toca;
/// solo si el feed pasa, el llamador la activa con
/// `pnk_fijar_confianza`. Documentos rechazados salen con
/// `code: "confianza_rechazada"`. No descarga nada.
char *pnk_verificar_feed_con_confianza(
    const char *feed_json,
    const char *firma_hex,
    const char *instalados_json,
    const unsigned char *claves_raiz,
    size_t claves_raiz_len,
    const unsigned char *delegaciones,
    size_t delegaciones_len,
    const unsigned char *revocaciones,
    size_t revocaciones_len,
    long long min_serial_delegaciones,
    long long min_serial_revocaciones);

/// Cerrojo de la transacción de confianza: quien
/// aplica/juzga/guardar en secuencia lo toma en escritura
/// y ningún juicio suelto (verificar/instalar/diferencia/
/// feed, también por ctypes desde el packer) entra a
/// mitad. Recursivo por hilo; cada tomar pide su soltar
/// en el mismo hilo.
void pnk_tomar_cerrojo_confianza(void);
void pnk_soltar_cerrojo_confianza(void);

/// La GPU Apple y Metal bajo los nombres de los informes de prueba.
char *pnk_gpu_metal(const char *nombre_gpu);

/// Libera un JSON devuelto por cualquier `pnk_*` (nunca `pnk_version`).
/// NULL no hace nada.
void pnk_liberar(char *json);

#ifdef __cplusplus
}
#endif

#endif /* PEANUTS_KITS_H */

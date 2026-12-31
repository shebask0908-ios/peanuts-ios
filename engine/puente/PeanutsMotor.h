#ifndef PEANUTS_MOTOR_H
#define PEANUTS_MOTOR_H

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
#include <stdint.h>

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

/// Puente Swift <-> motor de Peanuts Native para iOS.
///
/// Esta cabecera es la frontera estable entre la app (SwiftUI, en español)
/// y el motor reunido (núcleo C de Peanuts 0.2.3 + mitad Apple/Metal de
/// nxnative). El motor entero enlaza en la app y el arranque real va por
/// ArranqueHost (pn_arranque_preparar, con el env.txt en sus parámetros)
/// y la construcción por el constructor (PackerBackend); este puente da
/// versión, estado, parada, registro y la sonda JIT/memoria, todo real.
/// No hay construir/lanzar/aplicar-env sueltos aquí: solo guardaban el
/// env en una lista muerta y devolvían «sin arranque» ya falso, y se
/// retiraron (r27 aplicar-env; r102 construir/lanzar).
///
/// Convenciones:
/// - Las cadenas son UTF-8 terminadas en NUL.
/// - `error`/`capacidad_error`: si no son NULL/0, reciben el motivo en
///   español (siempre terminado en NUL si capacidad_error > 0).
/// - Ninguna función retiene los punteros recibidos tras volver.
/// - Las claves internas DM_* y el formato env.txt son los del original.

typedef enum {
    PN_MOTOR_ESTADO_NO_ENLAZADO = 0,
    PN_MOTOR_ESTADO_LISTO = 1,
    PN_MOTOR_ESTADO_EN_MARCHA = 2,
    PN_MOTOR_ESTADO_ERROR = 3
} pn_motor_estado_t;

typedef enum {
    PN_MOTOR_OK = 0,
    /// Ya no se devuelve (el motor enlaza); se conserva por ABI.
    PN_MOTOR_NO_ENLAZADO = -1,
    PN_MOTOR_ARGUMENTO_INVALIDO = -2,
    PN_MOTOR_NO_EN_MARCHA = -3
} pn_motor_resultado_t;

/// Versión del original que se está traduciendo ("0.2.3-1").
/* r247 (01-4): nullability explicita, como ArranqueHost.h. */
PN_PUENTE_API const char *_Nonnull pn_motor_version_original(void);

/// Versión de esta frontera Swift<->motor (no del original).
PN_PUENTE_API const char *_Nonnull pn_motor_version_puente(void);

/// Estado actual del motor enlazado en la app.
PN_PUENTE_API pn_motor_estado_t pn_motor_estado(void);

/// Estado en palabras, en español, listo para mostrar.
PN_PUENTE_API const char *_Nonnull pn_motor_estado_texto(void);

/// Parar el juego en marcha (Stop del menú de sesión).
PN_PUENTE_API pn_motor_resultado_t pn_motor_parar(char *_Nullable error, size_t capacidad_error);

/// Registro del motor en español/inglés tal cual lo emite el host.
/// Copia como máximo capacidad-1 bytes y termina en NUL si capacidad > 0.
/// Devuelve los bytes que harían falta sin el NUL final, para poder
/// pedir el tamaño con pn_motor_registro(NULL, 0).
PN_PUENTE_API size_t pn_motor_registro(char *_Nullable buffer, size_t capacidad);

/// Sonda JIT/memoria: prueba de verdad, sin matar el proceso si algo
/// falla (cada paso deja su veredicto y el motivo en `detalle`).
typedef struct {
    int mmap_rw;            ///< mmap RW de una página y escritura: 1 si sí
    int mprotect_rx;        ///< mprotect a RX de esa página: 1 si sí
    int ejecutar;           ///< el `ret` escrito se ejecutó y volvió: 1 si sí
    int alias_rw;           ///< alias vm_remap RW del mismo contenido: 1 si sí
    int arena_ok;           ///< miniatura del loader: reserva PROT_NONE, MAP_FIXED RW dentro, sellado RX y ejecución: 1 si sí
    int resellado_ok;       ///< reabrir ese texto sellado a RW, cambiarlo y volver a sellarlo RX ejecutando: 1 si sí
    int alias_rx_rw;        ///< alias vm_remap RW de una página RX (cheats/hooks): 1 si sí
    uint64_t memoria_disponible;  ///< os_proc_available_memory (0 si no aplica)
    uint64_t huella_fisica;       ///< phys_footprint del proceso (0 si no se pudo leer)
    char detalle[256];            ///< veredicto en español, listo para mostrar
} pn_motor_sonda_t;

/// Rellena `salida` con la sonda. Devuelve PN_MOTOR_OK si la sonda se
/// hizo (aunque el JIT falle: eso va en los campos), o
/// PN_MOTOR_ARGUMENTO_INVALIDO si `salida` es NULL.
PN_PUENTE_API pn_motor_resultado_t pn_motor_sonda(pn_motor_sonda_t *_Nullable salida);

/// Huella física actual, sin sonda ni línea en el registro:
/// la píldora del overlay la pide cada pocos segundos y la
/// sonda completa le borraba el registro al llenarlo.
PN_PUENTE_API uint64_t pn_motor_huella_fisica(void);

/// Suelta presión del asignador (malloc_zone_pressure_relief):
/// tras cargar módulos y cuando iOS avisa de memoria baja,
/// para que el pico transitorio no quede en la huella.
PN_PUENTE_API void pn_motor_soltar_presion_memoria(void);

#ifdef __cplusplus
}
#endif

#endif /* PEANUTS_MOTOR_H */

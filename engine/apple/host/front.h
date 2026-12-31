/* Forward al host de Peanuts: el árbol apple espera dm/host, aquí el host es peanuts/host.
 * web_apple.m (nxnative) además necesita dm_web y front_metal_layer del front.h de
 * nxnative (apple/front/front.h), que el de Peanuts no trae porque su núcleo no tiene
 * applet web. No se incluye entero: ambos definen dm_touch (struct anónimo) y chocan.
 * Solo las declaraciones web, idénticas a las de apple/front/front.h. */
#pragma once
#include <stddef.h>
#include <stdint.h>   /* tanda 38: uint32_t de dm_web_opts, sin depender del front.h de Peanuts */
#include "../../peanuts/host/front.h"
#ifdef __cplusplus
extern "C" {   /* r271 (01-1): gemelo de apple/front/front.h (r264 01-1); definiciones C/ObjC, un includer Cxx manglaba cada simbolo */
#endif
void *front_metal_layer(void);
typedef struct { uint32_t repeat_delay, repeat_pulse; } dm_web_opts;
int front_web_open(const char *dir, const char *path, const char *callback, int hidden, const dm_web_opts *opts);
void front_web_show(void);
void front_web_send(const char *msg, size_t n);
void front_web_close(void);
void front_web_shot(const char *path);
void dm_web_message(const char *msg, size_t n);
void dm_web_ended(uint32_t reason, const char *url);
void dm_web_failed(const char *why);
/* Pantalla (nvn_mtl.m; declaraciones idénticas a apple/front/front.h de
 * nxnative, que este forwarder no puede incluir entero por dm_touch).
 * Definiciones: front_ios.m (max_fps, picture_shape); variable_refresh
 * solo existe en front_mac.m y nvn_mtl.m trae su débil 0 (iOS: ninguna). */
int front_screen_max_fps(void);
int front_screen_variable_refresh(void);
void front_picture_shape(int w, int h);
#ifdef __cplusplus
}   /* r271 (01-1) */
#endif

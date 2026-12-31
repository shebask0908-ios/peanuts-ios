/*
 * Shim gpb_* (interfaz GPU de Peanuts 0.2.3, pensada para el replay Vulkan)
 * -> mtl_* (backend Metal de nxnative). Código nuevo de este port, GPL-3.0.
 *
 * Tanda 6 — reconciliación nvn_obj.h (ver audit/motor-reunion.md):
 * tex_t, view_t y samp_par tienen layout idéntico en ambos árboles
 * (tex_t 0x80 con serial al final, view_t 16, samp_par 40 desde byte 8);
 * prog_t difiere solo en nstage (u32 en Peanuts, u8+depth en nxnative)
 * con sd[] en offset 8 y serial en el mismo offset en ambos, así que el
 * puntero viaja tal cual y depth queda a 0 (PROG_DEPTH_UNSET) en objetos
 * creados por la capa NVN de Peanuts. Por eso reg/tex/prog/present
 * delegan ya en mtl_* con los tipos de Peanuts.
 *
 * exec: los records de Peanuts y de nxnative comparten op_hdr y los ops
 * 0..53; difieren en 54..57 (WAIT_EVENT/WAIT_SYNC/DLSS/PATCH_SIZE en
 * Peanuts, DLSS/MULTI_DRAW/WAIT_EVENT/WAIT_SYNC/PATCH_SIZE en nxnative)
 * y en tres payloads (p_bind_tex1 con bases, p_dlss_t2t sin equivalente,
 * p_draw/p_draw_idx mdi_n/mdi_stride). gpb_sub_index traduce todos los
 * handles de la sumisión a piezas propias partidas en cada
 * OP_WAIT_EVENT/OP_WAIT_SYNC (índice de lookahead: gpb_exec_rest valida
 * el sufijo y al reproducir cada pieza el replay recibe en
 * mtl_exec_rest los buffers traducidos que la siguen en orden de
 * reproducción, sin cruzar una espera aparcada) y el módulo gpb_esperas
 * decide reproducir o aparcar cada pieza (ver gpb_esperas.h: reordenar
 * productor/consumidor como qsched/nq_worker, porque en la única cola
 * Metal una espera GPU bloquearía al productor que va detrás). OP_CALL
 * se inlinea recursivamente y OP_JUMP se sigue, como hace el replay.
 * Un multi-draw indirect-count expandido por el recorder de Peanuts en
 * mdi_n records (cada uno con mdi_n/mdi_stride) se recompone en un solo
 * OP_MULTI_DRAW de nxnative, que conserva n y stride para el enmascarado
 * GPU del rango entero (mdx_run/draw_multi); si la serie no está
 * contigua o no es representable, los records viajan sueltos con el pad
 * a cero, como los escribe el recorder de nxnative. Hueco exacto:
 * OP_DLSS con p_dlss_t2t no tiene equivalente Metal (queda el p_dlss
 * normal, que sí viaja).
 *
 * Todo mtl_* se declara débil: si el backend Metal no está enlazado, el
 * símbolo vale NULL y el shim devuelve el resultado seguro registrando
 * el hueco una vez por tipo, sin fingir trabajo GPU.
 */
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdatomic.h>
#include <pthread.h>
#include <sched.h>
#include <time.h>
#include <unistd.h>

#include "nvn_obj.h"   /* tipos de Peanuts (include path: engine/peanuts/gfx/nvn) */
#include "gpb_esperas.h"

/* Layouts de nxnative que deben coincidir (audit/motor-reunion.md §tanda 6) */
_Static_assert(sizeof(tex_t) == 0x80, "tex_t de Peanuts != 0x80 de nxnative");
_Static_assert(sizeof(view_t) == 16, "view_t != 16");
_Static_assert(sizeof(samp_par) == 40, "samp_par != 40");
_Static_assert(offsetof(prog_t, sd) == 8, "prog_t.sd no está en offset 8 como en nxnative");

/* weak_import en Apple: plain weak en una declaración externa no es
 * referencia débil en Mach-O (el propio ConstructorJuego lo documenta);
 * con weak a secas, un mtl_* ausente tumbaba el enlace en vez de valer
 * NULL como promete el comentario de cabecera. En ELF, weak. */
#if defined(__APPLE__)
#define DEBIL __attribute__((weak_import))
#else
#define DEBIL __attribute__((weak))
#endif
DEBIL void mtl_set_depth_zero(int);
DEBIL void mtl_set_origin_lower_left(int);
DEBIL void mtl_set_queue_origin_lower_left(int);
DEBIL void mtl_pool_add(const void *, uint64_t);
DEBIL void mtl_pool_del(const void *);
DEBIL void mtl_alias_drop_pool(const void *);
DEBIL int mtl_addr(uint64_t, uint64_t, void **, uint64_t *);
DEBIL void mtl_prepare(void);
DEBIL void mtl_sub_begin(void);
DEBIL uint64_t mtl_sub_commit(void);
DEBIL uint64_t mtl_last_fence(void);
DEBIL void mtl_queue_activate(uint64_t);
DEBIL void mtl_queue_forget(uint64_t);
DEBIL int mtl_wait(uint64_t, uint64_t);
DEBIL int mtl_wait_acq(uint64_t, uint64_t);
DEBIL void mtl_finish(void);
DEBIL void mtl_drain(void);
DEBIL void mtl_present_wait(uint64_t);
DEBIL void mtl_exec(const uint8_t *);
DEBIL void mtl_exec_rest(const uint64_t *, int);
DEBIL uint64_t mtl_present(const tex_t *, double, const int [4], unsigned, uint64_t *);
DEBIL void mtl_present_flush(void);
DEBIL int mtl_display_hz(void);
DEBIL void mtl_set_tex_pool_n(int);
DEBIL void mtl_set_frame(uint64_t);
DEBIL double mtl_gpu_ms(uint64_t);
DEBIL void mtl_stats(uint64_t *, uint64_t *);
DEBIL uint64_t mtl_drawable_ns_take(void);
DEBIL int mtl_has_window(void);
DEBIL int mtl_fps_target(void);
DEBIL double mtl_presented_time(uint64_t);
DEBIL void mtl_tex_init(const tex_t *);
DEBIL int mtl_tex_release(tex_t *);
DEBIL void mtl_pkg_stats(uint64_t *, uint64_t *);
DEBIL unsigned mtl_cpu_tex_count(void);
DEBIL uint64_t mtl_upload_ns_take(void);
DEBIL void mtl_create_stats(uint64_t *, uint64_t *);
DEBIL void mtl_read_texels(const tex_t *, unsigned, unsigned, const NVNcopyRegion *, uint8_t *, size_t, size_t);
DEBIL void mtl_reg_tex(int, const tex_t *, const view_t *);
DEBIL void mtl_reg_image(int, const tex_t *, const view_t *);
DEBIL void mtl_tex_cpu_written(const tex_t *);
DEBIL int mtl_tex_cpu_flushed(const tex_t *);
DEBIL void mtl_reg_samp(int, const samp_par *);
DEBIL void mtl_prog_release(prog_t *);
DEBIL void mtl_prog_forget(const prog_t *);
DEBIL void mtl_prog_prefetch(const prog_t *);
DEBIL void mtl_present_progress(uint64_t *, uint64_t *);
DEBIL uint64_t mtl_upload_bytes(void);
DEBIL void mtl_create_ns(uint64_t *, uint64_t *);
DEBIL void mtl_hybrid_stats(uint64_t *, uint64_t *, uint64_t *);
DEBIL void mtl_pso_line(char *, size_t);
DEBIL uint64_t mtl_completed_fence(void);
DEBIL int mtl_tex_init_gl(tex_t *, uint32_t);
DEBIL int mtl_tex_write_subregion(const tex_t *, unsigned, unsigned, const NVNcopyRegion *, const uint8_t *, size_t, size_t, int, int, int);
DEBIL void mtl_tex_storage_cpu_written(const tex_t *);
DEBIL int nvn_fmt_bpb(int, int *, int *);   /* nvn_tex.c: bytes por bloque y bw/bh del formato */
DEBIL int nvn_gl_sync_wait(uint64_t, uint64_t);   /* front_adaptador.m: fence GL real */
extern pthread_mutex_t g_sub_mu;                 /* nvn_present.c: una sumisión cada vez */

/* Aviso una vez por tipo de hueco (por contenido de la cadena), no
 * una vez global: el primer hueco no debe tapar los demás. */
static void hueco(const char *que) {
    static const char *dichos[64];
    static int n_dichos;
    static _Atomic int cerrojo;
    while (atomic_exchange_explicit(&cerrojo, 1, memory_order_acquire)) sched_yield();
    int ya = 0;
    for (int i = 0; i < n_dichos; i++)
        if (!strcmp(dichos[i], que)) { ya = 1; break; }
    if (!ya && n_dichos < 64) dichos[n_dichos++] = que;
    atomic_store_explicit(&cerrojo, 0, memory_order_release);
    if (!ya)
        fprintf(stderr, "[peanuts-ios] gpb sin backend Metal enlazado: %s\n", que);
}

/* ---- Esperas GPU (gpb_esperas): backend Metal y estado de sumisión ---- */
static int g_esperas_on = -1;
static _Atomic int g_poll_pausa;
static uint64_t g_sub_serial;
static int g_sub_origin_ll;
static esp_pieza *g_piezas;
static unsigned g_npiezas, g_cpiezas;
static unsigned g_trad_saltos;   /* topes de traducción de la sumisión entera (abajo) */
static uint64_t g_trad_bytes;
static uint64_t *g_index;   /* índice de lookahead (gpb_sub_index, abajo) */
static int g_nindex, g_index_pos, g_index_active;

static uint64_t esp_reproducir(void *ctx, uint64_t serial, int origin_ll,
                               const esp_trozo *trozos, unsigned n) {
    (void)ctx;
    if (!mtl_exec || !mtl_sub_begin || !mtl_sub_commit) return 0;
    if (mtl_queue_activate) mtl_queue_activate(serial);
    if (mtl_set_queue_origin_lower_left) mtl_set_queue_origin_lower_left(origin_ll);
    mtl_sub_begin();
    /* Lookahead (gpb_exec_rest/gpb_sub_index): antes de cada pieza, el
     * replay sabe qué buffers traducidos la siguen en esta misma
     * reproducción. No se le da trabajo aparcado tras una espera: eso
     * no es lo que sigue en orden de reproducción. */
    uint64_t rest_stack[64];
    uint64_t *rest = n > 64 ? malloc(n * sizeof *rest) : rest_stack;
    if (rest) for (unsigned i = 0; i < n; i++) rest[i] = (uint64_t)(uintptr_t)trozos[i].p;
    for (unsigned i = 0; i < n; i++) {
        if (mtl_exec_rest) mtl_exec_rest(rest ? rest + i + 1 : NULL, rest ? (int)(n - i - 1) : 0);
        mtl_exec(trozos[i].p);
    }
    if (mtl_exec_rest) mtl_exec_rest(NULL, 0);
    if (rest != rest_stack) free(rest);
    return mtl_sub_commit();
}
static uint64_t esp_completado(void *ctx) { (void)ctx; return mtl_completed_fence ? mtl_completed_fence() : 0; }
static uint64_t esp_ultimo_fisico(void *ctx) { (void)ctx; return mtl_last_fence ? mtl_last_fence() : 0; }
static int esp_esperar_fisico(void *ctx, uint64_t fence, uint64_t timeout_ns, int acq) {
    (void)ctx;
    if (acq) return mtl_wait_acq ? mtl_wait_acq(fence, timeout_ns) : 0;
    return mtl_wait ? mtl_wait(fence, timeout_ns) : 0;
}
static int esp_esperar_gl(void *ctx, uint64_t handle, uint64_t timeout_ns) {
    (void)ctx;
    /* r244 (02-3): sin nvn_gl_sync_wait enlazado se devolvia 1
     * (espera cumplida) sin hueco: la pieza aparcada se
     * reproducía sin que la fence GL hubiera senalado, contra
     * la promesa de cabecera de no fingir trabajo. Como las
     * esperas fisicas sin backend: 0 y el hueco dicho una vez;
     * gpb_esperas sigue como valvula, ya no en silencio. */
    if (!nvn_gl_sync_wait) { hueco("esperar_gl"); return 0; }
    return nvn_gl_sync_wait(handle, timeout_ns);
}
static uint64_t esp_ahora(void *ctx) {
    (void)ctx; struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}
static void esp_dormir(void *ctx, uint64_t ns) {
    (void)ctx; struct timespec ts = {(time_t)(ns / 1000000000ull), (long)(ns % 1000000000ull)};
    nanosleep(&ts, NULL);
}
static void esp_log(void *ctx, const char *msg) { (void)ctx; fprintf(stderr, "%s\n", msg); }
/* r248 (02-1): comprobar g_poll_pausa y reproducir no era
 * atomico frente a la suspension: el poll (o una senal CPU,
 * un QueueFinish o un forget) podia pasar la comprobacion,
 * dm_gfx_suspend cerrar la puerta y drenar, y la reproduccion
 * commitear despues, ya en fondo. Contador de reproductores
 * fuera de la puerta grafica: se entra con g_sub_mu ya tomado
 * (asi el contado nunca espera ese cerrojo) y se re-comprueba
 * la pausa ya contado; gpb_drain pone la pausa y espera a que
 * el contador llegue a cero antes de drenar. Quien entra tras
 * la pausa ve el nivel y no reproduce. */
static pthread_mutex_t g_replay_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_replay_cv = PTHREAD_COND_INITIALIZER;
static int g_replay_n;
static int replay_entra(void) {   /* g_sub_mu tomado */
    pthread_mutex_lock(&g_replay_mu); g_replay_n++;
    int activo = !atomic_load(&g_poll_pausa);
    pthread_mutex_unlock(&g_replay_mu);
    return activo;
}
static void replay_sale(void) {
    pthread_mutex_lock(&g_replay_mu);
    if (--g_replay_n == 0) pthread_cond_broadcast(&g_replay_cv);
    pthread_mutex_unlock(&g_replay_mu);
}
static void replay_espera(void) {
    pthread_mutex_lock(&g_replay_mu);
    while (g_replay_n) pthread_cond_wait(&g_replay_cv, &g_replay_mu);
    pthread_mutex_unlock(&g_replay_mu);
}
/* r251 (02-1): el hilo poll despertaba cada 1 ms para siempre
 * (1000 despertares/s en menus, en pausa y suspendido, sin
 * aparcadas que liberar: la CPU nunca entraba en reposo).
 * Condvar de aviso: sin aparcadas o suspendido duerme hasta
 * que algo pueda cambiar eso (un commit/espera de cola que
 * aparca, la reanudacion, un present/sub_begin que quita la
 * pausa, el drenaje); con aparcadas sigue sondeando a 1 ms
 * como antes, porque una escritura directa de la CPU y el
 * tope de aparcado no avisan. La generacion se toma antes de
 * mirar: un aviso entre la mirada y la espera no se pierde.
 * Nunca se tiene g_poll_mu al tomar g_sub_mu (los avisos lo
 * toman con g_sub_mu puesto, el poll solo lo suelta). */
static pthread_mutex_t g_poll_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_poll_cv;
static unsigned g_poll_gen;
static void poll_cv_init(void) {
    pthread_condattr_t at; pthread_condattr_init(&at);
    pthread_condattr_setclock(&at, CLOCK_MONOTONIC);
    pthread_cond_init(&g_poll_cv, &at);
    pthread_condattr_destroy(&at);
}
/* Un solo once compartido: con uno por funcion, la segunda
 * via reinicializaba la condvar sobre la que la primera ya
 * esperaba y el aviso se perdia (cazado en la prueba local
 * de esta ronda). */
static pthread_once_t g_poll_once = PTHREAD_ONCE_INIT;
static void poll_despierta(void) {
    pthread_once(&g_poll_once, poll_cv_init);
    pthread_mutex_lock(&g_poll_mu);
    g_poll_gen++;
    pthread_cond_broadcast(&g_poll_cv);
    pthread_mutex_unlock(&g_poll_mu);
}
static unsigned poll_gen(void) {
    pthread_once(&g_poll_once, poll_cv_init);
    pthread_mutex_lock(&g_poll_mu);
    unsigned gen = g_poll_gen;
    pthread_mutex_unlock(&g_poll_mu);
    return gen;
}
/* Duerme hasta que la generacion cambie o pase max_ns
 * (UINT64_MAX = sin tope). El plazo lo juzga el llamante con
 * su reloj monotono; esto solo es el mecanismo de espera. */
static void poll_espera(unsigned gen, uint64_t max_ns) {
    pthread_once(&g_poll_once, poll_cv_init);
    pthread_mutex_lock(&g_poll_mu);
    if (max_ns == UINT64_MAX) {
        while (g_poll_gen == gen)
            pthread_cond_wait(&g_poll_cv, &g_poll_mu);
    } else {
        struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
        uint64_t ns = (uint64_t)ts.tv_nsec + max_ns;
        ts.tv_sec += (time_t)(ns / 1000000000ull);
        ts.tv_nsec = (long)(ns % 1000000000ull);
        while (g_poll_gen == gen
               && pthread_cond_timedwait(&g_poll_cv, &g_poll_mu, &ts) == 0) {}
    }
    pthread_mutex_unlock(&g_poll_mu);
}
/* r248 (02-1): esp_lock es la puerta de esp_esperar_logico
 * (SyncWait fuera de la puerta grafica, que fuerza aparcadas
 * bajo este cerrojo): contar tambien ahi, ya con g_sub_mu
 * tomado; la espera fisica va fuera.
 * r250 (02-2): el resultado se descartaba y esp_esperar_logico
 * forzaba aunque la pausa ya estuviera puesta: gpb_wait la
 * mira antes de entrar, asi que una SyncWait que pasaba esa
 * mirada y llegaba a esp_lock despues de que gpb_drain hubiera
 * esperado al contador (aun a cero) y drenado, forzaba lo
 * aparcado ya en fondo. Devolver activo y que el forzado lo
 * respete, como el resto de entradas r248. */
static int esp_lock(void *ctx) { (void)ctx; pthread_mutex_lock(&g_sub_mu); return replay_entra(); }
static void esp_unlock(void *ctx) { (void)ctx; replay_sale(); pthread_mutex_unlock(&g_sub_mu); }

/* Hilo poll: libera aparcadas por señal CPU/almacén directo y por tope
 * aunque no llegue otra sumisión (qsched sondea cada 1 ms). Pausado en
 * suspensión (gpb_drain): no se emite GPU en segundo plano.
 * r246 (02-1/02-2): g_poll_pausa es el nivel de suspensión
 * gráfica, no un aviso: lo pone dm_gfx_suspend antes de cerrar
 * la puerta (gpb_gfx_suspendido(1)) y solo lo quita la
 * reanudación a cero dueños (gpb_gfx_resumed); r252 (02-3):
 * ni sub_begin ni present lo quitan ya, una sumision en vuelo
 * de antes de suspender lo quitaba en fondo. Antes lo quitaba cualquier
 * espera/señal CPU, que corre fuera de la puerta: con piezas
 * aparcadas vivas (el drenaje ya no puede forzarlas siempre,
 * ver gpb_drain) una SyncWait en fondo las reproducía y
 * emitía GPU en segundo plano. */
static void *esp_poll_main(void *arg) {
    (void)arg;
    for (;;) {
        unsigned gen = poll_gen();   /* r251 (02-1) */
        if (atomic_load(&g_poll_pausa)) {
            poll_espera(gen, UINT64_MAX);   /* suspendido: la reanudacion avisa */
            continue;
        }
        /* esp_hay_aparcadas leía las colas sin cerrojo mientras
         * esp_enviar las mutaba bajo g_sub_mu (carrera de datos).
         * trylock: si una sumisión lo tiene, este milisegundo se
         * salta en vez de encolar detrás de ella. */
        if (pthread_mutex_trylock(&g_sub_mu)) {
            /* r251 (02-1): cerrojo ocupado (una preparacion
             * larga lo tiene minutos): reintentar a 1 ms eran
             * 1000 despertares/s sin poder drenar; el commit
             * que aparca avisa y despierta en el acto, y sin
             * aviso basta mirar cada 10 ms. */
            poll_espera(gen, 10000000ull);
            continue;
        }
        int hay = replay_entra() && esp_hay_aparcadas();
        if (hay) esp_poll();   /* r248 (02-1) */
        replay_sale();
        pthread_mutex_unlock(&g_sub_mu);
        if (hay) usleep(1000);   /* con aparcadas, el sondeo de siempre */
        else poll_espera(gen, UINT64_MAX);   /* r251 (02-1): sin aparcadas, a dormir */
    }
    return NULL;
}
static void esperas_init(void) {
    {
        const char *e = getenv("DM_GPB_ESPERAS");
        /* r277 (02-5): cualquier basura («false», «no»)
         * encendia las esperas y «10junk» valia 10 ms:
         * solo 0/1 exactos (recorte env.txt) y milisegundos
         * enteros exactos, como el resto de lectores env;
         * lo demas, el defecto y [RED]. */
        g_esperas_on = 1;
        if (e) {
            while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;
            size_t en = strlen(e);
            while (en && (e[en - 1] == ' ' || e[en - 1] == '\t' || e[en - 1] == '\r' || e[en - 1] == '\n')) en--;
            if (en == 1 && e[0] == '0') g_esperas_on = 0;
            else if (en && !(en == 1 && e[0] == '1'))
                fprintf(stderr, "[RED] DM_GPB_ESPERAS no es 0/1; las esperas GPU quedan encendidas\n");
        }
        if (g_esperas_on) {
            uint64_t park_ms = 200;
            const char *m = getenv("DM_GPB_ESPERA_MS");
            if (m) {
                while (*m == ' ' || *m == '\t' || *m == '\r' || *m == '\n') m++;
                if (*m == '+') m++;
                uint64_t v = 0; int digitos = 0, ok = 1;
                for (const char *q = m; *q; q++) {
                    if (*q >= '0' && *q <= '9') { digitos++; if (v < 60000) v = v * 10 + (uint64_t)(*q - '0'); if (v > 60000) v = 60000; }
                    else if (*q == ' ' || *q == '\t' || *q == '\r' || *q == '\n') {
                        while (*q == ' ' || *q == '\t' || *q == '\r' || *q == '\n') q++;
                        if (*q) ok = 0;
                        break;
                    } else { ok = 0; break; }
                }
                if (ok && digitos && v > 0) park_ms = v;
                else if (digitos || *m)
                    fprintf(stderr, "[RED] DM_GPB_ESPERA_MS no es un entero positivo; tope de 200 ms\n");
            }
            static const esp_backend backend = {
                NULL, esp_reproducir, esp_completado, esp_ultimo_fisico,
                esp_esperar_fisico, esp_esperar_gl, esp_ahora, esp_dormir,
                esp_log, esp_lock, esp_unlock,
            };
            esp_init(&backend, park_ms * 1000000ull);
            pthread_t th;
            /* r291 (03-1): sin hilo poll las esperas se
             * desactivan, pero el anuncio de abajo decia
             * que aparcar/reordenar seguia activo (y el
             * aviso salia como «sin backend Metal»); con
             * presion de hilos el log mentia sobre la
             * degradacion. Anunciar solo lo que corre y
             * comprobar el detach, como r200. */
            if (!pthread_create(&th, NULL, esp_poll_main, NULL)) {
                if (pthread_detach(th))
                    fprintf(stderr, "[RED] esperas GPU: el hilo poll no se pudo desacoplar; corre, su estado de salida queda guardado\n");
                fprintf(stderr, "[peanuts-ios] esperas GPU: aparcar/reordenar (tope %llu ms; DM_GPB_ESPERAS=0: descartar como antes)\n",
                        (unsigned long long)park_ms);
            } else {   /* aparcadas sin poll solo se liberaban en envíos/present */
                g_esperas_on = 0;
                fprintf(stderr, "[RED] esperas GPU: sin hilo poll, desactivadas\n");
            }
        }
    }
}
static int esperas_on(void) {
    /* pthread_once: esperas_on se llama también fuera de g_sub_mu
     * (gpb_wait, gpb_present) y dos primeros llamantes a la vez
     * hacían doble esp_init y doble hilo poll sobre el int pelado. */
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, esperas_init);
    return g_esperas_on;
}

/* Delegación directa (misma firma que mtl_*) */
void gpb_set_depth_zero(int on) { if (mtl_set_depth_zero) mtl_set_depth_zero(on); else hueco("set_depth_zero"); }
void gpb_set_origin_lower_left(int on) { if (mtl_set_origin_lower_left) mtl_set_origin_lower_left(on); else hueco("set_origin_lower_left"); }
void gpb_set_queue_origin_lower_left(int on) { g_sub_origin_ll = on != 0; if (!esperas_on()) { if (mtl_set_queue_origin_lower_left) mtl_set_queue_origin_lower_left(on); else hueco("set_queue_origin_lower_left"); } }
static _Atomic int g_present_origin_ll;
void gpb_set_present_origin_lower_left(int on) { atomic_store(&g_present_origin_ll, on != 0); }
void gpb_pool_add(const void *mem, uint64_t size) { if (mtl_pool_add) mtl_pool_add(mem, size); else hueco("pool_add"); }
void gpb_pool_del(const void *mem) { if (mtl_pool_del) mtl_pool_del(mem); else hueco("pool_del"); }
void gpb_pool_need(const void *addr, uint64_t len, const char *why) {
    (void)why; /* En Metal el pool es zero-copy: registrar el rango basta. */
    if (mtl_pool_add) mtl_pool_add(addr, len); else hueco("pool_need");
}
void gpb_pool_place(const void *addr, uint64_t len, const char *why) { gpb_pool_need(addr, len, why); }
void gpb_alias_drop_pool(const void *pool) { if (mtl_alias_drop_pool) mtl_alias_drop_pool(pool); else hueco("alias_drop_pool"); }
int gpb_addr(uint64_t addr, uint64_t len, void **buf, uint64_t *off) {
    if (mtl_addr) return mtl_addr(addr, len, buf, off);
    hueco("addr"); return 0;
}
void gpb_prepare(void) { if (mtl_prepare) mtl_prepare(); else hueco("prepare"); }
void gpb_sub_begin(void) {
    g_trad_saltos = 0; g_trad_bytes = 0;
    /* r252 (02-3): la pausa ya no se quita aqui. Una sumision
     * en vuelo de antes de suspender llegaba a sub_begin con
     * la suspension esperando inflight y quitaba la pausa:
     * el poll y las esperas reproducian aparcadas en fondo
     * hasta que el drenaje la reponia. La pausa solo la mueve
     * dm_gfx_suspend con su contador (gpb_gfx_suspendido/
     * resumed); esto solo despierta al poll por si hay
     * aparcadas que liberar ya reanudado. */
    poll_despierta();   /* r251 (02-1) */
    free(g_index); g_index = NULL; g_nindex = g_index_pos = g_index_active = 0;
    /* Piezas de una sumisión que nunca llegó a commit (begin tras
     * begin): poner el contador a cero las fugaba y, peor, sus
     * buffers quedaban huérfanos sin reproducir ni liberar. */
    for (unsigned i = 0; i < g_npiezas; i++) {
        free(g_piezas[i].recs); free(g_piezas[i].senales); free(g_piezas[i].syncs);
    }
    g_npiezas = 0;
    if (esperas_on()) return;   /* las piezas se reproducen en el commit */
    if (mtl_sub_begin) mtl_sub_begin(); else hueco("sub_begin");
}
uint64_t gpb_sub_commit(void);   /* tras la traducción de records, abajo */
uint64_t gpb_last_fence(void) {
    if (esperas_on()) return esp_ultimo_logico();
    if (mtl_last_fence) return mtl_last_fence();
    return 0;
}
uint64_t gpb_acquire_fence(uint64_t presented) { return presented; }
void gpb_queue_activate(uint64_t serial) {
    g_sub_serial = serial;
    if (!esperas_on()) { if (mtl_queue_activate) mtl_queue_activate(serial); else hueco("queue_activate"); }
}
void gpb_queue_forget(uint64_t serial) {   /* g_sub_mu tomado (nvn_sync.c) */
    /* r246 (02-2): finalizar una queue en fondo forzaba sus
     * aparcadas y emitía GPU suspendido; quedan aparcadas y
     * se reproducen al reanudar, en su orden. */
    if (esperas_on()) { if (replay_entra()) esp_forzar_cola(serial, ESP_FORZAR_FORGET); replay_sale(); }   /* r248 (02-1): g_sub_mu ya tomado por el llamante */
    if (mtl_queue_forget) mtl_queue_forget(serial); else hueco("queue_forget");
}
static int gpb_wait_suspendido(uint64_t fence, uint64_t timeout_ns, int acq);   /* r265 (02-3): definido abajo, junto a gpb_wait */
void gpb_queue_wait_fence(uint64_t serial, uint64_t fence) {   /* g_sub_mu tomado */
    if (esperas_on()) {   /* r248 (02-1): g_sub_mu ya tomado; sin sitio de colas la barrera fuerza lo aparcado */
        esp_espera_cola(serial, fence, replay_entra());   /* aparcar siempre; forzar solo activo */
        replay_sale();
        poll_despierta();   /* r251 (02-1): la barrera puede quedar aparcada */
        return;
    }
    /* r265 (02-3): gemelo de r263 (02-3): sin esperas, esta
     * espera no miraba la pausa: suspendida devolvia el falso
     * de mtl_wait y la cola seguia sin la ordenacion pedida,
     * o esperaba sin plazo contra un fence que no avanza en
     * fondo. Seguir suspendida como gpb_wait, sin plazo. */
    if (atomic_load(&g_poll_pausa)) { (void)gpb_wait_suspendido(fence, UINT64_MAX, 0); return; }
    if (!mtl_wait) { hueco("queue_wait_fence"); return; }
    if (!mtl_wait(fence, UINT64_MAX) && atomic_load(&g_poll_pausa))
        (void)gpb_wait_suspendido(fence, UINT64_MAX, 0);
}
/* r246 (02-1/02-2): nivel de suspensión para el shim, ver el
 * comentario del hilo poll. dm_gfx_suspend lo pone antes de
 * cerrar la puerta y lo quita al reanudar a cero dueños, así
 * una espera/señal que llega entre el cierre y el drenaje ya
 * no fuerza aparcadas. */
/* r265 (02-2): reclamo del drenaje en el shim, junto a la
 * pausa: el de r263 (02-2) en nvn_present.c se reclamaba al
 * salir de dm_gfx_suspend, y un drenaje de un episodio que
 * llegaba a forzar ya en el siguiente (reanudar y suspender
 * en el hueco) no consumia el de ese episodio: su suspend
 * drenaba otra vez en fondo. Se arma en la transicion a
 * pausa y lo reclama quien llega a forzar. */
static _Atomic int g_drain_armado;
void gpb_gfx_suspendido(int on) { if (on) { if (!atomic_exchange(&g_poll_pausa, 1)) atomic_store(&g_drain_armado, 1); poll_despierta(); } }   /* r251 (02-1): el poll pasa a dormir suspendido; r265 (02-2) */
void gpb_gfx_resumed(void) { atomic_store(&g_drain_armado, 0); atomic_store(&g_poll_pausa, 0); poll_despierta(); }   /* r251 (02-1/02-2); r265 (02-2) */
void gpb_event_cpu_signal(void) {
    /* r83: al volver, una señal CPU libera la aparcada cuyo
     * productor aterrizó sin enviar ni presentar. r246
     * (02-2): suspendido no, la señal ya quedó escrita en
     * memoria y el poll la libera al reanudar; drenar aquí
     * reproducía la aparcada y emitía GPU en fondo. */
    if (!atomic_load(&g_poll_pausa) && esperas_on()) {
        /* r248 (02-1): esp_senal_cpu tomaba g_sub_mu dentro, tras
         * la comprobacion de pausa; tomarlo aqui y contar ya con
         * el cerrojo, re-comprobando el nivel (esp_poll es el
         * mismo esp_drenar). En fondo se sigue saliendo antes,
         * sin encolar detras de una sumision en preparacion. */
        pthread_mutex_lock(&g_sub_mu);
        if (replay_entra()) esp_poll();
        replay_sale();
        pthread_mutex_unlock(&g_sub_mu);
    }
}
static int gpb_wait_suspendido(uint64_t fence, uint64_t timeout_ns, int acq) {
    /* Suspendido, esp_esperar_logico con timeout forzaba lo
     * aparcado (el productor no viene mientras este hilo
     * espera) y emitía GPU en fondo. Sondear sin forzar
     * (timeout 0 no fuerza) hasta que el fence conste, se
     * agote el plazo o se reanude; al reanudar, la espera de
     * siempre con el plazo que quede. */
    uint64_t t0 = esp_ahora(NULL);
    while (atomic_load(&g_poll_pausa)) {
        unsigned gen = poll_gen();   /* r251 (02-2) */
        if (esperas_on() ? esp_esperar_logico(fence, 0, acq)
                         : (acq ? mtl_wait_acq && mtl_wait_acq(fence, 0)
                                : mtl_wait && mtl_wait(fence, 0))) return 1;
        /* r251 (02-2): sondear cada 1 ms suspendido eran 1000
         * despertares/s en fondo (con audio de fondo el proceso
         * no se suspende y la bateria lo paga). La reanudacion
         * avisa por la condvar del poll y despierta en el acto;
         * el re-sondeo a 25 ms solo cubre el fence que completa
         * durante el drenaje, ya con la pausa puesta. El plazo
         * se sigue juzgando con el reloj monotono y la espera
         * no pasa de lo que queda (r249 (02-1)). */
        uint64_t dormir = 25000000ull;
        if (timeout_ns != UINT64_MAX) {
            uint64_t pasado = esp_ahora(NULL) - t0;
            if (pasado >= timeout_ns) return 0;
            if (timeout_ns - pasado < dormir) dormir = timeout_ns - pasado;
        }
        poll_espera(gen, dormir);
    }
    if (timeout_ns != UINT64_MAX) {
        uint64_t pasado = esp_ahora(NULL) - t0;
        timeout_ns = pasado >= timeout_ns ? 0 : timeout_ns - pasado;
    }
    if (esperas_on()) return esp_esperar_logico(fence, timeout_ns, acq);
    if (acq ? mtl_wait_acq : mtl_wait) return acq ? mtl_wait_acq(fence, timeout_ns) : mtl_wait(fence, timeout_ns);
    hueco(acq ? "wait_acq" : "wait"); return 0;
}
int gpb_wait(uint64_t fence, uint64_t timeout_ns) {
    if (atomic_load(&g_poll_pausa)) return gpb_wait_suspendido(fence, timeout_ns, 0);   /* r246 (02-2) */
    if (esperas_on()) {   /* r250 (02-2): si la suspension entro a mitad, la espera sigue suspendida con el resto del plazo, no vuelve falsa al instante */
        uint64_t t0 = esp_ahora(NULL);
        int r = esp_esperar_logico(fence, timeout_ns, 0);
        if (!r && atomic_load(&g_poll_pausa)) {
            uint64_t pasado = esp_ahora(NULL) - t0;
            return gpb_wait_suspendido(fence, timeout_ns == UINT64_MAX ? UINT64_MAX : (pasado >= timeout_ns ? 0 : timeout_ns - pasado), 0);
        }
        return r;
    }
    /* r263 (02-3): la via sin esperas no seguia suspendida
     * si la suspension entraba a mitad, como r250 (02-2) en
     * la de esperas: volvia falsa en fondo o esperaba el
     * plazo entero contra un fence que no avanza. */
    if (!mtl_wait) { hueco("wait"); return 0; }
    { uint64_t t0 = esp_ahora(NULL);
      int r = mtl_wait(fence, timeout_ns);
      if (!r && atomic_load(&g_poll_pausa)) {
          uint64_t pasado = esp_ahora(NULL) - t0;
          return gpb_wait_suspendido(fence, timeout_ns == UINT64_MAX ? UINT64_MAX : (pasado >= timeout_ns ? 0 : timeout_ns - pasado), 0);
      }
      return r; }
}
int gpb_wait_acq(uint64_t fence, uint64_t timeout_ns) {
    if (atomic_load(&g_poll_pausa)) return gpb_wait_suspendido(fence, timeout_ns, 1);   /* r246 (02-2) */
    if (esperas_on()) {   /* r250 (02-2): idem gpb_wait */
        uint64_t t0 = esp_ahora(NULL);
        int r = esp_esperar_logico(fence, timeout_ns, 1);
        if (!r && atomic_load(&g_poll_pausa)) {
            uint64_t pasado = esp_ahora(NULL) - t0;
            return gpb_wait_suspendido(fence, timeout_ns == UINT64_MAX ? UINT64_MAX : (pasado >= timeout_ns ? 0 : timeout_ns - pasado), 1);
        }
        return r;
    }
    if (!mtl_wait_acq) { hueco("wait_acq"); return 0; }   /* r263 (02-3): idem gpb_wait */
    { uint64_t t0 = esp_ahora(NULL);
      int r = mtl_wait_acq(fence, timeout_ns);
      if (!r && atomic_load(&g_poll_pausa)) {
          uint64_t pasado = esp_ahora(NULL) - t0;
          return gpb_wait_suspendido(fence, timeout_ns == UINT64_MAX ? UINT64_MAX : (pasado >= timeout_ns ? 0 : timeout_ns - pasado), 1);
      }
      return r; }
}
void gpb_finish(void) {
    /* r263 (02-1): suspendido se volvia tras mtl_finish con
     * lo aparcado aun sin reproducir: QueueFinish daba la
     * cola por acabada y el pool desmapeaba paginas que la
     * reproduccion al reanudar iba a leer. Como submit/
     * present en la puerta y SyncWait suspendida, esperar
     * a la reanudacion y acabar de verdad; la reanudacion
     * avisa por la condvar del poll. */
    for (;;) {
        while (atomic_load(&g_poll_pausa)) {
            unsigned gen = poll_gen();
            if (!atomic_load(&g_poll_pausa)) break;
            poll_espera(gen, UINT64_MAX);
        }
        if (!esperas_on()) break;
        pthread_mutex_lock(&g_sub_mu);
        int activo = replay_entra();   /* r248 (02-1) */
        if (activo) esp_forzar(ESP_FORZAR_FINISH);
        replay_sale();
        pthread_mutex_unlock(&g_sub_mu);
        if (activo) break;   /* si la suspension reentro, otra vuelta */
    }
    if (mtl_finish) mtl_finish(); else hueco("finish");
}
void gpb_drain(void) {
    /* r252 (02-3): la pausa la puso gpb_gfx_suspendido bajo
     * g_susp_mu antes de llamarnos; reponerla aqui la dejaba
     * puesta si un resume ya la habia quitado entre el
     * desbloqueo de dm_gfx_suspend y este drenaje. */
    /* r253 (02-5): dm_gfx_suspend suelta g_susp_mu antes de
     * drenar; si la reanudacion ya quito la pausa en ese
     * hueco, forzar lo aparcado y drenar la GPU entera era
     * trabajo de fondo hecho ya en primer plano (paron del
     * hilo que suspendia). Sin pausa no hay drenaje que
     * hacer: lo aparcado lo libera el poll reanudado. La
     * ventana tras esta mirada queda declarada: una nueva
     * suspension en ella hace este drenaje suyo tambien. */
    if (!atomic_load(&g_poll_pausa)) return;
    poll_despierta();   /* r251 (02-1): el poll pasa a dormir suspendido */
    replay_espera();   /* r248 (02-1): quien ya reproducia fuera de la puerta termina antes del drenaje; nadie nuevo pasa la pausa */
    /* r255 (02-2): la mirada de r253 (02-5) era solo al entrar;
     * una reanudacion durante replay_espera dejaba este
     * drenaje forzando lo aparcado y drenando la GPU ya en
     * primer plano. Re-mirar antes de forzar; la ventana tras
     * esta segunda mirada queda declarada como la de r253. */
    if (!atomic_load(&g_poll_pausa)) return;
    if (!atomic_exchange(&g_drain_armado, 0)) return;   /* r265 (02-2): este episodio ya dreno */
    if (esperas_on()) {
        /* r246 (02-1): tomar g_sub_mu aquí interbloqueaba el
         * fondo. Una sumisión en gpb_prepare lo tiene fuera de
         * la puerta (minutos en el primer arranque) y al
         * terminar espera la puerta cerrada con el cerrojo
         * puesto; el drenaje, en main, esperaba el cerrojo y
         * la reanudación que abre la puerta también va en
         * main: nadie avanzaba. Si el cerrojo está ocupado no
         * se fuerza: lo aparcado queda aparcado (el poll y las
         * esperas ya no lo reproducen suspendido) y se libera
         * al reanudar; lo ya enviado lo drena mtl_drain. */
        if (!pthread_mutex_trylock(&g_sub_mu)) {
            esp_forzar(ESP_FORZAR_FINISH); pthread_mutex_unlock(&g_sub_mu);
        } else {
            fprintf(stderr, "[peanuts-ios] drenaje en suspensión sin el cerrojo de sumisión: lo aparcado espera a la reanudación\n");
        }
    }
    if (mtl_drain) mtl_drain(); else hueco("drain");
}
void gpb_present_wait(uint64_t ticket) { if (mtl_present_wait) mtl_present_wait(ticket); else hueco("present_wait"); }

/* reg/tex/prog/present: layouts reconciliados arriba, delegación real */
uint64_t gpb_present(const tex_t *t, double period_s, const int crop[4]) {
    if (!t) { hueco("present sin textura"); return 0; }
    if (!mtl_present) { hueco("present"); return 0; }
    poll_despierta();   /* r251 (02-1); r252 (02-3): sin quitar la pausa, como sub_begin */
    if (esperas_on()) {
        /* esp_hay_aparcadas leía las colas sin cerrojo (la misma
         * carrera que la ronda 1 tapó en el hilo poll): present no
         * corre bajo g_sub_mu. Chequeo dentro.
         * r253 (02-1): present corre dentro de la puerta
         * grafica (gfx_enter) y tomar g_sub_mu ahi interbloqueaba
         * con una sumision en gpb_prepare (tiene g_sub_mu fuera
         * de la puerta y al terminar espera la puerta) si la
         * suspension entraba entre medias: dm_gfx_suspend
         * esperaba al present en vuelo, el present esperaba
         * g_sub_mu y la sumision esperaba la puerta que solo
         * la reanudacion en main abre. trylock como el drenaje
         * de r246 (02-1): con el cerrojo ocupado no se fuerza
         * aqui (lo aparcado lo libera el poll/commit que
         * sigue) y el present sale de la puerta. */
        if (!pthread_mutex_trylock(&g_sub_mu)) {
            if (esp_hay_aparcadas()) esp_forzar(ESP_FORZAR_PRESENT);
            pthread_mutex_unlock(&g_sub_mu);
        }
    }
    uint64_t copy = 0;
    unsigned flags = atomic_load(&g_present_origin_ll) ? 2u /* PRESENT_ORIGIN_LL */ : 0u;
    return mtl_present(t, period_s, crop, flags, &copy);
}
void gpb_present_flush(void) { if (mtl_present_flush) mtl_present_flush(); else hueco("present_flush"); }
int gpb_display_hz(void) { return mtl_display_hz ? mtl_display_hz() : 0; }
void gpb_set_tex_pool_n(int n) { if (mtl_set_tex_pool_n) mtl_set_tex_pool_n(n); }
void gpb_set_frame(uint64_t f) { if (mtl_set_frame) mtl_set_frame(f); }
double gpb_gpu_ms(uint64_t f) { return mtl_gpu_ms ? mtl_gpu_ms(f) : -1; }
void gpb_stats(uint64_t *passes, uint64_t *draws) {
    /* r83: mtl_* escribe sin mirar NULL (como present_progress, que
     * ya pasaba temporales); estas tres delegaban el NULL tal cual. */
    uint64_t pa = 0, dr = 0;
    if (mtl_stats) mtl_stats(&pa, &dr);
    if (passes) *passes = pa;
    if (draws) *draws = dr;
}
uint64_t gpb_drawable_ns_take(void) { return mtl_drawable_ns_take ? mtl_drawable_ns_take() : 0; }
int gpb_has_window(void) { return mtl_has_window ? mtl_has_window() : 0; }
int gpb_fps_target(void) { return mtl_fps_target ? mtl_fps_target() : 0; }
double gpb_presented_time(uint64_t n) { return mtl_presented_time ? mtl_presented_time(n) : 0; }
void gpb_tex_init(const tex_t *t) { if (mtl_tex_init) mtl_tex_init(t); }
int gpb_tex_init_gl(tex_t *t, uint32_t name) {
    /* La imagen es la textura GL del juego, compartida sin copia: la
     * misma MTLTexture que dibuja la capa GL (mtl_tex_init_gl). */
    if (mtl_tex_init_gl) return mtl_tex_init_gl(t, name);
    hueco("tex_init_gl");
    return 0;
}
int gpb_tex_release(tex_t *t) { return mtl_tex_release ? mtl_tex_release(t) : 1; }
void gpb_pkg_stats(uint64_t *uploads, uint64_t *reuploads) {
    uint64_t up = 0, re = 0;
    if (mtl_pkg_stats) mtl_pkg_stats(&up, &re);
    if (uploads) *uploads = up;
    if (reuploads) *reuploads = re;
}
unsigned gpb_cpu_tex_count(void) { return mtl_cpu_tex_count ? mtl_cpu_tex_count() : 0; }
uint64_t gpb_upload_ns_take(void) { return mtl_upload_ns_take ? mtl_upload_ns_take() : 0; }
void gpb_create_stats(uint64_t *lib, uint64_t *pso) {
    uint64_t li = 0, ps = 0;
    if (mtl_create_stats) mtl_create_stats(&li, &ps);
    if (lib) *lib = li;
    if (pso) *pso = ps;
}
void gpb_read_texels(const tex_t *t, unsigned level, unsigned layer0,
                     const NVNcopyRegion *r, uint8_t *dst, size_t row, size_t img) {
    if (mtl_read_texels) mtl_read_texels(t, level, layer0, r, dst, row, img);
    else hueco("read_texels");
}
void gpb_reg_tex(int id, const tex_t *t, const view_t *v) { if (mtl_reg_tex) mtl_reg_tex(id, t, v); else hueco("reg_tex"); }
void gpb_reg_image(int id, const tex_t *t, const view_t *v) { if (mtl_reg_image) mtl_reg_image(id, t, v); else hueco("reg_image"); }
void gpb_reg_samp(int id, const samp_par *p) { if (mtl_reg_samp) mtl_reg_samp(id, p); else hueco("reg_samp"); }
void gpb_tex_cpu_written(const tex_t *t) { if (mtl_tex_cpu_written) mtl_tex_cpu_written(t); }
void gpb_tex_flushed(const tex_t *t) { if (mtl_tex_cpu_flushed) (void)mtl_tex_cpu_flushed(t); }
int gpb_tex_write_region(const tex_t *t, unsigned level, unsigned layer0,
                         const NVNcopyRegion *r, const uint8_t *src, size_t row, size_t img) {
    /* Staging directo (mtl_tex_write_subregion, como el llamante de
     * nxnative): el parche se copia a un slab lineal y llega a la
     * MTLTexture por blit en la siguiente sumisión; el propio staging
     * mantiene el almacenamiento guest coherente byte a byte por su
     * alias RW, sin ensuciar páginas dirty. Por eso se intenta ANTES
     * de escribir el guest (nvn_texture.c): si se escribiera antes, el
     * chequeo de dirty del staging lo rechazaría y tocaría re-subir la
     * textura entera. bw/bh/bpb salen de la tabla de formatos.
     * 1 = staged (solo se marca storage_cpu_written, como upstream;
     * marcar cpu_written re-subiría entero). 0 = no staged: el
     * llamante escribe el guest y marca cpu_written. */
    if (!t || !r || !src) return 0;
    if (!mtl_tex_write_subregion || !nvn_fmt_bpb) { hueco("tex_write_region"); return 0; }
    int bw = 1, bh = 1, bpb = nvn_fmt_bpb(t->d.format, &bw, &bh);
    if (!bpb) return 0;
    if (!mtl_tex_write_subregion(t, level, layer0, r, src, row, img, bw, bh, bpb)) return 0;
    if (mtl_tex_storage_cpu_written) mtl_tex_storage_cpu_written(t);
    return 1;
}
void gpb_prog_release(prog_t *p) { if (mtl_prog_release) mtl_prog_release(p); }
void gpb_prog_forget(const prog_t *p, uint64_t serial) {
    (void)serial; /* nxnative retira por serial en su owner; forget suelta los bindings */
    if (mtl_prog_forget) mtl_prog_forget(p);
}
void gpb_prog_prefetch(const prog_t *p) { if (mtl_prog_prefetch) mtl_prog_prefetch(p); }

/* Estadísticas: delegan en mtl_* (los de nxnative escriben sin
 * comprobar NULL, así que aquí se les pasan temporales si el
 * llamante deja algún puntero a NULL). Sin backend, ceros. */
void gpb_present_progress(uint64_t *queued, uint64_t *done) {
    uint64_t q = 0, d = 0;
    if (mtl_present_progress) mtl_present_progress(&q, &d);
    if (queued) *queued = q;
    if (done) *done = d;
}
uint64_t gpb_upload_bytes(void) { return mtl_upload_bytes ? mtl_upload_bytes() : 0; }
void gpb_create_ns(uint64_t *lib_ns, uint64_t *pso_ns) {
    uint64_t lib = 0, pso = 0;
    if (mtl_create_ns) mtl_create_ns(&lib, &pso);
    if (lib_ns) *lib_ns = lib;
    if (pso_ns) *pso_ns = pso;
}
void gpb_hybrid_stats(uint64_t *draws, uint64_t *made, uint64_t *none) {
    uint64_t dr = 0, ma = 0, no = 0;
    if (mtl_hybrid_stats) mtl_hybrid_stats(&dr, &ma, &no);
    if (draws) *draws = dr;
    if (made) *made = ma;
    if (none) *none = no;
}
void gpb_pso_line(char *out, size_t n) {
    if (!out || !n) return;
    if (mtl_pso_line) mtl_pso_line(out, n);
    else out[0] = 0;
}
/* frame_extra/gpu_extra no tienen equivalente mtl_*: neutras. */
void gpb_frame_extra(uint64_t f, char *out, size_t n) { (void)f; if (out && n) out[0] = 0; }
void gpb_gpu_extra(uint64_t f, char *out, size_t n) { (void)f; if (out && n) out[0] = 0; }

/* ---- exec: traducción de records Peanuts -> nxnative, partida en esperas ---- */
/* Ops de Peanuts (nvn_obj.h): 0..53 idénticos en nxnative. */
enum { P_OP_END = 0, P_OP_JUMP = 1, P_OP_BEGIN = 2, P_OP_CALL = 3, P_OP_SIGNAL_EVENT = 4,
       P_OP_REPORT_COUNTER = 5, P_OP_COPY_B2B = 6, P_OP_UPDATE_UB = 7, P_OP_SET_RT = 8,
       P_OP_CLEAR_COLOR = 9, P_OP_CLEAR_DS = 10, P_OP_VIEWPORTS = 11, P_OP_SCISSOR = 12,
       P_OP_DEPTH_RANGE = 13, P_OP_BIND_PROGRAM = 14, P_OP_BIND_STATE = 15,
       P_OP_BIND_VATTR = 16, P_OP_BIND_VSTREAM = 17, P_OP_BIND_VBUF = 18,
       P_OP_BIND_UBO = 19, P_OP_BIND_SSBO = 20, P_OP_BIND_TEX = 21, P_OP_BIND_SAMP = 22,
       P_OP_STENCIL = 23, P_OP_POLY_OFFSET = 24, P_OP_DRAW = 25, P_OP_DRAW_IDX = 26,
       P_OP_DISPATCH = 27, P_OP_BARRIER = 28, P_OP_SET_TEX_POOL = 29, P_OP_SET_SAMP_POOL = 30,
       P_OP_COPY_B2T = 31, P_OP_COPY_STRIDE = 32, P_OP_BLEND_COLOR = 33, P_OP_COPY_T2B = 34,
       P_OP_BIND_IMG = 35, P_OP_COPY_T2T = 36, P_OP_RESET_COUNTER = 37, P_OP_CLEAR_TEX = 38,
       P_OP_CLEAR_BUF = 39, P_OP_DEPTH_CLAMP = 40, P_OP_RENDER_COND = 41, P_OP_FENCE_SYNC = 42,
       P_OP_TF_BIND = 43, P_OP_TF_STATE = 44, P_OP_RAST_DISCARD = 45, P_OP_VP_SWIZZLE = 46,
       P_OP_BIND_TEX1 = 47, P_OP_PRIM_RESTART = 48, P_OP_BIND_UBO_SMALL = 49,
       P_OP_BIND_VBUF1 = 50, P_OP_DRAW_TEX = 51, P_OP_ALPHA_REF = 52, P_OP_PUSH_CONST = 53,
       P_OP_WAIT_EVENT = 54, P_OP_WAIT_SYNC = 55, P_OP_DLSS = 56, P_OP_PATCH_SIZE = 57 };

/* r45: el record vive en memoria de comandos del guest y puede parchearse
 * tras grabar (clase r44); el replay lee el payload según la op y, en los
 * records variables, según el n/size del propio record, sin conocer
 * h.size (state_op ni lo recibe). Un n parcheado mayor que el record
 * hacía leer —y en bh_fresh, escribir los handles diferidos— fuera del
 * buffer traducido, y un h.size corto dejaba el payload fuera. Aquí, en
 * el único paso de todo record hacia el replay, se revalida que el
 * payload que el replay va a leer cabe en h.size; el record inválido se
 * descarta y el resto de la sumisión sigue, como hacen los guardas del
 * replay con los rangos parcheados. Los records que el recorder produce
 * (nvn_record.c: RECN por cuenta real, REC_SNAP con snapshot tras el
 * struct) pasan igual que antes. */
static int rec_fits(op_hdr h, size_t payload) { return h.size >= 8 && (size_t)h.size - 8 >= payload; }
static int record_ok(op_hdr h, const uint8_t *a) {
    switch (h.op) {
    case P_OP_END: case P_OP_BEGIN: return 1;
    case P_OP_JUMP: case P_OP_CALL: case P_OP_FENCE_SYNC: case P_OP_WAIT_SYNC:
    case P_OP_RESET_COUNTER: case P_OP_SET_TEX_POOL: case P_OP_SET_SAMP_POOL:
    case P_OP_BARRIER: return rec_fits(h, 8);
    case P_OP_SIGNAL_EVENT: case P_OP_REPORT_COUNTER: case P_OP_WAIT_EVENT:
    case P_OP_BIND_TEX1: return rec_fits(h, 16);
    case P_OP_COPY_B2B: return rec_fits(h, 24);
    case P_OP_UPDATE_UB: { uint64_t n; if (!rec_fits(h, 16)) return 0; memcpy(&n, a + 8, 8);
        return n <= (64u << 10) && rec_fits(h, 16 + (size_t)n); }
    case P_OP_SET_RT: return rec_fits(h, sizeof(p_set_rt));
    case P_OP_CLEAR_COLOR: return rec_fits(h, sizeof(p_clear_color));
    case P_OP_CLEAR_DS: return rec_fits(h, sizeof(p_clear_ds));
    case P_OP_VIEWPORTS: return rec_fits(h, sizeof(p_viewports));
    case P_OP_SCISSOR: return rec_fits(h, sizeof(p_scissor));
    case P_OP_DEPTH_RANGE: return rec_fits(h, sizeof(p_depth_range));
    case P_OP_BIND_PROGRAM: return rec_fits(h, sizeof(p_bind_program));
    case P_OP_BIND_STATE: { int32_t kind; static const uint8_t sz[6] = {
            sizeof(blend_st), sizeof(color_st), sizeof(chmask_st),
            sizeof(ms_st), sizeof(poly_st), sizeof(ds_st) };
        if (!rec_fits(h, 4)) return 0;
        memcpy(&kind, a, 4);
        return kind < 0 || kind > 5 || rec_fits(h, 4 + sz[kind]); }
    case P_OP_BIND_VATTR: { int32_t n; if (!rec_fits(h, 8)) return 0; memcpy(&n, a + 4, 4);
        return n >= 0 && n <= 32 && rec_fits(h, 8 + 4 * (size_t)n); }
    case P_OP_BIND_VSTREAM: { int32_t n; if (!rec_fits(h, 8)) return 0; memcpy(&n, a + 4, 4);
        return n >= 0 && n <= 16 && rec_fits(h, 8 + 8 * (size_t)n); }
    case P_OP_BIND_VBUF: { int32_t n; if (!rec_fits(h, 8)) return 0; memcpy(&n, a + 4, 4);
        return n >= 0 && n <= 16 && rec_fits(h, 8 + 16 * (size_t)n); }
    case P_OP_BIND_UBO: case P_OP_BIND_SSBO: return rec_fits(h, sizeof(p_bind_buf));
    case P_OP_BIND_TEX: case P_OP_BIND_SAMP: case P_OP_BIND_IMG: { int32_t n;
        if (!rec_fits(h, offsetof(p_bind_handles, h))) return 0;
        memcpy(&n, a + 8, 4);
        return n >= 0 && n <= 32 && rec_fits(h, offsetof(p_bind_handles, h) + 8 * (size_t)n); }
    case P_OP_STENCIL: return rec_fits(h, sizeof(p_stencil));
    case P_OP_POLY_OFFSET: return rec_fits(h, sizeof(p_poly_offset));
    case P_OP_DRAW: return rec_fits(h, offsetof(p_draw, ind));
    case P_OP_DRAW_IDX: return rec_fits(h, offsetof(p_draw_idx, ind));
    case P_OP_DISPATCH: return rec_fits(h, sizeof(p_dispatch));
    case P_OP_COPY_B2T: case P_OP_COPY_T2B: return rec_fits(h, sizeof(p_copy_b2t));
    case P_OP_COPY_STRIDE: return rec_fits(h, sizeof(p_copy_stride));
    case P_OP_BLEND_COLOR: return rec_fits(h, sizeof(p_blend_color));
    case P_OP_COPY_T2T: return rec_fits(h, sizeof(p_copy_t2t));
    case P_OP_CLEAR_TEX: return rec_fits(h, sizeof(p_clear_tex));
    case P_OP_CLEAR_BUF: return rec_fits(h, sizeof(p_clear_buf));
    case P_OP_DEPTH_CLAMP: return rec_fits(h, sizeof(p_depth_clamp));
    case P_OP_RENDER_COND: return rec_fits(h, sizeof(p_render_cond));
    case P_OP_TF_BIND: return rec_fits(h, sizeof(p_tf_bind));
    case P_OP_TF_STATE: return rec_fits(h, sizeof(p_tf_state));
    case P_OP_RAST_DISCARD: return rec_fits(h, sizeof(p_rast_discard));
    case P_OP_VP_SWIZZLE: return rec_fits(h, sizeof(p_vp_swizzle));
    case P_OP_PRIM_RESTART: return rec_fits(h, sizeof(p_prim_restart));
    case P_OP_BIND_UBO_SMALL: return rec_fits(h, sizeof(p_bind_ubo_small));
    case P_OP_BIND_VBUF1: return rec_fits(h, sizeof(p_bind_vbuf1));
    case P_OP_DRAW_TEX: return rec_fits(h, sizeof(p_draw_tex));
    case P_OP_ALPHA_REF: return rec_fits(h, sizeof(p_alpha_ref));
    case P_OP_PUSH_CONST: { uint32_t n; if (!rec_fits(h, offsetof(p_push_const, data))) return 0;
        memcpy(&n, a + 4, 4); return rec_fits(h, offsetof(p_push_const, data) + (size_t)n); }
    case P_OP_DLSS: return rec_fits(h, sizeof(p_dlss));
    case P_OP_PATCH_SIZE: return rec_fits(h, sizeof(p_patch_size));
    default: return 1;   /* op desconocida: el switch de traducir la rechaza como antes */
    }
}
/* Ops de nxnative para los mismos records. */
enum { A_OP_DLSS = 54, A_OP_MULTI_DRAW = 55, A_OP_PATCH_SIZE = 58 };

struct buf { uint8_t *p; size_t n, cap; int oom; };
static void buf_put(struct buf *b, const void *src, size_t n) {
    if (b->oom) return;
    if (n > SIZE_MAX - b->n) { b->oom = 1; return; }
    if (b->n + n > b->cap) {
        size_t cap = b->cap ? b->cap : 4096;
        while (cap < b->n + n) {
            if (cap > SIZE_MAX / 2) { cap = b->n + n; break; }
            cap *= 2;
        }
        uint8_t *p = realloc(b->p, cap);
        if (!p) { b->oom = 1; return; }
        b->p = p; b->cap = cap;
    }
    memcpy(b->p + b->n, src, n); b->n += n;
}

/* Tope de bytes traducidos por sumisión (ver traducir): 256 MiB ya es
 * muy por encima de una sumisión real. Cada pieza cerrada carga además
 * su coste fijo (el buf de records nace con cap 4096 y se retiene hasta
 * el commit): sin cargarlo, un WAIT cada 24 B de entrada creaba una
 * pieza de 4 KiB retenidos — amplificación ~170× sobre el tope — y
 * exec repetido sin commit añadía piezas vacías sin fin tras el tope. */
#define MAX_BYTES_TRAD (256ull << 20)
#define COSTE_PIEZA 4096ull

/* Traductor de una sumisión: piezas partidas en cada WAIT, con las
 * señales y los sync de OP_FENCE_SYNC de cada pieza (gpb_esperas). */
struct trad {
    struct buf cur;
    esp_senal *sen; unsigned nsen, csen;
    esp_sync **syncs; unsigned nsync, csync;
    int espera_kind;
    volatile uint32_t *word; uint32_t mode, value;
    uint32_t sync_fenced; uint64_t sync_fence;
};
static void trad_pieza_cierra(struct trad *t) {
    if (g_trad_bytes > MAX_BYTES_TRAD && !t->cur.n && !t->nsen && !t->nsync && !t->espera_kind) {
        /* Tras el tope, una pieza vacía (exec sin commit repetido) no
         * se acumula: se descarta sin retener su buf. */
        free(t->cur.p); free(t->sen); free(t->syncs);
        memset(t, 0, sizeof *t);
        return;
    }
    g_trad_bytes += COSTE_PIEZA;
    op_hdr end = { P_OP_END, 8 };
    buf_put(&t->cur, &end, 8);
    if (g_npiezas == g_cpiezas) {
        unsigned c = g_cpiezas ? g_cpiezas * 2 : 16;
        esp_pieza *np = realloc(g_piezas, c * sizeof *np);
        if (!np) {
            hueco("exec: sin memoria para piezas; pieza descartada sin señalar");
            free(t->cur.p); free(t->sen); free(t->syncs);
            memset(t, 0, sizeof *t);
            return;
        }
        g_piezas = np; g_cpiezas = c;
    }
    esp_pieza *pz = &g_piezas[g_npiezas++];
    memset(pz, 0, sizeof *pz);
    pz->recs = t->cur.p; pz->n = t->cur.oom ? 0 : t->cur.n;
    if (t->cur.oom) {
        /* Sin records no hay trabajo GPU: conservar señales/syncs
         * hacía que reproducir_lote los anotara como aterrizados
         * (fence del último físico) sin haber ejecutado nada, y el
         * guest leía datos que la GPU nunca escribió. */
        hueco("exec: sin memoria traduciendo records; pieza descartada sin señalar");
        free(t->sen); free(t->syncs);
        t->sen = NULL; t->nsen = 0; t->syncs = NULL; t->nsync = 0;
    }
    pz->senales = t->sen; pz->nsenales = t->nsen;
    pz->syncs = t->syncs; pz->nsyncs = t->nsync;
    /* r20: lo retenido de verdad (capacidades), para el backpressure de
     * aparcado: el buf nace con 4 KiB y crece al doble, contar solo n
     * dejaba pasar el tope de 128 MiB en memoria real. */
    pz->retenido = t->cur.cap + (size_t)t->csen * sizeof *t->sen +
                   (size_t)t->csync * sizeof *t->syncs;
    pz->espera_kind = t->espera_kind;
    pz->word = t->word; pz->mode = t->mode; pz->value = t->value;
    pz->sync_fenced = t->sync_fenced; pz->sync_fence = t->sync_fence;
    memset(t, 0, sizeof *t);
}
static void trad_senal(struct trad *t, volatile uint32_t *word, uint32_t mode, uint32_t value) {
    if (t->nsen == t->csen) {
        unsigned c = t->csen ? t->csen * 2 : 8;
        esp_senal *ns = realloc(t->sen, c * sizeof *ns);
        if (!ns) { t->cur.oom = 1; return; }   /* señal perdida en silencio: la espera aparcaba hasta el tope */
        t->sen = ns; t->csen = c;
    }
    t->sen[t->nsen++] = (esp_senal){word, mode, value};
}
static void trad_sync(struct trad *t, esp_sync *sync) {
    if (t->nsync == t->csync) {
        unsigned c = t->csync ? t->csync * 2 : 8;
        esp_sync **ns = realloc(t->syncs, c * sizeof *ns);
        if (!ns) { t->cur.oom = 1; return; }
        t->syncs = ns; t->csync = c;
    }
    t->syncs[t->nsync++] = sync;
}

/* Multi-draw indirect-count: el recorder de Peanuts lo expande en
 * mdi_n records OP_DRAW/OP_DRAW_IDX contiguos, cada uno con su mdi_i,
 * el mdi_n total y el mdi_stride (p_draw/p_draw_idx, últimos 4 bytes,
 * donde nxnative tiene pad). Si la serie completa está contigua y es
 * exactamente la que el recorder escribe (mismo prim/itype/ibuf/cnt,
 * ind avanzando stride a stride), se recompone en el OP_MULTI_DRAW de
 * nxnative (p_multi_draw), que conserva n y stride: el replay enmascara
 * el rango entero en GPU (mdx_run) o lee el conteo una vez
 * (draw_multi), en vez de decidir draw a draw. Si no (serie partida
 * por un salto de segmento, stride 0 no representable, record suelto),
 * viaja suelto con el pad a cero, como lo escribe nxnative. */
struct a_multi_draw { uint64_t ind, cnt, ibuf; int64_t stride; int32_t max, prim, itype, pad; };
_Static_assert(sizeof(struct a_multi_draw) == 48, "p_multi_draw de nxnative != 48");
static int mdi_colapsa(struct trad *t, const uint8_t *p, op_hdr h, const uint8_t **next) {
    int idx = h.op == P_OP_DRAW_IDX;
    unsigned full = idx ? 64 : 56;   /* 8 de cabecera + p_draw_idx/p_draw entero */
    /* Exacto, no mínimo: la serie se recorre a paso `full` y con
     * h.size > full el siguiente record no está ahí, está a h.size;
     * leerlo a `full` interpretaba payload como cabecera y podía
     * colapsar (saltar) records que no eran la serie. */
    if (h.size != full) return 0;
    const uint8_t *a = p + 8;
    int32_t prim, itype = -1, mdi_i; uint16_t mdi_n, mdi_stride;
    uint64_t ind, cnt, ibuf = 0;
    memcpy(&prim, a, 4);
    if (idx) { memcpy(&itype, a + 4, 4); memcpy(&ibuf, a + 24, 8); memcpy(&ind, a + 32, 8);
               memcpy(&cnt, a + 40, 8); memcpy(&mdi_i, a + 48, 4);
               memcpy(&mdi_n, a + 52, 2); memcpy(&mdi_stride, a + 54, 2); }
    else     { memcpy(&ind, a + 24, 8); memcpy(&cnt, a + 32, 8); memcpy(&mdi_i, a + 40, 4);
               memcpy(&mdi_n, a + 44, 2); memcpy(&mdi_stride, a + 46, 2); }
    if (!cnt || mdi_i != 0 || mdi_n < 2 || !mdi_stride) return 0;
    const uint8_t *q = p;
    for (int i = 1; i < mdi_n; i++) {
        q += full;
        op_hdr qh; memcpy(&qh, q, sizeof qh);
        if (qh.op != h.op || qh.size != h.size) return 0;
        const uint8_t *b = q + 8;
        int32_t qprim, qitype = -1, qmdi_i; uint16_t qn, qstride;
        uint64_t qind, qcnt, qibuf = 0;
        memcpy(&qprim, b, 4);
        if (idx) { memcpy(&qitype, b + 4, 4); memcpy(&qibuf, b + 24, 8); memcpy(&qind, b + 32, 8);
                   memcpy(&qcnt, b + 40, 8); memcpy(&qmdi_i, b + 48, 4);
                   memcpy(&qn, b + 52, 2); memcpy(&qstride, b + 54, 2); }
        else     { memcpy(&qind, b + 24, 8); memcpy(&qcnt, b + 32, 8); memcpy(&qmdi_i, b + 40, 4);
                   memcpy(&qn, b + 44, 2); memcpy(&qstride, b + 46, 2); }
        if (qprim != prim || qitype != itype || qibuf != ibuf || qcnt != cnt ||
            qmdi_i != i || qn != mdi_n || qstride != mdi_stride ||
            qind != ind + (uint64_t)i * mdi_stride) return 0;
    }
    op_hdr o = { A_OP_MULTI_DRAW, 8 + (uint32_t)sizeof(struct a_multi_draw) };
    struct a_multi_draw m = { ind, cnt, ibuf, mdi_stride, mdi_n, prim, itype, 0 };
    buf_put(&t->cur, &o, 8); buf_put(&t->cur, &m, sizeof m);
    *next = q + full;
    return 1;
}

/* Tope de OP_JUMP por sumisión: un ciclo de saltos sin OP_END no debe
 * colgar el traductor para siempre. El contador es de toda la
 * sumisión (se comparte con los OP_CALL anidados). */
#define MAX_SALTOS 1000000u
/* Y el de bytes (MAX_BYTES_TRAD, arriba): un segmento válido grande
 * con OP_JUMP atrás se copiaba hasta MAX_SALTOS veces (OOM/cuelgue)
 * sin tocar el contador de saltos hasta el final. */
static void traducir(struct trad *t, const uint8_t *p, int profundidad,
                     unsigned *saltos, uint64_t *bytes) {
    if (profundidad > 16) { hueco("exec: OP_CALL demasiado profundo"); return; }
    for (;;) {
        op_hdr h; memcpy(&h, p, sizeof h);
        if (h.size < 8 || (h.size & 7)) { hueco("exec: record corrupto"); return; }
        *bytes += h.size;
        if (*bytes > MAX_BYTES_TRAD) { hueco("exec: demasiados bytes traducidos (ciclo sin OP_END)"); return; }
        const uint8_t *a = p + 8;
        /* r45: payload que el replay leerá, contra h.size (record_ok). */
        if (!record_ok(h, a)) { hueco("exec: record corto para su op o cuenta parcheada"); p += h.size; continue; }
        switch (h.op) {
        case P_OP_END: return;
        case P_OP_JUMP: {
            if (++*saltos > MAX_SALTOS) {
                hueco("exec: demasiados OP_JUMP (ciclo sin OP_END)");
                return;
            }
            const uint8_t *tgt; memcpy(&tgt, a, 8);
            if ((uintptr_t)tgt < 0x10000) { hueco("exec: OP_JUMP a dirección nula"); return; }
            p = tgt; continue; }
        case P_OP_CALL: { uint64_t tgt; memcpy(&tgt, a, 8);
            if (++*saltos > MAX_SALTOS) { hueco("exec: demasiados OP_CALL (ramificación sin fin)"); return; }   /* solo la profundidad estaba topada: N llamadas a sí mismo = N^16 */
            if (tgt < 0x10000) { hueco("exec: OP_CALL a dirección nula"); break; }
            traducir(t, (const uint8_t *)(uintptr_t)tgt, profundidad + 1, saltos, bytes); break; }
        case P_OP_WAIT_EVENT: case P_OP_WAIT_SYNC: {
            if (!esperas_on()) break;   /* DM_GPB_ESPERAS=0: descartada, como antes */
            trad_pieza_cierra(t);
            if (h.op == P_OP_WAIT_EVENT) {
                volatile uint32_t *word; uint32_t mode, value;
                memcpy(&word, a, 8); memcpy(&mode, a + 8, 4); memcpy(&value, a + 12, 4);
                t->espera_kind = ESP_ESPERA_EVENTO;
                /* Palabra nula o casi: decidir/senal la desreferencian
                 * (leer) y la tabla de señales usa -1 de tumba. */
                t->word = (uintptr_t)word >= 0x10000 ? word : NULL;
                t->mode = mode; t->value = value;
            } else {
                const sync_t *sync; memcpy(&sync, a, 8);
                if ((uintptr_t)sync >= 0x10000) {   /* snapshot al enviar */
                    t->espera_kind = ESP_ESPERA_SYNC;
                    t->sync_fenced = __atomic_load_n(&sync->fenced, __ATOMIC_ACQUIRE);
                    t->sync_fence = __atomic_load_n(&sync->fence, __ATOMIC_RELAXED);
                }
            }
            break; }
        case P_OP_SIGNAL_EVENT: {
            volatile uint32_t *word; uint32_t mode, value;
            memcpy(&word, a, 8); memcpy(&mode, a + 8, 4); memcpy(&value, a + 12, 4);
            /* r45: la palabra nula/casi se filtraba para la tabla de
             * señales pero el record viajaba igual y el replay la
             * desreferenciaba al publicar; no viaja. */
            if ((uintptr_t)word >= 0x10000) { trad_senal(t, word, mode, value); buf_put(&t->cur, p, h.size); }
            break; }
        case P_OP_FENCE_SYNC: {
            esp_sync *sync; memcpy(&sync, a, 8);
            /* r45: como la señal: sync nulo/casi no viaja (el replay
             * escribía s->fence sin revalidar el puntero guardado). */
            if ((uintptr_t)sync >= 0x10000) { trad_sync(t, sync); buf_put(&t->cur, p, h.size); }
            break; }
        case P_OP_BIND_TEX1: {
            /* Handle relativo a los pools activos al ejecutar, como en
             * nxnative (bind_rec): las bases del record NO se suman
             * aquí, bound_handle suma las de la cola al usarlo. Sumarlas
             * en los dos sitios era la doble base con segundo pool. */
            int32_t stage, slot; uint64_t hh;
            memcpy(&stage, a, 4); memcpy(&slot, a + 4, 4); memcpy(&hh, a + 8, 8);
            op_hdr o = { P_OP_BIND_TEX1, 24 };
            int32_t st = stage & ~0x100;   /* fuera BIND_TEX1_NOBASE */
            uint64_t h2 = (uint32_t)hh;
            buf_put(&t->cur, &o, 8); buf_put(&t->cur, &st, 4);
            buf_put(&t->cur, &slot, 4); buf_put(&t->cur, &h2, 8);
            break; }
        case P_OP_DRAW: case P_OP_DRAW_IDX: {
            const uint8_t *next = NULL;
            if (mdi_colapsa(t, p, h, &next)) { p = next; continue; }
            buf_put(&t->cur, p, h.size);
            /* mdi_n/mdi_stride ocupan el pad de nxnative: a cero, como
             * lo escribe su recorder, para que ningún lector del pad
             * vea n|stride<<16 como un valor. */
            unsigned off = h.op == P_OP_DRAW_IDX ? 52 : 44;
            if (!t->cur.oom && h.size >= 8 + off + 4)
                memset(t->cur.p + t->cur.n - h.size + 8 + off, 0, 4);
            break; }
        case P_OP_DLSS: case P_OP_PATCH_SIZE: {
            op_hdr o = h; o.op = h.op == P_OP_DLSS ? A_OP_DLSS : A_OP_PATCH_SIZE;
            buf_put(&t->cur, &o, 8); buf_put(&t->cur, a, h.size - 8);
            break; }
        default:
            if (h.op > P_OP_PATCH_SIZE) { hueco("exec: op desconocido"); return; }
            buf_put(&t->cur, p, h.size);
            break;
        }
        p += h.size;
    }
}


/* Índice de lookahead de la sumisión (gpb_sub_index/gpb_exec_rest):
 * sub_index traduce todos los handles por adelantado, en orden, a las
 * piezas de g_piezas; exec_rest valida que el sufijo que anuncia el
 * llamante es el del índice y exec valida la posición. Al reproducir,
 * esp_reproducir entrega a mtl_exec_rest los buffers traducidos que
 * siguen a cada pieza (nunca trabajo aparcado tras una espera).
 * Traducir en sub_index en vez de en cada exec no cambia la semántica:
 * entre ambos no corre código del juego (misma llamada de sumisión) y
 * los binds diferidos guardan la dirección, que el replay lee al
 * ejecutar. Sin índice (llamante que no pasa por sub_index), exec
 * traduce su handle como antes y el lookahead se limita a las piezas
 * de ese handle. */
static void traducir_handle(const uint8_t *handle) {
    /* Handle casi nulo del guest: OP_JUMP/OP_CALL ya lo rechazaban, el handle
     * superior no, y traducir desreferenciaba la dirección bogus. */
    if ((uintptr_t)handle < 0x10000) { hueco("exec: handle nulo o casi"); return; }
    struct trad t; memset(&t, 0, sizeof t);
    /* Los topes son de la sumisión, no de cada handle: reiniciarlos
     * aquí dejaba que sub_index tradujera n handles de 256 MiB cada
     * uno y las piezas se acumularan sin cota hasta el commit.
     * Se reinician en sub_begin/sub_commit (y tras la reproducción
     * inmediata sin esperas, que libera las piezas en cada exec). */
    traducir(&t, handle, 0, &g_trad_saltos, &g_trad_bytes);
    trad_pieza_cierra(&t);
}
static void reproducir_local(esp_pieza *piezas, unsigned n) {
    /* DM_GPB_ESPERAS=0: reproducción inmediata con el mismo lookahead */
    uint64_t rest_stack[64];
    uint64_t *rest = n > 64 ? malloc(n * sizeof *rest) : rest_stack;
    if (rest) for (unsigned i = 0; i < n; i++) rest[i] = (uint64_t)(uintptr_t)piezas[i].recs;
    for (unsigned i = 0; i < n; i++) {
        if (!piezas[i].n) continue;
        if (mtl_exec_rest) mtl_exec_rest(rest ? rest + i + 1 : NULL, rest ? (int)(n - i - 1) : 0);
        mtl_exec(piezas[i].recs);
    }
    if (mtl_exec_rest) mtl_exec_rest(NULL, 0);
    if (rest != rest_stack) free(rest);
    for (unsigned i = 0; i < n; i++) {
        free(piezas[i].recs); free(piezas[i].senales); free(piezas[i].syncs);
    }
}
void gpb_sub_index(const uint64_t *h, int n) {
    free(g_index); g_index = NULL; g_nindex = g_index_pos = 0; g_index_active = 1;
    if (!mtl_exec) { hueco("exec"); return; }
    if (n > 0 && h) {
        g_index = malloc((size_t)n * sizeof *g_index);
        if (!g_index) { hueco("sub_index: sin memoria"); g_index_active = 0; return; }
        memcpy(g_index, h, (size_t)n * sizeof *g_index);
        g_nindex = n;
    }
    for (int i = 0; i < g_nindex; i++)
        if (g_index[i]) traducir_handle((const uint8_t *)(uintptr_t)g_index[i]);
}
void gpb_exec_rest(const uint64_t *handles, int n) {
    if (!g_index_active) {
        if (n > 0) hueco("exec_rest sin sub_index: lookahead solo dentro del handle");
        return;
    }
    int esperado = g_nindex - g_index_pos - 1;
    if (esperado < 0) esperado = 0;
    if (n != esperado || (n > 0 && (!handles || memcmp(handles, g_index + g_index_pos + 1, (size_t)n * sizeof *handles))))
        hueco("exec_rest no casa con el índice de sub_index");
}
void gpb_exec(const uint8_t *handle) {
    if (!handle) return;
    if (!mtl_exec) { hueco("exec"); return; }
    if (g_index_active) {
        if (g_index_pos >= g_nindex || g_index[g_index_pos] != (uint64_t)(uintptr_t)handle)
            hueco("exec no casa con el índice de sub_index");
        g_index_pos++;
        return;   /* ya traducido en sub_index */
    }
    traducir_handle(handle);
    if (!esperas_on()) {   /* vía antigua: exec inmediato, esperas descartadas */
        reproducir_local(g_piezas, g_npiezas);
        g_npiezas = 0;
        g_trad_saltos = 0; g_trad_bytes = 0;   /* piezas liberadas: el tope vuelve a ser por exec */
    }
}
uint64_t gpb_sub_commit(void) {
    g_trad_saltos = 0; g_trad_bytes = 0;
    if (g_index_active && g_index_pos != g_nindex)
        hueco("sub_commit sin exec de todos los handles del índice");
    free(g_index); g_index = NULL; g_nindex = g_index_pos = g_index_active = 0;
    if (!esperas_on()) {
        reproducir_local(g_piezas, g_npiezas);
        g_npiezas = 0;
        if (mtl_sub_commit) return mtl_sub_commit();
        hueco("sub_commit");
        return 0;
    }
    if (!g_npiezas) {   /* sumisión vacía: una pieza sin records */
        struct trad t; memset(&t, 0, sizeof t);
        trad_pieza_cierra(&t);
    }
    esp_pieza *piezas = malloc(g_npiezas * sizeof *piezas);
    if (!piezas) {
        hueco("sub_commit: sin memoria");
        for (unsigned i = 0; i < g_npiezas; i++) {
            free(g_piezas[i].recs); free(g_piezas[i].senales); free(g_piezas[i].syncs);
        }
        g_npiezas = 0; return 0;
    }
    memcpy(piezas, g_piezas, g_npiezas * sizeof *piezas);
    unsigned n = g_npiezas;
    g_npiezas = 0;
    uint64_t fence = esp_enviar(g_sub_serial, g_sub_origin_ll, piezas, n);
    poll_despierta();   /* r251 (02-1): puede haber aparcado piezas */
    return fence;
}

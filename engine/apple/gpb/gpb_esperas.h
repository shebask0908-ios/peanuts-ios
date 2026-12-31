/*
 * Esperas GPU de NVN (OP_WAIT_EVENT / OP_WAIT_SYNC) sobre la única cola
 * Metal, en C puro sin Metal: el backend se inyecta (gpb_metal_shim.c lo
 * cablea a mtl_*; la prueba local, a dobles). Código nuevo, GPL-3.0.
 *
 * Semántica (la del original, vk_android/vka_qsched.h y dm/gfx/nvn/
 * nvn_queue.inc de nxnative): el trabajo tras una espera corre cuando el
 * evento alcanza el valor (EQUAL exacto; GEQUAL_WRAP:
 * (uint32_t)(actual - valor) < 0x80000000) o el sync se alcanza. El
 * productor puede enviarse DESPUÉS que el consumidor en otra cola NVN
 * (Ocarina of Time: la pasada de caché ambiental de la cola 5 espera al
 * productor de iluminación de la cola 1, enviado luego, cada frame).
 * En una sola cola Metal en orden, una espera GPU (encodeWaitForEvent)
 * no sirve para ese caso: el command buffer consumidor bloquearía la
 * cola y el productor, detrás, nunca correría. Lo que hacen ambos
 * originales es aparcar la continuación del consumidor y reproducir
 * antes el productor (qsched / nq_worker). Eso es este módulo, dentro
 * del shim: la sumisión se parte en piezas en cada WAIT, la pieza que
 * espera y las siguientes de su cola se aparcan, las demás colas
 * siguen, y al drenar se reproduce en orden productor→consumidor.
 *
 * Casos que no aparcan:
 * - El predicado ya vale en memoria, o lo hará valer una señal ya
 *   reproducida y en vuelo (WRITE exacta: su command buffer va delante
 *   en la cola, el orden ya garantiza el dato; como nq_event_write).
 *   Una señal ADD en vuelo aparca hasta que aterriza: su resultado
 *   depende de lo que la CPU escriba entretanto (nxnative, exact=0).
 * - OP_WAIT_SYNC sobre un sync ya cercado por una sumisión reproducida:
 *   el orden de la cola ya lo garantiza. Sin cercar: pasa (semántica de
 *   snapshot del SDK; Sparking! ZERO espera su propio sync antes de
 *   cercarlo). Cercado por una sumisión aparcada: aparca tras ella.
 *   Sync de GL (fenced=3): espera CPU al fence GL, como QueueWaitSync.
 * - Evento que la CPU señala (aprendido: dos liberaciones por memoria
 *   sin señal reproducida, QS_GATE_LEARN): la sumisión se parte y se
 *   espera en CPU con tope (la "gate" de Vulkan; en Metal no hay
 *   semáforo que la CPU pueda señalar para una palabra guest).
 *
 * Válvulas (como qsched): present, espera CPU de un fence aparcado,
 * finish/drain, finalize de cola, tope de aparcado (200 ms por
 * defecto) y tope de bytes aparcados (128 MiB de records traducidos
 * retenidos: sin él, sumisiones tras una espera que no vale se
 * acumulaban sin cota dentro de la ventana de aparcado o sin present
 * que forzara, contra el techo de ~6 GB de LiveContainer) liberan lo
 * aparcado con las esperas pasadas, en orden de sumisión, con log.
 * Sin ellas, un productor que nunca llega colgaría el juego; con
 * ellas, el peor caso es el comportamiento anterior (descartar la
 * espera) solo en ese frame.
 *
 * Fences lógicos: cada sumisión reserva un fence lógico en orden de
 * envío; el físico de Metal se asigna al reproducir (puede ser otro
 * orden). Todo fence que ve el juego es lógico: gpb_last_fence, los
 * sync de OP_FENCE_SYNC (el módulo los pre-escribe al aparcar y los
 * re-escribe tras reproducir, porque mtl_exec escribe el físico) y los
 * de QueueFenceSync/acquire. gpb_wait resuelve lógico→físico.
 *
 * Cerrojos: esp_enviar/esp_drenar/esp_forzar/esp_poll/esp_espera_cola
 * se llaman con el cerrojo de sumisión tomado (g_sub_mu). esp_senal_cpu
 * y esp_esperar_logico lo toman por el backend.
 */
#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* sync_t de NVN (nvn_obj.h, idéntico en ambos árboles): solo se tocan
 * fenced/fence de los sync de OP_FENCE_SYNC. */
typedef struct { uint32_t magic, fenced; uint64_t fence; } esp_sync;
#ifdef __cplusplus
static_assert(offsetof(esp_sync, fence) == 8, "sync_t.fence no está en 8");
#else
_Static_assert(offsetof(esp_sync, fence) == 8, "sync_t.fence no está en 8");
#endif

enum esp_espera_kind {
    ESP_SIN_ESPERA = 0,
    ESP_ESPERA_EVENTO,   /* OP_WAIT_EVENT: word/mode/value */
    ESP_ESPERA_SYNC,     /* OP_WAIT_SYNC: sync_fenced/sync_fence (snapshot) */
};
enum esp_forzar_why {
    ESP_FORZAR_PRESENT = 0, ESP_FORZAR_CPU_WAIT, ESP_FORZAR_FINISH,
    ESP_FORZAR_FORGET, ESP_FORZAR_TIMEOUT, ESP_FORZAR_PRESION,
    ESP_FORZAR_N
};

typedef struct { volatile uint32_t *word; uint32_t mode, value; } esp_senal;
typedef struct { const uint8_t *p; size_t n; } esp_trozo;

/* Una pieza de sumisión: records ya traducidos (sin el WAIT que la
 * precede; con OP_END al final si n>0) y la espera que va delante. */
typedef struct esp_pieza {
    uint8_t *recs; size_t n;                 /* propiedad del módulo tras esp_enviar */
    esp_senal *senales; unsigned nsenales;   /* OP_SIGNAL_EVENT de la pieza */
    esp_sync **syncs; unsigned nsyncs;       /* OP_FENCE_SYNC de la pieza */
    size_t retenido;   /* r20: bytes realmente retenidos (capacidades de
                        * recs/senales/syncs, no solo lo usado); 0 = sin
                        * declarar, se cuenta lo usado. Sin esto una pieza
                        * de 8 B contaba ~8 B y retenía su buf de 4 KiB:
                        * el tope de 128 MiB de aparcado se pasaba en
                        * memoria real sin disparar ESP_FORZAR_PRESION. */
    int espera_kind;
    volatile uint32_t *word; uint32_t mode, value;   /* ESP_ESPERA_EVENTO */
    uint32_t sync_fenced; uint64_t sync_fence;       /* ESP_ESPERA_SYNC */
} esp_pieza;

typedef struct esp_backend {
    void *ctx;
    /* Reproduce trozos como UNA sumisión Metal en la cola serial y
     * devuelve su fence físico (0 = sin backend: nada se reprodujo). */
    uint64_t (*reproducir)(void *ctx, uint64_t serial, int origin_ll,
                           const esp_trozo *trozos, unsigned n);
    uint64_t (*completado)(void *ctx);       /* fence físico completado */
    uint64_t (*ultimo_fisico)(void *ctx);
    int (*esperar_fisico)(void *ctx, uint64_t fence, uint64_t timeout_ns, int acq);
    int (*esperar_gl)(void *ctx, uint64_t handle, uint64_t timeout_ns);
    uint64_t (*ahora_ns)(void *ctx);
    void (*dormir_ns)(void *ctx, uint64_t ns);
    void (*log)(void *ctx, const char *msg);
    int (*lock)(void *ctx);   /* r250 (02-2): 1 si se puede reproducir/forzar (no suspendido); 0 = solo mirar, no forzar */
    void (*unlock)(void *ctx);
} esp_backend;

/* park_ns: tope de aparcado y de espera CPU de gate (0 = 200 ms). */
void esp_init(const esp_backend *backend, uint64_t park_ns);
int esp_predicado(uint32_t actual, uint32_t mode, uint32_t valor);

/* Envía una sumisión partida en piezas (toma propiedad de piezas y de
 * sus buffers). Devuelve el fence lógico reservado. Cerrojo tomado. */
uint64_t esp_enviar(uint64_t serial, int origin_ll, esp_pieza *piezas, unsigned n);
/* nvnQueueWaitSync: el trabajo posterior de serial espera al fence
 * lógico. Cerrojo tomado. */
void esp_espera_cola(uint64_t serial, uint64_t fence_logico, int puede_forzar);   /* r248 (02-1): suspendido aparca la barrera sin forzar la valvula sin sitio */
/* Drena aparcadas cuya espera ya vale; libera por tope las viejas.
 * Cerrojo tomado. Devuelve cuántas piezas se reprodujeron. */
unsigned esp_drenar(void);
unsigned esp_poll(void);                     /* = esp_drenar (tope incluido) */
/* Libera todo lo aparcado con las esperas pasadas, en orden lógico. */
void esp_forzar(int why);
/* Como esp_forzar pero solo la cola de serial (queue forget: olvidar
 * una cola no debe reproducir antes de tiempo el trabajo aparcado
 * de las demás, cuyas esperas siguen sin valer). */
void esp_forzar_cola(uint64_t serial, int why);
/* nvnEventSignal escribió una palabra: puede liberar aparcadas. */
void esp_senal_cpu(void);
uint64_t esp_ultimo_logico(void);
int esp_hay_aparcadas(void);
/* Espera un fence lógico (o físico desconocido, p. ej. acquire viejo).
 * timeout_ns=0: solo sondea. Si el fence está aparcado y hay timeout,
 * fuerza el drenaje (válvula CPU wait de qsched) antes de esperar. */
int esp_esperar_logico(uint64_t fence, uint64_t timeout_ns, int acq);

typedef struct {
    uint64_t envios, aparcadas, liberadas, forzadas[ESP_FORZAR_N];
    uint64_t pasadas_memoria, pasadas_encolada, gates, gate_timeouts;
} esp_stats;
void esp_stats_get(esp_stats *out);

#ifdef __cplusplus
}
#endif

/* Ver gpb_esperas.h: semántica, casos y válvulas. */
#include "gpb_esperas.h"

#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { ESP_MAX_COLAS = 16, ESP_GATE_LEARN = 2, ESP_TABLA = 256 };
/* Backpressure: bytes de records traducidos retenidos en nodos
 * aparcados. Pasado el tope, el siguiente envío fuerza lo aparcado
 * (válvula ESP_FORZAR_PRESION, como present/timeout) antes de aparcar
 * más: lo retenido queda acotado a tope + una sumisión. */
#define ESP_MAX_APARCADO (128ull << 20)

typedef struct esp_nodo {
    struct esp_nodo *next;
    esp_pieza p;
    uint64_t logico;        /* fence lógico de su sumisión */
    uint64_t t_aparcada;    /* ns, para el tope */
    int senalada;           /* el replay señaló su palabra mientras aparcaba */
} esp_nodo;
typedef struct { uint64_t serial; int origin_ll; esp_nodo *head, *tail; } esp_cola;
typedef struct { volatile uint32_t *word; uint32_t value; uint64_t fence; int exact; } esp_encolada;
typedef struct { const volatile uint32_t *word; int cpu; } esp_gate_word;
typedef struct { uint64_t logico, fisico; unsigned aparcadas; } esp_mapa;   /* r252 (02-2): piezas de esa sumision aun aparcadas */

static esp_backend B;
static int g_on;
static uint64_t g_park_ns = 200ull * 1000000ull;
static esp_cola g_colas[ESP_MAX_COLAS];
static int g_ncolas;
static esp_encolada g_enc[ESP_TABLA];
static esp_gate_word g_gw[32];
static int g_ngw, g_gw_next;
static esp_mapa *g_mapa; static size_t g_nmapa, g_cmapa;
static int g_mapa_perdido; static uint64_t g_mapa_perdido_fisico;   /* r83: ver mapa_pon */
static _Atomic uint64_t g_ultimo_logico;   /* gpb_last_fence lo lee fuera de g_sub_mu (present) */
static uint64_t g_aparcado_bytes;          /* retenido en nodos aparcados (cerrojo de sumisión) */
static esp_stats g_stats;
static uint64_t pieza_bytes(const esp_pieza *p) {
    uint64_t usado = (uint64_t)p->n + (uint64_t)p->nsenales * sizeof *p->senales +
                     (uint64_t)p->nsyncs * sizeof *p->syncs;
    /* r20: manda lo retenido si el productor lo declara (capacidades) */
    uint64_t retenido = (uint64_t)p->retenido;
    return (retenido > usado ? retenido : usado) + sizeof(esp_nodo);
}

static void pieza_libera(esp_pieza *p);
void esp_init(const esp_backend *backend, uint64_t park_ns) {
    if (!backend) return;
    /* Todo puntero salvo log se llama sin guarda: un backend incompleto
     * saltaba a NULL en la primera espera. Sin encender, como sin init. */
    if (!backend->reproducir || !backend->completado || !backend->ultimo_fisico ||
        !backend->esperar_fisico || !backend->esperar_gl || !backend->ahora_ns ||
        !backend->dormir_ns || !backend->lock || !backend->unlock) return;
    if (g_on) {
        /* Segunda sesión sin _exit (pendiente declarado en la pasada
         * 80): sin reset, las colas/mapa/señales del título anterior
         * seguían vivas y el nuevo heredaba esperas ajenas y fences
         * lógicos que colisionaban con los suyos. Se suelta todo lo
         * aparcado (sus records son de la sesión muerta) y se parte
         * de cero. Cerrojo tomado por el llamante, como el resto. */
        for (int i = 0; i < g_ncolas; i++) {
            esp_nodo *nd = g_colas[i].head;
            while (nd) { esp_nodo *nx = nd->next; pieza_libera(&nd->p); free(nd); nd = nx; }
        }
        memset(g_colas, 0, sizeof g_colas); g_ncolas = 0; g_aparcado_bytes = 0;
        memset(g_enc, 0, sizeof g_enc);
        memset(g_gw, 0, sizeof g_gw); g_ngw = 0; g_gw_next = 0;
        free(g_mapa); g_mapa = NULL; g_nmapa = 0; g_cmapa = 0;
        g_mapa_perdido = 0; g_mapa_perdido_fisico = 0;
        atomic_store(&g_ultimo_logico, 0);
        memset(&g_stats, 0, sizeof g_stats);
    }
    B = *backend;
    g_park_ns = park_ns ? park_ns : 200ull * 1000000ull;   /* 0 = default, not the previous session's park (esp_init reset above) */
    g_on = 1;
}
int esp_predicado(uint32_t actual, uint32_t mode, uint32_t valor) {
    return mode == 0 ? actual == valor : mode == 1 && (uint32_t)(actual - valor) < 0x80000000u;   /* r79 */
}
static void elog(const char *msg) { if (B.log) B.log(B.ctx, msg); }
static uint32_t leer(const volatile uint32_t *w) {
    return atomic_load_explicit((_Atomic uint32_t *)w, memory_order_acquire);
}

/* ---------- señales encoladas (qs_ev / nq_event_write) ---------- */
/* Tumba de desalojo: una entrada desalojada no puede volverse NULL
 * (rompería la cadena de sondeo de las claves que la cruzaban) ni
 * reusarse en el sitio para otra palabra (esa palabra sondea desde
 * su propio hash y puede no pasar por este hueco: la señal quedaba
 * registrada donde nadie la buscaba, y duplicada al reinsertar).
 * La tumba se cruza sondeando y se reusa solo si está en la cadena
 * de la palabra nueva. */
#define ENC_TUMBA ((volatile uint32_t *)(uintptr_t)-1)
static esp_encolada *enc_buscar(const volatile uint32_t *w, int crear) {
    uint64_t x = ((uint64_t)(uintptr_t)w >> 2) * 0x9e3779b97f4a7c15ull;
    size_t i = (size_t)(x >> 40) & (ESP_TABLA - 1);
    esp_encolada *tumba = NULL;
    for (size_t k = 0; k < ESP_TABLA; k++) {
        esp_encolada *e = &g_enc[(i + k) & (ESP_TABLA - 1)];
        if (e->word == w) return e;
        if (e->word == ENC_TUMBA) { if (!tumba) tumba = e; continue; }
        if (!e->word) {
            if (!crear) return NULL;
            esp_encolada *dst = tumba ? tumba : e;
            dst->word = (volatile uint32_t *)w;
            dst->value = 0; dst->fence = 0; dst->exact = 0;
            return dst;
        }
    }
    if (crear && tumba) {
        tumba->word = (volatile uint32_t *)w;
        tumba->value = 0; tumba->fence = 0; tumba->exact = 0;
        return tumba;
    }
    if (crear) {
        /* Tabla llena: desalojar una completada dejándola tumba y
         * reintentar; la nueva entra en su propia cadena. */
        for (size_t k = 0; k < ESP_TABLA; k++) {
            esp_encolada *e = &g_enc[k];
            if (e->word && e->word != ENC_TUMBA &&
                e->fence <= B.completado(B.ctx)) {
                e->word = ENC_TUMBA; e->value = 0; e->fence = 0; e->exact = 0;
                return enc_buscar(w, 1);
            }
        }
    }
    return NULL;   /* tabla llena y todo en vuelo: la espera aparcará, no pasará mal */
}
static int enc_en_vuelo(const esp_encolada *e) {
    return e && e->fence > B.completado(B.ctx);
}
static void senal_reproducida(volatile uint32_t *word, uint32_t mode, uint32_t value, uint64_t fisico) {
    if (!word || !fisico || mode > 1) return;   /* r79 */
    for (int i = 0; i < g_ncolas; i++) {
        esp_nodo *h = g_colas[i].head;
        if (h && h->p.espera_kind == ESP_ESPERA_EVENTO && h->p.word == word) h->senalada = 1;
    }
    esp_encolada *e = enc_buscar(word, 1);
    if (!e) return;
    uint32_t base = enc_en_vuelo(e) ? e->value : leer(word);
    e->value = mode == 1 ? base + value : value;
    e->exact = mode == 0;
    if (fisico > e->fence) e->fence = fisico;
}

/* ---------- aprendizaje de gate CPU (QS_GATE_LEARN) ---------- */
static esp_gate_word *gw_buscar(const volatile uint32_t *w, int crear) {
    for (int i = 0; i < g_ngw; i++) if (g_gw[i].word == w) return &g_gw[i];
    if (!crear) return NULL;
    esp_gate_word *g = g_ngw < 32 ? &g_gw[g_ngw++] : &g_gw[g_gw_next++ % 32];
    g->word = w; g->cpu = 0;
    return g;
}
static int gw_es_cpu(const volatile uint32_t *w) {
    esp_gate_word *g = gw_buscar(w, 0);
    return g && g->cpu >= ESP_GATE_LEARN;
}
static void gw_nota(const volatile uint32_t *w, int por_memoria) {
    esp_gate_word *g = gw_buscar(w, por_memoria);
    /* Tope: cpu crecía sin límite por cada liberación (y el veto es
     * -1000000, que también subía): a la larga, overflow con signo. */
    if (g && por_memoria && g->cpu < ESP_GATE_LEARN) g->cpu++;
    else if (g && !por_memoria && g->cpu > 0) g->cpu = 0;
}

/* ---------- mapa lógico → físico ---------- */
static void mapa_pon(uint64_t logico, uint64_t fisico) {
    for (size_t i = 0; i < g_nmapa; i++)
        if (g_mapa[i].logico == logico) { if (fisico > g_mapa[i].fisico) g_mapa[i].fisico = fisico; return; }
    if (g_nmapa == g_cmapa) {
        size_t c = g_cmapa ? g_cmapa * 2 : 256;
        esp_mapa *m = g_cmapa > SIZE_MAX / (2 * sizeof *g_mapa) ? NULL
                      : realloc(g_mapa, c * sizeof *m);
        if (m) { g_mapa = m; g_cmapa = c; }
        else {
            /* r83: sin memoria para crecer, primero se compactan los
             * completados (la poda de abajo solo corría con >4096 y
             * tras insertar). Si aun así no cabe, la entrada se pierde
             * pero queda anotada: esp_esperar_logico daba por
             * completado todo fence desconocido <= último lógico
             * (pensando en la poda), y con la entrada perdida por OOM
             * el juego leía datos que la GPU aún no había escrito.
             * El físico perdido mayor cubre en la única cola a todo
             * trabajo anterior. */
            uint64_t done = B.completado(B.ctx); size_t k = 0;
            for (size_t i = 0; i < g_nmapa; i++)
                if (!g_mapa[i].fisico || g_mapa[i].fisico > done || g_mapa[i].aparcadas) g_mapa[k++] = g_mapa[i];   /* r252 (02-2) */
            g_nmapa = k;
            if (g_nmapa == g_cmapa) {
                g_mapa_perdido = 1;
                if (fisico > g_mapa_perdido_fisico) g_mapa_perdido_fisico = fisico;
                return;
            }
        }
    }
    g_mapa[g_nmapa++] = (esp_mapa){logico, fisico, 0};
    /* poda: los completados viejos ya no se esperan (SyncWait tardío de
     * un fence completado pasa por físico desconocido <= completado) */
    if (g_nmapa > 4096) {
        uint64_t done = B.completado(B.ctx); size_t k = 0;
        for (size_t i = 0; i < g_nmapa; i++)
            if (!g_mapa[i].fisico || g_mapa[i].fisico > done || g_mapa[i].aparcadas) g_mapa[k++] = g_mapa[i];   /* r252 (02-2) */
        g_nmapa = k;
    }
}
static int mapa_busca(uint64_t logico, uint64_t *fisico) {
    for (size_t i = 0; i < g_nmapa; i++)
        if (g_mapa[i].logico == logico) { *fisico = g_mapa[i].fisico; return 1; }
    return 0;
}
/* r252 (02-1/02-2): cuantas piezas de la sumision siguen
 * aparcadas. El fisico de un lote parcial (las primeras
 * piezas reproducidas, el resto aparcado) no completa el
 * fence: un sync de una pieza aparcada, o una espera de sync
 * sobre ese fence, se daban por cumplidos al aterrizar el
 * lote parcial, antes de que el trabajo aparcado corriera. */
static unsigned mapa_aparcadas(uint64_t logico) {
    for (size_t i = 0; i < g_nmapa; i++)
        if (g_mapa[i].logico == logico) return g_mapa[i].aparcadas;
    return 0;
}
static void mapa_aparca(uint64_t logico, int delta) {
    if (!logico) return;
    for (size_t i = 0; i < g_nmapa; i++)
        if (g_mapa[i].logico == logico) {
            if (delta > 0) g_mapa[i].aparcadas++;
            else if (g_mapa[i].aparcadas) g_mapa[i].aparcadas--;
            return;
        }
    if (delta > 0) {
        mapa_pon(logico, 0);
        /* Sin memoria la entrada se pierde (g_mapa_perdido):
         * no reintentar, la espera cae a esa valvula. */
        for (size_t i = 0; i < g_nmapa; i++)
            if (g_mapa[i].logico == logico) { g_mapa[i].aparcadas++; return; }
    }
}

/* ---------- decisión de una espera ---------- */
enum { DEC_PASA, DEC_PASA_ENCOLADA, DEC_ESPERA_CPU, DEC_ESPERA_GL, DEC_APARCA };
static int decidir(const esp_pieza *p, uint64_t logico_propio) {
    if (p->espera_kind == ESP_SIN_ESPERA) return DEC_PASA;
    if (p->espera_kind == ESP_ESPERA_EVENTO) {
        if (!p->word) return DEC_PASA;
        esp_encolada *e = enc_buscar(p->word, 0);
        if (enc_en_vuelo(e)) {
            /* La palabra valdrá e->value cuando aterrice; si eso cumple
             * y es WRITE exacta, el orden de la cola ya ordena el dato */
            if (esp_predicado(e->value, p->mode, p->value) && e->exact) return DEC_PASA_ENCOLADA;
            return DEC_APARCA;   /* hasta que aterrice o el productor se reproduzca */
        }
        if (esp_predicado(leer(p->word), p->mode, p->value)) return DEC_PASA;
        return gw_es_cpu(p->word) ? DEC_ESPERA_CPU : DEC_APARCA;
    }
    if (p->espera_kind != ESP_ESPERA_SYNC) return DEC_APARCA;   /* r79 */
    /* ESP_ESPERA_SYNC: snapshot al enviar */
    if (!p->sync_fenced) return DEC_PASA;
    if (p->sync_fenced > 3) return DEC_APARCA;   /* r79 */
    if (p->sync_fenced == 3) return DEC_ESPERA_GL;
    uint64_t f = p->sync_fence;
    if (!f || (logico_propio && f == logico_propio)) return DEC_PASA;   /* cercado en esta misma sumisión */
    uint64_t fisico;
    if (mapa_busca(f, &fisico)) return fisico && !mapa_aparcadas(f) ? DEC_PASA : DEC_APARCA;   /* r252 (02-2) */
    if (f <= atomic_load(&g_ultimo_logico)) return DEC_APARCA;     /* reservado, aún sin reproducir */
    /* Fence desconocido (físico viejo/acquire): si ya se envió, el
     * orden de la cola lo cubre; si no, no es nuestro: pasa como antes */
    return DEC_PASA;
}

/* ---------- reproducción ---------- */
static void pieza_libera(esp_pieza *p) {
    free(p->recs); free(p->senales); free(p->syncs);
    memset(p, 0, sizeof *p);
}
static void syncs_pon(esp_pieza *p, uint64_t logico) {
    for (unsigned i = 0; i < p->nsyncs; i++)
        if (p->syncs[i]) {   /* fence before kind, release: a SyncWait on another thread must not see kind 1 with the previous fence */
            __atomic_store_n(&p->syncs[i]->fence, logico, __ATOMIC_RELAXED);
            __atomic_store_n(&p->syncs[i]->fenced, 1, __ATOMIC_RELEASE);
        }
}
/* Reproduce piezas[0..n) como una sumisión; anota señales y syncs. */
static uint64_t reproducir_lote(uint64_t serial, int origin_ll,
                                esp_pieza *piezas, unsigned n, uint64_t logico) {
    uint64_t fisico = 0;
    unsigned i = 0;
    while (i < n) {
        esp_trozo trozos[64]; unsigned nt = 0, j = i;
        while (j < n && nt < 64) {
            if (piezas[j].n) trozos[nt++] = (esp_trozo){piezas[j].recs, piezas[j].n};
            j++;
        }
        fisico = nt ? B.reproducir(B.ctx, serial, origin_ll, trozos, nt)
                    : B.ultimo_fisico(B.ctx);
        /* Físico 0 (backend ausente o commit vacío): las piezas se
         * liberaban sin anotar señales ni syncs y un sync guest quedaba
         * sin cercar. Anotar igual con el último físico conocido. */
        uint64_t f = fisico ? fisico : B.ultimo_fisico(B.ctx);
        if (f) mapa_pon(logico, f);
        for (unsigned k = i; k < j; k++) {
            for (unsigned m = 0; m < piezas[k].nsenales; m++)
                senal_reproducida(piezas[k].senales[m].word, piezas[k].senales[m].mode,
                                  piezas[k].senales[m].value, f ? f : 1);
            syncs_pon(&piezas[k], logico);
        }
        i = j;
    }
    return fisico;
}

static esp_cola *cola_de(uint64_t serial, int origin_ll) {   /* origin_ll -1: conservar */
    for (int i = 0; i < g_ncolas; i++)
        if (g_colas[i].serial == serial) {
            if (origin_ll >= 0) g_colas[i].origin_ll = origin_ll;
            return &g_colas[i];
        }
    for (int i = 0; i < g_ncolas; i++)
        if (!g_colas[i].head) {
            g_colas[i].serial = serial;
            g_colas[i].origin_ll = origin_ll > 0;
            return &g_colas[i];
        }
    if (g_ncolas == ESP_MAX_COLAS) return NULL;
    esp_cola *q = &g_colas[g_ncolas++];
    q->serial = serial; q->origin_ll = origin_ll > 0;
    return q;
}
static void aparcar(esp_cola *q, esp_pieza *piezas, unsigned desde, unsigned n, uint64_t logico) {
    /* r252 (02-1): reservar el fence en el mapa antes de
     * publicar ningun sync. Antes syncs_pon publicaba
     * fenced=1/fence=logico y el mapa se reservaba al final
     * del bucle: un SyncWait en ese hueco no encontraba el
     * fence, lo veia <= ultimo logico y lo daba por
     * completado y podado, leyendo datos aun sin escribir. */
    if (logico) mapa_pon(logico, 0);
    for (unsigned i = desde; i < n; i++) {
        esp_nodo *nd = calloc(1, sizeof *nd);
        if (!nd) {   /* trabajo perdido: que se vea y que el fence lógico no cuelgue al juego */
            elog("[peanuts-ios] sin memoria para aparcar: pieza perdida, syncs al fence lógico");
            syncs_pon(&piezas[i], logico); pieza_libera(&piezas[i]); continue;
        }
        nd->p = piezas[i]; nd->logico = logico; nd->t_aparcada = B.ahora_ns(B.ctx);
        g_aparcado_bytes += pieza_bytes(&nd->p);
        if (q->tail) q->tail->next = nd; else q->head = nd;
        q->tail = nd;
        mapa_aparca(logico, 1);   /* r252 (02-1): enlazada y contada antes de publicar el sync */
        syncs_pon(&nd->p, logico);   /* el juego ve el fence lógico ya */
        g_stats.aparcadas++;
    }
}

static int esperar_palabra(volatile uint32_t *word, uint32_t mode, uint32_t value, uint64_t timeout_ns) {
    uint64_t t0 = B.ahora_ns(B.ctx);
    /* r251 (02-4): sondear a 0,2 ms todo el tope de aparcado
     * (200 ms) eran 5000 despertares/s con g_sub_mu tomado,
     * quemando un nucleo justo cuando el productor CPU aun no
     * ha llegado. Los primeros 2 ms a 0,2 ms (la señal suele
     * estar al caer) y despues a 1 ms: la liberacion se retrasa
     * como mucho 1 ms y el plazo no se pasa, se duerme solo lo
     * que queda de el. */
    for (unsigned n = 0;; n++) {
        if (esp_predicado(leer(word), mode, value)) return 1;
        uint64_t pasado = B.ahora_ns(B.ctx) - t0;
        if (pasado >= timeout_ns) return 0;
        uint64_t dormir = n < 10 ? 200000ull : 1000000ull;
        if (timeout_ns - pasado < dormir) dormir = timeout_ns - pasado;
        B.dormir_ns(B.ctx, dormir);   /* la señal CPU no avisa por condvar */
    }
}

uint64_t esp_enviar(uint64_t serial, int origin_ll, esp_pieza *piezas, unsigned n) {
    if (!piezas) n = 0;
    /* r259 (02-2): el logico se publicaba (fetch_add) antes de
     * reservarlo en el mapa: un present en ese hueco leia
     * pfence=logico, el acquire lo publicaba en su sync y
     * esp_esperar_logico, sin entrada en el mapa y con
     * fence <= ultimo, lo daba por podado y completado antes
     * de reproducir/aparcar nada. Reservar primero (g_sub_mu
     * tomado por el llamante, un solo asignador) y publicar
     * el ultimo despues: quien lee el nuevo ya encuentra su
     * entrada. Sin piezas/esperas no hay trabajo que esperar. */
    uint64_t logico = atomic_load(&g_ultimo_logico) + 1;
    if (g_on && n) mapa_pon(logico, 0);
    atomic_store(&g_ultimo_logico, logico);
    g_stats.envios++;
    if (!g_on || !n) { for (unsigned i = 0; i < n; i++) pieza_libera(&piezas[i]); free(piezas); return logico; }
    if (g_aparcado_bytes > ESP_MAX_APARCADO) {
        char buf[160];
        snprintf(buf, sizeof buf,
                 "[peanuts-ios] %llu MiB de records aparcados sin productor: se libera pasado por presión de memoria",
                 (unsigned long long)(g_aparcado_bytes >> 20));
        elog(buf);
        esp_forzar(ESP_FORZAR_PRESION);
    }
    esp_cola *q = cola_de(serial, origin_ll);
    if (q && q->head) {   /* su cola está aparcada: detrás, en orden */
        aparcar(q, piezas, 0, n, logico);
        free(piezas);
        esp_drenar();
        return logico;
    }
    unsigned lote = 0;   /* piezas[lote..i) listas para reproducir juntas */
    for (unsigned i = 0; i < n; i++) {
        int dec = decidir(&piezas[i], logico);
        if (dec == DEC_PASA || dec == DEC_PASA_ENCOLADA) {
            if (dec == DEC_PASA_ENCOLADA) g_stats.pasadas_encolada++;
            else if (piezas[i].espera_kind != ESP_SIN_ESPERA) g_stats.pasadas_memoria++;
            continue;
        }
        if (i > lote) {
            reproducir_lote(serial, origin_ll, piezas + lote, i - lote, logico);
            lote = i;
            dec = decidir(&piezas[i], logico);   /* la señal previa ya está encolada */
            if (dec == DEC_PASA || dec == DEC_PASA_ENCOLADA) continue;
        }
        if (dec == DEC_ESPERA_CPU) {
            g_stats.gates++;
            if (!esperar_palabra(piezas[i].word, piezas[i].mode, piezas[i].value, g_park_ns)) {
                char buf[160];
                snprintf(buf, sizeof buf,
                         "[peanuts-ios] espera de evento CPU agotada (%llu ms, palabra %p=%#x, esperaba %s %#x): sigue y la palabra vuelve a aparcar",
                         (unsigned long long)(g_park_ns / 1000000), (void *)piezas[i].word,
                         leer(piezas[i].word), piezas[i].mode == 0 ? "==" : ">=", piezas[i].value);
                elog(buf);
                gw_nota(piezas[i].word, 0);
                esp_gate_word *g = gw_buscar(piezas[i].word, 1);
                if (g) g->cpu = -1000000;   /* vetada: aparca para siempre (qs_gate_ban) */
                g_stats.gate_timeouts++;
            }
            continue;   /* la pieza entra en el lote siguiente */
        }
        if (dec == DEC_ESPERA_GL) {
            B.esperar_gl(B.ctx, piezas[i].sync_fence, UINT64_MAX);
            continue;
        }
        /* DEC_APARCA: esta pieza y el resto, a la cola */
        if (!q) q = cola_de(serial, origin_ll);
        if (q) aparcar(q, piezas, i, n, logico);
        else {   /* sin sitio de colas: válvula, se reproduce pasado */
            elog("[peanuts-ios] sin sitio para aparcar esperas: se reproduce con la espera pasada");
            reproducir_lote(serial, origin_ll, piezas + i, n - i, logico);
            for (unsigned k = i; k < n; k++) pieza_libera(&piezas[k]);
        }
        for (unsigned k = 0; k < i; k++) pieza_libera(&piezas[k]);
        free(piezas);
        return logico;
    }
    if (n > lote) reproducir_lote(serial, origin_ll, piezas + lote, n - lote, logico);
    for (unsigned i = 0; i < n; i++) pieza_libera(&piezas[i]);
    free(piezas);
    esp_drenar();   /* este envío puede ser el productor de una aparcada */
    return logico;
}

void esp_espera_cola(uint64_t serial, uint64_t fence_logico, int puede_forzar) {   /* r248 (02-1) */
    if (!g_on || !fence_logico) return;
    uint64_t fisico;
    /* r255 (02-1): gemelo de r252 (02-2) sin cerrar en la
     * barrera de cola: con el fisico del lote parcial y
     * piezas aun aparcadas se volvia sin aparcar la barrera
     * y el trabajo posterior de la cola corria antes que lo
     * aparcado. Solo cubre el orden si nada queda aparcado. */
    if (mapa_busca(fence_logico, &fisico) && fisico && !mapa_aparcadas(fence_logico)) return;   /* ya reproducido: el orden cubre */
    if (!mapa_busca(fence_logico, &fisico) && fence_logico > atomic_load(&g_ultimo_logico)) return;
    esp_pieza p; memset(&p, 0, sizeof p);
    p.espera_kind = ESP_ESPERA_SYNC; p.sync_fenced = 1; p.sync_fence = fence_logico;
    esp_cola *q = cola_de(serial, -1);
    if (q) aparcar(q, &p, 0, 1, 0);   /* nodo barrera: sin fence lógico propio */
    else {
        /* Sin sitio de colas la barrera se tiraba en silencio y el
         * trabajo posterior corría sin esperar al fence: forzar lo
         * aparcado (el productor incluido) ordena al menos eso. */
        if (puede_forzar) {
            elog("[peanuts-ios] sin sitio para la barrera de cola: se fuerza lo aparcado");
            esp_forzar(ESP_FORZAR_FORGET);
        } else elog("[peanuts-ios] sin sitio para la barrera de cola suspendido: barrera perdida, lo aparcado espera a la reanudacion");   /* r248 (02-1) */
    }
}

/* Reproduce la cabeza de q y las siguientes que ya pasen, en lote. */
/* solo_una: al forzar, solo las piezas de la sumisión de la cabeza
 * (el tope de aparcado liberaba también las recién aparcadas detrás,
 * cuyas esperas no habían agotado nada). */
static unsigned drenar_cola_lim(esp_cola *q, int forzar, int solo_una) {
    uint64_t logico_cabeza = q->head ? q->head->logico : 0;
    unsigned hechas = 0;
    while (q->head) {
        esp_nodo *h = q->head;
        int dec = forzar ? DEC_PASA : decidir(&h->p, h->logico);
        if (dec == DEC_APARCA) break;
        if (dec == DEC_ESPERA_CPU) {
            /* Al drenar no se bloquea el hilo que drena (puede ser el
             * productor): se espera a que la palabra valga, por poll */
            if (!esp_predicado(leer(h->p.word), h->p.mode, h->p.value)) break;
            dec = DEC_PASA;
        }
        if (dec == DEC_ESPERA_GL) { B.esperar_gl(B.ctx, h->p.sync_fence, UINT64_MAX); dec = DEC_PASA; }
        /* lote: cabezas consecutivas que pasan, mismo origen */
        esp_pieza lote[64]; uint64_t logicos[64]; unsigned nl = 0;
        int por_memoria = h->p.espera_kind == ESP_ESPERA_EVENTO && !h->senalada;
        volatile uint32_t *palabra = h->p.espera_kind == ESP_ESPERA_EVENTO ? h->p.word : NULL;
        while (q->head && nl < 64) {
            esp_nodo *nd = q->head;
            if (solo_una && nd->logico != logico_cabeza) break;
            if (nl && !forzar && decidir(&nd->p, nd->logico) == DEC_APARCA) break;
            if (nl && !forzar && decidir(&nd->p, nd->logico) == DEC_ESPERA_CPU &&
                !esp_predicado(leer(nd->p.word), nd->p.mode, nd->p.value)) break;
            /* Una espera GL que no es cabeza entraba en el lote sin
             * esperar su fence: solo la cabeza pasa por esperar_gl.
             * Cortar el lote; la siguiente vuelta la trata de cabeza. */
            if (nl && !forzar && decidir(&nd->p, nd->logico) == DEC_ESPERA_GL) break;
            q->head = nd->next; if (!q->head) q->tail = NULL;
            mapa_aparca(nd->logico, -1);   /* r252 (02-2) */
            g_aparcado_bytes -= pieza_bytes(&nd->p);
            lote[nl] = nd->p; logicos[nl] = nd->logico; nl++;
            free(nd); hechas++;
        }
        /* un lote por fence lógico: reproducir_lote anota un solo lógico */
        unsigned i = 0;
        while (i < nl) {
            unsigned j = i + 1;
            while (j < nl && logicos[j] == logicos[i]) j++;
            reproducir_lote(q->serial, q->origin_ll, lote + i, j - i, logicos[i]);
            i = j;
        }
        for (unsigned k = 0; k < nl; k++) pieza_libera(&lote[k]);
        if (palabra && !forzar) gw_nota(palabra, por_memoria);
        g_stats.liberadas++;
        if (solo_una && q->head && q->head->logico != logico_cabeza) break;
        if (!forzar) continue;
    }
    return hechas;
}
static unsigned drenar_cola(esp_cola *q, int forzar) {
    return drenar_cola_lim(q, forzar, 0);
}

unsigned esp_drenar(void) {
    if (!g_on) return 0;
    unsigned total = 0;
    for (int moved = 1; moved;) {
        moved = 0;
        for (int i = 0; i < g_ncolas; i++) {
            esp_cola *q = &g_colas[i];
            if (!q->head) continue;
            unsigned h = drenar_cola(q, 0);
            if (h) { total += h; moved = 1; continue; }
            /* tope de aparcado: el productor no llegó */
            if (g_park_ns && B.ahora_ns(B.ctx) - q->head->t_aparcada > g_park_ns) {
                char buf[192];
                esp_pieza *p = &q->head->p;
                if (p->espera_kind == ESP_ESPERA_EVENTO)
                    snprintf(buf, sizeof buf,
                             "[peanuts-ios] espera de evento aparcada %llu ms sin productor (palabra %p=%#x, esperaba %s %#x): se libera pasada",
                             (unsigned long long)(g_park_ns / 1000000), (void *)p->word,
                             leer(p->word), p->mode == 0 ? "==" : ">=", p->value);
                else
                    snprintf(buf, sizeof buf,
                             "[peanuts-ios] espera de sync aparcada %llu ms sin productor (fence lógico %llu): se libera pasada",
                             (unsigned long long)(g_park_ns / 1000000),
                             (unsigned long long)p->sync_fence);
                elog(buf);
                if (p->espera_kind == ESP_ESPERA_EVENTO) gw_nota(p->word, 0);
                g_stats.forzadas[ESP_FORZAR_TIMEOUT]++;
                total += drenar_cola_lim(q, 1, 1);   /* solo la sumisión vieja */
                moved = 1;
            }
        }
    }
    return total;
}
unsigned esp_poll(void) { return esp_drenar(); }

void esp_forzar(int why) {
    if (!g_on) return;
    int hay = 0;
    for (int i = 0; i < g_ncolas; i++) if (g_colas[i].head) hay = 1;
    if (!hay) return;
    if (why >= 0 && why < ESP_FORZAR_N) g_stats.forzadas[why]++;
    /* en orden lógico: la cabeza de menor fence primero (qs_force_all) */
    for (;;) {
        esp_cola *best = NULL;
        for (int i = 0; i < g_ncolas; i++)
            if (g_colas[i].head && (!best || g_colas[i].head->logico < best->head->logico))
                best = &g_colas[i];
        if (!best) break;
        /* solo las piezas de esa sumisión; las demás colas esperan su turno */
        esp_cola tmp = *best;
        esp_nodo *keep = NULL, **kt = &keep;
        uint64_t logico = best->head->logico;
        esp_nodo *nd = best->head;
        best->head = best->tail = NULL;
        esp_nodo *run = NULL, **rt = &run;
        for (; nd; nd = nd->next) {
            if (nd->logico == logico) { *rt = nd; rt = &nd->next; }
            else { *kt = nd; kt = &nd->next; }
        }
        *rt = NULL; *kt = NULL;
        tmp.head = run; tmp.tail = NULL;
        drenar_cola(&tmp, 1);
        best->head = keep;
        best->tail = NULL;
        for (esp_nodo *t = keep; t; t = t->next) best->tail = t;
    }
}

void esp_forzar_cola(uint64_t serial, int why) {
    if (!g_on) return;
    for (int i = 0; i < g_ncolas; i++) {
        if (g_colas[i].serial != serial || !g_colas[i].head) continue;
        if (why >= 0 && why < ESP_FORZAR_N) g_stats.forzadas[why]++;
        drenar_cola(&g_colas[i], 1);
        return;
    }
}
void esp_senal_cpu(void) {
    if (!g_on) return;
    if (B.lock(B.ctx)) esp_drenar();   /* r250 (02-2): suspendido no se reproduce */
    B.unlock(B.ctx);
}
uint64_t esp_ultimo_logico(void) { return atomic_load(&g_ultimo_logico); }
int esp_hay_aparcadas(void) {
    for (int i = 0; i < g_ncolas; i++) if (g_colas[i].head) return 1;
    return 0;
}
int esp_esperar_logico(uint64_t fence, uint64_t timeout_ns, int acq) {
    if (!fence) return 1;
    if (!g_on) return B.esperar_fisico ? B.esperar_fisico(B.ctx, fence, timeout_ns, acq) : 0;
    int activo = B.lock(B.ctx);   /* r250 (02-2) */
    uint64_t fisico = 0;
    int conocido = mapa_busca(fence, &fisico);
    /* r252 (02-2): con piezas de la sumision aun aparcadas el
     * fisico del lote parcial no completa el fence. */
    unsigned aparcadas = mapa_aparcadas(fence);
    /* r259 (02-3): g_mapa_perdido/_fisico se leian tras soltar
     * el cerrojo y mapa_aparcadas otra vez fuera en la valvula
     * OOM: una sumision concurrente podia reallocar g_mapa
     * entre medias (UAF) y publicar el perdido a medias.
     * Capturar todo bajo el cerrojo, como el resto. */
    int perdido = g_mapa_perdido; uint64_t perdido_fisico = g_mapa_perdido_fisico;
    if (activo && (aparcadas || (conocido && !fisico)) && timeout_ns) {
        esp_forzar(ESP_FORZAR_CPU_WAIT);   /* el productor no viene mientras este hilo espera */
        conocido = mapa_busca(fence, &fisico);
        aparcadas = mapa_aparcadas(fence);
        perdido = g_mapa_perdido; perdido_fisico = g_mapa_perdido_fisico;
    }
    B.unlock(B.ctx);
    if (aparcadas) return 0;   /* sondeo, o suspendido sin poder forzar */
    if (conocido) {
        if (!fisico) return 0;
        return B.esperar_fisico(B.ctx, fisico, timeout_ns, acq);
    }
    if (fence <= atomic_load(&g_ultimo_logico)) {
        /* Reservado y podado del mapa: ya completó. También al sondear
         * (timeout 0): antes caía a esperar_fisico con el número lógico
         * como si fuera físico, un fence ajeno cualquiera. r83: eso
         * solo vale si ninguna entrada se perdió por OOM; si se
         * perdió, se fuerza lo aparcado (con timeout) y se espera al
         * físico perdido mayor, que en la única cola cubre a este. */
        if (!perdido) return 1;   /* r259 (02-3): captura bajo cerrojo */
        int hay_aparcadas = 1;
        if (timeout_ns) {
            if (B.lock(B.ctx)) esp_forzar(ESP_FORZAR_CPU_WAIT);   /* r250 (02-2) */
            conocido = mapa_busca(fence, &fisico);
            hay_aparcadas = esp_hay_aparcadas();
            unsigned aparcadas_mapa = mapa_aparcadas(fence);   /* r259 (02-3): dentro, no tras soltar */
            perdido_fisico = g_mapa_perdido_fisico;
            B.unlock(B.ctx);
            if (conocido && fisico && !aparcadas_mapa) return B.esperar_fisico(B.ctx, fisico, timeout_ns, acq);   /* r255 (02-1): idem en la valvula OOM */
        }
        if (perdido_fisico)
            return B.esperar_fisico(B.ctx, perdido_fisico, timeout_ns, acq);
        return timeout_ns && !hay_aparcadas ? 1 : 0;
    }
    return B.esperar_fisico(B.ctx, fence, timeout_ns, acq);
}
void esp_stats_get(esp_stats *out) { if (out) *out = g_stats; }

#include "audio_input.h"
#include <math.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum { INPUT_MAX = 8, INPUT_MUTED_MAX = 64, INPUT_CLOSED = DM_AUDIO_INPUT_CLOSED, INPUT_STOPPED = DM_AUDIO_INPUT_STOPPED, INPUT_STARTED = DM_AUDIO_INPUT_STARTED, INPUT_MAX_FRAMES = 96000 };

struct dm_audio_input_stream {
    int16_t *samples;
    int muted;   // dm_audio_input_open_muted: starts and stops without capture, never fills
    uint32_t capacity, sample_mask;
    _Atomic uint32_t head, tail;
    _Atomic uint32_t gain_bits, user_gain_bits;
    _Atomic uint64_t dropped, captured, read, read_requests, underruns, zero_fill;
    _Atomic uint64_t pre_squares, post_squares, level_samples;
    _Atomic uint32_t pre_peak, post_peak;
    _Atomic uint64_t last_report_ns;
    _Atomic int state;
    _Atomic int closing;   /* r115 (04-7): close lo reclama; ningun lector nuevo entra */
    _Atomic unsigned refs; /* r115 (04-7): lectores/purge en vuelo que close espera */
    pthread_mutex_t read_lock;   // r94: serialises readers and purge (below)
    _Atomic(dm_audio_input_notify_fn) notify;
    void *notify_ctx;
};

static _Atomic(dm_audio_input_stream *) input_streams[INPUT_MAX];
/* r115 (04-7): registro de streams vivos (tambien muted) bajo
 * input_lock. Un lector reclama por igualdad de puntero sin
 * desreferenciar s: si close ya lo libero, no esta en el registro y
 * no se toca; si esta, refs impide liberarlo hasta que salga. */
static dm_audio_input_stream *input_all[INPUT_MAX + INPUT_MUTED_MAX];
static int input_all_n;
static int input_register_locked(dm_audio_input_stream *s) {
    if (input_all_n >= INPUT_MAX + INPUT_MUTED_MAX) return -1;
    input_all[input_all_n++] = s;
    return 0;
}
static void input_unregister_locked(dm_audio_input_stream *s) {
    for (int i = 0; i < input_all_n; i++)
        if (input_all[i] == s) { input_all[i] = input_all[--input_all_n]; return; }
}
static _Atomic uint32_t input_writers;
static _Atomic int input_ready;
static pthread_mutex_t input_lock = PTHREAD_MUTEX_INITIALIZER;
static unsigned input_started_count;
static int input_muted_n;   /* bajo input_lock: los muted no ocupan slot de input_streams y sin tope se abrían sin fin (un hilo worker por InputStream con evento) */

// Resampler state belongs to the single AUHAL producer callback.
static double input_rate, input_next_output;
static uint64_t input_frame_index;
static float input_previous;
static int input_have_previous;

typedef struct {
    uint64_t samples, pre_squares, post_squares;
    uint32_t pre_peak, post_peak;
} input_level_window;

static uint32_t float_bits(float f) { uint32_t u; memcpy(&u, &f, sizeof u); return u; }
static float bits_float(uint32_t u) { float f; memcpy(&f, &u, sizeof f); return f; }

static float input_user_gain(void) {
    const char *text = getenv("DM_MIC_GAIN");
    /* r227 (04-7): sin recorte de env.txt (" 2"/"2\r\n" caian a 1.0 en
     * rojo) y strtof escaneaba un env enorme de espacios/digitos. */
    if (text && strnlen(text, 257) > 256) text = "largo";
    if (text) { while (*text == ' ' || *text == '\t' || *text == '\r' || *text == '\n') text++; }
    if (!text || !*text) return 1.0f;
    /* r301 (04-1): sin coma decimal (r21): «1,5» caia a 1.0 en
     * rojo, cuando rumble/shake/motion aceptan la coma si no
     * hay punto. Copia acotada (<=256 arriba) y una pasada. */
    char buf[257]; int bn = 0; while (text[bn]) bn++;
    { int cm = -1, punto = 0;
      for (int i = 0; i < bn; i++) { buf[i] = text[i]; if (buf[i] == '.') punto = 1; else if (buf[i] == ',' && cm < 0) cm = i; }
      buf[bn] = 0;
      if (!punto && cm >= 0) buf[cm] = '.'; }
    text = buf;
    char *end = NULL;
    const char *hx = text; if (*hx == '-' || *hx == '+') hx++;   /* r270 (04-3): gemelo de r267 (04-5): «0x1p1» era ganancia 2 en hex */
    float gain = hx[0] == '0' && (hx[1] == 'x' || hx[1] == 'X') ? 0 : strtof(text, &end);
    if (hx[0] == '0' && (hx[1] == 'x' || hx[1] == 'X')) end = (char *)text;
    while (end && (*end == ' ' || *end == '\t' || *end == '\r' || *end == '\n')) end++;
    if (end != text && !*end && isfinite(gain) && gain >= 1.0f && gain <= 8.0f) return gain;
    /* r124 (04-8): basura o fuera de 1..8 caia a 1.0 en silencio en
     * cada open. Una vez en rojo, sin el valor entero. */
    static _Atomic int said;
    if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed))
        fprintf(stderr, "[dm] [RED] DM_MIC_GAIN: want 1..8; gain 1.0\n");
    return 1.0f;
}
/* r124 (04-8): DM_MIC solo encendia con "1" exacto y "true"/basura
 * apagaba el microfono en silencio. Bool exacto; basura en rojo una
 * vez y apagado (el defecto). */
static int input_mic_on(void) {
    const char *e = getenv("DM_MIC");
    if (e && strnlen(e, 257) > 256) e = "largo";   /* r227 (04-7): idem, y " 1"/"1\r\n" apagaba el microfono en rojo */
    if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; }
    size_t en = e ? strlen(e) : 0;
    while (en && (e[en - 1] == ' ' || e[en - 1] == '\t' || e[en - 1] == '\r' || e[en - 1] == '\n')) en--;
    if (!en) return 0;
    if ((en == 1 && e[0] == '1') || (en == 4 && !strncmp(e, "true", 4)) || (en == 2 && !strncmp(e, "on", 2))) return 1;
    if ((en == 1 && e[0] == '0') || (en == 5 && !strncmp(e, "false", 5)) || (en == 3 && !strncmp(e, "off", 3))) return 0;
    static _Atomic int said;
    if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed))
        fprintf(stderr, "[dm] [RED] DM_MIC: not a boolean (want 1/true/on or 0/false/off); microphone off\n");
    return 0;
}

static uint64_t monotonic_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts)) return 0;
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static void level_add(input_level_window *w, float before, float after) {
    double a = fabs((double)before), b = fabs((double)after);
    uint32_t ap = a >= 4294.0 ? UINT32_MAX : (uint32_t)(a * 1000000.0);
    uint32_t bp = b >= 4294.0 ? UINT32_MAX : (uint32_t)(b * 1000000.0);
    uint64_t asq = a >= 4294.0 ? UINT64_MAX / 4 : (uint64_t)(a * a * 1000000.0);
    uint64_t bsq = b >= 4294.0 ? UINT64_MAX / 4 : (uint64_t)(b * b * 1000000.0);
    w->samples++;
    w->pre_squares += asq;
    w->post_squares += bsq;
    if (ap > w->pre_peak) w->pre_peak = ap;
    if (bp > w->post_peak) w->post_peak = bp;
}

static void atomic_max_u32(_Atomic uint32_t *target, uint32_t value) {
    uint32_t old = atomic_load_explicit(target, memory_order_relaxed);
    while (old < value && !atomic_compare_exchange_weak_explicit(target, &old, value, memory_order_relaxed, memory_order_relaxed)) { }
}

static float soft_limit(float value) {
    if (!isfinite(value)) return 0.0f;
    float magnitude = fabsf(value);
    if (magnitude <= 0.98f) return value;
    float excess = magnitude - 0.98f;
    float limited = 0.98f + 0.02f * excess / (excess + 0.02f);
    return copysignf(limited, value);
}

static float dbfs(uint32_t peak, uint64_t squares, uint64_t samples, int rms) {
    double level = rms ? (samples ? sqrt((double)squares / 1000000.0 / (double)samples) : 0.0) : (double)peak / 1000000.0;
    return level > 0.0 ? (float)(20.0 * log10(level)) : -120.0f;
}

int dm_audio_input_available(void) {
    return input_mic_on() && dm_audio_input_platform_device_available();   /* r124 (04-8) */
}

void dm_audio_input_device_name(char out[DM_AUDIO_INPUT_NAME_SIZE]) {
    if (!out) return;
    memset(out, 0, DM_AUDIO_INPUT_NAME_SIZE);
    memcpy(out, DM_AUDIO_INPUT_DEVICE, sizeof DM_AUDIO_INPUT_DEVICE);
}

static dm_audio_input_stream *input_open(int format, int channels, int rate, int capacity_frames, int muted) {
    if (format != DM_AUDIO_INPUT_PCM16 || channels != DM_AUDIO_INPUT_CHANNELS || rate != DM_AUDIO_INPUT_RATE ||
        capacity_frames <= 0 || capacity_frames > INPUT_MAX_FRAMES || (!muted && !dm_audio_input_available())) return NULL;

    if (muted) {
        pthread_mutex_lock(&input_lock);
        if (input_muted_n >= INPUT_MUTED_MAX) { pthread_mutex_unlock(&input_lock); return NULL; }
        input_muted_n++;
        pthread_mutex_unlock(&input_lock);
        dm_audio_input_stream *s = calloc(1, sizeof *s);
        if (!s) {
            pthread_mutex_lock(&input_lock); input_muted_n--; pthread_mutex_unlock(&input_lock);
            return NULL;
        }
        s->muted = 1;
        s->capacity = (uint32_t)capacity_frames;
        atomic_init(&s->head, 0); atomic_init(&s->tail, 0);
        atomic_init(&s->gain_bits, float_bits(1.0f));
        atomic_init(&s->user_gain_bits, float_bits(input_user_gain()));
        atomic_init(&s->state, INPUT_STOPPED); pthread_mutex_init(&s->read_lock, NULL);   // r94
        atomic_init(&s->closing, 0); atomic_init(&s->refs, 0);   /* r115 (04-7) */
        atomic_init(&s->notify, NULL);
        pthread_mutex_lock(&input_lock);
        if (input_register_locked(s)) {
            input_muted_n--;
            pthread_mutex_unlock(&input_lock);
            pthread_mutex_destroy(&s->read_lock);
            free(s);
            return NULL;
        }
        pthread_mutex_unlock(&input_lock);
        return s;
    }

    pthread_mutex_lock(&input_lock);
    int free_slot = -1;
    for (int i = 0; i < INPUT_MAX; i++) if (!atomic_load_explicit(&input_streams[i], memory_order_relaxed)) { free_slot = i; break; }
    if (free_slot < 0) { pthread_mutex_unlock(&input_lock); return NULL; }

    // Cursor arithmetic wraps at 2^32. Power-of-two storage keeps the slot sequence continuous across that wrap.
    // The stream still exposes and enforces the exact capacity the game requested.
    uint32_t storage = 1;
    while (storage < (uint32_t)capacity_frames) storage <<= 1;
    dm_audio_input_stream *s = calloc(1, sizeof *s);
    if (s) s->samples = calloc(storage, sizeof *s->samples);
    if (!s || !s->samples) {
        free(s);
        pthread_mutex_unlock(&input_lock);
        return NULL;
    }
    s->capacity = (uint32_t)capacity_frames;
    s->sample_mask = storage - 1;
    atomic_init(&s->head, 0); atomic_init(&s->tail, 0);
    atomic_init(&s->gain_bits, float_bits(1.0f));
    atomic_init(&s->user_gain_bits, float_bits(input_user_gain()));
    atomic_init(&s->dropped, 0); atomic_init(&s->captured, 0); atomic_init(&s->read, 0); atomic_init(&s->read_requests, 0); atomic_init(&s->underruns, 0); atomic_init(&s->zero_fill, 0);
    atomic_init(&s->pre_squares, 0); atomic_init(&s->post_squares, 0); atomic_init(&s->level_samples, 0);
    atomic_init(&s->pre_peak, 0); atomic_init(&s->post_peak, 0); atomic_init(&s->last_report_ns, 0);
    atomic_init(&s->state, INPUT_STOPPED); pthread_mutex_init(&s->read_lock, NULL);   // r94
    atomic_init(&s->closing, 0); atomic_init(&s->refs, 0);   /* r115 (04-7) */
    atomic_init(&s->notify, NULL);
    if (input_register_locked(s)) {   /* r115 (04-7): sin registro no hay reclamo seguro */
        pthread_mutex_destroy(&s->read_lock);
        free(s->samples); free(s);
        pthread_mutex_unlock(&input_lock);
        return NULL;
    }
    atomic_store_explicit(&input_streams[free_slot], s, memory_order_seq_cst);
    pthread_mutex_unlock(&input_lock);
    return s;
}
dm_audio_input_stream *dm_audio_input_open(int format, int channels, int rate, int capacity_frames) { return input_open(format, channels, rate, capacity_frames, 0); }
dm_audio_input_stream *dm_audio_input_open_muted(int format, int channels, int rate, int capacity_frames) { return input_open(format, channels, rate, capacity_frames, 1); }

static void input_close_capture_locked(void) {
    atomic_store_explicit(&input_ready, 0, memory_order_release);
    dm_audio_input_platform_close();  // joins the callback before resetting its resampler
    input_rate = 0;
    input_have_previous = 0;
}

static int input_start_capture_locked(void) {
    input_close_capture_locked();
    if (dm_audio_input_platform_prepare() || dm_audio_input_platform_start()) {
        dm_audio_input_platform_close();
        return -1;
    }
    atomic_store_explicit(&input_ready, 1, memory_order_release);
    return 0;
}

// The route listener runs on its own control queue. Preserve the streams and their start requests
// through a missing device or failed reopen, so a later device event or Start can bring them back.
void dm_audio_input_watch(void) { dm_audio_input_platform_listen(); }

void dm_audio_input_route_changed(void) {
    pthread_mutex_lock(&input_lock);
    if (input_started_count && dm_audio_input_platform_route_changed()) input_start_capture_locked();
    pthread_mutex_unlock(&input_lock);
    if (input_mic_on()) dm_audio_input_device_changed();   /* r124 (04-8) */
}

static void input_stop_locked(dm_audio_input_stream *s) {
    if (atomic_load_explicit(&s->state, memory_order_relaxed) != INPUT_STARTED) return;
    atomic_store_explicit(&s->state, INPUT_STOPPED, memory_order_release);
    if (s->muted) return;
    if (!--input_started_count) input_close_capture_locked();
}

/* r115 (04-7): reclamar un stream para leer/purgar. Solo se compara
 * el puntero contra el registro bajo input_lock (sin desreferenciar
 * un s que close ya pudo liberar); reclamado, refs mantiene vivo el
 * objeto y su read_lock hasta input_release. */
static int input_claim(dm_audio_input_stream *s) {
    if (!s) return 0;
    pthread_mutex_lock(&input_lock);
    int ok = 0;
    for (int i = 0; i < input_all_n; i++)
        if (input_all[i] == s && !atomic_load_explicit(&s->closing, memory_order_relaxed)) {
            atomic_fetch_add_explicit(&s->refs, 1, memory_order_relaxed);
            ok = 1;
            break;
        }
    pthread_mutex_unlock(&input_lock);
    return ok;
}
static void input_release(dm_audio_input_stream *s) {
    atomic_fetch_sub_explicit(&s->refs, 1, memory_order_release);
}

void dm_audio_input_close(dm_audio_input_stream *s) {
    if (!s) return;
    pthread_mutex_lock(&input_lock);
    /* r115 (04-7): reclamar el stream y sacarlo del registro antes de
     * liberar nada: ningun lector/purge nuevo entra, y los que ya
     * estan dentro se esperan abajo. Antes close solo esperaba a los
     * escritores del callback y destruia read_lock/free(samples) con
     * un lector copiando dentro (use-after-free; en muted ni espera). */
    int live = 0;
    for (int i = 0; i < input_all_n; i++) if (input_all[i] == s) live = 1;
    if (!live) { pthread_mutex_unlock(&input_lock); return; }   // ya cerrado: no tocar memoria liberada
    atomic_store_explicit(&s->closing, 1, memory_order_release);
    input_unregister_locked(s);
    input_stop_locked(s);
    int muted = s->muted;
    if (muted && input_muted_n > 0) input_muted_n--;
    if (!muted)
        for (int i = 0; i < INPUT_MAX; i++) {
            if (atomic_load_explicit(&input_streams[i], memory_order_relaxed) == s) {
                atomic_store_explicit(&input_streams[i], NULL, memory_order_seq_cst);
                break;
            }
        }
    pthread_mutex_unlock(&input_lock);

    // A callback that has sampled the old slot must finish. A callback entering after the
    // count is observed at zero can only see the cleared slot (the writer-count and slot atomics are seq_cst).
    if (!muted) while (atomic_load_explicit(&input_writers, memory_order_seq_cst)) sched_yield();
    while (atomic_load_explicit(&s->refs, memory_order_acquire)) sched_yield();   /* r115 (04-7): lectores/purge en vuelo */
    pthread_mutex_destroy(&s->read_lock);
    free(s->samples);
    free(s);
}

int dm_audio_input_start(dm_audio_input_stream *s) {
    /* r124 (04-4): start/stop/state/capacity/gain/set_gain/set_notify
     * desreferenciaban s sin reclamar: tras close (que libera) era
     * use-after-free; r115 solo reclamo read/purge. */
    if (!input_claim(s)) return -1;
    pthread_mutex_lock(&input_lock);
    if (s->muted) {
        atomic_store_explicit(&s->state, INPUT_STARTED, memory_order_release);
        pthread_mutex_unlock(&input_lock);
        input_release(s);   /* r124 (04-4) */
        return 0;
    }
    int was_started = atomic_load_explicit(&s->state, memory_order_relaxed) == INPUT_STARTED;
    if (!was_started) atomic_store_explicit(&s->state, INPUT_STARTED, memory_order_release);
    int result = 0;
    if (!atomic_load_explicit(&input_ready, memory_order_acquire) || dm_audio_input_platform_failed())
        result = input_start_capture_locked();
    if (!was_started) {
        if (result) atomic_store_explicit(&s->state, INPUT_STOPPED, memory_order_release);
        else input_started_count++;
    }
    pthread_mutex_unlock(&input_lock);
    input_release(s);   /* r124 (04-4) */
    return result;
}

void dm_audio_input_stop(dm_audio_input_stream *s) {
    if (!input_claim(s)) return;   /* r124 (04-4) */
    pthread_mutex_lock(&input_lock);
    input_stop_locked(s);
    pthread_mutex_unlock(&input_lock);
    input_release(s);
}

/* r74: head solo avanza. Un purge y un read concurrentes se pisaban:
 * el store del read (head+n viejo) retrocedía el head que el purge
 * acababa de poner en tail y las muestras purgadas reaparecían. */
static void head_advance(dm_audio_input_stream *s, uint32_t target) {
    uint32_t cur = atomic_load_explicit(&s->head, memory_order_acquire);
    while ((int32_t)(target - cur) > 0 &&
           !atomic_compare_exchange_weak_explicit(&s->head, &cur, target, memory_order_release, memory_order_acquire)) { }
}
void dm_audio_input_purge(dm_audio_input_stream *s) {
    if (!input_claim(s)) return;   /* r115 (04-7) */
    /* r94: under read_lock, as dm_audio_input_read: a purge landing
     * mid-copy advanced head past the samples being copied, letting the
     * producer overwrite them before the copy finished. */
    pthread_mutex_lock(&s->read_lock);
    head_advance(s, atomic_load_explicit(&s->tail, memory_order_acquire));
    pthread_mutex_unlock(&s->read_lock);
    input_release(s);
}

int dm_audio_input_state(const dm_audio_input_stream *s) {
    if (!input_claim((dm_audio_input_stream *)s)) return INPUT_CLOSED;   /* r124 (04-4) */
    int state = atomic_load_explicit(&s->state, memory_order_acquire);
    if (state == INPUT_STARTED && !s->muted && (!atomic_load_explicit(&input_ready, memory_order_acquire) || dm_audio_input_platform_failed())) state = INPUT_STOPPED;
    input_release((dm_audio_input_stream *)s);
    return state;
}

int dm_audio_input_capacity(const dm_audio_input_stream *s) {
    if (!input_claim((dm_audio_input_stream *)s)) return 0;   /* r124 (04-4) */
    int cap = (int)s->capacity;
    input_release((dm_audio_input_stream *)s);
    return cap;
}

static void input_report_if_due(dm_audio_input_stream *s) {
    uint64_t now = monotonic_ns(), last = atomic_load_explicit(&s->last_report_ns, memory_order_relaxed);
    if (!now || now - last < 2000000000ull || !atomic_compare_exchange_strong_explicit(&s->last_report_ns, &last, now, memory_order_relaxed, memory_order_relaxed)) return;
    char name[0x100] = "unknown", uid[0x100] = "unknown";
    double rate = 0.0; int channels = 0;
    dm_audio_input_platform_info(name, uid, &rate, &channels);
    uint64_t captured = atomic_exchange_explicit(&s->captured, 0, memory_order_relaxed);
    uint64_t read = atomic_exchange_explicit(&s->read, 0, memory_order_relaxed);
    uint64_t requests = atomic_exchange_explicit(&s->read_requests, 0, memory_order_relaxed);
    uint64_t underruns = atomic_exchange_explicit(&s->underruns, 0, memory_order_relaxed);
    uint64_t zero = atomic_exchange_explicit(&s->zero_fill, 0, memory_order_relaxed);
    uint64_t dropped = atomic_exchange_explicit(&s->dropped, 0, memory_order_relaxed);
    uint64_t samples = atomic_exchange_explicit(&s->level_samples, 0, memory_order_relaxed);
    uint64_t pre_squares = atomic_exchange_explicit(&s->pre_squares, 0, memory_order_relaxed);
    uint64_t post_squares = atomic_exchange_explicit(&s->post_squares, 0, memory_order_relaxed);
    uint32_t pre_peak = atomic_exchange_explicit(&s->pre_peak, 0, memory_order_relaxed);
    uint32_t post_peak = atomic_exchange_explicit(&s->post_peak, 0, memory_order_relaxed);
    float user_gain = bits_float(atomic_load_explicit(&s->user_gain_bits, memory_order_relaxed));
    float game_gain = bits_float(atomic_load_explicit(&s->gain_bits, memory_order_relaxed));
    fprintf(stderr, "[dm] audio input: device=\"%s\" uid=\"%s\" rate=%.0f channels=%d captured=%llu read=%llu read_requests=%llu underruns=%llu zero_fill=%llu dropped=%llu gain=%.2fx game_gain=%.2fx pre_peak=%.1f dBFS pre_rms=%.1f dBFS post_peak=%.1f dBFS post_rms=%.1f dBFS resampler=%.6f\n",
            name, uid, rate, channels,
            (unsigned long long)captured, (unsigned long long)read, (unsigned long long)requests,
            (unsigned long long)underruns, (unsigned long long)zero, (unsigned long long)dropped,
            user_gain, game_gain, dbfs(pre_peak, pre_squares, samples, 0), dbfs(pre_peak, pre_squares, samples, 1),
            dbfs(post_peak, post_squares, samples, 0), dbfs(post_peak, post_squares, samples, 1),
            rate > 0.0 ? rate / DM_AUDIO_INPUT_RATE : 0.0);
}

int dm_audio_input_filled(const dm_audio_input_stream *s) {
    if (!input_claim((dm_audio_input_stream *)s)) return 0;   /* r124 (04-4) */
    int out = 0;
    if (!s->muted && dm_audio_input_state(s) == INPUT_STARTED) {
        uint32_t tail = atomic_load_explicit(&s->tail, memory_order_acquire);
        uint32_t head = atomic_load_explicit(&s->head, memory_order_acquire);
        uint32_t n = tail - head;
        input_report_if_due((dm_audio_input_stream *)s);
        out = n > s->capacity ? (int)s->capacity : (int)n;
    }
    input_release((dm_audio_input_stream *)s);
    return out;
}

int dm_audio_input_free(const dm_audio_input_stream *s) {
    if (!input_claim((dm_audio_input_stream *)s)) return 0;   /* r124 (04-4) */
    int filled = dm_audio_input_filled(s);
    int out = (int)s->capacity - filled;
    input_release((dm_audio_input_stream *)s);
    return out;
}

int dm_audio_input_read(dm_audio_input_stream *s, void *dst, int frames) {
    if (!s || !dst || frames <= 0) return 0;
    if (!input_claim(s)) return 0;   /* r115 (04-7): cerrado o cerrandose */
    if (frames > (int)s->capacity) frames = (int)s->capacity;
    memset(dst, 0, (size_t)frames * sizeof(int16_t));
    if (s->muted || dm_audio_input_state(s) != INPUT_STARTED) { input_release(s); return 0; }
    /* r94: two concurrent readers both copied from the same head and
     * both returned the same samples (head_advance only stopped the
     * second store, not the duplicate delivery). One reader at a time;
     * head stays put during the copy, so the producer still drops
     * instead of overwriting what is being read. */
    pthread_mutex_lock(&s->read_lock);
    uint32_t head = atomic_load_explicit(&s->head, memory_order_relaxed);
    uint32_t tail = atomic_load_explicit(&s->tail, memory_order_acquire);
    uint32_t available = tail - head;
    uint32_t n = available < (uint32_t)frames ? available : (uint32_t)frames;
    int16_t *out = dst;
    uint32_t slot = head & s->sample_mask;
    uint32_t first = s->sample_mask + 1 - slot;
    if (first > n) first = n;
    memcpy(out, s->samples + slot, first * sizeof *out);
    memcpy(out + first, s->samples, (n - first) * sizeof *out);
    head_advance(s, head + n);   /* r74 */
    atomic_fetch_add_explicit(&s->read_requests, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&s->read, n, memory_order_relaxed);
    atomic_fetch_add_explicit(&s->zero_fill, (uint32_t)frames - n, memory_order_relaxed);
    if (n < (uint32_t)frames) atomic_fetch_add_explicit(&s->underruns, 1, memory_order_relaxed);
    pthread_mutex_unlock(&s->read_lock);
    input_report_if_due(s);
    input_release(s);   /* r115 (04-7) */
    return (int)n;
}

float dm_audio_input_gain(const dm_audio_input_stream *s) {
    if (!input_claim((dm_audio_input_stream *)s)) return 1.0f;   /* r124 (04-4) */
    float g = bits_float(atomic_load_explicit(&s->gain_bits, memory_order_relaxed));
    input_release((dm_audio_input_stream *)s);
    return g;
}

void dm_audio_input_set_gain(dm_audio_input_stream *s, float gain) {
    if (!input_claim(s)) return;   /* r124 (04-4) */
    if (!(gain >= 0.0f)) gain = 0.0f;
    if (gain > 8.0f) gain = 8.0f;
    atomic_store_explicit(&s->gain_bits, float_bits(gain), memory_order_relaxed);
    input_release(s);
}

void dm_audio_input_set_notify(dm_audio_input_stream *s, dm_audio_input_notify_fn fn, void *ctx) {
    if (!input_claim(s)) return;   /* r124 (04-4) */
    if (s->muted) { input_release(s); return; }
    /* Siempre serializar: sin notify previo, un callback en vuelo podía
     * cargar el fn nuevo con el ctx viejo (o a la inversa). */
    atomic_store_explicit(&s->notify, NULL, memory_order_seq_cst);
    while (atomic_load_explicit(&input_writers, memory_order_seq_cst)) sched_yield();
    s->notify_ctx = ctx;
    if (fn) atomic_store_explicit(&s->notify, fn, memory_order_seq_cst);
    input_release(s);   /* r124 (04-4) */
}

static void input_push_sample(float value, dm_audio_input_stream *const *streams, input_level_window *levels) {
    if (!(value == value)) value = 0.0f;
    for (int i = 0; i < INPUT_MAX; i++) {
        dm_audio_input_stream *s = streams[i];
        if (!s || atomic_load_explicit(&s->state, memory_order_relaxed) != INPUT_STARTED) continue;
        float user_gain = bits_float(atomic_load_explicit(&s->user_gain_bits, memory_order_relaxed));
        float game_gain = bits_float(atomic_load_explicit(&s->gain_bits, memory_order_relaxed));
        float gain = user_gain * game_gain;
        if (gain > 8.0f) gain = 8.0f;
        float sample = soft_limit(value * gain);
        level_add(&levels[i], value, sample);
        uint32_t tail = atomic_load_explicit(&s->tail, memory_order_relaxed);
        uint32_t head = atomic_load_explicit(&s->head, memory_order_acquire);
        atomic_fetch_add_explicit(&s->captured, 1, memory_order_relaxed);
        if (tail - head >= s->capacity) { atomic_fetch_add_explicit(&s->dropped, 1, memory_order_relaxed); continue; }
        int16_t pcm = sample <= -1.0f ? INT16_MIN : sample >= 1.0f ? INT16_MAX : (int16_t)(sample * 32768.0f);
        s->samples[tail & s->sample_mask] = pcm;
        atomic_store_explicit(&s->tail, tail + 1, memory_order_release);
    }
}

void dm_audio_input_process(const float *const *channels, int channel_count, uint32_t frames, double sample_rate) {
    if (!frames || !channels || channel_count < 1 || channel_count > 8 || !(sample_rate >= 8000.0 && sample_rate <= 192000.0)) return;
    for (int c = 0; c < channel_count; c++) if (!channels[c]) return;
    atomic_fetch_add_explicit(&input_writers, 1, memory_order_seq_cst);
    dm_audio_input_stream *streams[INPUT_MAX];
    input_level_window levels[INPUT_MAX] = {0};
    for (int i = 0; i < INPUT_MAX; i++) streams[i] = atomic_load_explicit(&input_streams[i], memory_order_seq_cst);
    if (input_rate != sample_rate) {
        input_rate = sample_rate; input_next_output = 0; input_frame_index = 0; input_previous = 0; input_have_previous = 0;
    }
    double step = sample_rate / DM_AUDIO_INPUT_RATE;
    for (uint32_t i = 0; i < frames; i++) {
        float mono = 0.0f;
        for (int c = 0; c < channel_count; c++) mono += channels[c][i];
        mono /= (float)channel_count;
        if (!input_have_previous) {
            input_push_sample(mono, streams, levels);
            input_previous = mono; input_have_previous = 1; input_frame_index = 1; input_next_output = step;
            continue;
        }
        uint64_t t = input_frame_index++;
        while (input_next_output <= (double)t) {
            double fraction = input_next_output - (double)(t - 1);
            if (fraction >= 0.0) input_push_sample(input_previous + (mono - input_previous) * (float)fraction, streams, levels);
            input_next_output += step;
        }
        input_previous = mono;
    }
    for (int i = 0; i < INPUT_MAX; i++) {
        dm_audio_input_stream *s = streams[i];
        if (!s || !levels[i].samples) continue;
        atomic_fetch_add_explicit(&s->level_samples, levels[i].samples, memory_order_relaxed);
        atomic_fetch_add_explicit(&s->pre_squares, levels[i].pre_squares, memory_order_relaxed);
        atomic_fetch_add_explicit(&s->post_squares, levels[i].post_squares, memory_order_relaxed);
        atomic_max_u32(&s->pre_peak, levels[i].pre_peak);
        atomic_max_u32(&s->post_peak, levels[i].post_peak);
        dm_audio_input_notify_fn notify = atomic_load_explicit(&s->notify, memory_order_seq_cst);
        if (notify) notify(s->notify_ctx);
    }
    atomic_fetch_sub_explicit(&input_writers, 1, memory_order_seq_cst);
}

// VideoToolbox reference state is private to its session. Keep the compressed
// input from a random-access picture so a replacement can reconstruct that
// state without skipping pictures or returning substitutes to the player.
#pragma once
#include <stddef.h>   /* r208 (04-9): size_t propio, sin depender de VideoToolbox ni del orden de inclusion */
#include <stdlib.h>   /* r208 (04-9): free de movie_vt_clear declarado aqui */
#include <VideoToolbox/VideoToolbox.h>

// Owned by a decoder's worker owner, so Stop / Flush / Finalize can cancel a
// wait without touching codec state that is private to the worker thread.
typedef struct movie_vt_control { int cancelled; } movie_vt_control;
void movie_vt_cancel(movie_vt_control *control);
void movie_vt_continue(movie_vt_control *control);
int movie_vt_wait(movie_vt_control *control);
int movie_vt_wait_unavailable(movie_vt_control *control);
enum { MOVIE_VT_CANCELLED = 1 };

typedef struct {
    CMSampleBufferRef *samples;
    size_t count, capacity, bytes;   /* r262 (04-3): bytes retenidos */
    int key, replaying;
    OSStatus status;
    movie_vt_control *control;
} movie_vt_history;

static void movie_vt_clear(movie_vt_history *h) {
    if (!h) return;   // r79
    if (h->samples && h->count <= h->capacity)
        for (size_t i = 0; i < h->count; i++) if (h->samples[i]) CFRelease(h->samples[i]);
    free(h->samples); h->samples = NULL; h->count = h->capacity = h->bytes = 0; h->key = 0; h->replaying = 0;   /* r262 (04-3) */
}
static void movie_vt_remember(movie_vt_history *h, CMSampleBufferRef sample) {
    if (!h || !sample || !h->key) return;   // r79
    if (h->count > h->capacity || (h->count && !h->samples)) { movie_vt_clear(h); return; }   // r79
    /* GOP sin fin: el historial crecía sin cota reteniendo cada sample.
     * Pasado el tope se pierde el replay (key=0), no la memoria. */
    if (h->count >= 8192) { movie_vt_clear(h); return; }
    /* r262 (04-3): el tope era de conteo: 8192 samples de hasta el
     * buffer de entrada entero retenian GiB por decoder. Cuota de
     * bytes; pasada, se pierde el replay como con el conteo. */
    size_t sample_bytes = CMSampleBufferGetTotalSampleSize(sample);
    if (sample_bytes > (64u << 20) || h->bytes > (64u << 20) - sample_bytes) { movie_vt_clear(h); return; }
    if (h->count == h->capacity) {
        size_t capacity = h->capacity ? h->capacity * 2 : 16;
        if (capacity < h->capacity || capacity > (size_t)-1 / sizeof *h->samples) { movie_vt_clear(h); return; }   // r79
        CMSampleBufferRef *samples = realloc(h->samples, capacity * sizeof *h->samples);
        if (!samples) { movie_vt_clear(h); return; }   /* OOM: sin replay, no die() */
        h->samples = samples; h->capacity = capacity;
    }
    h->samples[h->count++] = (CMSampleBufferRef)CFRetain(sample); h->bytes += sample_bytes;   /* r262 (04-3) */
}
static OSStatus movie_vt_submit(movie_vt_history *h, VTDecompressionSessionRef session, CMSampleBufferRef sample, void *source) {
    if (!h || !session || !sample) return MOVIE_VT_CANCELLED;   // r79
    if (h->replaying && !movie_vt_wait(h->control)) return MOVIE_VT_CANCELLED;
    h->status = noErr;
    OSStatus status = VTDecompressionSessionDecodeFrame(session, sample, h->replaying ? kVTDecodeFrame_DoNotOutputFrame : 0, source, NULL);
    // Neither asynchronous nor temporal processing is enabled: the callback's
    // status is available before DecodeFrame returns (also during replay).
    return status ? status : h->status;
}
static OSStatus movie_vt_create(movie_vt_history *h, CMVideoFormatDescriptionRef format, CFDictionaryRef attributes,
                                const VTDecompressionOutputCallbackRecord *callback, VTDecompressionSessionRef *session) {
    if (session) *session = NULL;   /* r195 (04-8): un fallo/cancelacion dejaba la sesion anterior en session */
    if (!h || !session) return MOVIE_VT_CANCELLED;   /* r193 (04-5): h nulo desreferenciaba h->control (el resto de la cabecera guarda) */
    for (;;) {
        if (!movie_vt_wait(h->control)) return MOVIE_VT_CANCELLED;
        OSStatus status = VTDecompressionSessionCreate(NULL, format, NULL, attributes, callback, session);
        if (status != kVTVideoDecoderNotAvailableNowErr) return status;
        int resumed = movie_vt_wait_unavailable(h->control);
        if (resumed < 0) return MOVIE_VT_CANCELLED;
        if (!resumed) return status;   // an active app's creation failure, not a lifecycle wait
    }
}
static OSStatus movie_vt_replay(movie_vt_history *h, VTDecompressionSessionRef session) {
    if (!h || !session || h->count > h->capacity || (h->count && !h->samples)) return MOVIE_VT_CANCELLED;   // r79
    OSStatus status = noErr; h->replaying = 1;
    for (size_t i = 0; i < h->count && !status; i++) status = movie_vt_submit(h, session, h->samples[i], NULL);
    h->replaying = 0;
    return status;
}

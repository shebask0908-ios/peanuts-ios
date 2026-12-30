// The controller applet's prompt (front.h front_ctrl_support; hle_hid.c ctrl_support; GitHub issue #1640). A game that opens nn::hid::ShowControllerSupport wanting more players
// than it sees gets, on a Switch, the system's player screen, which stays open until enough controllers are there or the player closes it. With a window the front end shows a
// prompt over the game and the game's thread waits for it: a controller that joins meanwhile (its first button with Press a button to join, its connection without) is a player
// at once. B or Escape closes it (canceled). With at least the minimum in, it is done when a player presses A (or Return), when the maximum has joined, or when no connected
// controller is left to join. No time limit and no close on a focus loss: a Switch has neither. Pure, so tests/t_ctrl_prompt.c checks it without a controller or a window.
#pragma once
#include <stddef.h>
#include <stdint.h>   /* r230 (04-6): uintptr_t propio */
#include <stdio.h>
#include <string.h>
#if defined(__unix__) || defined(__APPLE__)
size_t strnlen(const char *, size_t);   /* r197 (04-8) */
#endif

typedef enum {
    CP_IDLE,     // nothing shown, the game has its input
    CP_OPEN,     // the prompt is open: the game's thread waits, the game gets no controller or keyboard input
    CP_SETTLE,   // the prompt has its answer and is gone: the game gets controller input again once A and B are up, so the A or B that closed it never reaches the game
} cp_phase;

typedef struct {
    cp_phase phase;
    int min, max;     // the game's playerCountMin and playerCountMax (max <= 0: none)
    int joined;       // the players the game sees (dm_players_reported) at the last step
    int a_up, b_up;   // A and B have been up since the prompt opened or a player last joined: a button held then does not count
    int ok;           // the answer once settled: 1 done, 0 canceled
} ctrl_prompt;

// Opens the prompt with the buttons as they are now (pressed on any controller)
static inline void cp_open(ctrl_prompt *q, int min, int max, int joined, int a, int b) {
    if (!q) return;
    if (min < 0) min = 0;
    if (max < 0 || (max > 0 && max < min)) max = 0;   /* r113: max negativo quedaba y {max} imprimia -5 en vez de ninguno (0) */
    if (joined < 0) joined = 0;
    *q = (ctrl_prompt){.phase = CP_OPEN, .min = min, .max = max, .joined = joined, .a_up = !a, .b_up = !b};
}

// One step: joined = the players the game sees, waiting = connected controllers that are no player yet, a / b = A / B pressed on any controller (a press that makes a controller
// join changes joined, so it does not count), confirm / cancel = a key pressed (Return, Escape) or a touch on the prompt's buttons since the last step
static inline cp_phase cp_step(ctrl_prompt *q, int joined, int waiting, int a, int b, int confirm, int cancel) {
    if (!q) return CP_IDLE;
    if (q->min < 0) q->min = 0;   /* r195 (04-9): q corrupto con min/max/joined negativos confirmaba con cero jugadores (cp_open acota, step no) */
    if (q->max < 0 || (q->max > 0 && q->max < q->min)) q->max = 0;
    if (q->joined < 0) q->joined = 0;
    if (joined < 0) joined = 0;
    if (waiting < 0) waiting = 0;   // r30: a negative waiting count read as "someone still to join" forever
    switch (q->phase) {
    default: q->phase = CP_IDLE; break;   // r76: a corrupt phase blocked input forever
    case CP_IDLE:
        break;
    case CP_OPEN:
        if (joined != q->joined) { q->joined = joined; q->a_up = !a; q->b_up = !b; }
        if (!a) q->a_up = 1;
        if (!b) q->b_up = 1;
        if ((b && q->b_up) || cancel) { q->phase = CP_SETTLE; q->ok = 0; }   // with A and B at once the safe one wins
        else if (joined >= q->min && ((a && q->a_up) || confirm || (q->max > 0 && joined >= q->max) || !waiting)) { q->phase = CP_SETTLE; q->ok = 1; }
        break;
    case CP_SETTLE:
        if (!a && !b) q->phase = CP_IDLE;
        break;
    }
    return q->phase;
}

// The game gets no controller input in these phases
static inline int cp_blocks_input(cp_phase p) { return p == CP_OPEN || p == CP_SETTLE; }
// Whether A would finish it now (the prompt shows its action enabled)
static inline int cp_can_confirm(const ctrl_prompt *q) { return q && q->phase == CP_OPEN && q->joined >= 0 && q->joined >= (q->min < 0 ? 0 : q->min); }   /* r195 (04-9) */

// The texts, in this order, one per line of DM_CTRL_PROMPT_TEXT: the title, the hint, the count, the done button, the cancel button. {min}, {max} and {joined} in a text are
// replaced by the numbers. An empty or missing line (or no text) keeps the English one
enum { CP_TEXT_TITLE, CP_TEXT_HINT, CP_TEXT_COUNT, CP_TEXT_DONE, CP_TEXT_CANCEL, CP_TEXTS };
static const char *const cp_text_default[CP_TEXTS] = {"{min} players wanted", "Press a button on each controller to join.", "Players: {joined} of {min}", "Done", "Cancel"};
// Text i of text (DM_CTRL_PROMPT_TEXT, NULL when unset) into out, with the numbers in
static inline void cp_text(const char *text, int i, const ctrl_prompt *q, char *out, size_t cap) {
    if (!out || !cap) return;
    if (!q) { out[0] = 0; return; }   /* r193 (04-9): out quedaba con el texto anterior de la tarjeta */
    if (i < 0 || i >= CP_TEXTS) i = 0;   /* cp_text_default[i] fuera de rango */
    const char *s = text; size_t n = 0;
    /* r197 (04-8): strchr/strlen y el chequeo de linea en blanco
     * escaneaban una linea artesanal enorme entera por un texto de
     * tarjeta de cap bytes; la busqueda se acota a 8192 (pasado eso
     * la linea se corta ahi, el cap llena mucho antes). */
    size_t remain = s ? strnlen(s, 8192) : 0;
    for (int k = 0; s && k < i; k++) { const char *e = memchr(s, '\n', remain); if (!e) { s = NULL; break; } remain -= (size_t)(e + 1 - s); s = e + 1; }
    if (s) { const char *e = memchr(s, '\n', remain); n = e ? (size_t)(e - s) : remain; }
    /* r117-16: un DM_CTRL_PROMPT_TEXT con CRLF dejaba
     * el \r al final de cada texto (la tarjeta lo
     * pintaba y una linea vacia CRLF no caia al
     * defecto). Fuera el \r de fin de linea. */
    if (n && s[n - 1] == '\r') n--;
    /* r140 (01-6): una linea de solo espacios no es la
     * linea vacia del contrato y dejaba titulo/boton en
     * blanco; cae al defecto como la vacia. */
    { size_t k = 0; while (k < n && (s[k] == ' ' || s[k] == '\t')) k++; if (k == n) n = 0; }
    if (!n) { s = cp_text_default[i]; n = strlen(s); }
    /* r230 (04-6): out sobre la linea: un numero mas largo que su
     * {min}/{joined} escribia por delante de lo leido y corrompia el
     * resto del texto. En sitio no se sustituye; vacio. */
    if ((uintptr_t)out >= (uintptr_t)s && (uintptr_t)out - (uintptr_t)s < n) { out[0] = 0; return; }
    if ((uintptr_t)s > (uintptr_t)out && (uintptr_t)s - (uintptr_t)out < cap) { out[0] = 0; return; }
    int qmin = q->min, qmax = q->max, qjoined = q->joined;   /* r230 (04-6): q sobre out se pisaba al escribir */
    size_t o = 0;
    if (!cap) return;
    for (size_t k = 0; k < n && o + 1 < cap;) {
        static const char *const key[3] = {"{min}", "{max}", "{joined}"};
        int v = -1; size_t kl = 0;
        for (int j = 0; j < 3; j++) { size_t l = strlen(key[j]); if (k + l <= n && !memcmp(s + k, key[j], l)) { v = j == 0 ? qmin : j == 1 ? (qmax > 0 ? qmax : 0) : qjoined;   /* r230 (04-6) */   /* r113 */
            /* r124-17: un q corrupto con min/joined
             * negativos imprimia «-5 players» en la
             * tarjeta (cp_open los acota, cp_text no). */
            if (v < 0) v = 0; kl = l; break; } }
        if (kl) { int w = snprintf(out + o, cap - o, "%d", v); o = w < 0 ? o : o + (size_t)w < cap ? o + (size_t)w : cap - 1; k += kl; }
        /* r123-19: un ESC/tab/CR suelto en el texto
         * viajaba crudo a la tarjeta (r117-16 solo
         * quito el \r de fin de linea). Control a
         * espacio, como el resto de saneados. */
        else { unsigned char ch = (unsigned char)s[k++];
               out[o++] = ch < 0x20 || ch == 0x7f ? ' ' : (char)ch; }
    }
    /* r110-18: cortar a cap-1 partia un caracter UTF-8
     * multibyte y @(texto) en DmGamepad daba nil (titulo
     * o boton vacio). Retroceder la secuencia incompleta. */
    {
        size_t k = o;
        while (k > 0 && o - k < 3
               && ((unsigned char)out[k - 1] & 0xC0) == 0x80)
            k--;
        if (k > 0 && ((unsigned char)out[k - 1] & 0xC0) == 0xC0) {
            unsigned char lead = (unsigned char)out[k - 1];
            size_t want = lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : 2;
            if (o - (k - 1) < want) o = k - 1;
        }
    }
    /* r118-18: un DM_CTRL_PROMPT_TEXT no UTF-8
     * (env.txt en otra codificacion) copiaba los
     * bytes tal cual y @(texto) en DmGamepad daba
     * nil: titulo/boton Done en blanco sin causa.
     * Byte invalido -> '?', secuencia valida intacta
     * (incluye rechazar overlong/surrogates/>U+10FFFF
     * en lo que afecta a que NSString lo acepte). */
    for (size_t k = 0; k < o;) {
        unsigned char c = (unsigned char)out[k];
        if (c < 0x80) { k++; continue; }
        size_t want = c >= 0xF0 ? 4 : c >= 0xE0 ? 3
                    : c >= 0xC2 ? 2 : 0;
        int ok = want && k + want <= o;
        for (size_t j = 1; ok && j < want; j++)
            ok = ((unsigned char)out[k + j] & 0xC0) == 0x80;
        if (ok && want == 3) {
            unsigned v = ((c & 0x0F) << 12)
                | (((unsigned char)out[k + 1] & 0x3F) << 6)
                | ((unsigned char)out[k + 2] & 0x3F);
            ok = v >= 0x800 && !(v >= 0xD800 && v <= 0xDFFF);
        }
        if (ok && want == 4) {
            unsigned v = ((c & 0x07) << 18)
                | (((unsigned char)out[k + 1] & 0x3F) << 12)
                | (((unsigned char)out[k + 2] & 0x3F) << 6)
                | ((unsigned char)out[k + 3] & 0x3F);
            ok = v >= 0x10000 && v <= 0x10FFFF;
        }
        if (!ok) { out[k] = '?'; k++; }
        else k += want;
    }
    out[o] = 0;
}

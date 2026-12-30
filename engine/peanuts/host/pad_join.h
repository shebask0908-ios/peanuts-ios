// The controller applet's join screen (nn::hid::ShowControllerSupport), pure so tests/t_hid.c checks it without controllers: the game's ControllerSupportArg and the rules by
// which controllers become its players. The front end draws the screen and feeds it the controllers' L, R, A and B (input_android.c).
//
// ControllerSupportArg, 0x430 bytes, as the SDK's ShowControllerSupportCore pushes it to the applet (Orbitals' SDK 21.4.2 sdk+0x73ec00; SetDefault sdk+0x73f250 and
// SetExplainText sdk+0x73f040 give the fields): +0 player count min (s8, default 0), +1 max (s8, 4), +2 take over the connection (1), +3 left justify (1), +4 permit dual
// Joy-Con (1), +5 single mode (0), +6 identification colour on (0), +7 eight colours of 4 bytes (R, G, B, A), +0x27 explain text on (0), +0x28 eight texts of 0x81 bytes (UTF-8,
// 0x80 and a NUL). The result is { playerCount, selectedId, code }: code 0 OK, 2 → 2202-3102, anything else → canceled (2202-3101).
//
// The rules, as the console's applet: the players are numbered in the order the controllers press L and R together (held at once, in either order): the first is player 1.
// With take over, the controllers already on players the game reads start on them provisionally (left justify: numbered from player 1 without gaps; without it they keep
// their numbers), so A keeps them as they are; the first L + R clears them and the numbering starts again from that controller. A on a joined controller ends it once at least
// min (and at least one) controllers have joined; B cancels it only from player 1's controller (on a console the others cannot), and so does the front end (Back, the screen's
// Cancel). A controller that disconnects leaves its slot (left justify: the ones after it move up). Single mode is one player. The joined controllers become the players at
// the end; the others are not connected.
// One change from the console (pad_join_keep): a taken-over player 1 that was just used (it chose the mode that opened the screen) stays player 1 at the first L + R of
// another controller, which joins after it: a friend handed a controller joins as player 2 at once, and player 1 does not press L + R again. Not for one player.
#pragma once
#include <stdint.h>
#include <string.h>
#include "dm_input.h"

typedef struct {
    int min, max, take_over, left_justify, permit_dual, single, color_on, text_on;
    uint8_t color[DM_PLAYERS][4];
    char text[DM_PLAYERS][0x81];
} ctrl_arg;
enum { CTRL_ARG_SIZE = 0x430 };

static void ctrl_arg_parse(ctrl_arg *a, const uint8_t *b) {   // b: the game's argument (CTRL_ARG_SIZE bytes), or NULL for SetDefault's values
    if (!a) return;
    /* r230 (04-1): b sobre a: el memset borraba el argumento antes
     * de leerlo y salian los valores cero. Construir en local y
     * asignar al final. */
    ctrl_arg t; memset(&t, 0, sizeof t);
    if (!b) { t.max = 4; t.take_over = t.left_justify = t.permit_dual = 1; *a = t; return; }
    t.min = (int8_t)b[0]; t.max = (int8_t)b[1];
    t.take_over = b[2] != 0; t.left_justify = b[3] != 0; t.permit_dual = b[4] != 0; t.single = b[5] != 0; t.color_on = b[6] != 0;
    if (t.color_on) memcpy(t.color, b + 7, sizeof t.color);   // guard past-the-end reads when older SDK ControllerSupportArg has text/color disabled
    t.text_on = b[0x27] != 0;
    if (t.text_on) for (int i = 0; i < DM_PLAYERS; i++) { memcpy(t.text[i], b + 0x28 + i * 0x81, 0x80); t.text[i][0x80] = 0; }   // guard past-the-end reads when text is disabled
    *a = t;
}

enum { JOIN_KEYS = 16 };   // controllers whose L / R the screen follows at once
typedef struct {
    ctrl_arg a;
    int max, min;                          // the bounds in force: max 1..DM_PLAYERS (1 in single mode), 0 <= min <= max
    const void *player[DM_PLAYERS];        // the controller joined on each player, NULL: open
    struct { const void *o; int l, r; } k[JOIN_KEYS];
    int done;                              // 0 open, 1 OK, -1 canceled
    int provisional;                       // the players are the taken-over ones until the first L + R
    const void *keep;                      // the taken-over player 1 that stays at that L + R (pad_join_keep), NULL: none
} pad_join;

static int pad_join_count(const pad_join *j) { if (!j) return 0; int n = 0; for (int p = 0; p < DM_PLAYERS; p++) n += j->player[p] != NULL; return n; }
static int pad_join_of(const pad_join *j, const void *o) { if (!j) return -1; for (int p = 0; o && p < DM_PLAYERS; p++) if (j->player[p] == o) return p; return -1; }
static void pad_join_justify(pad_join *j) {   // left justify: the joined players numbered from 1 without gaps, in their order
    if (!j || !j->a.left_justify) return;
    int n = 0; for (int p = 0; p < DM_PLAYERS; p++) if (j->player[p]) { const void *o = j->player[p]; j->player[p] = NULL; j->player[n++] = o; }
}
static int pad_join_can_end(const pad_join *j) { if (!j) return 0; int n = pad_join_count(j); return n >= j->min && n >= 1; }
static void pad_join_finish(pad_join *j) { if (j && j->done != 1 && j->done != -1 && pad_join_can_end(j)) j->done = 1; }   // r77
// held[p]: the controller on player p before the screen (NULL: none); usable: the players the game reads (dm_pad_usable)
static void pad_join_start(pad_join *j, const ctrl_arg *a_, const void *const held_[DM_PLAYERS], uint32_t usable) {
    if (!j || !a_) return;
    /* r230 (04-2): a==&j->a o held==j->player (reabrir la pantalla
     * con su propio estado): el memset los borraba antes de leerlos.
     * Foto de las entradas antes de limpiar. */
    ctrl_arg av = *a_; const ctrl_arg *a = &av;
    const void *heldv[DM_PLAYERS]; const void *const *held = NULL;
    if (held_) { memcpy(heldv, held_, sizeof heldv); held = heldv; }
    memset(j, 0, sizeof *j); j->a = *a;
    j->max = a->single ? 1 : a->max < 1 ? 1 : a->max > DM_PLAYERS ? DM_PLAYERS : a->max;
    j->min = a->min < 0 ? 0 : a->min > j->max ? j->max : a->min;
    if (a->take_over) {
        int n = 0;
        for (int p = 0; p < DM_PLAYERS; p++) if (held && held[p] && usable >> p & 1 && pad_join_of(j, held[p]) < 0) {   // r30: one controller on two slots counted as two players
            int q = a->left_justify ? n : p;
            if (q < j->max) { j->player[q] = held[p]; n++; }
        }
        j->provisional = n > 0;
    }
}
// o stays player 1 at the first L + R of another controller, when it is the taken-over player 1 and the game wants more than one player (the front end: it was just used)
static void pad_join_keep(pad_join *j, const void *o) { if (!j) return; j->keep = o && j->provisional && j->max > 1 && j->player[0] == o ? o : NULL; }
// A controller's L, R, A or B (Switch buttons, DM_BTN_*) going down or up. Returns the player a controller joined on, else -1
static int pad_join_key(pad_join *j, const void *o, uint64_t button, int down) {
    if (!j || j->done == 1 || j->done == -1 || !o) return -1;   // r77
    if (j->max < 1) j->max = 1;
    if (j->max > DM_PLAYERS) j->max = DM_PLAYERS;   // r30: the join loop wrote past player[]
    if (j->min < 0) j->min = 0;   /* r193 (04-7): min corrupto fuera de 0..max (start lo acota, key no): can_end nunca o con cero; r197 (04-1): acotar max despues de min dejaba min>max con max>DM_PLAYERS y can_end nunca */
    if (j->min > j->max) j->min = j->max;
    int s = -1, freek = -1;
    for (int i = 0; i < JOIN_KEYS; i++) { if (j->k[i].o == o) s = i; else if (!j->k[i].o && freek < 0) freek = i; }
    if (s < 0 && (button == DM_BTN_L || button == DM_BTN_R)) { if (!down) return -1; if (freek < 0) return -1; s = freek; j->k[s].o = o; j->k[s].l = j->k[s].r = 0; }   /* r231 (04-3): un up suelto/fuera de orden creaba slot k; 16 llenaban JOIN_KEYS y nadie mas podia unirse */
    if (button == DM_BTN_L) j->k[s].l = down;
    if (button == DM_BTN_R) j->k[s].r = down;
    if ((button == DM_BTN_L || button == DM_BTN_R) && down && j->k[s].l && j->k[s].r && (j->provisional || pad_join_of(j, o) < 0)) {
        if (j->provisional) {   // the first L + R: the numbering starts again from this controller, after a kept player 1
            memset(j->player, 0, sizeof j->player); j->player[0] = j->keep; j->provisional = 0;
            if (j->keep == o) return 0;   // the kept player 1's own L + R
        }
        for (int p = 0; p < j->max; p++) if (!j->player[p]) { j->player[p] = o; return p; }
        return -1;   // every player taken
    }
    if (button == DM_BTN_A && down && pad_join_of(j, o) >= 0) pad_join_finish(j);
    if (button == DM_BTN_B && down && pad_join_of(j, o) == 0) j->done = -1;   // only player 1's controller
    /* r231 (04-3): el slot k quedaba ocupado tras soltar L y R (unido
     * o no): 16 mandos a lo largo de la pantalla agotaban JOIN_KEYS
     * aunque ninguno siguiera pulsando. Con los dos arriba se libera;
     * el siguiente down lo recrea y pad_join_of evita reunirse. */
    if (s >= 0 && (button == DM_BTN_L || button == DM_BTN_R) && !j->k[s].l && !j->k[s].r) j->k[s].o = NULL;
    return -1;
}
// The screen's own button gives o (the on-screen controls) player 1: when it is open, or over the taken-over players, who press L + R to join after it. 0, else -1
static int pad_join_first_free(const pad_join *j, const void *o) { return j && j->max >= 1 && j->done != 1 && j->done != -1 && o && pad_join_of(j, o) < 0 && (!j->player[0] || j->provisional); }   /* r195 (04-10): max corrupto <1 dejaba entrar al jugador 1 sobre el maximo (key ya lo acota) */
static int pad_join_first(pad_join *j, const void *o) {
    if (!pad_join_first_free(j, o)) return -1;
    if (j->provisional) { memset(j->player, 0, sizeof j->player); j->provisional = 0; j->keep = NULL; }
    j->player[0] = o; return 0;
}
static void pad_join_gone(pad_join *j, const void *o) {   // a controller disconnected
    /* r166 (04-1): tras done (OK/cancelado) una desconexion aun
     * quitaba/justificaba jugadores: el resultado ya decidido cambiaba
     * antes de que el front lo leyera (count bajo min con done=1).
     * key/finish/cancel/first ya protegian el estado terminal. */
    if (!j || j->done == 1 || j->done == -1) return;
    if (j->keep == o) j->keep = NULL;
    int p = pad_join_of(j, o); if (p >= 0) { j->player[p] = NULL; pad_join_justify(j); }
    for (int i = 0; i < JOIN_KEYS; i++) if (j->k[i].o == o) j->k[i].o = NULL;
}
static void pad_join_cancel(pad_join *j) { if (j && j->done != 1 && j->done != -1) j->done = -1; }   // r77

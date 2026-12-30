/* Unión de los dos dm_input.h (tanda 21, CI #41): el de Peanuts
 * (peanuts/host, núcleo: companion, pad_raw, motion_sens) y el de
 * nxnative (apple/host: raíles Joy-Con, GL/GR, dm_pad_letters,
 * dm_joy_*, dm_input_hold/peek). Los valores DM_BTN_* 0..15,
 * DM_BTN_SHAKE, DM_STICK_MAX y DM_PLAYERS coinciden en ambos.
 * Antes eran dos archivos con #pragma once y una TU que incluía los
 * dos (pad_switch2_apple.m: switch2_proto.h -> este, y
 * hle_haptics.h de Peanuts -> el suyo) redefinía los 16 enumeradores.
 * Ahora este incluye el de Peanuts y añade solo lo de nxnative,
 * idéntico al original; incluir ambos en cualquier orden es seguro. */
#pragma once
#include <stdint.h>   /* tanda 38 (CI #106): uint8_t/uint64_t propios, sin depender del include de Peanuts */
#include "../../peanuts/host/dm_input.h"
#include <stdatomic.h>
#include <stdlib.h>
enum {
    // Joy-Con rail buttons (NpadButton 24..27). For whole controllers, use RSL/RSR to request SL/SR on the single Joy-Con shown to the game.
    DM_BTN_LSL = 1u << 24, DM_BTN_LSR = 1u << 25, DM_BTN_RSL = 1u << 26, DM_BTN_RSR = 1u << 27,
};
#define DM_BTN_GL    (1ull << 61)   // not an NpadButton: Switch 2 GL back button, assigned via DM_PAD_MAP (input_map.h); never reaches the game's buttons directly
#define DM_BTN_GR    (1ull << 62)   // not an NpadButton: Switch 2 GR back button, assigned via DM_PAD_MAP (input_map.h); never reaches the game's buttons directly
// Face buttons by position (the default): right A, bottom B, top X, left Y, as on a Switch controller, so the game's prompts point at the right place but an Xbox pad's letters
// differ. DM_PAD_LETTERS=1 (the Buttons by letter setting): a pad with an Xbox pad's letters (A bottom, B right, X left, Y top) presses the Switch button of the letter it shows.
// Nintendo's pads have the Switch's letters at the Switch's places and do not change. Cached atomically in one TU (front_adaptador.m: 0 uncached, 1 off, 2 on;
// dm_pad_letters_reset clears it for tests) -- a static inline here gave every TU its own cache, so a reset in one never reached the others.
// dm_face_by_letter turns the buttons of the positions into those of the letters (A and B, X and Y trade places); the non-Nintendo pad readers call it:
// GameController (pad_apple.h), raw HID (pad_hid.h), Steam Controller (pad_steam.h), USB Xbox One GIP (pad_gip.h), and USB Xbox 360 XUSB (pad_xusb.h).
int dm_pad_letters(void);
int dm_pad_labelled_mode(void);   /* r21: 0 por posición, 1 por letra (DM_PAD_LETTERS>0 / DM_PAD_LABELLED=1), 2 DM_PAD_LABELLED=2 (A/B por letra, X/Y por posición) */
void dm_pad_letters_reset(void);
static inline uint64_t dm_face_by_letter(uint64_t m) {
    return (m & ~(uint64_t)(DM_BTN_A | DM_BTN_B | DM_BTN_X | DM_BTN_Y)) |
           ((m & (DM_BTN_A | DM_BTN_X)) << 1) | ((m & (DM_BTN_B | DM_BTN_Y)) >> 1);
}
int dm_players_reported(void);   // the players the game sees: player 1 and each player whose npad it supports, a split pair of Joy-Cons as two (hle_hid.c), as the controller applet counts them (ctrl_prompt.h). Any thread
// Player 1's right stick drives the six-axis sensor while enabled. Changing the mode resets its pose to level.
int dm_stick_motion_enabled(void);
void dm_stick_motion_set(int enabled);
// Joy-Cons as devices of their own (a front end that reads Joy-Cons one by one: Switch 2 Joy-Cons, pad_switch2_apple.m): pad p (the same index as dm_pad_set_player's player) holds a left Joy-Con (sides bit 0), a right one (bit 1) or both;
// sides 0 is a Pro-style pad again. Each Joy-Con reports its own buttons (NpadButton bits, including the rail buttons) and stick, and its own sensor; the pad's merged state of dm_pad_set_player
// stays the fallback for a game that supports no Joy-Con style. The game decides how the Joy-Cons of a pair are used (dual: one npad with two sensors; single: two npads, hle_hid.c)
void dm_joy_attach(int pad, uint32_t sides);   // sides | DM_JOY_2: they are Joy-Con 2s (the Switch 2 styles, the mouse sensor)
#define DM_JOY_2 4u
#define DM_JOY_ALONE 8u   // with one side: the player chose to play that Joy-Con on its own (SL + SR held), so it is a single Joy-Con, not a pair that lost a half
// A Joy-Con's own colours, RGB each: body, buttons, accent (a Joy-Con 2 keeps them in its memory, s2_info_colors); NULL: not known. The game paints its Joy-Con icons with them
// (GetNpadJoyIconDecorationColor, hle_hid.c). Set before the dm_joy_attach that shows the Joy-Con, which forgets those of a side the pad does not hold
void dm_joy_colors(int pad, int side, const uint8_t rgb[9]);
void dm_joy_set(int pad, int side, uint64_t buttons, int32_t sx, int32_t sy);   // side 0 left, 1 right
void dm_motion_set_joy(int pad, int side, const float acc[3], const float rot[3], uint64_t sample_ns);   // like dm_motion_set_hid, for one Joy-Con's sensor
void dm_motion_phone_mode(int mode, int off);   // r115-13: el front publica por partida el modo gyro del telefono releido del env (-1 auto, 0 nunca, 1 siempre; off = DM_MOTION=0); el host ya no se queda con el de la primera partida
void dm_motion_clear_joy(int pad, int side);
// A Joy-Con's mouse sensor (the Joy-Con 2's, on its rail side): the movement since the last report, in sensor counts (x right, y toward the player), and its state (DM_JOYMOUSE_*).
// The game reads it as that Joy-Con's JcmsState ring (hle_hid.c); nothing is reported for a Joy-Con that never calls this
enum { DM_JOYMOUSE_CONNECTED = 1u << 0, DM_JOYMOUSE_ON_SURFACE = 1u << 1 };
void dm_joy_mouse(int pad, int side, int32_t dx, int32_t dy, uint32_t state);
int dm_joy_mouse_wanted(void);   // 1 once the game has set up the mouse sensors or pointer (InitializeJcms / InitializeNmouse): a front end turns a Joy-Con's sensor on only then. Any thread
uint32_t dm_joy_npad(int player, int side);   // the npad id of one Joy-Con of player + 1's pad (side 0 left, 1 right): each half of a split pair has its own npad
uint32_t dm_player_npad(int player);  // the npad id the game reads player p + 1 on: Handheld (0x20) or No1 (0) for player 1, No n (id n - 1) for player n, unless the game swapped npads (SwapNpadAssignment)
// A library applet in front of the game (the offline web page, hle_web.c / web_apple.m): while held, the game reads no buttons and centred sticks on every npad, as an application
// out of focus does, and presses made meanwhile are dropped when the hold ends. dm_input_peek reads what the applet sees: every path ORed (any controller drives it), each stick
// axis the most deflected one, plus the presses since the last peek (a tap between two peeks is reported once). Any thread
void dm_input_hold(int on);
void dm_input_peek(uint64_t *buttons, int32_t axes[4]);
extern void (*dm_pad_hook)(uint64_t now, uint64_t *buttons, int32_t *lx, int32_t *ly, int32_t *rx, int32_t *ry);

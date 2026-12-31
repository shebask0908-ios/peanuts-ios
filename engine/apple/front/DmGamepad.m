// Virtual gamepad (Nintendo button positions), physical controllers and keyboards (GameController), handed to the host through dm_input_set and dm_pad_set_player (hle_hid.c, bit layout in dm_input.h).
//   One unified virtual gamepad layout (Pro Controller style), plus Tap mode in handheld mode, configured in the in-game menu (GameMenu.swift); choices are kept in NSUserDefaults (each game is its own app, so per game); the first launch starts in Tap when the game profile sets pad_layout touch (DM_GAME_PAD_LAYOUT == 2).
//   The menu button starts at the top centre and can be dragged within the safe area (saved per game; dropping near top centre snaps back to default). DM_MENU_BUTTON selects its idle behaviour (startup-only):
//     dim (default) dims to 25% after three idle seconds and brightens when touched; fade hides to 0% after three idle seconds until any touch reveals it (without opening the menu); off hides it completely.
//   Tap (touch): no control but the menu button, every other touch goes to the game's local touch viewport; offered only while the game is in handheld mode, the only one in which it reads the touch screen (Balatro, played by touch).
//   Virtual gamepad: top corners ZL above L (one column), ZR above R likewise, teardrops with the tip toward the screen corner; − and + side by side at the top centre; L3 / R3 (small round keys in the top row, inward of ZL / ZR);
//     the left stick in the bottom-left corner (fixed ring, tilt measured from the ring centre, small dead zone), the D-pad inward of and below the left stick (8-way; when the left stick is hidden in Touch controls, the D-pad moves into the bottom-left thumb spot and expands to match the left stick's size),
//     the A (right) B (bottom) X (top) Y (left) diamond in the bottom-right corner (sliding a finger between keys switches keys), and a right stick that is not drawn (a touch landing in the right third of the screen on no control holds it: centred where it lands, the centre dragged along once the finger passes the stick radius).
//     Left stick, D-pad, Right stick and L3 / R3 are all on by default and individually toggleable in the in-game Touch controls menu.
//   Touch-down ownership: the menu button where it is nearer than a locked key (a view of its own, DmMenuButton), locked keys next (shoulders, − / +, L3 / R3), then whichever of the diamond, the D-pad and the left stick has the smallest distance / grab radius (the left stick's grab circle borders the D-pad),
//     then the right stick for a touch in the right third.
//   Everything hugs the edges and corners to leave the picture room; controls sit over the picture, one CAShapeLayer each: a press only swaps the fill, a stick only moves its knob, nothing redraws the whole screen.
//   Touches no control takes (outside the right third while the right stick is on) go to the game's touch screen when DmLayout assigns a local game viewport (pushGame; Super Mario Galaxy's pointer in handheld mode).
//   The virtual gamepad (all but the menu button) hides while a physical controller is connected, and after a mapped physical keyboard key press until a direct screen touch or keyboard disconnect; unclaimed touches go to the game only when a local game viewport exists. Physical controllers keep every button (D-pad and right stick included) and map by position: bottom = B, right = A, left = Y, top = X (same positions as on a Switch controller); a Nintendo pad maps by its labels (pad_apple.h).
//   Physical keyboards (GCKeyboard) use the Mac key map (front_mac.m): WASD left stick, arrow keys D-pad (with Shift held: right stick), J=A K=B U=X I=Y, F/G stick presses, Q/E/Z/C = L/R/ZL/ZR, Return=+ Tab=−, [ / ] = SL/SR on a single Joy-Con, Space=shake.
//   Each physical controller is a player of its own (local co-op), as on the Mac: the first one connected is player 1, together with the touch gamepad and physical keyboard, the next player 2, and so on up to 8; see "Physical controllers" below.
//   Shaking the phone shakes the controller (DM_BTN_SHAKE: its six-axis sensor, hle_hid.c), whichever controls are in use; see "Shaking the phone" below.
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import <CoreMotion/CoreMotion.h>
#import <CoreText/CoreText.h>
#include <pthread.h>
#include "dm.h"
#include "dm_input.h"
#include "stick_deadzone.h"
#include "front.h"
#include <game_profile.h>
#include "haptics_apple.h"
#include "motion_apple.h"
#include "motion_fusion.h"
#include "pad_apple.h"
#include "pad_slots.h"
#include "input_map.h"
#include "ctrl_prompt.h"
#include "pad_switch2_apple.h"
#include <stdatomic.h>
#import "DmLayout.h"
#import "DmGameMenu.h"

enum { B_A = 0, B_B, B_X, B_Y, B_LS, B_RS, B_L, B_R, B_ZL, B_ZR, B_PLUS, B_MINUS, B_LEFT, B_UP, B_RIGHT, B_DOWN, B_N };
enum { C_NONE = 0, C_STICK, C_DPAD, C_FACE, C_BTN, C_GAME, C_OUTSIDE };   // which control a touch holds; C_GAME: none, the touch goes to the game's touch screen (finger slot << 8); C_OUTSIDE: none, it landed beside the picture and goes to the game once it slides in

/* r120-17: env_nonzero (r110-11) ya no se usa: los
 * interruptores 0/1 pasan por env_01 (tras
 * nombre_log). */
/* r118-15/16/17: nombres y valores de env viajaban
 * crudos al log (un salto/ESC en DM_MOTION, en el
 * vendorName de un mando o en un elemento Joy-Con
 * inyectaba lineas/ANSI, gemelo de r117-14 en el
 * spec). Copia saneada acotada; thread-local porque
 * pad_name devuelve const char* para el slot/log. */
static const char *nombre_log(const char *s) {
    static _Thread_local char buf[96];
    if (!s) s = "?";
    /* r119-15: el UTF-8 invalido de un env (env.txt en
     * otra codificacion) viajaba tal cual y el log
     * quedaba no UTF-8, gemelo de r118-18 en cp_text.
     * Byte invalido a '?'; secuencia valida intacta y
     * sin partirla al cortar (r118-12). */
    size_t i = 0, o = 0;
    while (s[i] && o + 1 < sizeof buf) {
        unsigned char c = (unsigned char)s[i];
        if (c < 0x80) {
            buf[o++] = c < 0x20 || c == 0x7f ? ' ' : (char)c;
            i++;
            continue;
        }
        /* r144 (01-1): F5..FF caia en la rama de 4 bytes y
         * F8/FC con continuaciones pasaba el rango (c&7
         * pequeno): log no UTF-8, gemelo de env_log r137. */
        size_t want = c >= 0xF0 ? (c <= 0xF4 ? 4 : 0)
                    : c >= 0xE0 ? 3 : c >= 0xC2 ? 2 : 0;
        int ok = want && o + want < sizeof buf;
        for (size_t j = 1; ok && j < want; j++)
            ok = ((unsigned char)s[i + j] & 0xC0) == 0x80;
        if (ok && want == 3) {
            unsigned v = ((c & 0x0F) << 12)
                | (((unsigned char)s[i + 1] & 0x3F) << 6)
                | ((unsigned char)s[i + 2] & 0x3F);
            ok = v >= 0x800 && !(v >= 0xD800 && v <= 0xDFFF);
        }
        if (ok && want == 4) {
            unsigned v = ((c & 0x07) << 18)
                | (((unsigned char)s[i + 1] & 0x3F) << 12)
                | (((unsigned char)s[i + 2] & 0x3F) << 6)
                | ((unsigned char)s[i + 3] & 0x3F);
            ok = v >= 0x10000 && v <= 0x10FFFF;
        }
        if (!ok) {
            if (want && o + want >= sizeof buf
                    && s[i + 1]) break;  /* no partir al cortar */
            buf[o++] = '?'; i++;
        } else {
            for (size_t j = 0; j < want; j++) buf[o++] = s[i++];
        }
    }
    buf[o] = 0;
    return buf;
}
static NSString *nombre_log_ns(NSString *s) {
    /* Como nombre_log pero con sitio para las listas
     * de elementos de joy_describe (su proposito es
     * nombrarlos): 512, controles a espacio. */
    /* r147 (01-2): UTF8String convertia el NSString entero
     * (vendor/categoria/nombre de un periferico artesanal de
     * megabytes) para copiar 512 bytes; recortar antes, sin
     * partir caracteres compuestos. 512 unidades UTF-16 ya
     * llenan los 512 bytes de salida en el peor caso. */
    if (s.length > 512)
        s = [s substringToIndex:[s rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 512)].length];
    const char *c = s.UTF8String ?: "?";
    char buf[513];
    size_t i = 0;
    for (; i + 1 < sizeof buf; i++) {   /* r177 (01-3): c[i] en la condicion y tres veces en el cuerpo, por caracter */
        char ch = c[i]; if (!ch) break;
        buf[i] = (unsigned char)ch < 0x20 || (unsigned char)ch == 0x7f ? ' ' : ch;
    }
    size_t k = i;
    while (k > 0 && i - k < 3
           && ((unsigned char)buf[k - 1] & 0xC0) == 0x80) k--;
    if (k > 0 && ((unsigned char)buf[k - 1] & 0xC0) == 0xC0) {
        unsigned char lead = (unsigned char)buf[k - 1];
        size_t want = lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : 2;
        if (i - (k - 1) < want) i = k - 1;
    }
    buf[i] = 0;
    return @(buf);
}
/* r146 (01-5): nombres/listas de elementos Joy-Con enormes se
 * ordenaban, unian y retenian enteros para un log que
 * nombre_log_ns recorta a 512, y joy_log_first_presses recorria
 * el diccionario entero en cada poll de 120 Hz. Un Joy-Con real
 * tiene decenas de elementos; pasado eso es artesanal. */
static NSString *joy_nombre_corto(NSString *s) {
    if (!s) return @"?";
    if (s.length <= 128) return s;
    return [s substringToIndex:[s rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 128)].length];
}
static NSString *joy_lista_log(NSDictionary *d) {
    NSUInteger d_n = d.count;   /* r165 (01-1): count dos veces y out.length tres por nombre */
    if (d_n > 64) return @"...";
    NSMutableString *out = [NSMutableString string];
    /* r156 (01-5): se ordenaban los nombres enteros (artesanal de
     * megabytes) para un log de 512, y una clave no-NSString
     * comparaba contra NSString antes del chequeo de tipo. Recortar
     * a 512 antes de ordenar no cambia lo visible: pasado eso la
     * salida ya se corta. */
    NSMutableArray *names = [NSMutableArray arrayWithCapacity:d_n];   /* r165 (01-1) */
    for (id key in d) {
        NSString *n = [key isKindOfClass:[NSString class]] ? key : @"?";
        if (n.length > 512)
            n = [n substringToIndex:[n rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 512)].length];
        [names addObject:n];
    }
    NSUInteger out_len = 0;   /* r165 (01-1): la longitud llevada, sin pedirla por nombre */
    for (NSString *name in [names sortedArrayUsingSelector:@selector(compare:)]) {
        if (out_len >= 512) break;   /* r177 (01-4): el separador se anadia antes de la cota y la salida pasaba de 512 para tirarse al recortar */
        if (out_len) { [out appendString:@", "]; out_len += 2; if (out_len >= 512) break; }
        NSUInteger room = 512 - out_len;
        NSString *n = name;
        NSUInteger n_len = n.length;   /* r167 (01-7): length en el recorte y otra vez al sumar */
        if (n_len > room) {
            NSRange corta = [n rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, room)];
            n = [n substringToIndex:corta.length]; n_len = corta.length;
        }
        [out appendString:n]; out_len += n_len;
    }
    return out;
}
/* r120-17: DM_PAD_MERGE/PRESS_TO_JOIN basura caia a
 * env_nonzero en silencio («basura» apagaba, «2»/
 * «1abc» encendia). Solo 0/1; lo demas, defecto
 * (apagado) y [RED] saneado, clase r108-15. */
/* r139 (01-1): recorte de espacios/CRLF de env.txt como
 * front_env_01 (front_ios.m); " 1"/"1 " caian a apagado
 * con [RED] y solo-espacios no es no puesto. */
static const char *env_recortado(const char *e, size_t *n) {
    if (!e) { *n = 0; return NULL; }
    /* r145 (01-1): un env artesanal enorme (megabytes de espacios o
     * de basura) se recorria entero con strlen en cada lector; los
     * valores del front no llegan a 256. Pasado eso, longitud
     * centinela mayor que cualquier valor valido: env_01/env_es lo
     * rechazan y el recorte de cola no se hace. */
    size_t total = strnlen(e, 257);   /* r177 (01-5): tras la cota, strlen reescaneaba el valor entero; el total ya medido menos la cabeza es el largo */
    if (total > 256) { *n = 257; return e; }
    size_t head = 0;
    while (e[head] == ' ' || e[head] == '\t' || e[head] == '\r' || e[head] == '\n') head++;   /* r143 (01-3): CRLF de cabeza */
    e += head;
    size_t len = total - head;   /* r177 (01-5) */
    while (len && (e[len - 1] == ' ' || e[len - 1] == '\t'
                   || e[len - 1] == '\r' || e[len - 1] == '\n')) len--;
    *n = len;
    return e;
}
/* r165 (01-2): comparar contra el recorte ya hecho; env_es
 * recortaba (strnlen + blancos) en cada comparacion y los
 * lectores comparan el mismo valor contra 0/1/auto/off... */
static int env_es_recortado(const char *t, size_t n, const char *v) {
    /* r179 (01-1): strlen(v) escaneaba la palabra entera antes de
     * comparar; si los n primeros casan, v mide al menos n (en t no
     * hay NUL dentro de n, es el recorte medido) y v[n] es seguro:
     * la igualdad es strncmp a cero y terminador justo ahi. */
    return t && !strncmp(t, v, n) && !v[n];
}
static int env_es(const char *e, const char *v) {
    size_t n; const char *t = env_recortado(e, &n);
    return env_es_recortado(t, n, v);
}
static int env_01(const char *nombre, const char *e) {
    size_t n; const char *t = env_recortado(e, &n);
    if (!t || !n) return 0;
    if (n == 1) { if (t[0] == '0') return 0; if (t[0] == '1') return 1; }   /* r188 (01-4): n == 1 comparado para el 0 y otra vez para el 1 */
    LOG("[RED] front end: %s=%s no es 0/1; queda apagado",
        nombre, nombre_log(e));
    return 0;
}
static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static uint64_t g_touch_btn, g_shake_btn, g_kbd_btn;
static int g_kbd_w, g_kbd_a, g_kbd_s, g_kbd_d;
static int g_kbd_rl, g_kbd_ru, g_kbd_rr, g_kbd_rd;   // arrow keys pressed with Shift held: right stick (released as right stick regardless of Shift state)
static int32_t g_touch_lx, g_touch_ly, g_touch_rx, g_touch_ry;
// The saved touch layout drawn by the Swift app over this view
// (ControlesTactiles.swift MandoTactilEnJuegoView, the editor's
// disposition): its own source in publish(), because dm_input_set
// is one slot and a second writer would overwrite the keyboard /
// shake state (and be overwritten by it). While it is active
// (dm_touch_ext_active) this view's fixed virtual pad and gear
// hide and unclaimed touches go to the game's touch screen, as
// with a physical controller; keyboard, shake, physical pads and
// the game touch screen keep working exactly as before.
static uint64_t g_ext_btn;
static int32_t g_ext_lx, g_ext_ly, g_ext_rx, g_ext_ry;
// r108-11: el prompt de mandos y las alertas bloqueantes
// tienen la entrada; publish() no lo sabia y el shake / el
// overlay Swift (turbo/macro con temporizador) seguian
// publicando con la tarjeta arriba. Estado conservado,
// salida a cero; al soltar se republica lo que siga puesto.
static _Atomic int g_prompt_bloquea;
static _Atomic int g_alerta_bloquea;   // contador: alertas solapadas
static int entrada_bloqueada(void) {
    return atomic_load(&g_prompt_bloquea)
        || atomic_load(&g_alerta_bloquea) > 0;
}
static void publish(void);
static void pads_reread(void);   // r109-12, definido abajo
static void game_touch_republish(void);   // r114-11, definido abajo
void dm_gamepad_block_input(int on) {   // alerta arriba/abajo (front_ios.m)
    if (on) {
        atomic_fetch_add(&g_alerta_bloquea, 1);
        dm_touch_set(NULL, 0);   // r112-13: la pantalla tactil del juego tambien se suelta
    }
    else {
        int v = atomic_load(&g_alerta_bloquea);
        while (v > 0 && !atomic_compare_exchange_weak(
                   &g_alerta_bloquea, &v, v - 1)) { }
        /* r109-12: al soltar la ultima alerta, releer los
         * mandos fisicos como al cerrar el prompt: lo que
         * sigan manteniendo no republica solo (sin cambio
         * no hay handler) y quedaba soltado para siempre. */
        if (v == 1) {
            /* r161 (01-6): un bloque por liberacion de la ultima
             * alerta; si las alertas parpadeaban con main ocupado
             * se encolaban sin cota, y pads_reread/republish leen
             * el estado vigente al correr: un solo bloque pendiente
             * relee lo mismo (las puertas de alerta viven dentro). */
            static _Atomic int reread_pending;
            if (!atomic_load(&reread_pending) && !atomic_exchange(&reread_pending, 1))
                dispatch_async(dispatch_get_main_queue(),
                               ^{ atomic_store(&reread_pending, 0);
                                  pads_reread();
                                  game_touch_republish(); });
        }
    }
    publish();
}
static void prompt_bloquea_set(int on) {
    /* r155 (01-3): cp_poll en idle lo llama por reporte de mando
     * y el exchange era un RMW por reporte aunque ya estuviera
     * a 0; si ya vale on no hay nada que publicar. */
    if (atomic_load(&g_prompt_bloquea) == on) return;
    if (atomic_exchange(&g_prompt_bloquea, on) != on) {
        publish();
        /* r114-11: pushGame se gatea con alerta/prompt
         * (r112-13) y el estado _game se conserva, pero al
         * caer la tarjeta nadie republicaba la pantalla
         * tactil del juego: un dedo que seguia puesto
         * quedaba soltado hasta moverse (gemelo tactil de
         * r113-11 con mandos). */
        if (!on) game_touch_republish();
    }
}
static int32_t axis_clamp(int32_t v) { return v > DM_STICK_MAX ? DM_STICK_MAX : v < -DM_STICK_MAX ? -DM_STICK_MAX : v; }
/* r153 (01-1): publish() reenviaba la misma tupla a dm_input_set
 * en cada llamada (kbdReread publica por tecla, dm_touch_ext_set
 * con los mismos valores, recompute sin cambio): dm_input_set
 * solo lo escribe publish (hle_hid.c es su unico destino), asi
 * que recordar la ultima tupla bajo g_mu y saltar la repetida
 * no cambia el estado del host. */
static uint64_t g_pub_btn; static int32_t g_pub_axes[4]; static int g_pub_valid;
static void publish_locked(uint64_t btn, int32_t lx, int32_t ly, int32_t rx, int32_t ry) {   // g_mu tomado
    if (g_pub_valid && btn == g_pub_btn && lx == g_pub_axes[0] && ly == g_pub_axes[1] && rx == g_pub_axes[2] && ry == g_pub_axes[3]) return;
    g_pub_valid = 1; g_pub_btn = btn; g_pub_axes[0] = lx; g_pub_axes[1] = ly; g_pub_axes[2] = rx; g_pub_axes[3] = ry;
    dm_input_set(btn, lx, ly, rx, ry);
}
static void publish(void) {   // touch gamepad, saved-layout overlay, physical keyboard and shake; the host ORs them with player 1's controller and takes whichever stick is deflected more (hle_hid.c)
    pthread_mutex_lock(&g_mu);
    if (entrada_bloqueada()) {   // r108-11
        publish_locked(0, 0, 0, 0, 0);
        pthread_mutex_unlock(&g_mu);
        return;
    }
    int32_t klx = (g_kbd_d - g_kbd_a) * DM_STICK_MAX, kly = (g_kbd_w - g_kbd_s) * DM_STICK_MAX;
    int32_t krx = (g_kbd_rr - g_kbd_rl) * DM_STICK_MAX, kry = (g_kbd_ru - g_kbd_rd) * DM_STICK_MAX;
    // r102: la fuente se elige por stick entero (mayor magnitud),
    // no por eje: mezclar X de una fuente con Y de otra creaba una
    // diagonal fantasma que ninguna fuente estaba pidiendo.
    // r107-13: prioridad declarada. La diagonal de teclado vale
    // 2*MAX^2 (ambos ejes a tope, como input_map.h del original)
    // y gana a cualquier inclinacion tactil/overlay; en empate
    // a un eje gana el tactil frente a teclado, y el overlay
    // dibujado frente al tactil fijo (antes el empate a tope
    // dejaba el stick dibujado sin ser el que leia el juego).
    int32_t lx = g_touch_lx, ly = g_touch_ly, rx = g_touch_rx, ry = g_touch_ry;
    /* r177 (01-1): sin teclas ni overlay (lo normal) las cuatro
     * magnitudes de teclado/overlay se calculaban igual por
     * publicacion; a cero nunca ganan (ml/mr >= 0 y el overlay
     * exige > 0), asi que solo se calculan si hay eje. */
    int32_t elx = g_ext_lx, ely = g_ext_ly;   /* r172 (01-1): ejes ext leidos en la magnitud y otra vez al asignar */
    /* r178 (01-1): sin teclado ni overlay rival (lo normal) la
     * magnitud tactil se calculaba igual por publicacion y nadie
     * la leia; solo si hay rival que pueda ganar el stick. */
    int kbd_l = klx || kly, ext_l = elx || ely;   /* r188 (01-1): residual de r177/r178 (01-1), el rival de cada stick se re-comprobaba en la magnitud y en su rama, por publicacion */
    int64_t ml = kbd_l || ext_l ? (int64_t)lx * lx + (int64_t)ly * ly : 0;
    if (kbd_l) { int64_t mkl = (int64_t)klx * klx + (int64_t)kly * kly;
        if (mkl > ml) { lx = klx; ly = kly; ml = mkl; } }
    if (ext_l) { int64_t mel = (int64_t)elx * elx + (int64_t)ely * ely;
        if (mel >= ml) { lx = elx; ly = ely; } }   /* r177 (01-1): mel > 0 ya lo da el eje */
    int32_t erx = g_ext_rx, ery = g_ext_ry;   /* r172 (01-1) */
    int kbd_r = krx || kry, ext_r = erx || ery;   /* r188 (01-1): idem stick derecho */
    int64_t mr = kbd_r || ext_r ? (int64_t)rx * rx + (int64_t)ry * ry : 0;   /* r178 (01-1): idem stick derecho */
    if (kbd_r) { int64_t mkr = (int64_t)krx * krx + (int64_t)kry * kry;
        if (mkr > mr) { rx = krx; ry = kry; mr = mkr; } }
    if (ext_r) { int64_t mer = (int64_t)erx * erx + (int64_t)ery * ery;
        if (mer >= mr) { rx = erx; ry = ery; } }   /* r177 (01-1) */
    publish_locked(g_touch_btn | g_ext_btn | g_shake_btn | g_kbd_btn,
                   lx, ly, rx, ry);   /* r153 (01-1) */
    pthread_mutex_unlock(&g_mu);
}
void dm_touch_ext_set(uint64_t buttons, int32_t lx, int32_t ly, int32_t rx, int32_t ry) {
    lx = axis_clamp(lx); ly = axis_clamp(ly); rx = axis_clamp(rx); ry = axis_clamp(ry);
    pthread_mutex_lock(&g_mu);
    /* r156 (01-9): la misma tupla (turbo/macro del overlay por
     * temporizador) reescribia el estado y republicaba con un
     * segundo lock; publish ya dedupaba la salida (r153 (01-1)),
     * pero el trabajo por llamada seguia. Sin cambio de ext no
     * hay nada nuevo que publicar: los bloqueos publican solos. */
    if (g_ext_btn == buttons && g_ext_lx == lx && g_ext_ly == ly && g_ext_rx == rx && g_ext_ry == ry) {
        pthread_mutex_unlock(&g_mu);
        return;
    }
    g_ext_btn = buttons;
    g_ext_lx = lx; g_ext_ly = ly;
    g_ext_rx = rx; g_ext_ry = ry;
    pthread_mutex_unlock(&g_mu);
    publish();
}
static BOOL ext_clear_locked(void) {   // g_mu held
    BOOL had = g_ext_btn || g_ext_lx || g_ext_ly || g_ext_rx || g_ext_ry;
    g_ext_btn = 0; g_ext_lx = g_ext_ly = g_ext_rx = g_ext_ry = 0;
    return had;
}
static void ext_clear(void) {   // nothing the saved-layout overlay held stays pressed
    pthread_mutex_lock(&g_mu);
    BOOL had = ext_clear_locked();
    pthread_mutex_unlock(&g_mu);
    if (had) publish();
}

// ---- Physical keyboard (GCKeyboard, Mac key map from front_mac.m) ----
static uint64_t kbd_button(GCKeyCode code) {
    if (code == GCKeyCodeKeyJ) return DM_BTN_A;
    if (code == GCKeyCodeKeyK) return DM_BTN_B;
    if (code == GCKeyCodeKeyU) return DM_BTN_X;
    if (code == GCKeyCodeKeyI) return DM_BTN_Y;
    if (code == GCKeyCodeKeyF) return DM_BTN_LS;
    if (code == GCKeyCodeKeyG) return DM_BTN_RS;
    if (code == GCKeyCodeKeyQ) return DM_BTN_L;
    if (code == GCKeyCodeKeyE) return DM_BTN_R;
    if (code == GCKeyCodeKeyZ) return DM_BTN_ZL;
    if (code == GCKeyCodeKeyC) return DM_BTN_ZR;
    if (code == GCKeyCodeReturnOrEnter) return DM_BTN_PLUS;
    if (code == GCKeyCodeTab) return DM_BTN_MINUS;
    if (code == GCKeyCodeLeftArrow) return DM_BTN_LEFT;
    if (code == GCKeyCodeUpArrow) return DM_BTN_UP;
    if (code == GCKeyCodeRightArrow) return DM_BTN_RIGHT;
    if (code == GCKeyCodeDownArrow) return DM_BTN_DOWN;
    if (code == GCKeyCodeOpenBracket) return DM_BTN_RSL;
    if (code == GCKeyCodeCloseBracket) return DM_BTN_RSR;
    if (code == GCKeyCodeSpacebar) return DM_BTN_SHAKE;
    return 0;
}
static int *kbd_rstick_axis(GCKeyCode code) {
    if (code == GCKeyCodeLeftArrow) return &g_kbd_rl;
    if (code == GCKeyCodeUpArrow) return &g_kbd_ru;
    if (code == GCKeyCodeRightArrow) return &g_kbd_rr;
    if (code == GCKeyCodeDownArrow) return &g_kbd_rd;
    return NULL;
}
static BOOL kbd_key(GCKeyCode code, BOOL pressed, BOOL shift) {
    int down = pressed ? 1 : 0;
    /* r157 (01-5): kbdReread relee las 23 teclas y cada una
     * republicaba (segundo lock de publish) aunque su estado ya
     * fuera ese; publish dedupaba la salida, no el trabajo.
     * r178 (01-3): WASD escaneaba antes las cadenas enteras de
     * kbd_button (19) y kbd_rstick_axis (4) para nada, por tecla
     * y por kbdReread; boton/eje solo si no es WASD. */
    pthread_mutex_lock(&g_mu);
    /* r175 (01-1): los ocho ejes se empaquetaban dos veces (antes y
     * despues) por tecla y por kbdReread; solo el eje/boton que esta
     * tecla toca puede cambiar, y eso es el cambio. */
    int cambio = 0; uint64_t button = 0; int *rs = NULL;
    if (code == GCKeyCodeKeyW) { cambio = g_kbd_w != down; g_kbd_w = down; }
    else if (code == GCKeyCodeKeyA) { cambio = g_kbd_a != down; g_kbd_a = down; }
    else if (code == GCKeyCodeKeyS) { cambio = g_kbd_s != down; g_kbd_s = down; }
    else if (code == GCKeyCodeKeyD) { cambio = g_kbd_d != down; g_kbd_d = down; }
    else if ((rs = kbd_rstick_axis(code)) != NULL) {
        button = kbd_button(code);
        uint64_t btn0 = g_kbd_btn; int rs0 = *rs;
        // Shift + arrow drives the right stick; releasing an arrow clears both right stick and D-pad so modifier transitions never leave either stuck.
        uint64_t btn = down && !shift ? btn0 | button : btn0 & ~button;   /* r188 (01-2): g_kbd_btn releido al aplicar y otra vez al detectar el cambio, por tecla */
        *rs = down && shift ? 1 : 0; g_kbd_btn = btn;
        cambio = btn0 != btn || rs0 != *rs;   /* r175 (01-1) */
    } else if ((button = kbd_button(code)) != 0) {   /* r178 (01-3) */
        uint64_t btn0 = g_kbd_btn;
        uint64_t btn = down ? btn0 | button : btn0 & ~button;   /* r188 (01-2) */
        g_kbd_btn = btn;
        cambio = btn0 != btn;   /* r175 (01-1) */
    } else {
        pthread_mutex_unlock(&g_mu);
        return NO;
    }
    pthread_mutex_unlock(&g_mu);
    if (cambio) publish();
    return YES;
}
static BOOL kbd_clear_locked(void) {
    BOOL had = g_kbd_btn || g_kbd_w || g_kbd_a || g_kbd_s || g_kbd_d || g_kbd_rl || g_kbd_ru || g_kbd_rr || g_kbd_rd;
    g_kbd_btn = 0;
    g_kbd_w = g_kbd_a = g_kbd_s = g_kbd_d = 0;
    g_kbd_rl = g_kbd_ru = g_kbd_rr = g_kbd_rd = 0;
    return had;
}
static void kbd_reset(void) {
    pthread_mutex_lock(&g_mu);
    BOOL had = kbd_clear_locked();
    pthread_mutex_unlock(&g_mu);
    if (had) publish();
}

// ---- Shaking the phone ----
// The accelerometer at 60 Hz (no gyroscope, no permission prompt): gravity is followed by a slow low-pass (about 0.8 s), and a sample whose acceleration beyond it exceeds DM_SHAKE_G
// (1.5 G by default; Documents/env.txt overrides) is a hit. The controller is shaken until 120 ms after the last hit: a flick is one shake (the host finishes it as a whole cycle)
// and shaking on keeps it going. Holding the phone and pressing the screen stays far below the threshold. Each detected shake is logged with its peak
static CMMotionManager *g_motion;
// r106: al resignar activa las muestras se pausan; un shake
// en curso quedaba puesto en publish() hasta la primera
// muestra tras volver. Se suelta al resignar.
// r107-12: el handler corre en su cola; una muestra ya
// encolada podia republicar tras el clear. La bandera se
// apaga antes de limpiar y el handler la consulta bajo
// g_mu (si el handler ya tenia el mutex, el clear va
// despues y gana; si no, ve la bandera apagada).
static _Atomic int g_shake_activo = 1;
/* r263 (01-2): nivel de inactividad del mando (resign, fondo
 * o pausa del panel, vía dm_gamepad_inactive/active). El
 * observer de DidBecomeActive reactivaba el shake sin
 * mirarlo y, si llegaba tras reaplicar la pausa, el shake
 * publicaba en plena pausa. */
static _Atomic int g_pad_inactivo;
/* r117-15: el low-pass de gravedad y last/peak vivian
 * en el handler sin reset al resignar: tras un rato en
 * fondo con el telefono girado, la primera muestra
 * comparaba contra la gravedad vieja y podia disparar
 * un shake falso al volver (y loguear el peak viejo).
 * Generacion que shake_clear/inactive suben; el
 * handler reinicia init/last/peak al verla cambiar. */
static _Atomic int g_shake_gen;
static void shake_clear(void) {
    atomic_store(&g_shake_activo, 0);
    atomic_fetch_add(&g_shake_gen, 1);   // r117-15
    pthread_mutex_lock(&g_mu);
    BOOL changed = g_shake_btn != 0;
    g_shake_btn = 0;
    pthread_mutex_unlock(&g_mu);
    if (changed) publish();
}
static _Atomic float g_shake_thr = 1.5f;   // r108-13: releido por partida
static double shake_thr_env(void) {
    const char *e = getenv("DM_SHAKE_G");
    /* r140 (01-2): recorte env.txt; "2 " / " 2" caian a
     * defecto con [RED]. El interior sigue estricto. */
    size_t en; const char *et = env_recortado(e, &en);
    if (!et || !en) return 1.5;
    if (en >= 32) {   /* r109-16: truncado aceptaba basura */
        LOG("[RED] front end: DM_SHAKE_G demasiado largo; queda 1.50 G");
        return 1.5;
    }
    char buf[32]; memcpy(buf, et, en); buf[en] = 0;   /* r177 (01-10): formatear el recorte ya acotado (en < 32) y escanear dos veces buscando punto/coma; copia y un escaneo, coma decimal como antes */
    { char *cm = NULL; int punto = 0;
      for (size_t i = 0; i < en; i++) { if (buf[i] == '.') punto = 1; else if (buf[i] == ',' && !cm) cm = buf + i; }
      if (!punto && cm) *cm = '.'; }
    char *end = NULL; double v = strtod(buf, &end);
    /* r105+r108-15: fuera de [0.05,20] G o con basura («2abc»
     * se aceptaba como 2) es un env roto: defecto y [RED].
     * r123-12: strtod tambien aceptaba hex («0x1p4» = 16)
     * y blanco inicial, la clase que r122-14 cerro en
     * haptics; forma decimal estricta aqui tambien
     * (tras el recorte de r140 el blanco de borde ya
     * no llega; el interior sigue rechazado). */
    const char *ini = buf[0] == '+' || buf[0] == '-' ? buf + 1 : buf;
    if (ini[0] == ' ' || ini[0] == '\t' || ini[0] == '\v'
            || ini[0] == '\f' || ini[0] == '\r' || ini[0] == '\n'
            || (ini[0] == '0' && (ini[1] == 'x' || ini[1] == 'X'))
            || end == buf || !end || *end || !isfinite(v)
            || v < 0.05 || v > 20) {
        LOG("[RED] front end: DM_SHAKE_G=%s no es un umbral en [0.05,20] G; queda 1.50 G", nombre_log(e));  // r118-15
        return 1.5;
    }
    return v;
}
static _Atomic int g_accel_on;   // r114-16: handler ya arrancado; r115-12: atomico, el handler lo apaga
/* r231 (01-2): cada arranque crea cola y handler nuevos; una
 * operacion ya encolada del handler viejo podia correr tras el
 * rearranque de otra partida y su error apagaba/paraba el sensor
 * nuevo (exchange + stop sin identidad). Generacion por arranque,
 * capturada por el handler, y las transiciones arranque/error
 * bajo un mutex para que stop y start no se crucen. */
static _Atomic uint64_t g_accel_gen;
static pthread_mutex_t g_accel_mu = PTHREAD_MUTEX_INITIALIZER;
static void motion_start(void) {
    if (g_motion && atomic_load(&g_accel_on)) {   // r108-13: otra partida, env reaplicado
        /* r265 (01-5): la siembra de r263 (01-2) quedaba tras
         * este retorno: vista nueva con el handler ya en marcha
         * heredaba shake e intervalo de la partida anterior
         * (apagado tras resignar o a 1 s tras inactivar) hasta
         * el proximo cambio de foco. Sembrar aqui tambien. */
        int activo = UIApplication.sharedApplication.applicationState
                == UIApplicationStateActive
            && !atomic_load(&g_pad_inactivo);
        atomic_store(&g_shake_activo, activo);
        g_motion.accelerometerUpdateInterval = activo ? 1.0 / 60 : 1.0;
        float thr = (float)shake_thr_env(); atomic_store(&g_shake_thr, thr);   /* r172 (01-2): el umbral guardado se releia para el log */
        LOG("front end: shaking the phone shakes the controller (threshold %.2f G)", (double)thr);
        return;
    }
    /* r114-16: si en la primera partida no habia
     * acelerometro, g_motion quedaba creado y las
     * siguientes partidas solo reaplicaban el umbral: el
     * shake moria para siempre sin reintentar el sensor. */
    if (!g_motion) g_motion = [CMMotionManager new];
    /* r263 (01-2): el nivel se siembra en cada arranque del
     * handler, no solo al crear el gestor: tras parar la
     * partida anterior quedaba el de entonces y una ventana
     * nacida en fondo/inactiva o con pausa puesta muestreaba
     * shake hasta el próximo cambio de foco. */
    int activo = UIApplication.sharedApplication.applicationState
            == UIApplicationStateActive
        && !atomic_load(&g_pad_inactivo);
    atomic_store(&g_shake_activo, activo);
    if (!g_motion.accelerometerAvailable) { LOG("front end: no accelerometer, shaking the phone does nothing"); return; }
    float thr = (float)shake_thr_env(); atomic_store(&g_shake_thr, thr);   /* r172 (01-2) */
    LOG("front end: shaking the phone shakes the controller (threshold %.2f G)", (double)thr);
    /* r266 (01-2): el arranque fresco ponia 60 Hz aunque la
     * ventana naciera inactiva o con pausa puesta; el handler
     * descartaba por g_shake_activo pero el sensor muestreaba
     * hasta el proximo cambio de foco. Como el retorno
     * anticipado de r265 (01-5): intervalo segun el nivel. */
    g_motion.accelerometerUpdateInterval = activo ? 1.0 / 60 : 1.0;
    NSOperationQueue *q = [NSOperationQueue new]; q.maxConcurrentOperationCount = 1;
    __block double gx = 0, gy = 0, gz = 0, last = -1, peak = 0; __block BOOL init = NO;
    __block int seen_gen = atomic_load(&g_shake_gen);   // r117-15
    /* r160 (01-2): el ultimo want era static: tras un error del
     * acelerometro (que limpia g_shake_btn sin subir la
     * generacion) el handler nuevo heredaba la clave y, si el
     * shake seguia, no reaplicaba el boton. Por handler. */
    __block uint64_t last_want = 0; __block int last_activo = 0, last_gen = 0, last_valid = 0;
    /* r115-12: puesto antes de arrancar; el handler
     * puede correr antes de que start... retorne y el
     * exchange de error debe verlo puesto.
     * r231 (01-2): generacion y arranque bajo g_accel_mu. */
    pthread_mutex_lock(&g_accel_mu);
    uint64_t accel_gen = atomic_fetch_add(&g_accel_gen, 1) + 1;
    atomic_store(&g_accel_on, 1);
    [g_motion startAccelerometerUpdatesToQueue:q withHandler:^(CMAccelerometerData *d, NSError *err) {
        if (accel_gen != atomic_load(&g_accel_gen)) return;   /* r231 (01-2): handler de un arranque anterior */
        if (err && !d) {
            /* r115-12: error permanente sin datos: antes
             * se ignoraba y g_accel_on quedaba puesto,
             * el shake moria en silencio para todo el
             * proceso. Registrar una vez, parar y dejar
             * que la siguiente partida reintente.
             * r231 (01-2): reclamar y parar bajo el mutex;
             * fuera, el rearranque (main, al ver on=0)
             * arrancaba y este stop paraba el sensor nuevo. */
            pthread_mutex_lock(&g_accel_mu);
            int vigente = accel_gen == atomic_load(&g_accel_gen)
                && atomic_exchange(&g_accel_on, 0);
            if (vigente) [g_motion stopAccelerometerUpdates];
            pthread_mutex_unlock(&g_accel_mu);
            if (vigente) {
                LOG("front end: accelerometer error (%s), shake off until the next game", nombre_log(nombre_log_ns(err.localizedDescription).UTF8String));  // r119-14: descripcion cruda al log
                pthread_mutex_lock(&g_mu);
                BOOL changed = g_shake_btn != 0; g_shake_btn = 0;
                pthread_mutex_unlock(&g_mu);
                if (changed) publish();
            }
            return;
        }
        if (!d) return;
        double ts = d.timestamp;   /* r165 (01-4): timestamp se pedia cinco veces por muestra (60 Hz) */
        int gen = atomic_load(&g_shake_gen);   // r117-15
        if (gen != seen_gen) { seen_gen = gen; init = NO; last = -1; peak = 0; }
        CMAcceleration a = d.acceleration;
        /* r112-11: una muestra NaN/inf envenenaba el
         * low-pass de gravedad para siempre (gx NaN ya
         * no se recupera) y el shake moria en silencio. */
        if (!isfinite(a.x) || !isfinite(a.y)
                || !isfinite(a.z) || !isfinite(ts))   /* r165 (01-4) */
            return;
        if (init && (!isfinite(gx) || !isfinite(gy)
                || !isfinite(gz))) init = NO;
        if (!init) { gx = a.x; gy = a.y; gz = a.z; init = YES; }
        double dx = a.x - gx, dy = a.y - gy, dz = a.z - gz, g2 = dx * dx + dy * dy + dz * dz;
        /* r144 (01-3): muestra finita enorme (1e308) daba
         * dx/g inf y envenenaba la gravedad como el NaN
         * de r112-11; sin lectura finita no se toca.
         * r178 (01-2): sqrt por muestra (60 Hz) aunque el golpe
         * quedara muy por debajo del umbral; g solo hace falta
         * cerca o sobre el umbral (peak), y g inf es g2 inf. */
        if (!isfinite(dx) || !isfinite(dy) || !isfinite(dz) || !isfinite(g2)) return;
        gx += dx * 0.02; gy += dy * 0.02; gz += dz * 0.02;   /* r165 (01-4): dx/dy/dz ya son a-g */
        /* r111-18: con la app resignada el golpe se
         * anotaba igual (last/peak) y al volver dentro de
         * los 120 ms el shake disparaba diferido, aunque
         * want saliera a cero mientras tanto. */
        int activo = atomic_load(&g_shake_activo);   /* r177 (01-2): el activo se cargaba dos veces por muestra (60 Hz); el de abajo reusa este y bajo el lock se re-comprueba como antes */
        if (!activo) last = -1;
        else { double thr = atomic_load(&g_shake_thr);
            if (g2 > thr * thr * 0.999999999) { double g = sqrt(g2);   /* r178 (01-2): el margen cubre el redondeo de thr*thr; la comparacion sigue siendo g > thr */
                if (g > thr) { if (last < 0) peak = 0; last = ts; peak = fmax(peak, g); } } }   // r108-13; r165 (01-4)
        /* r115-11: timestamp que retrocede (reinicio
         * del reloj del sensor): la diferencia negativa
         * era < 0.12 y el shake quedaba puesto hasta
         * superar last + 0.12. Retroceso = fin. */
        if (last >= 0 && ts < last) last = -1;   /* r165 (01-4) */
        BOOL on = last >= 0 && ts - last < 0.12;
        if (!on && last >= 0) { LOG("front end: phone shaken (peak %.1f G)", peak); last = -1; }
        uint64_t want = on ? DM_BTN_SHAKE : 0;
        /* r157 (01-6): lock de g_mu en cada muestra (60 Hz) aunque
         * want no cambiara. Ultimo want aplicado por el handler;
         * la generacion (shake_clear/inactive suben g_shake_gen y
         * seen_gen ya se actualiza arriba) y el activo forman parte
         * de la clave: tras un clear, want vuelve a aplicarse. */
        /* r160 (01-2): last_* son __block del handler (arriba) */
        if (!activo) want = 0;   // r107-12; r177 (01-2)
        if (last_valid && want == last_want && activo == last_activo && gen == last_gen) return;
        last_valid = 1; last_want = want; last_activo = activo; last_gen = gen;
        pthread_mutex_lock(&g_mu);
        if (!atomic_load(&g_shake_activo)) want = 0;   // r107-12: clear entre la carga y el lock
        BOOL changed = g_shake_btn != want; g_shake_btn = want; pthread_mutex_unlock(&g_mu);
        if (changed) publish();
    }];
    pthread_mutex_unlock(&g_accel_mu);   /* r231 (01-2) */
}

// ---- The phone's gyro ----
// A controller mounted on the phone (Backbone One, Razer Kishi, GameSir G8) has no motion sensors of its own: the phone in the middle is the console, as a Switch in handheld.
// So the phone's device motion (gyro + accelerometer, CoreMotion's fused gravity and user acceleration, 100 Hz, no permission prompt) drives player 1's six-axis sensor, turned
// into the Switch frame for the screen's orientation (motion_phone_to_switch, motion_fusion.h): x to the right of the picture, y to its top, z toward the player.
// The host keeps phone and controller orientations separately, choosing fresh controller data in auto mode and the phone alone in forced mode.
// DM_PHONE_MOTION: auto (default) while no controller supplies fresh gyro data (a DualSense held apart from the phone uses its own, motion_apple.h), 1 always, 0 never.
// DM_MOTION=0 (all live motion off; the NSP script's --no-motion builds it in) never starts device motion.
// Which frame the samples come in: on iOS 27 and later the pad view (full screen, over the picture) is the motion body (CMMotionManager.deviceMotionBody), so Core Motion delivers
// them in that view's frame for whichever display shows it and however it is turned: x to the right of the picture, y to its top, z toward the player, the Switch frame as it is.
// Before that they come in the hardware frame, turned here by the interface orientation, which holds only where the hardware frame is the screen's portrait frame: not on iPhone
// Duo's inner display, whose picture is a quarter turn from it (up / down and left / right swapped, GitHub issue #569). Open: while the scene is not full screen (Split View on the
// inner display) Core Motion falls back to the hardware frame without saying so, and the samples are then taken as the view's frame
static _Atomic int g_iface_orient = 3;      // UIInterfaceOrientation, updated on layout
static _Atomic int g_motion_body;           /* r216 (01-4): puesto en main (phone_motion_start) y leido en la cola de motion a 100 Hz; BOOL plano era carrera */
static _Atomic int g_phone_motion_on;   // r108-13: arranque/parada por partida; r117-11: atomico, el handler de error lo apaga
/* r231 (01-2): gemelo del acelerometro: handler viejo encolado
 * tras parar (modo off) y rearrancar podia apagar/parar el gyro
 * nuevo con su error, o publicar una muestra ya apagado. */
static _Atomic uint64_t g_phone_gen;
static pthread_mutex_t g_phone_mu = PTHREAD_MUTEX_INITIALIZER;
static void phone_motion_start(UIView *body) {
    // r108-15: basura no apaga en silencio (atoi daba 0).
    const char *e = getenv("DM_MOTION");
    int motion_off = 0;
    size_t e_n; const char *e_t = env_recortado(e, &e_n);   /* r165 (01-2): un recorte por valor, no uno por comparacion */
    if (e && *e && e_n) {   /* r139 (01-1): idem recorte */
        if (env_es_recortado(e_t, e_n, "0")) motion_off = 1;
        else if (!env_es_recortado(e_t, e_n, "1"))
            LOG("[RED] front end: DM_MOTION=%s no es 0/1; el movimiento queda encendido", nombre_log(e));  // r118-15
    }
    e = getenv("DM_PHONE_MOTION");
    int mode = -1;   // auto
    e_t = env_recortado(e, &e_n);   /* r165 (01-2) */
    if (e && *e && e_n && !env_es_recortado(e_t, e_n, "auto")) {   /* r139 (01-1) */
        if (env_es_recortado(e_t, e_n, "0")) mode = 0;
        else if (env_es_recortado(e_t, e_n, "1")) mode = 1;
        else LOG("[RED] front end: DM_PHONE_MOTION=%s no es auto/0/1; queda auto", nombre_log(e));  // r118-15
    }
    /* r115-13: el host decidia auto/forzado con el env
     * de la primera partida (pthread_once); publicar el
     * modo releido de esta partida antes de retornar. */
    dm_motion_phone_mode(mode, motion_off);
    if (motion_off || !mode) {
        pthread_mutex_lock(&g_phone_mu);   /* r231 (01-2) */
        atomic_fetch_add(&g_phone_gen, 1);
        if (atomic_exchange(&g_phone_motion_on, 0)) {
            [g_motion stopDeviceMotionUpdates];
        }
        pthread_mutex_unlock(&g_phone_mu);
        LOG("front end: %s, the phone's gyro is not used",
            motion_off ? "motion is off (DM_MOTION=0)"
                       : "the phone's gyro is off (DM_PHONE_MOTION=0)");
        return;
    }
    if (atomic_load(&g_phone_motion_on)) {
        /* r114-16: ya en marcha de otra partida, pero la
         * vista es nueva: en iOS 27 el deviceMotionBody
         * seguia siendo la vista muerta de la partida
         * anterior y el marco de las muestras ya no era
         * el de la foto. Actualizar el body y seguir. */
#if defined(__IPHONE_27_0)
        if (@available(iOS 27.0, *)) { g_motion.deviceMotionBody = body; atomic_store(&g_motion_body, 1); }
#endif
        /* r265 (01-5): idem el intervalo del gyro, que el
         * inactive dejo a 1 s y solo el active reponia. */
        if (g_motion) g_motion.deviceMotionUpdateInterval =
            UIApplication.sharedApplication.applicationState
                    == UIApplicationStateActive
                && !atomic_load(&g_pad_inactivo) ? 1.0 / 100 : 1.0;
        return;
    }
    if (!g_motion || !g_motion.deviceMotionAvailable) { LOG("front end: no device motion, the phone's gyro is not used"); return; }
    pthread_mutex_lock(&g_phone_mu);   /* r231 (01-2) */
    uint64_t phone_gen = atomic_fetch_add(&g_phone_gen, 1) + 1;
    atomic_store(&g_phone_motion_on, 1);   // r117-11: antes de arrancar, como g_accel_on (r115-12)
    LOG("front end: the phone's gyro drives the controller's six-axis sensor %s", mode < 0 ? "while no controller supplies fresh motion" : "always (DM_PHONE_MOTION=1)");
    /* r266 (01-2): gemelo del acelerometro, arranque fresco
     * a 100 Hz con la ventana inactiva o en pausa. */
    g_motion.deviceMotionUpdateInterval =
        UIApplication.sharedApplication.applicationState
                == UIApplicationStateActive
            && !atomic_load(&g_pad_inactivo) ? 1.0 / 100 : 1.0;
#if defined(__IPHONE_27_0)   // tanda 23: deviceMotionBody es API iOS 27; el SDK 26.5 de CI no la declara
    if (@available(iOS 27.0, *)) { g_motion.deviceMotionBody = body; atomic_store(&g_motion_body, 1); LOG("front end: the phone's motion comes in the pad view's frame (deviceMotionBody)"); }
#endif
    NSOperationQueue *q = [NSOperationQueue new]; q.maxConcurrentOperationCount = 1;
    [g_motion startDeviceMotionUpdatesToQueue:q withHandler:^(CMDeviceMotion *d, NSError *err) {
        if (phone_gen != atomic_load(&g_phone_gen)) return;   /* r231 (01-2) */
        /* r117-11: el error se ignoraba ((void)err) y
         * g_phone_motion_on quedaba puesto: un error
         * permanente del device motion mataba el gyro
         * del telefono en silencio para todo el proceso
         * (gemelo de r115-12 en el acelerometro).
         * Registrar una vez, parar y reintentar en la
         * siguiente partida. */
        if (err && !d) {
            pthread_mutex_lock(&g_phone_mu);   /* r231 (01-2): reclamar y parar sin cruzar un rearranque */
            int vigente = phone_gen == atomic_load(&g_phone_gen)
                && atomic_exchange(&g_phone_motion_on, 0);
            if (vigente) [g_motion stopDeviceMotionUpdates];
            pthread_mutex_unlock(&g_phone_mu);
            if (vigente)
                LOG("front end: device motion error (%s), phone gyro off until the next game", nombre_log(nombre_log_ns(err.localizedDescription).UTF8String));  // r119-14
            return;
        }
        if (!d || !atomic_load(&g_phone_motion_on)) return;   /* r231 (01-2): muestra encolada tras apagar por modo */
        if (!atomic_load(&g_shake_activo)) return;   // r108-16: resignada, sin orientacion fresca al juego pausado
        /* r112-11: NaN/inf del giroscopo viajaba tal cual
         * a dm_motion_set_switch y envenenaba la pose. */
        /* r173 (01-1): los tres vectores del motion pedidos seis
         * veces cada uno (isfinite y suma) a 100 Hz; una lectura. */
        __auto_type grav = d.gravity; __auto_type uacc = d.userAcceleration; __auto_type rotr = d.rotationRate; /* r212 (01-1): CMAcceleration y CMRotationRate son tipos distintos; un solo __auto_type con varios declaradores exige el mismo tipo deducido */
        if (!isfinite(grav.x) || !isfinite(grav.y) || !isfinite(grav.z)
                || !isfinite(uacc.x) || !isfinite(uacc.y) || !isfinite(uacc.z)
                || !isfinite(rotr.x) || !isfinite(rotr.y) || !isfinite(rotr.z)) return;
        /* r155 (01-9): finito en double no basta: una suma o un
         * giro artesanal pasado de FLT_MAX se convertia en inf
         * en el cast y envenenaba la pose igual que el NaN de
         * r112-11. Acotar antes de convertir. */
        double ga[3] = {grav.x + uacc.x, grav.y + uacc.y, grav.z + uacc.z};   /* r173 (01-1) */
        double gw[3] = {rotr.x, rotr.y, rotr.z};
        float a[3], w[3], as[3], ws[3];
        for (int i = 0; i < 3; i++) {
            a[i] = (float)fmin(fmax(ga[i], -3.0e38), 3.0e38);
            w[i] = (float)fmin(fmax(gw[i], -3.0e38), 3.0e38);
        }
        int o = atomic_load(&g_motion_body) ? 1 : atomic_load(&g_iface_orient);   /* r216 (01-4) */   // the body's frame is already the picture's: the portrait map, which leaves it as it is
        motion_phone_to_switch(o, a, as); motion_phone_to_switch(o, w, ws);
        /* r231 (01-2): publicar bajo el mutex de transicion;
         * si el modo se apago/rearranco mientras se calculaba,
         * esta muestra ya no es la vigente. */
        pthread_mutex_lock(&g_phone_mu);
        if (phone_gen == atomic_load(&g_phone_gen)
                && atomic_load(&g_phone_motion_on))
            dm_motion_set_switch(0, as, ws);
        pthread_mutex_unlock(&g_phone_mu);
    }];
    pthread_mutex_unlock(&g_phone_mu);   /* r231 (01-2) */
}

// ---- Layout constants (in u; x measured from the outer edge, the right half mirrors) ----
static const CGFloat
    K_ZL_X = 44, K_ZL_Y = 40, K_ZL_R = 26,          // ZL / ZR: centre from the outer edge and the top, radius
    K_L_X = 44, K_L_Y = 108, K_L_R = 24,            // L / R: same column as ZL / ZR
    K_DROP_TIP = 1.45,                              // teardrop tip distance from the centre (times the radius)
    K_CORNER_IN = 0.5,                              // how far the bottom-corner controls reach into the side safe-area inset (in landscape there is only the rounded screen corner there; the Dynamic Island is mid-edge)
    K_FACE_X = 81, K_PAD_Y = 82,                    // diamond centre from the outer edge; diamond and stick centre from the bottom (B's lower edge about 5 above it)
    K_FACE_GAP = 50, K_FACE_R = 27,                 // diamond: key distance from the centre, key radius
    K_PILL_DX = 52, K_PILL_Y = 22, K_PILL_W = 50, K_PILL_H = 28,   // − / +: centre from the screen's midline (the middle goes to the layout button) and from the top, size
    K_MENU_R = 15,                                  // menu button: top centre, level with − / +; it takes a touch within 1.6 times this (at least 22 points, half of a 44-point target)
    K_STICK_X = 81, K_STICK_R = 77, K_KNOB_R = 30,  // left stick: mirrors the diamond, the ring as large as the whole diamond (key distance + key radius), the knob a little larger than a diamond key
    K_STICK_GRAB = 1.4,                             // how near the ring centre a touch-down grabs a stick (times the ring radius)
    K_FULL = 0.8,                                   // full tilt at this fraction of the ring radius (the knob still travels to the ring edge)
    K_DEAD = 0.1,                                   // stick dead zone (times the ring radius)
    // D-pad, right stick, and stick clicks
    K_LOW_X = 231, K_LOW_Y = 64,                    // D-pad centre from the outer edge and the bottom (inward of and below the left stick, as on a Pro Controller)
    K_DPAD_R = 48, K_ARM_W = 17, K_ARM_IN = 11,     // D-pad: arm outer edge from the centre, half-width, tip from the centre (scaled to K_STICK_R when left stick is hidden)
    K_DPAD_GRAB = 1.3,                              // D-pad grab radius (times the outer edge)
    K_RSTICK_R = 60,                                // right stick (not drawn): radius around its centre, the touch-down point
    K_RSWIPE = 1.0 / 3,                             // right stick area: this fraction of the screen width from the right edge (not in u)
    K_CLICK_X = 102, K_CLICK_R = 17;                // L3 / R3: centre from the outer edge (level with ZL / ZR), radius
static const NSTimeInterval K_MENU_SHOWN = 3;       // seconds at full opacity before dimming / auto-hiding
static const CGFloat K_MENU_IDLE_ALPHA = 0.25;      // idle opacity in Dimmed mode
typedef NS_ENUM(NSInteger, DmMenuMode) { DmMenuModeDim = 0, DmMenuModeFade = 1, DmMenuModeOff = 2 };
static const int k_btns[] = {B_ZL, B_L, B_ZR, B_R, B_MINUS, B_PLUS, B_LS, B_RS};   // keys locked at touch-down
static NSString *const k_layout_key = @"DmPadLayout";   // NSUserDefaults: 2 = Tap, any other value = touch gamepad (keeps earlier 0/1 saves compatible)
static NSString *const k_menu_position_key = @"DmMenuPosition";
static NSString *const k_swap_face_key = @"DmPadSwapFace";   // NSUserDefaults: YES swaps A/B and X/Y on the touch diamond
static NSString *const k_show_key = @"DmPadShow";            // NSUserDefaults: 4 ints [ls, dpad, rs, l3r3], 1 = shown (default), 0 = hidden
static NSString *const k_scale_key = @"DmPadScale";          // NSUserDefaults: 80, 100 (absent), or 120 (percent)
static NSString *const k_opacity_key = @"DmPadOpacity";      // NSUserDefaults: 25, 50, 75, or 100 (absent) (percent)
enum { P_LSTICK = 0, P_DPAD, P_RSTICK, P_L3R3, P_N };        // toggleable touch controls (all on by default)
int dm_opmode(void);   // hle_oe.c: 0 = handheld

@interface DmGamepad : UIView
- (void)arrange:(DmLayout)layout;
- (BOOL)menuTakes:(CGPoint)p;
- (void)menuOpen:(BOOL)open;
- (BOOL)menuRevealedBy:(UIEvent *)e;
- (void)kbdReread;   // r106: relee el mapa tras menu/texto/foco
- (void)pushGame;    // r114-11: republicar al desbloquear
@end
// The menu button: a UIButton whose menu is the in-game menu (UIKit draws it and takes the touches while it is open). Its hit circle is larger than the drawn one, and a key nearer
// to the touch wins (− / + sit beside it), so it asks the pad
@interface DmMenuButton : UIButton
@end
@implementation DmMenuButton
- (BOOL)pointInside:(CGPoint)p withEvent:(UIEvent *)e { DmGamepad *pad = (DmGamepad *)self.superview; return ![pad menuRevealedBy:e] && [pad menuTakes:[self convertPoint:p toView:pad]]; }
// Keep the gear visible while its menu is presented (UIControl's context menu delegate methods).
- (void)contextMenuInteraction:(UIContextMenuInteraction *)i willDisplayMenuForConfiguration:(UIContextMenuConfiguration *)c animator:(id<UIContextMenuInteractionAnimating>)a {
    [super contextMenuInteraction:i willDisplayMenuForConfiguration:c animator:a]; [(DmGamepad *)self.superview menuOpen:YES];
}
- (void)contextMenuInteraction:(UIContextMenuInteraction *)i willEndForConfiguration:(UIContextMenuConfiguration *)c animator:(id<UIContextMenuInteractionAnimating>)a {
    [super contextMenuInteraction:i willEndForConfiguration:c animator:a]; [(DmGamepad *)self.superview menuOpen:NO];
}
@end
static __weak DmGamepad *g_view;
/* r102 (01-1): dm_touch_ext_active puede llegar antes de que exista
 * la vista (el onAppear de EnJuegoRealView y el viewDidAppear de
 * DmRootVC no tienen orden garantizado): sin recordar el deseo, el
 * [nil setExtActive:] se perdía y convivían el mando Swift y este
 * pad fijo con su engranaje toda la partida. Se aplica al crear. */
static BOOL g_ext_wanted;
static __weak DmGamepad *g_kbd_owner;
static void pads_start(void);   // Physical controllers, below
static int cp_handle_key(GCKeyCode code, BOOL pressed);   // Controller applet prompt, below

static void sensores_y_poll_parar(void);   /* r251 (01-2): definida tras el poll Joy-Con */
@implementation DmGamepad {
    NSMapTable<UITouch *, NSNumber *> *_owner;     // touch → control (with the key for C_BTN or the stick for C_STICK, << 8)
    UITouch *_stick[2]; CGPoint _stickNow[2];      // the touch holding each stick and where it is now (0 left, 1 right)
    CGPoint _rCentre;                              // the right stick's centre: where its touch landed, dragged along past K_RSTICK_R
    uint64_t _faceBits, _dpadBits, _btnBits;
    int32_t _touchAx[4]; BOOL _touchValid;   /* r159 (01-9): ultima tupla tactil publicada por recompute */
    NSMapTable<UITouch *, NSNumber *> *_faceOf;    // which keys each touch on the diamond currently holds
    UITouch *_faceCacheTouch; uint64_t _faceCacheVal;   /* r181 (01-9): ultimo toque/valor de cara, sin buscar en _faceOf por movimiento */
    CAShapeLayer *_key[B_N]; CATextLayer *_label[B_N];   // one layer per key
    CAShapeLayer *_ring, *_knob;                   // the left stick (the right one is not drawn)
    DmMenuButton *_menu;                           // opens the in-game menu (GameMenu.swift)
    DmMenuMode _menuMode;                          // DM_MENU_BUTTON: dim (25% idle), fade (0% until touch), off (hidden)
    BOOL _menuIsOpen, _menuDragging;               // keep the gear visible while it or its menu is in use
    NSTimeInterval _menuRevealedAt;                // timestamp of the touch event that revealed an auto-hidden gear: that touch does not open it
    CGPoint _menuPosition;                         // saved fractions [0, 1] of the safe travel area, independent of drag preview
    BOOL _menuMoved;
    UIImpactFeedbackGenerator *_touchFeedback;       // one short feedback per touch-control press edge
    unsigned _hapticSticks;
    BOOL _stickShown;                              // the left stick was held at the last refresh
    BOOL _tap;                                     // Tap mode (no controls, every touch to the game)
    CALayer *_controls;                            // holds every control layer: hidden while a physical controller is connected or after a mapped keyboard key press until a direct screen touch (the view itself stays, for game touches)
    BOOL _padOff;                                  // virtual controls are hidden (physical controller connected, or hidden by keyboard use): touches go to the game unless a direct touch restores keyboard-hidden controls
    BOOL _padConnected;                            // a physical controller is connected (GameController or Switch 2 Bluetooth)
    BOOL _extActive;                               // the Swift saved-layout overlay governs the touch controls: this view's fixed pad and gear hide, its touches go to the game
    BOOL _kbHidden;                                // a mapped physical keyboard key hid the virtual controls until the next direct screen touch or keyboard disconnect
    GCKeyboard *_keyboard;                         // coalesced physical keyboard (GameController)
    NSHashTable<id> *_textEditing;                 // active UITextField / UITextView editors; weak so a deallocated field never sticks editing on
    DmLayout _layout;
    UITouch *_game[16];                            // touches on the game's touch screen by finger slot
    CGPoint _extTap; BOOL _extTapOn; unsigned _extTapGen;   // the Swift overlay's short tap on a floating stick, handed back as a brief game touch (dm_touch_ext_tap)
    double _extTapDeadline; BOOL _extTapTimerOn;   /* r148 (01-4): un solo temporizador de expiracion, no un dispatch_after por tap */
    BOOL _ignoreSaved;                             // DM_SAVED_CHOICES=0: start from defaults and leave saved touch preferences alone
    BOOL _swapFace;                                // A/B and X/Y swapped on the touch diamond
    BOOL _hidden[P_N];                             // hidden touch controls (all shown by default)
    int _padScale, _padOpacity;                    // controls size (80/100/120 %) and opacity (25/50/75/100 %)
    int _appliedOpacity;                           /* r154 (01-4): opacidad ya pintada en las capas (0 = ninguna) */
    UIColor *_cIdle, *_cOn, *_cLine, *_cRingFill, *_cText, *_cTextOn;   // opacity-scaled leaf layer colors (keeps _controls.opacity == 1)
    uint64_t _refreshBits; BOOL _refreshValid, _refreshKnobOn; CGPoint _refreshKnobPos;   /* r149 (01-4): ultimo estado pintado por refresh */
    BOOL _layValid, _laySwap, _layMenuMoved, _layMenuDragging; CGRect _layBounds, _layControls, _layGame; UIEdgeInsets _laySafe;   /* r150 (01-2): firma del ultimo layoutSubviews */
    int _layScale; unsigned _layHidden; CGPoint _layMenuPos, _layMenuCenter; CGFloat _layDisplayScale; BOOL _laySep, _layTopSafe, _layCustom, _layTap, _layPadOff;
}

static UIColor *k_idle, *k_on, *k_line, *k_ringFill, *k_text, *k_textOn;
static CAShapeLayer *shape(CALayer *parent) {
    CAShapeLayer *l = [CAShapeLayer layer];
    l.fillColor = k_idle.CGColor; l.strokeColor = k_line.CGColor; l.lineWidth = 1.5;
    l.shadowColor = UIColor.blackColor.CGColor; l.shadowOpacity = 0.2; l.shadowRadius = 3; l.shadowOffset = CGSizeMake(0, 1);
    [parent addSublayer:l]; return l;
}
static CATextLayer *label(CALayer *parent, NSString *s) {
    CATextLayer *t = [CATextLayer layer];
    t.string = s; t.alignmentMode = kCAAlignmentCenter; t.foregroundColor = k_text.CGColor;
    [parent addSublayer:t]; return t;
}
static BOOL isExactInt(id value, int *out) {
    if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) return NO;
    double d = [value doubleValue];
    if (!isfinite(d) || d != trunc(d) || d < INT_MIN || d > INT_MAX) return NO;
    *out = (int)d;
    return YES;
}
static BOOL validScale(int pct) { return pct == 80 || pct == 100 || pct == 120; }
static BOOL validOpacity(int pct) { return pct == 25 || pct == 50 || pct == 75 || pct == 100; }
static BOOL parseMenuPosition(NSString *value, CGPoint *out) {
    /* r143 (01-2): una cadena enorme en defaults corruptos se
     * recorria entera (strstr/sscanf) al arrancar; lo que guarda
     * NSStringFromCGPoint de dos fracciones no llega a 64. */
    NSUInteger vlen = value.length;   /* r167 (01-1): length dos veces y strstr 0x/0X dos escaneos */
    if (!vlen || vlen > 64) return NO;
    double x = 0, y = 0; char extra = 0;
    /* r124-15: %lf aceptaba hex («{0x1p-1, 0.5}»)
     * como posicion guardada limpia. */
    const char *s = value.UTF8String;
    if (!s || s[0] != '{') return NO;   /* r189 (01-3): UTF8String puede dar NULL y s[0] desreferenciaba nulo */   /* r180 (01-7): sin la llave el sscanf de abajo ya rechazaba, tras escanear el 0x entero */
    for (const char *q = s; q[0] && q[1]; q++) if (q[0] == '0' && (q[1] == 'x' || q[1] == 'X')) return NO;   /* r167 (01-1) */
    if (sscanf(s, "{%lf, %lf}%c", &x, &y, &extra) != 2) return NO;
    if (!isfinite(x) || !isfinite(y) || x < 0 || x > 1 || y < 0 || y > 1) return NO;
    *out = CGPointMake(x, y);
    return YES;
}

- (instancetype)initWithFrame:(CGRect)f {
    if ((self = [super initWithFrame:f])) {
        _layout = dm_layout(self.bounds, UIEdgeInsetsZero, NO, CGRectNull, DM_PICTURE_16_9);   // until the front end arranges it
        [self registerForTraitChanges:@[UITraitDisplayScale.class] withHandler:^(id<UITraitEnvironment> environment, UITraitCollection *previous) {
            [(UIView *)environment setNeedsLayout];
        }];
        self.multipleTouchEnabled = YES; self.opaque = NO; self.backgroundColor = UIColor.clearColor;
        const char *feedback = getenv("DM_TOUCH_HAPTICS");
        /* r119-18: basura («si», «on») daba env_nonzero 0
         * y apagaba el feedback tactil en silencio, la
         * clase de r108-15 en DM_MOTION/DM_RUMBLE. Solo
         * 0/1; lo demas, defecto y [RED]. */
        /* r140 (01-1): recorte env.txt como env_01 (r139);
         * " 0" dejaba el feedback encendido con [RED]. */
        size_t feedback_n; const char *feedback_t = env_recortado(feedback, &feedback_n);   /* r165 (01-3): el recorte ya hecho se tiraba y env_es lo rehacia tres veces */
        int feedback_es0 = env_es_recortado(feedback_t, feedback_n, "0");   /* r172 (01-3): "0" comparado en el aviso y otra vez al crear el generador */
        if (feedback_n && !feedback_es0 && !env_es_recortado(feedback_t, feedback_n, "1"))
            LOG("[RED] front end: DM_TOUCH_HAPTICS=%s no es 0/1; el feedback tactil queda encendido", nombre_log(feedback));
        if (!feedback_es0) {
            _touchFeedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
            [_touchFeedback prepare];
        }
        _owner = [NSMapTable strongToStrongObjectsMapTable]; _faceOf = [NSMapTable strongToStrongObjectsMapTable];
        _textEditing = [NSHashTable weakObjectsHashTable];
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            // each colour carries its own low opacity instead of lowering the whole view's alpha (that would add an off-screen pass for the full-screen layer)
            k_idle = [UIColor colorWithWhite:1 alpha:0.14]; k_on = [UIColor colorWithWhite:1 alpha:0.45]; k_line = [UIColor colorWithWhite:1 alpha:0.38];
            k_ringFill = [UIColor colorWithWhite:1 alpha:0.06]; k_text = [UIColor colorWithWhite:1 alpha:0.6]; k_textOn = [UIColor colorWithWhite:0 alpha:0.7];
        });
        _controls = [CALayer layer]; [self.layer addSublayer:_controls];
        _ring = shape(_controls); _ring.fillColor = k_ringFill.CGColor;
        _knob = shape(_controls);
        CAShapeLayer *in = [CAShapeLayer layer]; in.fillColor = nil; in.strokeColor = k_line.CGColor; in.lineWidth = 1.5;   // inner ring of the knob
        [_knob addSublayer:in];
        static NSString *const names[B_N] = {@"A", @"B", @"X", @"Y", @"L3", @"R3", @"L", @"R", @"ZL", @"ZR", @"+", @"−"};
        for (int b = 0; b < B_N; b++) {
            _key[b] = shape(_controls);
            NSString *name = names[b]; if (name) _label[b] = label(_key[b], name);   // the D-pad arms carry no label; r188 (01-3): names[b] en la guarda y otra vez al etiquetar, por tecla al arrancar
        }
        _menu = [DmMenuButton buttonWithType:UIButtonTypeCustom];
        _menu.backgroundColor = k_idle;
        CALayer *menuLayer = _menu.layer;   /* r172 (01-5): _menu.layer pedido en cada propiedad del engranaje */
        menuLayer.borderColor = k_line.CGColor; menuLayer.borderWidth = 1.5;
        menuLayer.shadowColor = UIColor.blackColor.CGColor; menuLayer.shadowOpacity = 0.2; menuLayer.shadowRadius = 3; menuLayer.shadowOffset = CGSizeMake(0, 1);
        _menu.tintColor = k_text; _menu.accessibilityLabel = @"Menú";
        const char *ignoreSaved = getenv("DM_SAVED_CHOICES");
        size_t ignore_n; const char *ignore_t = env_recortado(ignoreSaved, &ignore_n);   /* r140 (01-1); r165 (01-3): idem */
        int ignore_es0 = env_es_recortado(ignore_t, ignore_n, "0");   /* r172 (01-4): "0" comparado en el aviso y otra vez al fijar _ignoreSaved */
        if (ignore_n && !ignore_es0 && !env_es_recortado(ignore_t, ignore_n, "1"))
            LOG("[RED] front end: DM_SAVED_CHOICES=%s no es 0/1; se respetan las preferencias guardadas", nombre_log(ignoreSaved));
        _ignoreSaved = ignore_es0;
        _padScale = 100; _padOpacity = 100;
        CGPoint savedPos = CGPointZero;
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;   /* r172 (01-7): standardUserDefaults pedido para la posicion y otra vez para el layout */
        if (!_ignoreSaved && parseMenuPosition([defaults stringForKey:k_menu_position_key], &savedPos)) {
            _menuPosition = savedPos;
            _menuMoved = YES;
        }
        [self loadCustomPrefs];
        UIMenu *menu = CFBridgingRelease(dm_game_menu()); _menu.menu = menu; _menu.showsMenuAsPrimaryAction = YES;   /* r172 (01-6): el menu asignado se releia al fijar hidden */
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dragMenu:)];
        pan.maximumNumberOfTouches = 1;
        [_menu addGestureRecognizer:pan];
        __weak DmGamepad *weakSelf = self;
        [_menu addAction:[UIAction actionWithHandler:^(UIAction *a) { (void)a; [weakSelf showMenu]; }] forControlEvents:UIControlEventTouchDown];
        [_menu addAction:[UIAction actionWithHandler:^(UIAction *a) { (void)a; [weakSelf reset]; kbd_reset(); }] forControlEvents:UIControlEventMenuActionTriggered];   // the menu opens: release every key and touch first
        [self addSubview:_menu];
        const char *menuMode = getenv("DM_MENU_BUTTON");
        size_t menu_n; const char *menu_t = env_recortado(menuMode, &menu_n);   /* r165 (01-3): hasta cuatro recortes del mismo valor */
        if (env_es_recortado(menu_t, menu_n, "off")) _menuMode = DmMenuModeOff;   /* r140 (01-1) */
        else if (env_es_recortado(menu_t, menu_n, "fade")) _menuMode = DmMenuModeFade;
        else {
            _menuMode = DmMenuModeDim;
            if (menu_n && !env_es_recortado(menu_t, menu_n, "dim"))
                LOG("[RED] front end: DM_MENU_BUTTON=%s no es dim/fade/off; queda dim", nombre_log(menuMode));
        }
        /* r102 (01-1): sin menú real (dm_game_menu débil NULL en el
         * port Peanuts, cuyo menú es el Swift de EnJuego) el engranaje
         * era un botón muerto: no se dibuja. Con GameMenu.swift
         * (nxnative) el menú no es nil y se comporta como antes. */
        _menu.hidden = _menuMode == DmMenuModeOff || !menu;   /* r172 (01-6) */   // read once per start: the gear is the only way into the in-game menu, so that menu does not offer this switch
        [self showMenu];
        /* r97: objectForKey puede devolver otro tipo plist (defaults corruptos o de otra versión): integerValue sobre un NSArray/NSDictionary lanzaba y tumbaba el arranque. Y DM_SAVED_CHOICES=0 tampoco se respetaba aquí, a diferencia del resto de preferencias. */
        int l = DM_GAME_PAD_LAYOUT;
        if (!_ignoreSaved) isExactInt([defaults objectForKey:k_layout_key], &l);   /* r172 (01-7) */
        _tap = l == 2 && dm_opmode() == 0;   // Tap only in handheld mode (env.txt's DM_OPMODE may have changed it)
        [self applyOpacity];
        [self applyLayout];
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc addObserver:self selector:@selector(padsChanged:) name:GCControllerDidConnectNotification object:nil];
        [nc addObserver:self selector:@selector(padsChanged:) name:GCControllerDidDisconnectNotification object:nil];
        [nc addObserver:self selector:@selector(keyboardChanged:) name:GCKeyboardDidConnectNotification object:nil];
        [nc addObserver:self selector:@selector(keyboardChanged:) name:GCKeyboardDidDisconnectNotification object:nil];
        [nc addObserver:self selector:@selector(windowResignedKey:) name:UIWindowDidResignKeyNotification object:nil];
        [nc addObserver:self selector:@selector(windowBecameKey:) name:UIWindowDidBecomeKeyNotification object:nil];
        [nc addObserver:self selector:@selector(appWillResign:) name:UIApplicationWillResignActiveNotification object:nil];
        [nc addObserver:self selector:@selector(appDidBecome:) name:UIApplicationDidBecomeActiveNotification object:nil];
        for (NSNotificationName name in @[UITextFieldTextDidBeginEditingNotification, UITextFieldTextDidEndEditingNotification,
                                           UITextViewTextDidBeginEditingNotification, UITextViewTextDidEndEditingNotification])
            [nc addObserver:self selector:@selector(keyboardTextChanged:) name:name object:nil];
        g_view = self;
        pads_start();
        [self padsChanged:nil];
        [self keyboardChanged:nil];
        motion_start();
        phone_motion_start(self);
    }
    return self;
}
- (void)dealloc {
    /* r112-14: morir con un dedo/tecla puesto dejaba
     * g_touch/g_kbd/g_ext publicados hasta que otra
     * vista recomputara; solo si esta sigue siendo la
     * vista vigente (una nueva ya manda). */
    if (g_view == self) {
        /* r251 (01-2): los sensores (acelerometro 60 Hz y
         * device motion 100 Hz) y el poll Joy-Con (120 Hz)
         * son globales y nadie los paraba al morir la vista:
         * seguian muestreando en el lanzador tras parar la
         * partida, hasta resignar o matar la app. Solo si
         * esta sigue siendo la vista vigente: una partida
         * nueva ya los rearranco en su init. */
        sensores_y_poll_parar();
        pthread_mutex_lock(&g_mu);
        g_touch_btn = 0;
        g_touch_lx = g_touch_ly = g_touch_rx = g_touch_ry = 0;
        g_shake_btn = 0;
        kbd_clear_locked();
        pthread_mutex_unlock(&g_mu);
        ext_clear();
        dm_touch_set(NULL, 0);
        publish();
    }
    if (g_kbd_owner == self) {
        _keyboard.keyboardInput.keyChangedHandler = nil;
        g_kbd_owner = nil;
    }
    [NSNotificationCenter.defaultCenter removeObserver:self];
}
- (BOOL)controlShown:(int)c { return c >= 0 && c < P_N && !_hidden[c]; }
- (BOOL)leftStickOn { return !_hidden[P_LSTICK]; }
- (BOOL)dpadOn { return !_hidden[P_DPAD]; }
- (BOOL)rightStickOn { return !_hidden[P_RSTICK]; }
- (BOOL)stickClicksOn { return !_hidden[P_L3R3]; }
- (BOOL)customOffered { return !_padOff && !_tap && !_extActive; }
- (void)setExtActive:(BOOL)on {
    if (_extActive == on) return;
    [self reset];   // no native or overlay key stays held across the change
    _extActive = on;
    _menu.hidden = on || _menuMode == DmMenuModeOff || !_menu.menu;
    if (on) [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(fadeMenu) object:nil];
    else [self showMenu];
    [self updateControlsVisibility];
    [self setNeedsLayout];
}
- (BOOL)padConnected { return _padConnected; }
- (BOOL)swapFace { return _swapFace; }
- (int)padScale { return _padScale; }
- (int)padOpacity { return _padOpacity; }
- (BOOL)customChanged {
    if (_swapFace || _padScale != 100 || _padOpacity != 100) return YES;
    for (int c = 0; c < P_N; c++) if (_hidden[c]) return YES;
    return NO;
}
- (void)loadCustomPrefs {
    if (_ignoreSaved) return;
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    id swap = [d objectForKey:k_swap_face_key];
    /* r116-14: boolValue aceptaba cualquier NSNumber:
     * un 2, un 0.5 o un NaN en defaults corruptos/de
     * otra version encendia el intercambio A/B-X/Y en
     * silencio, mientras escala/opacidad/show caen al
     * defecto con isExactInt. Solo el bool que guarda
     * setSwapFace (setBool) o un int exacto 0/1, como
     * show; isExactInt solo rechazaria el bool legitimo
     * (CFBoolean), de ahi la rama explicita. */
    int swapInt = 0;
    if ([swap isKindOfClass:NSNumber.class]
        && CFGetTypeID((__bridge CFTypeRef)swap) == CFBooleanGetTypeID())
        _swapFace = [swap boolValue];
    else if (isExactInt(swap, &swapInt) && (swapInt == 0 || swapInt == 1))
        _swapFace = swapInt == 1;
    id sc = [d objectForKey:k_scale_key];
    int sci = 0;
    if (isExactInt(sc, &sci) && validScale(sci)) _padScale = sci;
    id op = [d objectForKey:k_opacity_key];
    int opi = 0;
    if (isExactInt(op, &opi) && validOpacity(opi)) _padOpacity = opi;
    NSArray *show = [d arrayForKey:k_show_key];
    if (show.count == P_N) {   /* r184 (01-9): show[i] subscrito por control al cargar; enumeracion en orden, mismo indice */
        BOOL h[P_N] = {NO};
        BOOL ok = YES;
        int i = 0;
        for (id v in show) {
            int n = 0;
            if (!isExactInt(v, &n) || (n != 0 && n != 1)) { ok = NO; break; }
            h[i++] = n == 0;
        }
        if (ok) memcpy(_hidden, h, sizeof _hidden);
    }
}
- (void)saveShowPrefs {
    if (_ignoreSaved) return;
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    /* r184 (01-1): el array y sus NSNumber se construian aunque
     * ningun control estuviera oculto y se tiraran al borrar la
     * clave; primero se sabe si hay algo que guardar. */
    BOOL any = NO;
    for (int c = 0; c < P_N; c++) if (_hidden[c]) { any = YES; break; }
    if (!any) { [d removeObjectForKey:k_show_key]; return; }
    NSMutableArray *a = [NSMutableArray arrayWithCapacity:P_N];
    for (int c = 0; c < P_N; c++) [a addObject:@(_hidden[c] ? 0 : 1)];
    [d setObject:a forKey:k_show_key];
}
- (void)applyOpacity {   // scale each leaf layer's colors directly so _controls.opacity stays 1 (no full-screen off-screen compositing pass)
    /* r154 (01-4): con la opacidad ya puesta (resetCustomPrefs en
     * 100) recreaba los seis colores y reasignaba trazo/sombra de
     * todas las capas. _cIdle nil es la primera aplicacion. */
    if (_cIdle && _appliedOpacity == _padOpacity) return;
    _appliedOpacity = _padOpacity;
    CGFloat op = _padOpacity / 100.0;
    _cIdle = [UIColor colorWithWhite:1 alpha:0.14 * op];
    _cOn = [UIColor colorWithWhite:1 alpha:0.45 * op];
    _cLine = [UIColor colorWithWhite:1 alpha:0.38 * op];
    _cRingFill = [UIColor colorWithWhite:1 alpha:0.06 * op];
    _cText = [UIColor colorWithWhite:1 alpha:0.6 * op];
    _cTextOn = [UIColor colorWithWhite:0 alpha:0.7 * op];
    float sh = (float)(0.2 * op);
    CGColorRef line = _cLine.CGColor;   /* r165 (01-6): CGColor se pedia B_N+3 veces por aplicacion */
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    _ring.fillColor = _cRingFill.CGColor; _ring.strokeColor = line; _ring.shadowOpacity = sh;
    _knob.strokeColor = line; _knob.shadowOpacity = sh;
    ((CAShapeLayer *)_knob.sublayers.firstObject).strokeColor = line;
    for (int b = 0; b < B_N; b++) { CAShapeLayer *key = _key[b]; key.strokeColor = line; key.shadowOpacity = sh; }   /* r174 (01-2): _key[b] dos veces por tecla */
    [CATransaction commit];
    _refreshValid = NO;   /* r149 (01-4): colores base nuevos, repintar todo */
    [self refresh];
}
- (void)setSwapFace:(BOOL)on {
    if (_swapFace == on) return;
    [self reset];
    _swapFace = on;
    if (!_ignoreSaved) {
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        if (on) [d setBool:YES forKey:k_swap_face_key]; else [d removeObjectForKey:k_swap_face_key];
    }
    [self setNeedsLayout];
}
- (void)setControl:(int)c shown:(BOOL)on {
    if (c < 0 || c >= P_N) return;
    BOOL hide = !on;
    if (_hidden[c] == hide) return;
    [self reset];
    _hidden[c] = hide;
    [self saveShowPrefs];
    [self applyLayout]; [self setNeedsLayout];
}
- (void)setPadScale:(int)pct {
    if (!validScale(pct) || _padScale == pct) return;
    [self reset];
    _padScale = pct;
    if (!_ignoreSaved) {
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        if (pct == 100) [d removeObjectForKey:k_scale_key]; else [d setInteger:pct forKey:k_scale_key];
    }
    [self setNeedsLayout];
}
- (void)setPadOpacity:(int)pct {
    if (!validOpacity(pct) || _padOpacity == pct) return;
    _padOpacity = pct;
    if (!_ignoreSaved) {
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        if (pct == 100) [d removeObjectForKey:k_opacity_key]; else [d setInteger:pct forKey:k_opacity_key];
    }
    [self applyOpacity];
}
- (void)resetCustomPrefs {
    /* r154 (01-5): ya en los valores por defecto soltaba los
     * toques, borraba preferencias y relayoutaba, como el
     * setTapMode de r153 (01-6). Sin nada cambiado en memoria y
     * sin claves guardadas que limpiar, no hay nada que resetear;
     * con claves, se limpian sin soltar toques. */
    /* r184 (01-2): el literal de las cuatro claves y su bucle
     * estaban escritos en las dos ramas; un solo sitio. */
    void (^clearKeys)(void) = ^{
        if (self->_ignoreSaved) return;
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        for (NSString *k in @[k_swap_face_key, k_show_key, k_scale_key, k_opacity_key]) [d removeObjectForKey:k];
    };
    if (![self customChanged]) { clearKeys(); return; }
    [self reset];
    _swapFace = NO;
    memset(_hidden, 0, sizeof _hidden);
    _padScale = 100; _padOpacity = 100;
    clearKeys();
    [self applyOpacity]; [self applyLayout]; [self setNeedsLayout];
}
- (void)applyLayout {   // show / hide controls for Tap mode and per-control toggles
    /* r154 (01-3): reasignaba hidden de todas las capas en cada
     * llamada aunque nada cambiara (setControl/opmode/tap/reset).
     * r158 (01-2): y abria/cerraba una CATransaction aunque ningun
     * hidden cambiara; primero se sabe si hay algo que tocar. */
    BOOL want[B_N], cur[B_N]; int changed = 0;
    BOOL dpad_on = !_hidden[P_DPAD], clicks_on = !_hidden[P_L3R3];   /* r165 (01-7): getters por tecla y hidden releido al aplicar */
    for (int b = 0; b < B_N; b++) { want[b] = _tap || (b >= B_LEFT ? !dpad_on : (isClick(b) && !clicks_on));
        cur[b] = _key[b].hidden; if (cur[b] != want[b]) changed = 1; }
    BOOL rh = _tap || _hidden[P_LSTICK];   /* r165 (01-7): !leftStickOn */
    BOOL ring_cur = _ring.hidden, knob_cur = _knob.hidden;   /* r169 (01-1): hidden de anillo/boton pedido al detectar y otra vez al aplicar */
    if (ring_cur != rh || knob_cur != rh) changed = 1;
    if (!changed) return;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    for (int b = 0; b < B_N; b++) if (cur[b] != want[b]) _key[b].hidden = want[b];
    if (ring_cur != rh) _ring.hidden = rh;   /* r169 (01-1) */
    if (knob_cur != rh) _knob.hidden = rh;
    [CATransaction commit];
}
- (BOOL)tapMode { return _tap; }
- (void)setTapMode:(BOOL)on {   // the in-game menu's pick: release every touch first (no key stays held), save, lay out again
    int opmode = dm_opmode();   /* r174 (01-1): dm_opmode pedido en want, en el atajo y al guardar */
    BOOL want = on && opmode == 0; int layout_val = want ? 2 : 1;   /* r185 (01-1): want ? 2 : 1 en el atajo y al guardar */
    /* r153 (01-6): pedir el modo ya puesto soltaba los toques,
     * reescribia la preferencia y relayoutaba, a diferencia de
     * los demas setters. Solo se ataja si la preferencia guardada
     * ya dice lo mismo (o no se guarda): tras docked _tap es NO
     * sin guardar y elegir off debe poder limpiar la guardada. */
    if (want == _tap && (_ignoreSaved || (on && opmode != 0) ||   /* r174 (01-1) */
        [NSUserDefaults.standardUserDefaults integerForKey:k_layout_key] == layout_val)) return;   /* r185 (01-1) */
    [self reset];
    _tap = want;
    // r106: DM_SAVED_CHOICES=0 deja las preferencias guardadas
    // en paz; esto escribia DmPadLayout igualmente.
    /* r115-17: pedir Tap en docked guardaba layout 1 y
     * borraba la preferencia Tap anterior, al contrario
     * que opmodeChanged, que no guarda al pasar a docked
     * para que handheld la recupere. Aplicar want=NO
     * sin escribir la preferencia en ese caso. */
    if (!_ignoreSaved && !(on && opmode != 0)) [NSUserDefaults.standardUserDefaults setObject:@(layout_val) forKey:k_layout_key];   /* r174 (01-1); r185 (01-1) */
    [self applyLayout]; [self setNeedsLayout];
}
- (void)opmodeChanged {   // docked: Tap goes (the game reads no touch screen then), unsaved, so handheld mode at the next start brings it back
    if (!_tap || dm_opmode() == 0) return;
    [self reset]; _tap = NO; [self applyLayout]; [self setNeedsLayout];
}
- (void)willMoveToSuperview:(UIView *)newSuperview {
    [super willMoveToSuperview:newSuperview];
    if (!newSuperview) [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(fadeMenu) object:nil];
}
- (void)showMenu {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(fadeMenu) object:nil];
    if (_menu.hidden) return;
    if (_menu.alpha < 1) [UIView animateWithDuration:0.15 delay:0 options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                                        animations:^{ self->_menu.alpha = 1; } completion:nil];
    if (!_menuIsOpen && !_menuDragging) [self performSelector:@selector(fadeMenu) withObject:nil afterDelay:K_MENU_SHOWN];
}
- (void)fadeMenu {   // dim to 25% in Dimmed mode; fade to 0% in Auto-hide mode (UIKit hit-testing skips alpha 0)
    if (_menu.hidden || _menuIsOpen || _menuDragging) return;
    CGFloat target = _menuMode == DmMenuModeFade ? 0 : K_MENU_IDLE_ALPHA;
    [UIView animateWithDuration:0.4 delay:0 options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{ self->_menu.alpha = target; } completion:nil];
}
- (BOOL)menuRevealedBy:(UIEvent *)e { return e && _menuRevealedAt > 0 && e.timestamp == _menuRevealedAt; }
- (void)menuOpen:(BOOL)open { _menuIsOpen = open; if (open) kbd_reset(); else [self kbdReread]; [self showMenu]; }
- (void)setTouchFeedback:(BOOL)on {
    if (!on) { _touchFeedback = nil; return; }
    if (!_touchFeedback) { _touchFeedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight]; [_touchFeedback prepare]; }
}

// ---- Layout (points; computed inside the safe area) ----
- (void)arrange:(DmLayout)layout {
    if (CGRectEqualToRect(_layout.controls, layout.controls) && CGRectEqualToRect(_layout.game, layout.game) && _layout.separated == layout.separated && _layout.topSafeOnly == layout.topSafeOnly && _layout.customPicture == layout.customPicture) return;
    [self reset];   // A finger held across a pose change must not leave a key or game touch stuck.
    _layout = layout;
    [self setNeedsLayout];
}
/* r164 (01-4): safe/corner pedian bounds dos/tres veces y u
 * pedia safe dos veces (bounds+insets cada una), por toque y
 * por layout; una lectura por getter, mismos rects. */
- (CGRect)safe { CGRect b = self.bounds; return CGRectIntersection(_layout.controls, UIEdgeInsetsInsetRect(b, dm_game_safe_insets(b, self.safeAreaInsets, _layout.topSafeOnly))); }
- (CGRect)corner { if (_layout.separated) return self.safe; CGRect b = self.bounds; UIEdgeInsets i = dm_game_safe_insets(b, self.safeAreaInsets, NO); i.left *= K_CORNER_IN; i.right *= K_CORNER_IN; return UIEdgeInsetsInsetRect(b, i); }   // the rectangle the bottom-corner controls use; r144 (01-2): insets crudos (negativo/NaN/inf expandia o envenenaba el rect, safe ya saneaba)
/* r183 (01-1): quien ya tiene safe/corner (que en separated es safe)
 * pedia self.u y u rehacia safe entero (bounds+insets+interseccion)
 * en cada centro/radio; con el rect ya calculado, sin rehacerlo. En
 * no separated u sale de bounds, como antes, y el rect se ignora. */
- (CGFloat)uWithSafe:(CGRect)s {
    CGFloat base;
    if (_layout.separated) base = MIN(MIN(s.size.height / 430.0, s.size.width / 700.0), 1.3);
    else base = MIN(self.bounds.size.height / 430.0, 1.3);
    if (!isfinite(base) || base < 0) base = 0;   /* r189 (01-2): bounds/safe corruptos daban u NaN/negativo y recompute llegaba a lrint(NaN), UB; controles a cero */
    return base * (_padScale / 100.0);   // 1 = 430 points tall (iPhone Pro Max landscape) at 100%
}
- (CGFloat)u { return [self uWithSafe:_layout.separated ? self.safe : CGRectZero]; }
static CGPoint side(CGRect s, int right, CGFloat dx, CGFloat y) { return CGPointMake(right ? CGRectGetMaxX(s) - dx : CGRectGetMinX(s) + dx, y); }
- (BOOL)portraitControls { if (!_layout.separated) return NO; CGRect b = self.bounds; return b.size.height > b.size.width; }   /* r164 (01-4): bounds dos veces */
- (CGPoint)portraitThumbCenter:(BOOL)right {
    CGRect s = self.safe;
    return CGPointMake(CGRectGetMinX(s) + s.size.width * (right ? 0.72 : 0.28),
                       CGRectGetMinY(s) + s.size.height * 0.58);
}
- (CGPoint)faceCenter {   /* r173 (01-2): corner/u se calculaban antes del retrato (tirados) y faceGap/faceHitR rehacian u (safe/bounds) por llamada */
    if (self.portraitControls) return [self portraitThumbCenter:YES];
    CGRect s = self.corner; CGFloat u = [self uWithSafe:s];   /* r183 (01-1) */
    CGFloat edge = _layout.separated ? K_FACE_GAP * u + MAX(K_FACE_R * u * 1.25, 22) : 0;
    return side(s, 1, MAX(K_FACE_X * u, edge), CGRectGetMaxY(s) - MAX(K_PAD_Y * u, edge)); }
- (CGFloat)faceGap { return K_FACE_GAP * self.u; }
- (CGFloat)faceR { return K_FACE_R * self.u; }
- (CGFloat)faceHitR { return MAX(self.faceR * 1.25, _layout.separated ? 22 : 0); }
- (CGPoint)facePos:(int)b { CGPoint c = self.faceCenter; CGFloat g = K_FACE_GAP * self.u;   /* r186 (01-4): faceGap rehacia u (safe/bounds) tras faceCenter, por tecla */
    if (_swapFace) b ^= 1;   // B_A(0)<->B_B(1), B_X(2)<->B_Y(3): Switch positions <-> Xbox positions
    switch (b) { case B_A: return CGPointMake(c.x + g, c.y); case B_B: return CGPointMake(c.x, c.y + g); case B_X: return CGPointMake(c.x, c.y - g); default: return CGPointMake(c.x - g, c.y); } }
- (CGPoint)stickHome {
    if (self.portraitControls) {
        CGPoint p = [self portraitThumbCenter:NO];
        if (self.dpadOn) { CGFloat u = self.u; p.x -= (self.leftStickOn ? K_DPAD_R : K_STICK_R) * u + 6 * u; }   /* r173 (01-3): dpadR y el 6u rehacian u */
        return p;
    }
    CGRect s = self.corner; CGFloat u = [self uWithSafe:s];   /* r173 (01-3); r183 (01-1) */
    return side(s, 0, K_STICK_X * u, CGRectGetMaxY(s) - K_PAD_Y * u);
}
- (CGPoint)stickCentre:(int)i { return i ? _rCentre : self.stickHome; }
- (CGFloat)stickR:(int)i { return (i ? K_RSTICK_R : K_STICK_R) * self.u; }
- (BOOL)inRightArea:(CGPoint)p { CGRect b = _layout.controls; return p.x >= CGRectGetMaxX(b) - b.size.width * K_RSWIPE; }
- (CGPoint)dpadCenter {
    if (self.portraitControls) {
        CGPoint p = [self portraitThumbCenter:NO];
        if (self.leftStickOn) { CGFloat u = self.u; p.x += K_STICK_R * u + 6 * u; }   /* r176 (01-1): stickR:0 y el 6u rehacian u (safe/bounds) dos veces por dpadCenter en retrato */
        return p;
    }
    if (!self.leftStickOn) return self.stickHome;   // D-pad-only: sit in the bottom-left thumb corner
    CGRect s = self.corner; CGFloat u = [self uWithSafe:s];   /* r183 (01-1) */
    return side(s, 0, K_LOW_X * u, CGRectGetMaxY(s) - K_LOW_Y * u);
}
- (CGFloat)dpadR { return (self.leftStickOn ? K_DPAD_R : K_STICK_R) * self.u; }
static BOOL isDrop(int b) { return b == B_ZL || b == B_L || b == B_ZR || b == B_R; }
static BOOL isClick(int b) { return b == B_LS || b == B_RS; }
- (CGPoint)dropCenter:(int)b { CGRect s = self.safe; CGFloat u = [self uWithSafe:s];   /* r183 (01-1) */ BOOL z = b == B_ZL || b == B_ZR;
    CGFloat edge = _layout.separated ? 22 : 0;
    return side(s, b == B_ZR || b == B_R, MAX((z ? K_ZL_X : K_L_X) * u, edge), CGRectGetMinY(s) + MAX((z ? K_ZL_Y : K_L_Y) * u, edge)); }
- (CGFloat)dropR:(int)b { return (b == B_ZL || b == B_ZR ? K_ZL_R : K_L_R) * self.u; }
- (CGPoint)clickCenter:(int)b { CGRect s = self.safe; CGFloat u = [self uWithSafe:s];   /* r183 (01-1) */ CGFloat edge = _layout.separated ? 22 : 0;
    return side(s, b == B_RS, MAX(K_CLICK_X * u, edge), CGRectGetMinY(s) + MAX(K_ZL_Y * u, edge)); }
- (CGRect)pillRect:(int)b { CGRect s = self.safe; CGFloat u = [self uWithSafe:s],   /* r183 (01-1) */ w = K_PILL_W * u, h = K_PILL_H * u;
    CGPoint c = CGPointMake(CGRectGetMidX(s) + (b == B_PLUS ? K_PILL_DX : -K_PILL_DX) * u, CGRectGetMinY(s) + MAX(K_PILL_Y * u, _layout.separated ? 14 : 0));   // − on the left, + on the right
    return CGRectMake(c.x - w / 2, c.y - h / 2, w, h); }
- (CGPoint)defaultMenuCenter { CGRect s = self.safe; return CGPointMake(CGRectGetMidX(s), CGRectGetMinY(s) + MAX(K_PILL_Y * [self uWithSafe:s],   /* r183 (01-1) */ _layout.separated ? 14 : 0)); }
- (CGFloat)menuHitRadius { return MAX(K_MENU_R * self.u * 1.6, 22); }
- (CGRect)menuTravelArea {   // inset by the drawn button radius so the gear stays inside safe and top-centre remains reachable
    CGRect safe = self.safe;
    /* r191 (01-9): CGRectIsEmpty no detecta NaN como vacio:
     * un safe NaN (bounds corruptos) daba un area NaN y
     * dragMenu guardaba _menuPosition NaN en memoria. */
    if (CGRectIsNull(safe) || CGRectIsEmpty(safe) ||
        !isfinite(safe.origin.x) || !isfinite(safe.origin.y) ||
        !isfinite(safe.size.width) || !isfinite(safe.size.height)) return CGRectZero;
    CGFloat margin = MIN(K_MENU_R * [self uWithSafe:safe], MIN(safe.size.width, safe.size.height) / 2);   /* r183 (01-1) */
    return CGRectInset(safe, margin, margin);
}

static CGFloat dist(CGPoint a, CGPoint b) { return hypot(a.x - b.x, a.y - b.y); }
static CGFloat rectDist(CGPoint p, CGRect r) {
    CGFloat dx = MAX(MAX(CGRectGetMinX(r) - p.x, 0), p.x - CGRectGetMaxX(r));
    CGFloat dy = MAX(MAX(CGRectGetMinY(r) - p.y, 0), p.y - CGRectGetMaxY(r));
    return hypot(dx, dy);
}
- (BOOL)menuPositionLeavesControlsFree:(CGPoint)p {   // keep the gear's hit area off every visible control's footprint
    if (_tap || _padOff) return YES;
    /* r173 (01-5): menuHitRadius/stickR/dpadR/faceGap/faceR/dropR
     * rehacian u pese al u local, en cada menuCenter/arrastre. */
    CGFloat u = self.u, mr = K_MENU_R * u, hr = MAX(K_MENU_R * u * 1.6, 22);
    BOOL leftOn = self.leftStickOn, dpadOn = self.dpadOn, clicksOn = self.stickClicksOn;   /* r175 (01-5): dpadOn/stickClicksOn pedidos por tecla en cada menuCenter/arrastre */
    if (leftOn && dist(p, self.stickHome) <= K_STICK_R * u + hr) return NO;
    if (dpadOn && dist(p, self.dpadCenter) <= (leftOn ? K_DPAD_R : K_STICK_R) * u + hr) return NO;
    /* r162 (01-10): facePos por tecla recomputaba faceCenter
     * (corner/safe) y faceGap, y faceR/self.u por tecla, en cada
     * menuCenter (layout y arrastre del engranaje); centro, hueco
     * y radio una vez, mismas posiciones que facePos. */
    CGPoint fc = self.faceCenter; CGFloat gap = K_FACE_GAP * u, fr = K_FACE_R * u;   /* r173 (01-5) */
    if (dist(p, fc) <= gap + mr) return NO;
    BOOL swap = _swapFace;   /* r188 (01-5): residual de r187 (01-3), _swapFace leido por tecla tambien aqui, por menuCenter/arrastre */
    for (int b = B_A; b <= B_Y; b++) {
        int bb = swap ? b ^ 1 : b;
        CGPoint fp = bb == B_A ? CGPointMake(fc.x + gap, fc.y) : bb == B_B ? CGPointMake(fc.x, fc.y + gap)
                   : bb == B_X ? CGPointMake(fc.x, fc.y - gap) : CGPointMake(fc.x - gap, fc.y);
        if (dist(p, fp) <= fr + hr) return NO;
    }
    for (int i = 0; i < (int)(sizeof k_btns / sizeof *k_btns); i++) {
        int b = k_btns[i]; BOOL click = isClick(b), drop = isDrop(b);   /* r186 (01-3): isClick dos veces por tecla (guarda y rama) e isDrop en la misma pasada */
        if (click && !clicksOn) continue;   /* r175 (01-5) */
        if (drop) { if (dist(p, [self dropCenter:b]) <= (b == B_ZL || b == B_ZR ? K_ZL_R : K_L_R) * u + hr) return NO; }   /* r173 (01-5) */
        else if (click) { if (dist(p, [self clickCenter:b]) <= K_CLICK_R * u + hr) return NO; }
        else { if (rectDist(p, [self pillRect:b]) <= mr + 4 * u) return NO; }
    }
    return YES;
}
- (CGPoint)menuCenter {
    CGRect area = self.menuTravelArea;
    if (_menuMoved && !CGRectIsEmpty(area)) {
        CGPoint area_origin = area.origin; CGSize area_size = area.size;   /* r187 (01-1): origen/tamano de area pedidos dos veces por menuCenter, como en dragMenu r185 (01-5) */
        CGPoint p = CGPointMake(area_origin.x + _menuPosition.x * area_size.width,
                                area_origin.y + _menuPosition.y * area_size.height);
        if ([self menuPositionLeavesControlsFree:p]) return p;
    }
    return self.defaultMenuCenter;
}
- (void)dragMenu:(UIPanGestureRecognizer *)pan {
    UIGestureRecognizerState state = pan.state;
    _menuDragging = state == UIGestureRecognizerStateBegan || state == UIGestureRecognizerStateChanged;
    /* r156 (01-6): showMenu en cada Changed cancelaba el fade
     * pendiente por movimiento; Began ya lo cancelo y dejo alpha=1,
     * y fadeMenu no corre con _menuDragging. */
    if (state != UIGestureRecognizerStateChanged) [self showMenu];
    CGRect area = self.menuTravelArea;
    if (state == UIGestureRecognizerStateCancelled || state == UIGestureRecognizerStateFailed || CGRectIsEmpty(area)) {
        _menu.center = self.menuCenter;
        return;
    }
    CGPoint delta = [pan translationInView:self];
    /* r191 (01-9): un delta/centro NaN producia target NaN con
     * las macros MIN/MAX y se persistia como posicion. */
    if (!isfinite(delta.x) || !isfinite(delta.y) ||
        !isfinite(_menu.center.x) || !isfinite(_menu.center.y)) {
        _menu.center = self.menuCenter;
        return;
    }
    [pan setTranslation:CGPointZero inView:self];
    CGPoint center = _menu.center;
    CGFloat area_min_x = CGRectGetMinX(area), area_max_x = CGRectGetMaxX(area);   /* r185 (01-5): bordes/origen/tamano de area pedidos al acotar y otra vez al guardar la posicion, por movimiento */
    CGFloat area_min_y = CGRectGetMinY(area), area_max_y = CGRectGetMaxY(area);
    CGPoint area_origin = area.origin; CGSize area_size = area.size;   /* r185 (01-5) */
    CGPoint target = CGPointMake(MIN(area_max_x, MAX(area_min_x, center.x + delta.x)),
                                 MIN(area_max_y, MAX(area_min_y, center.y + delta.y)));
    if (_menuDragging) {
        _menu.center = target;
        return;
    }
    if (state == UIGestureRecognizerStateEnded) {
        if (dist(target, self.defaultMenuCenter) <= K_MENU_R * self.u) {
            _menuMoved = NO;
            if (!_ignoreSaved) [NSUserDefaults.standardUserDefaults removeObjectForKey:k_menu_position_key];
        } else if ([self menuPositionLeavesControlsFree:target]) {
            _menuPosition = CGPointMake((target.x - area_origin.x) / area_size.width,   /* r185 (01-5) */
                                        (target.y - area_origin.y) / area_size.height);
            _menuMoved = YES;
            if (!_ignoreSaved) [NSUserDefaults.standardUserDefaults setObject:NSStringFromCGPoint(_menuPosition) forKey:k_menu_position_key];
        }
    }
    _menu.center = self.menuCenter;
}
- (CGFloat)buttonDistance:(int)b point:(CGPoint)p {
    CGFloat u = self.u; BOOL separated = _layout.separated;   /* r175 (01-6): separated leido tres/cuatro veces por tecla en cada btnAt */
    if (isDrop(b)) { BOOL z = b == B_ZL || b == B_ZR; return dist(p, [self dropCenter:b]) / MAX((z ? K_ZL_R : K_L_R) * u * 1.35, separated ? 22 : 0); }   /* r173 (01-6): dropR rehacia u pese al u local, por tecla en btnAt; r187 (01-2): isDrop ya comparo ZL/ZR y el radio los re-comparaba */
    if (isClick(b)) return dist(p, [self clickCenter:b]) / MAX(K_CLICK_R * u * 1.35, separated ? 22 : 0);
    CGRect r = CGRectInset([self pillRect:b], -8 * u, -8 * u);
    if (!separated && !CGRectContainsPoint(r, p)) return CGFLOAT_MAX;
    CGFloat min_sep = separated ? 28 : 0;   /* r187 (01-2): el minimo separated calculado para w y otra vez para h, por tecla pill en btnAt */
    CGFloat w = MAX(r.size.width, min_sep), h = MAX(r.size.height, min_sep);
    return MAX(fabs(p.x - CGRectGetMidX(r)) / (w / 2), fabs(p.y - CGRectGetMidY(r)) / (h / 2));
}
/* r164 (01-2): menuTakes rehacia buttonDistance del hit que
 * btnAt acababa de calcular (safe/u por tecla otra vez). */
- (int)btnAt:(CGPoint)p distance:(CGFloat *)outDistance {   // Locked at touch-down; nearest normalized target wins overlapping separated-layout hits.
    int best = -1; CGFloat distance = 1;
    BOOL clicksOn = self.stickClicksOn, separated = _layout.separated;   /* r174 (01-3): stickClicksOn por tecla click y separated por acierto, por toque */
    for (int i = 0; i < (int)(sizeof k_btns / sizeof *k_btns); i++) { int b = k_btns[i];
        if (isClick(b) && !clicksOn) continue;
        CGFloat d = [self buttonDistance:b point:p];
        if (d <= 1 && (best < 0 || d < distance)) {
            best = b; distance = d;
            if (!separated) break;   /* r174 (01-3) */
        }
    }
    if (outDistance) *outDistance = distance;
    return best;
}
- (int)btnAt:(CGPoint)p { return [self btnAt:p distance:NULL]; }
- (BOOL)menuTakes:(CGPoint)p {   // the menu button takes a touch in its hit circle unless a locked key's target is nearer (the drawn keys are hidden in Tap and with a controller)
    if (_menu.hidden || _menuDragging || _extActive) return NO;
    CGFloat distance = dist(p, _menu.center), radius = self.menuHitRadius;
    if (distance > radius) return NO;
    if (_tap || _padOff || (_layout.separated && !CGRectContainsPoint(_layout.controls, p))) return YES;
    CGFloat hitDistance = 1; int hit = [self btnAt:p distance:&hitDistance];   /* r164 (01-2) */
    return hit < 0 || distance / radius < hitDistance;
}
- (uint64_t)faceAt:(CGPoint)p {   // keys under the finger in the diamond (between two keys both count)
    /* r164 (01-1): facePos por tecla recomputaba faceCenter
     * (corner/safe/u) y faceGap, en cada toque/movimiento;
     * centro y hueco una vez, mismas posiciones que facePos. */
    /* r173 (01-7): faceHitR/faceGap rehacian u por toque/movimiento */
    CGFloat u = self.u;
    uint64_t m = 0; CGFloat r = MAX(K_FACE_R * u * 1.25, _layout.separated ? 22 : 0);
    CGPoint c = self.faceCenter; CGFloat g = K_FACE_GAP * u;
    BOOL swap = _swapFace;   /* r187 (01-3): _swapFace leido por tecla en cada toque/movimiento */
    for (int b = B_A; b <= B_Y; b++) {
        int bb = swap ? b ^ 1 : b;
        CGPoint fp = bb == B_A ? CGPointMake(c.x + g, c.y) : bb == B_B ? CGPointMake(c.x, c.y + g)
                   : bb == B_X ? CGPointMake(c.x, c.y - g) : CGPointMake(c.x - g, c.y);
        if (dist(p, fp) <= r) m |= 1ull << b;
    }
    return m;
}
- (uint64_t)dpadAt:(CGPoint)p {   // 8 directions: 45° each, diagonals press two keys; a small centre circle counts as none
    CGPoint c = self.dpadCenter; CGFloat dx = p.x - c.x, dy = p.y - c.y;
    if (hypot(dx, dy) < (self.leftStickOn ? K_DPAD_R : K_STICK_R) * self.u * 0.25) return 0;   /* r186 (01-5): dpadR rehacia u tras dpadCenter, por toque/movimiento */
    double a = atan2(-dy, dx) * 180 / M_PI; uint64_t m = 0;
    if (a > -67.5 && a < 67.5) m |= 1ull << B_RIGHT;
    if (a > 22.5 && a < 157.5) m |= 1ull << B_UP;
    if (a > 112.5 || a < -112.5) m |= 1ull << B_LEFT;
    if (a < -22.5 && a > -157.5) m |= 1ull << B_DOWN;
    return m;
}
/* r164 (01-3): recompute pedia stickR otra vez tras knobOffset
 * (u/safe por stick y por toque); el radio sale de la misma
 * pasada. Sin stick, R es el de siempre y el offset cero. */
- (CGPoint)knobOffset:(int)i radius:(CGFloat *)outRadius {   // knob offset from the stick centre (clamped to the stick radius)
    CGFloat R = [self stickR:i];
    if (outRadius) *outRadius = R;
    if (!_stick[i]) return CGPointZero;
    CGPoint h = [self stickCentre:i]; CGFloat dx = _stickNow[i].x - h.x, dy = _stickNow[i].y - h.y, d = hypot(dx, dy);
    /* r190 (01-1): r189 saneo u, pero un centro/radio corrupto
     * (safe/corner NaN o infinito) seguia dando dx/dy NaN y
     * recompute llegaba a lrint(NaN), UB. Sin geometria finita
     * el stick queda a cero, como con u a cero. */
    if (!isfinite(R) || R <= 0 || !isfinite(dx) || !isfinite(dy) || !isfinite(d)) return CGPointZero;
    if (d > R) { CGFloat scale = R / d; dx *= scale; dy *= scale; }   /* r187 (01-4): R/d calculado para dx y otra vez para dy, por stick y toque (y en refresh, abajo) */
    return CGPointMake(dx, dy);
}
- (CGPoint)knobOffset:(int)i { return [self knobOffset:i radius:NULL]; }

// ---- Touch ----
- (void)recompute {
    uint64_t face = 0; for (NSNumber *fv in _faceOf.objectEnumerator) face |= fv.unsignedLongLongValue;   /* r175 (01-2): objectForKey por toque en cada recompute; solo hacen falta los valores */
    uint64_t btn = 0, dpad = 0;
    for (UITouch *t in _owner) { uint64_t v = [_owner objectForKey:t].unsignedLongLongValue; int c = (int)(v & 0xff);
        if (c == C_BTN) btn |= 1ull << (v >> 8);
        else if (c == C_DPAD) dpad |= [self dpadAt:[t locationInView:self]]; }
    int32_t ax[4] = {0};
    for (int i = 0; i < 2; i++) {
        if (!_stick[i]) continue;   /* r175 (01-3): knobOffset/stickR (u/safe) por stick aunque no hubiera dedo y el eje quedara a cero, en cada movimiento */
        CGFloat R; CGPoint o = [self knobOffset:i radius:&R]; CGFloat d = hypot(o.x, o.y), dz = R * K_DEAD;   /* r164 (01-3) */
        if (!isfinite(d) || !isfinite(R) || R <= 0 || d <= dz) continue;   /* r190 (01-1): guarda final antes de lrint */
        CGFloat m = fmin((d - dz) / (R * K_FULL - dz), 1) / d;   // outside the dead zone: 0 rising to full at the full-tilt radius
        ax[i * 2] = (int32_t)lrint(o.x * m * 32767); ax[i * 2 + 1] = (int32_t)lrint(-o.y * m * 32767);   // host: up is positive; rounded so full tilt is exactly 32767
    }
    uint64_t old_face = _faceBits, old_dpad = _dpadBits, old_btn = _btnBits;   /* r188 (01-7): los bits anteriores en changed y otra vez en pressed, por recompute */
    BOOL changed = face != old_face || dpad != old_dpad || btn != old_btn;
    uint64_t all = face | dpad | btn;   /* r174 (01-4): face|dpad|btn rehecho en pressed y al publicar, por touchesMoved */
    uint64_t pressed = all & ~(old_face | old_dpad | old_btn);
    BOOL stick0 = _stick[0] != nil, stick1 = _stick[1] != nil;   /* r188 (01-7): _stick[0] en gripping y otra vez al decidir el refresh */
    unsigned gripping = (stick0 ? 1u : 0) | (stick1 ? 2u : 0);
    if (pressed || (gripping & ~_hapticSticks)) {
        [_touchFeedback impactOccurredWithIntensity:0.6]; [_touchFeedback prepare];
    }
    _hapticSticks = gripping;
    /* r159 (01-9): touchesMoved sin cambio de tupla (dedo quieto en
     * zona muerta, eventos repetidos) tomaba g_mu, reescribia
     * g_touch_* y republicaba; publish ya dedupaba la salida
     * (r153 (01-1)) pero no el lock. Sin cambio tactil no hay nada
     * nuevo: ext/teclado/shake y los bloqueos publican por su
     * cuenta, y la primera vez (_touchValid NO) siempre publica
     * (una vista nueva no hereda el g_touch de la anterior). */
    BOOL same = _touchValid && !changed &&   /* r176 (01-2): face/dpad/btn comparados otra vez tras changed, por recompute */
                ax[0] == _touchAx[0] && ax[1] == _touchAx[1] && ax[2] == _touchAx[2] && ax[3] == _touchAx[3];
    _faceBits = face; _dpadBits = dpad; _btnBits = btn;
    if (!same) {
        _touchValid = YES; memcpy(_touchAx, ax, sizeof ax);
        pthread_mutex_lock(&g_mu);
        g_touch_btn = all; g_touch_lx = ax[0];   /* r174 (01-4) */ g_touch_ly = ax[1]; g_touch_rx = ax[2]; g_touch_ry = ax[3];
        pthread_mutex_unlock(&g_mu);
        publish();
    }
    BOOL stick = stick0;   // only the left stick is drawn: the right one needs no refresh; r188 (01-7)
    if (changed || stick || _stickShown) [self refresh];   // also refresh on the stick release so the knob returns to the centre
    _stickShown = stick;
}
// Touches no control takes go to the game's touch screen, normalized on front_ios.m's actual 16:9 viewport (including portrait and tabletop splits): Super Mario Galaxy's pointer in handheld mode (profile op_mode). The host reports them only in handheld mode, as on the Switch (hle_hid.c touch_read)
- (void)pushGame {
    /* r112-13: publish() se gateaba con alerta/prompt
     * (r108-11) pero la pantalla tactil del juego no: un
     * dedo (o el extTap del overlay) tras la tarjeta
     * seguia llegando al juego. */
    if (entrada_bloqueada()) { dm_touch_set(NULL, 0); return; }
    CGRect b = _layout.game;
    if (b.size.width <= 0 || b.size.height <= 0) { dm_touch_set(NULL, 0); return; }
    dm_touch t[16]; int n = 0;
    for (int i = 0; i < 16; i++) { UITouch *gt = _game[i]; if (gt) {   /* r174 (01-6): _game[i] en la condicion y al pedir el punto, por pushGame */
        CGPoint p = dm_game_touch_point(b, [gt locationInView:self]);
        t[n++] = (dm_touch){(uint32_t)i, (float)p.x, (float)p.y};
    } }
    if (_extTapOn && n < 16) {
        /* r114-19: con el hueco 15 ocupado por un dedo real
         * el extTap no salia, y si ese dedo se levantaba
         * dentro de los ~80 ms el toque aparecia de golpe
         * al final. Usar cualquier hueco libre: el id es
         * arbitrario para el host. */
        int hueco = 15; BOOL libre = !_game[hueco];   /* r176 (01-3): _game[hueco] re-pedido tras el barrido en cada pushGame con extTap */
        if (!libre)
            for (int i = 0; i < 16; i++)
                if (!_game[i]) { hueco = i; libre = YES; break; }
        if (libre) {
            CGPoint p = dm_game_touch_point(b, _extTap);
            t[n++] = (dm_touch){(uint32_t)hueco,
                                (float)p.x, (float)p.y};
        }
    }
    dm_touch_set(t, n);
}
// A short tap on the Swift overlay's floating stick was not a drag: it
// goes to the game's touch screen as a brief contact at that point
// (fractions of the overlay, which covers this view), mapped on the
// game viewport like an unclaimed touch. Held ~80 ms so the host's
// touch poll sees it; a reset or a newer tap cancels the old expiry.
- (void)extTapX:(double)fx y:(double)fy {
    if (!isfinite(fx) || !isfinite(fy)) return;
    if (entrada_bloqueada()) return;   // r112-13
    // r103: fx/fy son coordenadas de ventana; convertir a
    // esta vista (overlay y gamepad pueden no coincidir).
    CGPoint p = self.window
        ? [self convertPoint:CGPointMake(fx, fy) fromView:nil]
        : CGPointMake(fx, fy);
    if (!dm_game_touch_begins(_layout, p)) return;
    /* r115-15: con los 16 huecos ocupados el extTap
     * quedaba puesto sin mostrarse y aparecia tarde si
     * un dedo se levantaba dentro de los ~80 ms. Sin
     * hueco libre al llegar, se descarta (y cancela un
     * extTap anterior aun pendiente). */
    BOOL huecoLibre = NO;
    for (int i = 0; i < 16; i++) if (!_game[i]) { huecoLibre = YES; break; }
    if (!huecoLibre) { _extTapOn = NO; _extTapGen++; return; }
    _extTap = p; _extTapOn = YES;
    _extTapGen++;
    [self pushGame];
    /* r148 (01-4): cada tap encolaba su dispatch_after; la
     * generacion anulaba el efecto de los viejos pero no su
     * acumulacion si el overlay llama muy rapido. Un solo
     * temporizador que al vencer mira el deadline del ultimo tap
     * y se reprograma solo si aun no toca expirar. */
    /* r236 (01-1): el plazo era de reloj de pared
     * y el temporizador de dispatch_after es
     * monotónico: un salto de hora
     * hacia atrás dejaba el tap puesto reprogramándose
     * hasta que la pared alcanzara el plazo (horas con
     * el toque fantasma en la pantalla del juego), y
     * uno hacia delante lo expiraba al primer tick.
     * Mismo reloj monotónico que el temporizador. */
    _extTapDeadline = CACurrentMediaTime() + 0.08;
    if (!_extTapTimerOn) { _extTapTimerOn = YES; [self extTapExpireIn:0.08]; }
}
- (void)extTapExpireIn:(double)delay {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        double left = self->_extTapDeadline - CACurrentMediaTime(); /* r236 (01-1) */
        BOOL tapOn = self->_extTapOn;   /* r172 (01-8): _extTapOn leido en la reprogramacion y otra vez al expirar */
        if (tapOn && left > 0) { [self extTapExpireIn:left]; return; }
        self->_extTapTimerOn = NO;
        if (!tapOn) return;
        self->_extTapOn = NO;
        [self pushGame];
    });
}
- (BOOL)gameBegin:(UITouch *)t {
    if (!dm_game_touch_begins(_layout, [t locationInView:self])) { [_owner setObject:@(C_OUTSIDE) forKey:t]; return NO; }
    for (int i = 0; i < 16; i++) if (!_game[i]) { _game[i] = t; [_owner setObject:@(C_GAME | (uint64_t)i << 8) forKey:t]; return YES; }
    /* r113-18: con los 16 huecos llenos el dedo quedaba
     * sin owner y touchesMoved lo ignoraba para siempre,
     * aunque un hueco se liberara con el dedo aun puesto;
     * como C_OUTSIDE reintenta al moverse sobre la foto. */
    [_owner setObject:@(C_OUTSIDE) forKey:t];
    return NO;
}
// While an offline HTML page is shown over the picture (web_apple.m front_web_touch), a touch no control would take goes to the page instead of the game's touch screen:
// the gamepad lets it through. The same tests as touchesBegan
int front_web_touch(void);
- (BOOL)controlAt:(CGPoint)p {
    BOOL separated = _layout.separated;   /* r176 (01-4): separated leido en la guarda y en cada radio, por hitTest */
    if (_padOff || (separated && !CGRectContainsPoint(_layout.controls, p))) return NO;
    if (_tap) return NO;
    if ([self btnAt:p] >= 0) return YES;
    /* r173 (01-4): faceGap/faceR/faceHitR/dpadR/stickR rehacian u
     * (safe/bounds) cinco veces por hitTest; u y radios una vez,
     * como en r166 (01-9), mismas formulas. */
    CGFloat tu = self.u; BOOL leftOn = self.leftStickOn; CGFloat faceRr = K_FACE_R * tu;
    CGFloat sep22 = separated ? 22 : 0;   /* r187 (01-5): el suelo separated calculado en cada radio, por hitTest (residual de r176 (01-4), que dejo separated local) */
    if (dist(p, self.faceCenter) / (K_FACE_GAP * tu + MAX(faceRr * 1.6, MAX(faceRr * 1.25, sep22))) <= 1) return YES;   /* r176 (01-4) */
    if (self.dpadOn && dist(p, self.dpadCenter) / MAX((leftOn ? K_DPAD_R : K_STICK_R) * tu * K_DPAD_GRAB, sep22) < 1) return YES;
    if (leftOn && !_stick[0] && dist(p, self.stickHome) / MAX(K_STICK_R * tu * K_STICK_GRAB, sep22) < 1) return YES;
    return self.rightStickOn && !_stick[1] && [self inRightArea:p];
}
- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)e {
    UIView *v = [super hitTest:p withEvent:e];   // before showMenu: an auto-hidden button (alpha 0) is skipped, so the touch that brings it back does not open it
    if (_menuMode == DmMenuModeFade && e && e.type == UIEventTypeTouches) {   // every touch, also one a web view below takes (nil)
        if (_menu.alpha == 0) _menuRevealedAt = e.timestamp;
        [self showMenu];
    }
    return v == self && front_web_touch() && ![self controlAt:p] ? nil : v;
}
static BOOL isDirectScreenTouch(UITouch *t) {
    if (![t respondsToSelector:@selector(type)]) return YES;
    UITouchType type = t.type;   /* r187 (01-9): t.type pedido en las dos comparaciones, por toque que revela */
    return type != UITouchTypeIndirect && type != UITouchTypeIndirectPointer;
}
- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    BOOL game = NO;
    if (_menuMode == DmMenuModeFade) [self showMenu];
    UITouch *revela = nil;
    if (_kbHidden && !_padConnected) {
        for (UITouch *t in ts) {
            if (isDirectScreenTouch(t)) {
                _kbHidden = NO;
                [self updateControlsVisibility];
                revela = t;
                break;
            }
        }
    }
    BOOL separated = _layout.separated;   /* r176 (01-5): separated leido por toque y en cada radio al bajar dedos */
    BOOL tap = _tap; CGRect controls_rect = _layout.controls;   /* r187 (01-6): _tap y _layout.controls leidos por toque al bajar dedos */
    for (UITouch *t in ts) {
        /* r115-14: el toque que revela los controles
         * ocultos por teclado seguia el flujo normal y
         * pulsaba el control bajo el dedo; como el menu
         * fade, el toque que revela no actua. */
        if (t == revela) { [_owner setObject:@(C_NONE) forKey:t]; continue; }
        if (_padOff) { game |= [self gameBegin:t]; continue; }
        CGPoint p = [t locationInView:self];
        if (separated && !CGRectContainsPoint(controls_rect, p)) { game |= [self gameBegin:t]; continue; }   /* r176 (01-5); r187 (01-6) */
        int hit = tap ? -1 : [self btnAt:p];   // the menu button took its own touches (menuTakes)
        if (hit >= 0) { [_owner setObject:@(C_BTN | (uint64_t)hit << 8) forKey:t]; continue; }
        if (tap) { game |= [self gameBegin:t]; continue; }   /* r187 (01-6) */
        // diamond, D-pad, left stick: take the one with the smallest distance / grab radius, if it is <= 1
        CGFloat best = 1; int kind = C_NONE, idx = 0;
        /* r166 (01-9): faceGap/faceR/faceHitR/dpadR/stickR pedian
         * self.u (y leftStickOn dos veces) por toque; u y radios una
         * vez, con las mismas formulas de los getters. */
        CGFloat tu = self.u; BOOL leftOn = self.leftStickOn;
        CGFloat faceRr = K_FACE_R * tu;
        CGFloat sep22 = separated ? 22 : 0;   /* r188 (01-6): residual de r187 (01-5), el suelo separated en cada radio tambien al bajar el dedo */
        CGFloat f = dist(p, self.faceCenter) / (K_FACE_GAP * tu + MAX(faceRr * 1.6, MAX(faceRr * 1.25, sep22))); if (f <= best) { best = f; kind = C_FACE; }   /* r176 (01-5) */
        if (self.dpadOn) { CGFloat d = dist(p, self.dpadCenter) / MAX((leftOn ? K_DPAD_R : K_STICK_R) * tu * K_DPAD_GRAB, sep22); if (d < best) { best = d; kind = C_DPAD; } }
        if (leftOn && !_stick[0]) { CGFloat s = dist(p, self.stickHome) / MAX(K_STICK_R * tu * K_STICK_GRAB, sep22); if (s < best) { best = s; kind = C_STICK; } }
        if (kind == C_NONE && self.rightStickOn && !_stick[1] && [self inRightArea:p]) { kind = C_STICK; idx = 1; _rCentre = p; }   // the right stick: centred where the touch lands
        if (kind == C_FACE) { uint64_t fv = [self faceAt:p]; [_owner setObject:@(C_FACE) forKey:t]; [_faceOf setObject:@(fv) forKey:t]; _faceCacheTouch = t; _faceCacheVal = fv; }   /* r181 (01-9) */
        else if (kind == C_DPAD) [_owner setObject:@(C_DPAD) forKey:t];
        else if (kind == C_STICK) { [_owner setObject:@(C_STICK | (uint64_t)idx << 8) forKey:t]; _stick[idx] = t; _stickNow[idx] = p; }
        else game |= [self gameBegin:t];
    }
    if (game) [self pushGame];
    [self recompute];
}
- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    BOOL game = NO;
    for (UITouch *t in ts) {
        uint64_t v = [_owner objectForKey:t].unsignedLongLongValue; int c = (int)(v & 0xff);
        /* r174 (01-5): locationInView por toque aunque el dueno
         * fuera C_BTN/C_NONE/C_GAME (p sin usar) en cada
         * touchesMoved; solo donde se usa, y v>>8 una vez. */
        if (c == C_FACE) { uint64_t f = [self faceAt:[t locationInView:self]];   /* r154 (01-1): boxeaba un NSNumber y reescribia el mapa en cada touchesMoved aunque el dedo siguiera sobre las mismas teclas */
            /* r181 (01-9): la busqueda en _faceOf solo para no reescribir el mismo valor, por movimiento; cache del ultimo toque */
            uint64_t cur = t == _faceCacheTouch ? _faceCacheVal : [_faceOf objectForKey:t].unsignedLongLongValue;
            if (cur != f) [_faceOf setObject:@(f) forKey:t];
            _faceCacheTouch = t; _faceCacheVal = f; }
        else if (c == C_STICK) { CGPoint p = [t locationInView:self]; uint64_t idx = v >> 8; _stickNow[idx] = p;   /* r174 (01-5) */
            if (idx == 1) { CGPoint centre = _rCentre; CGFloat d = dist(p, centre), R = [self stickR:1];   // the right stick's centre follows a finger past its radius, so turning back responds at once; r187 (01-7): _rCentre leido en dist y otra vez por eje, por movimiento
                if (d > R) _rCentre = CGPointMake(p.x - (p.x - centre.x) * R / d, p.y - (p.y - centre.y) * R / d); } }
        else if (c == C_GAME) game = YES;
        else if (c == C_OUTSIDE && dm_game_touch_enters(_layout, [t locationInView:self])) game |= [self gameBegin:t];   /* r174 (01-5) */   // from beside the picture onto it: a press at the edge, as a finger sliding from a console's bezel onto its screen
    }
    if (game) [self pushGame];
    [self recompute];
}
- (void)endTouches:(NSSet<UITouch *> *)ts tapped:(BOOL)ended {
    BOOL game = NO;
    /* r181 (01-1): el pre-barrido buscaba cada toque en _owner y el
     * bucle principal lo volvia a buscar; una pasada, y el pushGame
     * de ended sigue antes de limpiar _game (huecos diferidos en
     * mascara; pushGame solo lee _game/_extTap, no _owner/_faceOf). */
    BOOL anyGame = NO; uint32_t clearGame = 0;
    for (UITouch *t in ts) {
        uint64_t v = [_owner objectForKey:t].unsignedLongLongValue; uint64_t idx = v >> 8; int kind = (int)(v & 0xff);   /* r176 (01-6): v>>8 dos veces y _faceOf buscado tambien para toques sin cara (solo C_FACE entra en _faceOf), por fin de toque; r187 (01-8): v&0xff recalculado en las dos comparaciones */
        if (kind == C_GAME) { anyGame = YES; if (idx < 16) { clearGame |= 1u << idx; game = YES; } }
        [_owner removeObjectForKey:t]; if (kind == C_FACE) [_faceOf removeObjectForKey:t]; if (t == _faceCacheTouch) _faceCacheTouch = nil;   /* r181 (01-9) */
        for (int i = 0; i < 2; i++) if (t == _stick[i]) _stick[i] = nil;
    }
    if (ended && anyGame) [self pushGame];   // where the finger left the glass can be past its last move: the game reads the lift there
    for (int i = 0; i < 16; i++) if (clearGame >> i & 1) _game[i] = nil;
    /* r115-16: un dedo C_OUTSIDE estacionario sobre la
     * foto (sin hueco al bajar, r113-18) no reintentaba
     * si un hueco se liberaba sin que se moviera: no
     * hay touchesMoved nuevo. Reintentar los C_OUTSIDE
     * al terminar toques; gameBegin revalida begins y
     * hueco, y el de fuera de la foto sigue fuera. */
    /* r154 (01-2): allKeys asignaba un array en cada fin de toque
     * aunque no hubiera ningun C_OUTSIDE que reintentar; la copia
     * solo hace falta si existe uno (gameBegin muta _owner). */
    /* r175 (01-10): se barria _owner entero para saber si habia un
     * C_OUTSIDE y otra vez (allKeys + objectForKey por toque) para
     * reintentarlo, en cada fin de toque; los de fuera se recogen en
     * la primera pasada (array solo si hay alguno) y se revalidan
     * igual antes de gameBegin, que muta _owner. */
    /* r182 (01-6): con los 16 huecos de _game ocupados tras limpiar
     * los diferidos, gameBegin no puede aceptar ningun C_OUTSIDE
     * (exige hueco libre) y solo reescribiria el mismo C_OUTSIDE:
     * el barrido de _owner entero por fin de toque sobra. */
    BOOL huecoLibre = NO;
    for (int i = 0; i < 16; i++) if (!_game[i]) { huecoLibre = YES; break; }
    NSMutableArray<UITouch *> *outside = nil;
    if (huecoLibre) for (UITouch *t in _owner)
        if (([_owner objectForKey:t].unsignedLongLongValue & 0xff) == C_OUTSIDE) {
            if (!outside) outside = [NSMutableArray array];
            [outside addObject:t];
        }
    if (outside) for (UITouch *t in outside)
        if (([_owner objectForKey:t].unsignedLongLongValue & 0xff) == C_OUTSIDE)
            game |= [self gameBegin:t];
    if (game) [self pushGame];
    [self recompute];
}
- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { [self endTouches:ts tapped:YES]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { [self endTouches:ts tapped:NO]; }
- (void)reset {
    [_owner removeAllObjects]; [_faceOf removeAllObjects]; _faceCacheTouch = nil; _stick[0] = _stick[1] = nil;   /* r181 (01-9) */ for (int i = 0; i < 16; i++) _game[i] = nil; _extTapOn = NO; _extTapGen++;
    /* r116-12: ext_clear() publicaba con el tactil aun
     * puesto (g_touch solo cae en recompute): un estado
     * transitorio de lo que se esta soltando. Limpiar
     * el overlay bajo g_mu sin publicar y que el
     * publish de recompute salga ya a cero entero. */
    pthread_mutex_lock(&g_mu); ext_clear_locked(); pthread_mutex_unlock(&g_mu);
    [self pushGame]; [self recompute];
}

// ---- Shapes ----
static CGPathRef circlePath(CGPoint c, CGFloat r) { return CGPathCreateWithEllipseInRect(CGRectMake(c.x - r, c.y - r, 2 * r, 2 * r), NULL); }
static CGPathRef dropPath(CGPoint c, CGFloat r, CGFloat tipAngle, CGFloat round) {   // teardrop: circle + two tangents meeting at the tip, tip slightly rounded
    CGFloat d = r * K_DROP_TIP, th = acos(r / d);
    CGPoint tip = CGPointMake(c.x + d * cos(tipAngle), c.y + d * sin(tipAngle));
    CGFloat a1 = tipAngle + th, a2 = tipAngle - th;   /* r171 (01-1): tipAngle+-th se recalculaba en p1/p2 y en el arco */
    CGPoint p1 = CGPointMake(c.x + r * cos(a1), c.y + r * sin(a1)), p2 = CGPointMake(c.x + r * cos(a2), c.y + r * sin(a2));   /* r171 (01-1) */
    CGMutablePathRef p = CGPathCreateMutable();
    CGPathMoveToPoint(p, NULL, p2.x, p2.y);
    CGPathAddArcToPoint(p, NULL, tip.x, tip.y, p1.x, p1.y, round);
    CGPathAddArc(p, NULL, c.x, c.y, r, a1, a2 + 2 * M_PI, false);   /* r171 (01-1) */
    CGPathCloseSubpath(p); return p;
}
static CGPathRef armPath(CGPoint c, CGFloat R, CGFloat w, CGFloat in, CGFloat angle, CGFloat round) {   // one D-pad arm: an upward pentagon (tip toward the centre) rotated by angle around the centre
    CGPoint v[5] = {{-w, -R}, {w, -R}, {w, -(in + w)}, {0, -in}, {-w, -(in + w)}};
    CGFloat cs = cos(angle), sn = sin(angle);
    for (int i = 0; i < 5; i++) { CGFloat vx = v[i].x, vy = v[i].y; v[i] = CGPointMake(c.x + vx * cs - vy * sn, c.y + vx * sn + vy * cs); }   /* r171 (01-2): v[i].x/y leidos dos veces por vertice */
    CGMutablePathRef p = CGPathCreateMutable();
    CGPathMoveToPoint(p, NULL, (v[4].x + v[0].x) / 2, (v[4].y + v[0].y) / 2);
    for (int i = 0; i < 5; i++) { int j = i + 1 == 5 ? 0 : i + 1; CGPathAddArcToPoint(p, NULL, v[i].x, v[i].y, v[j].x, v[j].y, round); }   /* r186 (01-9): (i+1)%5 por vertice y brazo */
    CGPathCloseSubpath(p); return p;
}
static void setPath(CAShapeLayer *l, CGPathRef p) { l.path = p; l.shadowPath = p; CGPathRelease(p); }
static void placeLabel(CATextLayer *t, CGPoint c, CGFloat fs) {
    /* r148 (01-8): layoutSubviews crea una CTFont por etiqueta y
     * layout (resize animado: por frame); cache de 4 tamanos (los
     * de layoutSubviews), main. */
    static CTFontRef cached[4]; static CGFloat cachedFs[4], cachedH[4]; static int cachedNext;   /* r166 (01-8): ascent/descent/leading por etiqueta y layout */
    CTFontRef f = NULL; CGFloat fh = 0;
    for (int i = 0; i < 4; i++) if (cached[i] && cachedFs[i] == fs) { f = cached[i]; fh = cachedH[i]; break; }   /* r166 (01-8) */
    if (!f) {
        int slot = cachedNext; cachedNext = (cachedNext + 1) & 3;
        if (cached[slot]) CFRelease(cached[slot]);
        cached[slot] = CTFontCreateUIFontForLanguage(kCTFontUIFontEmphasizedSystem, fs, NULL);
        f = cached[slot];
        /* r220 (01-2): si la creacion fallaba, f era NULL y
         * CTFontGetAscent(NULL) desreferenciaba nulo en el
         * layout; y cachedFs quedaba puesto con la ranura
         * vacia. Sin fuente, altura 0 y ranura sin dueno:
         * el siguiente layout reintenta. */
        cachedFs[slot] = f ? fs : 0;
        fh = f ? CTFontGetAscent(f) + CTFontGetDescent(f) + CTFontGetLeading(f) : 0; cachedH[slot] = fh;   /* r166 (01-8) */
    }
    /* r157 (01-7): font/fontSize/frame reasignados en cada layout
     * aunque la etiqueta no se moviera (cambia otra entrada). */
    if (t.font != f) t.font = f;
    if (t.fontSize != fs) t.fontSize = fs;
    CGFloat h = fh, w = fs * 3;   /* r166 (01-8) */
    CGRect fr = CGRectMake(c.x - w / 2, c.y - h / 2, w, h);
    if (!CGRectEqualToRect(t.frame, fr)) t.frame = fr;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    UIWindowScene *ws = self.window.windowScene;
    /* r156 (01-7): atomic_store por layout aunque la orientacion
     * no cambiara (resize animado: por frame). */
    if (ws) { int o = (int)ws.effectiveGeometry.interfaceOrientation; if (atomic_load(&g_iface_orient) != o) atomic_store(&g_iface_orient, o); }
    /* r150 (01-2): cada setNeedsLayout (visibilidad, swap, tap)
     * reconstruia todos los CGPath y recolocaba etiquetas/menu
     * aunque ninguna entrada del layout hubiera cambiado. Firma
     * de las entradas que leen los helpers de posicion; si casa,
     * solo refresh (estado pulsado/knob, ya cacheado r149). */
    unsigned hiddenBits = 0; for (int c = 0; c < P_N; c++) if (_hidden[c]) hiddenBits |= 1u << c;
    /* r166 (01-5): bounds/safeAreaInsets/displayScale/_menu.center
     * pedidos en la firma y otra vez al guardarla (y displayScale
     * dos mas abajo); una lectura por layout. */
    CGRect layBounds = self.bounds; UIEdgeInsets laySafe = self.safeAreaInsets;
    CGFloat layDisplayScale = self.traitCollection.displayScale; CGPoint layMenuCenter = _menu.center;
    CGRect layControls = _layout.controls, layGame = _layout.game; BOOL laySep = _layout.separated, layTopSafe = _layout.topSafeOnly, layCustom = _layout.customPicture;   /* r186 (01-1): residual de r166 (01-5), los campos de _layout en la firma y otra vez al guardarla */
    if (_layValid && CGRectEqualToRect(_layBounds, layBounds)
        && UIEdgeInsetsEqualToEdgeInsets(_laySafe, laySafe)
        && CGRectEqualToRect(_layControls, layControls) && CGRectEqualToRect(_layGame, layGame)
        && _laySep == laySep && _layTopSafe == layTopSafe && _layCustom == layCustom
        && _layScale == _padScale && _laySwap == _swapFace && _layHidden == hiddenBits
        && _layMenuMoved == _menuMoved && _layMenuDragging == _menuDragging
        && CGPointEqualToPoint(_layMenuPos, _menuPosition)
        && (!_menuDragging || CGPointEqualToPoint(_layMenuCenter, layMenuCenter))
        && _layTap == _tap && _layPadOff == _padOff
        && _layDisplayScale == layDisplayScale) { [self refresh]; return; }   /* r166 (01-5) */
    _layValid = YES; _layBounds = layBounds; _laySafe = laySafe;
    _layControls = layControls; _layGame = layGame;
    _laySep = laySep; _layTopSafe = layTopSafe; _layCustom = layCustom;   /* r186 (01-1) */
    _layScale = _padScale; _laySwap = _swapFace; _layHidden = hiddenBits;
    _layMenuMoved = _menuMoved; _layMenuDragging = _menuDragging; _layMenuPos = _menuPosition;
    _layMenuCenter = layMenuCenter; _layDisplayScale = layDisplayScale; _layTap = _tap; _layPadOff = _padOff;   /* r166 (01-5) */
    CGFloat u = self.u;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    /* r190 (01-10): displayScale infinito llegaba a
     * contentsScale y a la cache de la imagen del menu; la
     * misma cota que DmGameView (front_ios.m). */
    CGFloat scale = isfinite(layDisplayScale) ? MIN(MAX(layDisplayScale, 1), 4) : 1;   /* r166 (01-5) */
    for (int b = 0; b < B_N; b++) { CATextLayer *lab = _label[b];   /* r173 (01-8): _label[b] tres veces por etiqueta y self.layer.bounds dos, por layout */
        if (lab && lab.contentsScale != scale) { lab.contentsScale = scale; [lab setNeedsDisplay]; } }
    { CGRect layerBounds = self.layer.bounds; if (!CGRectEqualToRect(_controls.frame, layerBounds)) _controls.frame = layerBounds; }   /* r157 (01-7); r173 (01-8) */
    { /* r166 (01-6): facePos por tecla recomputaba faceCenter/faceGap
       * y faceR por tecla en cada layout; centro/hueco/radio una vez,
       * mismas posiciones que facePos (swap incluido). */
      CGPoint fc = self.faceCenter; CGFloat fg = K_FACE_GAP * u, fr = K_FACE_R * u;
      BOOL swap = _swapFace;   /* r188 (01-9): residual de r187 (01-3), _swapFace por tecla tambien en layout */
      for (int b = B_A; b <= B_Y; b++) { int bb = swap ? b ^ 1 : b;
          CGPoint c = bb == B_A ? CGPointMake(fc.x + fg, fc.y) : bb == B_B ? CGPointMake(fc.x, fc.y + fg)
                    : bb == B_X ? CGPointMake(fc.x, fc.y - fg) : CGPointMake(fc.x - fg, fc.y);
          setPath(_key[b], circlePath(c, fr)); placeLabel(_label[b], c, 20 * u); } }
    for (int i = 0; i < (int)(sizeof k_btns / sizeof *k_btns); i++) { int b = k_btns[i];
        if (isDrop(b)) {
            BOOL right = b == B_ZR || b == B_R, z = b == B_ZL || b == B_ZR; CGPoint c = [self dropCenter:b];   /* r186 (01-2): b==B_ZR en right y otra vez en el radio, por tecla y layout */
            setPath(_key[b], dropPath(c, (z ? K_ZL_R : K_L_R) * u, right ? -M_PI_4 : -3 * M_PI_4, 4 * u));   /* r173 (01-9): dropR rehacia u pese al u local, por tecla en cada layout */ placeLabel(_label[b], c, 16 * u);   // tip toward the near top corner
        } else if (isClick(b)) {
            CGPoint c = [self clickCenter:b]; setPath(_key[b], circlePath(c, K_CLICK_R * u)); placeLabel(_label[b], c, 13 * u);
        } else {
            CGRect rc = [self pillRect:b];
            setPath(_key[b], CGPathCreateWithRoundedRect(rc, rc.size.height / 2, rc.size.height / 2, NULL)); placeLabel(_label[b], CGPointMake(CGRectGetMidX(rc), CGRectGetMidY(rc)), 18 * u);
        }
    }
    static const struct { int b; CGFloat angle; } arms[] = {{B_UP, 0}, {B_RIGHT, M_PI_2}, {B_DOWN, M_PI}, {B_LEFT, -M_PI_2}};   // the same arm in 90° steps
    CGFloat dR = (self.leftStickOn ? K_DPAD_R : K_STICK_R) * u; CGPoint dC = self.dpadCenter;   /* r173 (01-9): dpadR rehacia u */   /* r166 (01-7): dpadCenter/dpadR por brazo (4x) y dpadR para dScale */
    CGFloat dScale = dR / K_DPAD_R;   // matches u beside the left stick; scales arms proportionally when expanded to K_STICK_R
    for (int i = 0; i < 4; i++) { __auto_type arm = arms[i]; setPath(_key[arm.b], armPath(dC, dR, K_ARM_W * dScale, K_ARM_IN * dScale, arm.angle, 6 * dScale)); }   /* r188 (01-9): arms[i] indexado para la tecla y otra vez para el angulo, por brazo y layout */
    CGFloat mr = K_MENU_R * u; CGPoint mc;
    /* r176 (01-7): arrastrando, menuCenter (area y, si se movio,
     * menuPositionLeavesControlsFree sobre todos los controles) se
     * calculaba para tirarlo si el area no era vacia, y el area y
     * _menu.center se pedian otra vez, por layout del arrastre. */
    if (_menuDragging) {
        CGRect area = self.menuTravelArea;
        mc = CGRectIsEmpty(area) ? self.menuCenter
            : CGPointMake(MIN(CGRectGetMaxX(area), MAX(CGRectGetMinX(area), layMenuCenter.x)),
                          MIN(CGRectGetMaxY(area), MAX(CGRectGetMinY(area), layMenuCenter.y)));
    } else mc = self.menuCenter;
    CGRect menuF = CGRectMake(mc.x - mr, mc.y - mr, 2 * mr, 2 * mr);   /* r157 (01-7) */
    if (!CGRectEqualToRect(_menu.frame, menuF)) _menu.frame = menuF;
    CALayer *menuLayer = _menu.layer;   /* r173 (01-8): _menu.layer pedido cuatro veces por layout (radio y sombra) */
    if (menuLayer.cornerRadius != mr) menuLayer.cornerRadius = mr;
    /* r156 (01-8): UIBezierPath nuevo por layout aunque el radio
     * del engranaje no cambiara; cache por mr, como la imagen. */
    { static CGPathRef menuShadow; static CGFloat menuShadowR;
      if (!menuShadow || menuShadowR != mr) {
          if (menuShadow) CGPathRelease(menuShadow);
          menuShadow = CGPathCreateWithEllipseInRect(CGRectMake(0, 0, 2 * mr, 2 * mr), NULL);
          menuShadowR = mr;
      }
      if (menuLayer.shadowPath != menuShadow) menuLayer.shadowPath = menuShadow; }   /* r157 (01-7); r173 (01-8) */
    { /* r148 (01-8): imagen del sistema recreada por layout; cache por u */
      /* r153 (01-10): la cache ignoraba displayScale (la firma de
       * layout si lo incluye): al cambiar de pantalla la imagen
       * del menu quedaba renderizada para la escala anterior. */
      static UIImage *menuImg; static CGFloat menuImgU, menuImgScale;
      if (!menuImg || menuImgU != u || menuImgScale != scale) {   /* r166 (01-5); r190 (01-10): la escala saneada */
          menuImg = [UIImage systemImageNamed:@"gearshape.fill" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:13 * u weight:UIImageSymbolWeightSemibold]];
          menuImgU = u; menuImgScale = scale;   /* r190 (01-10) */
      }
      if ([_menu imageForState:UIControlStateNormal] != menuImg) [_menu setImage:menuImg forState:UIControlStateNormal];   /* r157 (01-7) */
    }
    setPath(_ring, circlePath(self.stickHome, K_STICK_R * u));   /* r173 (01-9): stickR rehacia u */
    CGFloat k = K_KNOB_R * u; CGRect knobB = CGRectMake(0, 0, 2 * k, 2 * k);   /* r157 (01-7) */
    if (!CGRectEqualToRect(_knob.bounds, knobB)) _knob.bounds = knobB;
    setPath(_knob, circlePath(CGPointMake(k, k), k));
    CAShapeLayer *in = (CAShapeLayer *)_knob.sublayers.firstObject; CGPathRef ip = circlePath(CGPointMake(k, k), k * 0.62);
    if (!CGRectEqualToRect(in.frame, knobB)) in.frame = knobB;   /* r157 (01-7); r168 (01-2): tras el ajuste de arriba _knob.bounds es knobB, se pedia dos veces mas */
    in.path = ip; CGPathRelease(ip);
    [CATransaction commit];
    [self refresh];
}
- (void)safeAreaInsetsDidChange { [super safeAreaInsetsDidChange]; [self setNeedsLayout]; }
- (void)refresh {   // pressed state → fill, sticks → knob position
    /* r149 (01-4): reasignaba fill/foreground de las B_N teclas y
     * la posicion del knob en cada llamada (recompute en cada
     * touchesMoved, layoutSubviews); solo las capas cambiadas. */
    uint64_t all = _faceBits | _dpadBits | _btnBits;
    /* r173 (01-10): knobOffset rehacia stickHome (corner/safe/u) y
     * stickR (u) tras el stickHome ya calculado, en cada recompute
     * ; mismo offset con h y un solo radio. */
    CGPoint h = self.stickHome, o = CGPointZero;
    BOOL knobOn = _stick[0] != nil;   /* r188 (01-8): _stick[0] al acotar el knob y otra vez en knobOn, por refresh */
    if (knobOn) { CGFloat R = [self stickR:0], dx = _stickNow[0].x - h.x, dy = _stickNow[0].y - h.y, d = hypot(dx, dy);
        if (!isfinite(R) || R <= 0 || !isfinite(dx) || !isfinite(dy) || !isfinite(d)) o = CGPointZero;   /* r190 (01-1): posicion NaN nunca casaba en la dedup y repetia la transaccion */
        else { if (d > R) { CGFloat scale = R / d; dx *= scale; dy *= scale; } o = CGPointMake(dx, dy); } }   /* r187 (01-4) */
    CGPoint pos = CGPointMake(h.x + o.x, h.y + o.y);
    if (!isfinite(pos.x) || !isfinite(pos.y)) pos = CGPointZero;   /* r190 (01-1) */
    BOOL valid = _refreshValid; CGPoint knob_pos = _refreshKnobPos;   /* r188 (01-8): _refreshValid/_refreshKnobPos en la guarda, en changed/knobFill y al recolocar */
    if (valid && all == _refreshBits && knobOn == _refreshKnobOn
        && CGPointEqualToPoint(pos, knob_pos)) return;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    uint64_t changed = valid ? all ^ _refreshBits : ~0ull;
    /* r175 (01-4): CGColor pedido por tecla cambiada (y otra vez para
     * el knob) en cada refresh; los cuatro colores una vez, y solo
     * los que esta pasada usa. */
    BOOL knobFill = !valid || knobOn != _refreshKnobOn;   /* r188 (01-8) */
    CGColorRef fillOn = nil, fillIdle = nil, textOn = nil, textIdle = nil;
    if (changed || knobFill) { fillOn = _cOn.CGColor; fillIdle = _cIdle.CGColor;
        if (changed) { textOn = _cTextOn.CGColor; textIdle = _cText.CGColor; } }
    for (int b = 0; b < B_N; b++) if ((changed >> b) & 1) { BOOL on = (all >> b) & 1;
        _key[b].fillColor = on ? fillOn : fillIdle; _label[b].foregroundColor = on ? textOn : textIdle; }
    if (!valid || !CGPointEqualToPoint(pos, knob_pos)) _knob.position = pos;   /* r188 (01-8) */
    if (knobFill) _knob.fillColor = knobOn ? fillOn : fillIdle;   /* r175 (01-4) */
    [CATransaction commit];
    _refreshBits = all; _refreshKnobOn = knobOn; _refreshKnobPos = pos; _refreshValid = YES;
}

- (void)updateControlsVisibility {
    BOOL hidden = _padConnected || _kbHidden || _extActive;
    if (_padOff == hidden) return;
    _padOff = hidden;
    _controls.hidden = hidden;
    if (hidden && !_tap) [self reset];
    [self setNeedsLayout];   // recheck the movable gear against visible/hidden controls
}
- (BOOL)keyboardAllowed {
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return NO;
    UIWindow *window = self.window;
    if (!window || !window.isKeyWindow) return NO;
    UIWindowScene *scene = window.windowScene;
    if (!scene || scene.activationState != UISceneActivationStateForegroundActive) return NO;
    if (window.rootViewController.presentedViewController) return NO;
    if (_menuIsOpen || _textEditing.anyObject != nil) return NO;
    return YES;
}
// r106: relee el mapa entero del teclado. Una tecla que sigue
// puesta tras cerrar el menu, terminar de editar texto o
// recuperar la ventana clave no genera evento nuevo: sin
// relectura el boton no existia hasta re-pulsar (gemelo del
// Cmd de r105). Con Cmd puesto no se relee: al soltarlo, la
// rama de Cmd de handleKeyboard relee.
- (void)kbdReread {
    if (!_keyboard || ![self keyboardAllowed]) return;
    GCKeyboardInput *keyboard = _keyboard.keyboardInput;
    if ([keyboard buttonForKeyCode:GCKeyCodeLeftGUI].isPressed
        || [keyboard buttonForKeyCode:GCKeyCodeRightGUI].isPressed) return;
    BOOL shift = [keyboard buttonForKeyCode:GCKeyCodeLeftShift].isPressed || [keyboard buttonForKeyCode:GCKeyCodeRightShift].isPressed;
    static const GCKeyCode mapa[] = {
        GCKeyCodeKeyW, GCKeyCodeKeyA, GCKeyCodeKeyS, GCKeyCodeKeyD,
        GCKeyCodeKeyJ, GCKeyCodeKeyK, GCKeyCodeKeyU, GCKeyCodeKeyI,
        GCKeyCodeKeyF, GCKeyCodeKeyG, GCKeyCodeKeyQ, GCKeyCodeKeyE,
        GCKeyCodeKeyZ, GCKeyCodeKeyC, GCKeyCodeReturnOrEnter,
        GCKeyCodeTab, GCKeyCodeLeftArrow, GCKeyCodeUpArrow,
        GCKeyCodeRightArrow, GCKeyCodeDownArrow,
        GCKeyCodeOpenBracket, GCKeyCodeCloseBracket,
        GCKeyCodeSpacebar };
    BOOL alguna = NO;
    for (unsigned i = 0; i < sizeof mapa / sizeof *mapa; i++) {
        GCKeyCode code = mapa[i];   /* r174 (01-7): mapa[i] al leer y al aplicar, por tecla */
        BOOL puesta = [keyboard buttonForKeyCode:code].isPressed;
        alguna = alguna || puesta;
        kbd_key(code, puesta, shift);
    }
    if (alguna && !_padConnected && !_kbHidden) {
        _kbHidden = YES;
        [self updateControlsVisibility];
    }
}
- (void)handleKeyboard:(GCKeyboardInput *)keyboard keyCode:(GCKeyCode)keyCode pressed:(BOOL)pressed {
    if (![self keyboardAllowed]) { kbd_reset(); return; }
    if (cp_handle_key(keyCode, pressed)) return;
    BOOL cmd = [keyboard buttonForKeyCode:GCKeyCodeLeftGUI].isPressed || [keyboard buttonForKeyCode:GCKeyCodeRightGUI].isPressed;
    BOOL isGui = keyCode == GCKeyCodeLeftGUI || keyCode == GCKeyCodeRightGUI;   /* r174 (01-8): la pareja GUI comparada en las dos ramas */
    /* r114-15: el orden inverso de r105 no estaba cubierto:
     * tecla puesta (A en el juego) y luego Cmd dejaba el
     * boton puesto durante todo el atajo, porque la
     * pulsacion de Cmd se tragaba sin soltar nada. Con Cmd
     * abajo el teclado es del sistema: soltar, y al soltar
     * el ultimo Cmd kbdReread restaura lo que siga puesto. */
    if (pressed && (cmd || isGui)) { kbd_reset(); return; }   /* r174 (01-8) */
    /* r105: Cmd+tecla se trago la pulsacion; al soltar
     * Cmd con la tecla aun puesta no llegaba ningun
     * evento y el boton no existia hasta re-pulsar. Al
     * soltar el ultimo Cmd se relee el mapa entero. */
    if (!pressed && !cmd && isGui) {   /* r174 (01-8) */
        [self kbdReread];
        return;
    }
    /* r106: Shift con una flecha ya puesta: la flecha seguia
     * siendo cruceta hasta re-pulsarla, aunque Shift+flecha
     * es el stick derecho. Al bajar Shift, las flechas
     * puestas pasan a stick; al soltar Shift no se relee
     * (la flecha se suelta como stick, como antes). */
    if (pressed
        && (keyCode == GCKeyCodeLeftShift || keyCode == GCKeyCodeRightShift)) {
        static const GCKeyCode flechas[] = {
            GCKeyCodeLeftArrow, GCKeyCodeUpArrow,
            GCKeyCodeRightArrow, GCKeyCodeDownArrow };
        for (unsigned i = 0; i < sizeof flechas / sizeof *flechas; i++) { GCKeyCode flecha = flechas[i];   /* r174 (01-8): flechas[i] al leer y al aplicar */
            if ([keyboard buttonForKeyCode:flecha].isPressed)
                kbd_key(flecha, YES, YES); }
        return;
    }
    BOOL shift = [keyboard buttonForKeyCode:GCKeyCodeLeftShift].isPressed || [keyboard buttonForKeyCode:GCKeyCodeRightShift].isPressed;
    if (kbd_key(keyCode, pressed, shift) && pressed && !_padConnected && !_kbHidden) {
        _kbHidden = YES;
        [self updateControlsVisibility];
    }
}
- (void)keyboardChanged:(NSNotification *)note {
    if (!NSThread.isMainThread) {
        /* r149 (01-6): un bloque por notificacion encolaba sin cota
         * con main ocupado si el teclado parpadeaba (BLE); se guarda
         * la ultima nota y un solo bloque la aplica (el estado se
         * relee de coalescedKeyboard al aplicar). */
        static NSNotification *queued_note; static _Atomic int queued_pending;
        @synchronized ([DmGamepad class]) { queued_note = note; }
        /* r159 (01-4): la nota ya quedo guardada bajo el lock y el
         * bloque la recoge limpiando pending en el mismo lock: con
         * bloque en vuelo, su nota es esta o una mas nueva y el
         * exchange era un RMW por notificacion. */
        if (atomic_load(&queued_pending)) return;
        if (atomic_exchange(&queued_pending, 1)) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSNotification *n;
            @synchronized ([DmGamepad class]) { n = queued_note; queued_note = nil; atomic_store(&queued_pending, 0); }
            /* r190 (01-8): el bloque capturaba la vista que
             * encolo; si ya no es la vigente, keyboardChanged
             * salia por g_view != self y el aviso se perdia
             * para la vigente. Se entrega a la vigente. */
            if (n) [(g_view ?: self) keyboardChanged:n];
        });
        return;
    }
    if (g_view != self) return;
    GCKeyboard *gone = [note.name isEqualToString:GCKeyboardDidDisconnectNotification] ? note.object : nil;
    GCKeyboard *now = GCKeyboard.coalescedKeyboard;
    if (gone && now == gone) now = nil;
    GCKeyboard *was = _keyboard;
    if (gone && was && gone != was && now == was) return;   // stale disconnect for an earlier keyboard
    /* r152 (01-8): notificacion repetida del mismo teclado ya
     * puesto (parpadeo BLE coalescido en r149 (01-6)) caia en
     * kbd_reset y soltaba las teclas mantenidas sin relectura:
     * el boton no volvia hasta re-pulsar. Sin cambio de teclado
     * no hay nada que rehacer. */
    if (now && now == was && !gone) return;
    BOOL kbd_changed = now != was;   /* r188 (01-10): now != was comparado al soltar el handler, al mostrar controles y al loguear, por aviso de teclado */
    if (was && kbd_changed && g_kbd_owner == self) was.keyboardInput.keyChangedHandler = nil;
    _keyboard = now;
    if (kbd_changed) _kbHidden = NO;
    kbd_reset();
    if (kbd_changed) {
        if (now) LOG("front end: physical keyboard connected (%s)", nombre_log(nombre_log_ns(now.vendorName ?: @"keyboard").UTF8String));  // r118-17
        else LOG("front end: physical keyboard disconnected");
    }
    if (now) {
        now.handlerQueue = dispatch_get_main_queue();
        g_kbd_owner = self;
        __weak DmGamepad *weakSelf = self;
        now.keyboardInput.keyChangedHandler = ^(GCKeyboardInput *keyboard, GCDeviceButtonInput *key, GCKeyCode keyCode, BOOL pressed) {
            (void)key;
            DmGamepad *view = weakSelf;
            if (!view || g_view != view || keyboard != view->_keyboard.keyboardInput) return;
            [view handleKeyboard:keyboard keyCode:keyCode pressed:pressed];
        };
    } else if (g_kbd_owner == self) {
        g_kbd_owner = nil;
    }
    /* r302 (01-1): un teclado que llega con una tecla ya
     * mantenida no genera evento por ella; sin relectura
     * tras instalar la escucha, el boton no existia hasta
     * soltarla y repulsar, como tras el menu o el texto. */
    if (now && kbd_changed) [self kbdReread];
    [self updateControlsVisibility];
}
- (void)keyboardTextChanged:(NSNotification *)note {
    if (g_view != self) return;
    id obj = note.object ?: self;
    NSNotificationName note_name = note.name;   /* r185 (01-3): note.name en las dos comparaciones por aviso de edicion */
    BOOL began = [note_name isEqualToString:UITextFieldTextDidBeginEditingNotification] ||
                 [note_name isEqualToString:UITextViewTextDidBeginEditingNotification];
    if (began) [_textEditing addObject:obj];
    else [_textEditing removeObject:obj];
    // r106: al terminar de editar, una tecla que sigue puesta
    // se relee en vez de perderse hasta re-pulsar.
    if (!began && _textEditing.anyObject == nil) [self kbdReread];
    else kbd_reset();
}
- (void)windowResignedKey:(NSNotification *)note {
    if (g_view != self) return;
    id obj = note.object;   /* r169 (01-8): note.object dos veces por aviso */
    if (!obj || obj == self.window) kbd_reset();
}
- (void)windowBecameKey:(NSNotification *)note {
    if (g_view != self) return;
    id obj = note.object;   /* r169 (01-8) */
    if (!obj || obj == self.window) [self kbdReread];
}
- (void)appWillResign:(NSNotification *)note {
    (void)note;
    shake_clear();
}
- (void)appDidBecome:(NSNotification *)note {
    (void)note;
    /* r263 (01-2): sin pisar la inactividad vigente (pausa
     * del panel reaplicada tras el foco); dm_gamepad_active
     * ya lo pone al volver de verdad. */
    if (!atomic_load(&g_pad_inactivo))
        atomic_store(&g_shake_activo, 1);   // r107-12
}

// ---- Physical controllers ----
// Each supported controller is a player of its own, as on the Mac (front_mac.m): it holds a slot (pad_slots.h: player 1 first, a reconnected controller
// gets its player back) and goes to dm_pad_set_player, and hle_hid.c reports player n on its own npad while the slot is held (dm_pad_players). Player 1's controller is ORed
// with the touch gamepad; a one-player game that supports only No1 / Handheld still sees every controller as player 1 (hle_hid.c). Each player has its controller's rumble and
// gyro; the phone's gyro is player 1's. With DM_PAD_MERGE=1 every controller is player 1, fused (buttons ORed, each stick from the controller deflecting it most). With DM_PAD_PRESS_TO_JOIN=1 a controller is
// no player until one of its buttons is pressed, then it is the lowest player free (pad_slot_take_lowest), as on the Mac: the players choose their order
static pad_slots g_slots;
static pad_map g_padmap;   // DM_PAD_MAP (input_map.h): standard button remaps and Switch 2 GL / GR back buttons
static pthread_mutex_t g_padmap_mu = PTHREAD_MUTEX_INITIALIZER;   // r103: asignación en vivo vs lectura (posible fuera de main)
static uint64_t padmap_apply(uint64_t m) {
    pthread_mutex_lock(&g_padmap_mu);
    uint64_t r = pad_map_apply(&g_padmap, m);
    pthread_mutex_unlock(&g_padmap_mu);
    return r;
}
static GCController *g_held[DM_PLAYERS];   // the controller of each slot, kept alive while it holds it (the slot table keys on its pointer)
static int g_merge, g_press_to_join;
static const char *pad_name(GCController *c);
static void pad_lights(GCController *c, int p);
static void npad_name(int p, char *out, size_t cap);
static int cp_poll(void);
static int s2pad_player(s2_pad *d);
static void s2pad_read(s2_pad *d);
static int g_merge_s2_rumble;
static GCController *g_merge_haptic;   // r105: en merge, a quien va el rumble del jugador 1 (solo cambia con boton, no con cada reporte de stick)
static void merge_rumble_to_s2(int on);
// r104 (10-11): DM_PAD_MERGE fusiona de verdad, no sobrescribe:
// estado guardado por mando (GameController o Switch 2, clave su
// puntero) y publicación con OR de botones y cada stick entero
// del mando que más lo inclina, como publish() con táctil/teclado.
// Antes el último en moverse borraba lo que otro mantenía. El
// mutex cubre el diccionario (el read de Switch 2 puede venir
// fuera de main); dm_pad_set bajo él solo hace atómicos
// (hle_hid.c), sin reentrar aquí.
typedef struct { uint64_t btn; int32_t lx, ly, rx, ry; } merge_pad_state;
static NSMutableDictionary<NSValue *, NSValue *> *g_merge_states;
static pthread_mutex_t g_merge_mu = PTHREAD_MUTEX_INITIALIZER;
static uint64_t g_merge_pub_btn; static int32_t g_merge_pub_axes[4]; static int g_merge_pub_valid;   /* r153 (01-2) */
static void merge_publish_locked(void) {   // g_merge_mu tomado
    uint64_t btn = 0;
    int32_t lx = 0, ly = 0, rx = 0, ry = 0;
    int64_t ml = 0, mr = 0;
    for (NSValue *v in g_merge_states.objectEnumerator) {   /* r152 (01-9): allValues asignaba un array por reporte; r175 (01-7): y el subscript buscaba cada valor por su clave, por reporte merge */
        merge_pad_state s;
        [v getValue:&s size:sizeof s];
        btn |= s.btn;
        int64_t l = (int64_t)s.lx * s.lx + (int64_t)s.ly * s.ly;
        if (l > ml) { ml = l; lx = s.lx; ly = s.ly; }
        int64_t r = (int64_t)s.rx * s.rx + (int64_t)s.ry * s.ry;
        if (r > mr) { mr = r; rx = s.rx; ry = s.ry; }
    }
    /* r160 (01-3): un mando cambia sin que el OR cambie (otro
     * mantiene el boton/eje ganador) y se republicaba igual. */
    if (g_merge_pub_valid && g_merge_pub_btn == btn && g_merge_pub_axes[0] == lx && g_merge_pub_axes[1] == ly && g_merge_pub_axes[2] == rx && g_merge_pub_axes[3] == ry) return;
    g_merge_pub_btn = btn; g_merge_pub_axes[0] = lx; g_merge_pub_axes[1] = ly; g_merge_pub_axes[2] = rx; g_merge_pub_axes[3] = ry; g_merge_pub_valid = 1;
    dm_pad_set(btn, lx, ly, rx, ry);
}
/* r152 (01-9): la clave NSValue se creaba por reporte de mando
 * (ritmo de sticks), como la del poll Joy-Con de r151 (01-7).
 * Cache pequeña por puntero bajo g_merge_mu; un mando nuevo en
 * una direccion reusada hereda la clave, que es el mismo valor. */
static NSValue *merge_key_locked(const void *key) {
    static const void *ptrs[16];
    static NSValue *vals[16];   /* estaticas: retenidas por ARC, no como campo de struct */
    static int next;
    for (int i = 0; i < 16; i++) if (ptrs[i] == key && vals[i]) return vals[i];
    NSValue *v = [NSValue valueWithPointer:key];
    ptrs[next] = key; vals[next] = v;
    next = (next + 1) & 15;
    return v;
}
static void merge_set(const void *key, uint64_t btn,
                      int32_t lx, int32_t ly, int32_t rx, int32_t ry) {
    merge_pad_state s = { btn, lx, ly, rx, ry };
    pthread_mutex_lock(&g_merge_mu);
    if (!g_merge_states) g_merge_states = [NSMutableDictionary dictionary];
    /* r153 (01-2): el mismo estado de un mando (reportes con el
     * stick quieto) creaba el NSValue, reescribia el diccionario
     * y republicaba escaneandolo entero; si el estado guardado
     * ya es este, el OR publicado no puede cambiar. */
    NSValue *k = merge_key_locked(key);
    NSValue *old = g_merge_states[k];
    if (old) { merge_pad_state o; [old getValue:&o size:sizeof o];
        if (!memcmp(&o, &s, sizeof s)) { pthread_mutex_unlock(&g_merge_mu); return; } }
    g_merge_states[k] =
        [NSValue valueWithBytes:&s objCType:@encode(merge_pad_state)];
    merge_publish_locked();
    pthread_mutex_unlock(&g_merge_mu);
}
static void merge_forget(const void *key) {   // mando ido: suelta solo lo suyo
    pthread_mutex_lock(&g_merge_mu);
    /* r153 (01-2): olvidar un mando que no estaba creaba la
     * clave y republicaba el mismo OR. */
    NSValue *k = merge_key_locked(key);
    if (g_merge_states[k]) { [g_merge_states removeObjectForKey:k]; merge_publish_locked(); }
    pthread_mutex_unlock(&g_merge_mu);
}
static void merge_clear(void) {   // nada queda pulsado ni resucita luego
    pthread_mutex_lock(&g_merge_mu);
    /* r153 (01-2): limpiar ya vacio reenviaba el cero; el primer
     * clear con estados si lo envia, como antes. */
    NSUInteger merge_n = g_merge_states.count;   /* r167 (01-10): removeAllObjects tambien con el diccionario ya vacio */
    if (merge_n || !g_merge_pub_valid || g_merge_pub_btn || g_merge_pub_axes[0] || g_merge_pub_axes[1] || g_merge_pub_axes[2] || g_merge_pub_axes[3]) {
        if (merge_n) [g_merge_states removeAllObjects];
        g_merge_pub_btn = 0; g_merge_pub_axes[0] = g_merge_pub_axes[1] = g_merge_pub_axes[2] = g_merge_pub_axes[3] = 0; g_merge_pub_valid = 1;
        dm_pad_set(0, 0, 0, 0, 0);
    }
    pthread_mutex_unlock(&g_merge_mu);
}
/* r154 (01-6/01-7): containsString sobre la categoria se repetia
 * en cada reporte/poll de 120 Hz (pad_lone_joycon dos veces y el
 * lado izquierdo en pad_report). Cache por puntero de categoria
 * retenida y aguja: si GameController recrea la cadena en cada
 * acceso no casa y se busca como siempre (parcial). Main, como
 * los reportes y el poll. */
static BOOL joy_category_has(NSString *cat, NSString *needle) {
    static NSString *cats[8], *needles[8]; static int hits[8], next;
    if (!cat) cat = @"?";
    for (int i = 0; i < 8; i++) if (cats[i] == cat && needles[i] == needle) return hits[i];
    /* r155 (01-1): con categoria pasada de 128, joy_nombre_corto
     * creaba un substring nuevo en cada reporte/poll y la cache
     * por puntero no casaba nunca: asignacion por llamada, justo
     * lo que r154 queria evitar. Buscar la aguja en el mismo
     * rango recortado sin materializarlo; la cache guarda la
     * categoria original retenida. */
    BOOL hit = cat.length <= 128 ? [cat containsString:needle]
        : [cat rangeOfString:needle options:0
                       range:[cat rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 128)]].location != NSNotFound;
    cats[next] = cat; needles[next] = needle; hits[next] = hit; next = (next + 1) & 7;
    return hit;
}
static void pad_report(GCController *c, uint64_t m, float lx, float ly, float rx, float ry) {
    /* r109-12: la alerta bloqueaba publish() (r108-11) pero
     * el mando fisico republicaba por aqui tras el reset
     * inicial, y el press-to-join unia jugadores con la
     * tarjeta arriba. El prompt no: unirse durante el es
     * su contrato (cp_poll de abajo). */
    if (atomic_load(&g_alerta_bloquea) > 0) return;
    m = padmap_apply(m);  // r103
    int p = g_merge ? 0 : pad_slot_of(&g_slots, (__bridge const void *)c); if (p < 0 && !g_press_to_join) return;
    if (p < 0) {   // DM_PAD_PRESS_TO_JOIN=1: it joins at its first button, a press the game also gets
        char nb[16];
        if (!m) return;
        /* r153 (01-4): mantener el boton con los jugadores llenos
         * logueaba en cada reporte (el stick sigue reportando);
         * primeras 8, como los RED8 de gfx. */
        /* r155 (01-2): pad_name se evaluaba por reporte aunque
         * no hubiera slot y el log ya estuviera acotado a 8
         * (r153 (01-4)): nombre_log_ns asigna y convierte el
         * vendor en cada reporte con los jugadores llenos. Sin
         * slot libre no se toma nada; el nombre solo si entra
         * o si toca una de las 8 lineas. */
        int libre = 0;
        for (int i = 0; i < DM_PLAYERS; i++) libre |= g_slots.owner[i] == NULL;
        if (!libre) { static _Atomic int said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8)   /* r160 (01-10): fetch_add por reporte para siempre (y el int envolvia) */ LOG("controller '%s': a button pressed, but all %d players are taken", pad_name(c), DM_PLAYERS); return; }
        if ((p = pad_slot_take_lowest(&g_slots, (__bridge const void *)c, pad_name(c))) < 0) return;
        g_held[p] = c; pad_lights(c, p); dm_motion_attach(c, p); dm_pad_players(pad_slot_mask(&g_slots));
        npad_name(p, nb, sizeof nb); LOG("controller '%s': a button pressed: player %d (npad %s)", pad_name(c), p + 1, nb);
    }
    if (cp_poll()) return;   // the controller applet's prompt has the controllers (front_ctrl_support)
    if (g_merge_s2_rumble && m) merge_rumble_to_s2(0);   // DM_PAD_MERGE: a button on this controller takes player 1's rumble back from a Switch 2 pad
    /* r105: en merge p=0 para todos y llamar aqui con
     * cada reporte alternando dos mandos reconfiguraba
     * los motores CoreHaptics (dispatch_sync) al ritmo
     * de los sticks. El rumble sigue al ultimo boton,
     * como el traspaso a Switch 2 de arriba; el primer
     * reporte (sin dueno) si lo asigna. */
    if (!g_merge || m || !g_merge_haptic) {
        dm_haptics_apple_controller(p, c);
        if (g_merge) g_merge_haptic = c;
    }
    /* r147 (01-1): containsString sobre una categoria artesanal
     * enorme se repetia en cada reporte/poll; las categorias
     * reales son cortas y joy_nombre_corto acota a 128. */
    int left_side = !c.extendedGamepad && joy_category_has(c.productCategory, @"Joy-Con (R)") ? 1 : 0;   /* r154 (01-7) */
    int32_t st[4];
    stick_deadzone_stick_f(lx, ly, stick_deadzone_for(left_side, STICK_DEADZONE_GC_DEFAULT), &st[0], &st[1]);
    stick_deadzone_stick_f(rx, ry, stick_deadzone_for(1, STICK_DEADZONE_GC_DEFAULT), &st[2], &st[3]);
    if (g_merge) merge_set((__bridge const void *)c, m, st[0], st[1], st[2], st[3]);
    else dm_pad_set_player(p, m, st[0], st[1], st[2], st[3]);
}
// iOS presents a lone Joy-Con sideways through live input, with no extended gamepad (#2971).
// Its direction pad is the stick and the face buttons go by position, as in SDL's Apple mapping:
// GC X->Switch A (right), A->B (bottom), Y->X (top), B->Y (left), which is also the Mac decoder's
// sideways table (pad_jc1.h) for both sides. r24: the original issue found iOS 27 listing the
// physical profile's elements while its change handler brought no presses, so a lone Joy-Con is
// read as the OR of live input and the physical profile, polled at 120 Hz while it listens, and
// its elements/first presses are logged by name -- the right Joy-Con is still untested on device,
// and a quarter-turn mapping must be visible in log.txt, not guessed at.
static BOOL pad_lone_joycon(GCController *c) {
    if (!c || c.extendedGamepad) return NO;
    NSString *cat = c.productCategory;   /* r174 (01-9): productCategory pedido dos veces por tick de 120 Hz */
    return joy_category_has(cat, @"Joy-Con") ||   /* r154 (01-6) */
           joy_category_has(cat, @"JoyCon");
}
/* r261 (01-1): pad_live_input estatico sin llamante (los sitios
 * leen c.input tras pad_lone_joycon): fuera, sin aviso de funcion
 * no usada ni superficie muerta. */
static id pad_stick_from(NSDictionary *dpads) {
    // r107-11: sin nombre conocido, nil (centrado), no
    // allValues.firstObject: el orden de NSDictionary no
    // esta garantizado y podia tomar la cruceta u otro
    // elemento, distinto entre live y profile. Los nombres
    // reales quedan en el log de joy_describe.
    return dpads[GCInputLeftThumbstick] ?: dpads[GCInputDirectionPad] ?:
           dpads[GCInputRightThumbstick];
}
static BOOL pad_button_pressed(id element, BOOL live) {
    if (!element) return NO;
    return live ? [[element pressedInput] pressed] : [element isPressed];
}
static uint64_t pad_buttons_from(NSDictionary *buttons, BOOL live) {
    uint64_t m = 0;
    #define K(name, bit) if (pad_button_pressed(buttons[name], live)) m |= 1ull << bit
    K(GCInputButtonX, B_A); K(GCInputButtonA, B_B); K(GCInputButtonY, B_X); K(GCInputButtonB, B_Y);
    K(GCInputLeftShoulder, B_L); K(GCInputRightShoulder, B_R); K(GCInputLeftTrigger, B_ZL); K(GCInputRightTrigger, B_ZR);
    K(GCInputButtonMenu, B_PLUS); K(GCInputButtonOptions, B_MINUS);
    K(GCInputLeftThumbstickButton, B_LS); K(GCInputRightThumbstickButton, B_RS);   /* r48: el derecho caía en B_LS como el izquierdo (read_pad sí usa B_RS) */
    #undef K
    return m;
}
static NSMutableSet<NSString *> *g_joy_logged;
static void joy_log_first_presses(GCController *c, NSDictionary *buttons, BOOL live) {
    if (!g_joy_logged) g_joy_logged = [NSMutableSet set];
    NSUInteger logged_n = g_joy_logged.count; int live_i = live ? 1 : 0;   /* r184 (01-3): count pedido al entrar y tras cada alta, y live ? 1 : 0 tres veces, por tick de 120 Hz */
    if (logged_n >= 64 || buttons.count > 64) return;   /* r146 (01-5) */
    /* r162 (01-9): la categoria recortada se rehacia por boton
     * pulsado en cada tick de 120 Hz (substring si pasa de 128);
     * es del mando, no del boton: una vez por llamada.
     * r163 (01-10): y aun asi se rehacia por llamada aunque ningun
     * boton estuviera pulsado, y con categoria/nombre pasados de
     * 128 el substring nuevo por tick hacia que la cache seen de
     * r153 (01-3) no casara nunca: clave formateada a 120 Hz con
     * el boton mantenido. Recorte perezoso y cacheado por puntero
     * del original retenido (si GameController recrea la cadena,
     * no casa y se recorta como siempre). */
    static NSString *corto_src[16], *corto_dst[16]; static int corto_next;
    NSString * (^corto)(NSString *) = ^NSString *(NSString *s) {
        if (!s) return joy_nombre_corto(s);
        for (int i = 0; i < 16; i++) if (corto_src[i] == s) return corto_dst[i];
        NSString *d = joy_nombre_corto(s);
        corto_src[corto_next] = s; corto_dst[corto_next] = d; corto_next = (corto_next + 1) & 15;
        return d;
    };
    NSString *cat_corta = nil;
    for (NSString *name in buttons) {
        if (!pad_button_pressed(buttons[name], live)) continue;
        if (!cat_corta) cat_corta = corto(c.productCategory);
        /* r153 (01-3): con el boton mantenido y ya logueado, cada
         * tick del poll de 120 Hz formateaba la clave solo para el
         * containsObject. Cache por punteros retenidos (categoria
         * y nombre ya logueados): si los objetos son los mismos,
         * la clave seria la misma; si no, el camino de siempre. */
        static NSString *seen_cat[16], *seen_name[16]; static int seen_live[16], seen_next;
        NSString *cat = cat_corta, *nm = corto(name);   /* r162 (01-9); r163 (01-10) */
        int seen = 0;
        for (int i = 0; i < 16; i++) if (seen_cat[i] == cat && seen_name[i] == nm && seen_live[i] == live_i) { seen = 1; break; }   /* r184 (01-3) */
        if (seen) continue;
        NSString *key = [NSString stringWithFormat:@"%@|%@|%@", cat,
                         live ? @"live" : @"profile", nm];   /* r146 (01-5): clave retenida acotada */
        seen_cat[seen_next] = cat; seen_name[seen_next] = nm; seen_live[seen_next] = live_i; seen_next = (seen_next + 1) & 15;   /* r184 (01-3) */
        if ([g_joy_logged containsObject:key]) continue;
        [g_joy_logged addObject:key]; logged_n++;   /* r184 (01-3) */
        LOG("controller '%s' (%s): lone Joy-Con %s element '%s' pressed",  // r118-17
            nombre_log_ns(c.vendorName).UTF8String,
            nombre_log_ns(c.productCategory).UTF8String,
            live ? "live" : "profile",
            nombre_log_ns(name).UTF8String);
        if (logged_n >= 64) return;   /* r184 (01-3) */
    }
}
static BOOL pad_lone_state(GCController *c, uint64_t *buttons, float *lx, float *ly) {
    if (!pad_lone_joycon(c)) return NO;
    GCControllerLiveInput *input = c.input;
    GCPhysicalInputProfile *profile = c.physicalInputProfile;
    /* r162 (01-9): buttons/dpads se pedian dos veces por tick de
     * 120 Hz (log y lectura); los diccionarios una vez. */
    NSDictionary *live_btns = input.buttons, *prof_btns = profile.buttons;
    joy_log_first_presses(c, live_btns, YES);
    joy_log_first_presses(c, prof_btns, NO);
    *buttons = pad_buttons_from(live_btns, YES) |
               pad_buttons_from(prof_btns, NO);
    id live_stick = pad_stick_from(input.dpads);
    id profile_stick = pad_stick_from(profile.dpads);
    float x1 = live_stick ? [[live_stick xAxis] value] : 0;
    float y1 = live_stick ? [[live_stick yAxis] value] : 0;
    float x2 = profile_stick ? [[profile_stick xAxis] value] : 0;
    float y2 = profile_stick ? [[profile_stick yAxis] value] : 0;
    /* r26: sanitize before the magnitude compare, not only after: a
     * NaN live axis made the compare false and centered the stick
     * even when the profile stick was reporting a real deflection. */
    if (!isfinite(x1)) x1 = 0;
    if (!isfinite(y1)) y1 = 0;
    if (!isfinite(x2)) x2 = 0;
    if (!isfinite(y2)) y2 = 0;
    if (x2 * x2 + y2 * y2 > x1 * x1 + y1 * y1) { x1 = x2; y1 = y2; }
    // r25: a NaN axis reached the poller's lroundf(lx * 256) (UB) and
    // the deadzone clamp as full deflection; centered is the truth.
    *lx = x1; *ly = y1;   /* r176 (01-9): isfinite re-comprobado tras sanear los cuatro ejes arriba (x1/y1 ya son finitos o cero), por tick de 120 Hz */
    return YES;
}
static BOOL pad_usable(GCController *c) {
    return c.extendedGamepad != nil || pad_lone_joycon(c);
}
static void joy_describe(GCController *c) {
    static NSMutableSet<NSString *> *described;
    if (!described) described = [NSMutableSet set];
    if (described.count >= 64) return;   /* r146 (01-5): claves retenidas sin cota */
    NSString *vendor = c.vendorName, *category = c.productCategory;   /* r185 (01-2): vendorName/productCategory para la clave y otra vez para el log */
    NSString *key = [NSString stringWithFormat:@"%@|%@", joy_nombre_corto(vendor), joy_nombre_corto(category)];   /* r185 (01-2) */
    if ([described containsObject:key]) return;
    [described addObject:key];
    GCControllerLiveInput *input = c.input;
    GCPhysicalInputProfile *profile = c.physicalInputProfile;
    LOG("controller '%s' (%s): lone Joy-Con sideways; live buttons [%s] dpads [%s]; profile buttons [%s] dpads [%s]",  // r118-17
        nombre_log_ns(vendor).UTF8String,   /* r185 (01-2) */
        nombre_log_ns(category).UTF8String,
        nombre_log_ns(joy_lista_log(input.buttons)).UTF8String,   /* r146 (01-5) */
        nombre_log_ns(joy_lista_log(input.dpads)).UTF8String,
        nombre_log_ns(joy_lista_log(profile.buttons)).UTF8String,
        nombre_log_ns(joy_lista_log(profile.dpads)).UTF8String);
}
static void read_pad(GCController *c) {
    GCExtendedGamepad *g = c.extendedGamepad;
    if (!g) {
        uint64_t m; float lx, ly;
        if (pad_lone_state(c, &m, &lx, &ly)) pad_report(c, m, lx, ly, 0, 0);
        return;
    }
    _Static_assert(DM_BTN_A == 1u << B_A && DM_BTN_B == 1u << B_B && DM_BTN_X == 1u << B_X && DM_BTN_Y == 1u << B_Y, "face button bits");
    uint64_t m = dm_pad_face(g);   // by position, a Nintendo pad by its labels
    #define K(btn, bit) if (btn.isPressed) m |= 1ull << bit
    K(g.leftShoulder, B_L); K(g.rightShoulder, B_R); K(g.leftTrigger, B_ZL); K(g.rightTrigger, B_ZR);
    K(g.buttonMenu, B_PLUS);
    /* r174 (01-10): buttonOptions/thumbstickButton pedidos en la
     * guarda y otra vez al leer, g.dpad cuatro veces y cada
     * thumbstick dos (x/y), por reporte de mando. */
    GCControllerButtonInput *options = g.buttonOptions; if (options) K(options, B_MINUS);
    GCControllerButtonInput *lsb = g.leftThumbstickButton; if (lsb) K(lsb, B_LS);
    GCControllerButtonInput *rsb = g.rightThumbstickButton; if (rsb) K(rsb, B_RS);
    GCControllerDirectionPad *dpad = g.dpad;
    K(dpad.left, B_LEFT); K(dpad.up, B_UP); K(dpad.right, B_RIGHT); K(dpad.down, B_DOWN);
    #undef K
    GCControllerDirectionPad *lstick = g.leftThumbstick, *rstick = g.rightThumbstick;   /* r174 (01-10) */
    pad_report(c, m, lstick.xAxis.value, lstick.yAxis.value, rstick.xAxis.value, rstick.yAxis.value);
}
// Polling is the third leg beside the two change handlers: if neither
// handler fires (the iOS 27 profile behaviour in #2971), the state is
// still read. Only changes are reported, so 120 Hz does not flood
// pad_report while the Joy-Con sits still.
static NSMutableArray<GCController *> *g_joy_polled;
static NSMutableArray<NSValue *> *g_joy_keys;   /* r151 (01-7): clave de g_joy_last por mando, paralela a g_joy_polled: crearla por mando y tick (120 Hz) era un NSValue por tick aunque nada cambiara */
// r104 (10-16): último estado crudo (bits y ejes cuantizados,
// comparado sin formatear cadena por tick. r262 (10-2): a
// 1/256 un movimiento menor no se republicaba (error de hasta
// ~128 unidades de stick, mas grueso que el sensor de 12
// bits); a 1/1024 el error baja a ~32 sin inundar el poll.
typedef struct { uint64_t m; int32_t x, y; } joy_poll_state;
static NSMutableDictionary<NSValue *, NSValue *> *g_joy_last;
static NSTimer *g_joy_timer;
static _Atomic uint64_t g_joy_gen;   /* r252 (01-1): arranque del poll encolado antes de parar la partida */
static _Atomic uint64_t g_act_gen;   /* r252 (01-5): declarada aqui, la usa sensores_y_poll_parar; definida su logica abajo */
static _Atomic int g_act_reset_pendiente;   /* r252 (01-5): idem */
static _Atomic uint64_t g_parada_gen;   /* r255 (01-1): partida vigente para el bloque reset */
static _Atomic uint64_t g_reset_para_gen;   /* r255 (01-1): partida que pidio el reset pendiente */
static NSArray<GCController *> *g_joy_conectados; static unsigned g_joy_tick;   /* r158 (01-5): GCController.controllers (array nuevo) en cada tick a 120 Hz solo para el contains; foto refrescada 1 vez/s y al arrancar el timer, la desconexion por notificacion sigue parando el poll en el acto */
static void joy_poll_stop(GCController *c) {
    NSUInteger ki = [g_joy_polled indexOfObject:c];   /* r151 (01-7) */
    if (ki != NSNotFound && ki < g_joy_keys.count) [g_joy_keys removeObjectAtIndex:ki];
    [g_joy_polled removeObject:c];
    [g_joy_last removeObjectForKey:[NSValue valueWithPointer:(__bridge const void *)c]];
    if (!g_joy_polled.count) { [g_joy_timer invalidate]; g_joy_timer = nil; }
}
/* r251 (01-2): fin de la partida (dealloc de la vista
 * vigente): parar sensores y poll, que son globales. Las
 * generaciones suben y los on se reclaman bajo sus mutex,
 * como en el apagado por modo/error (r231 (01-2)), para que
 * un handler encolado no resucite ni pare el arranque
 * siguiente; motion_start/phone_motion_start del init de la
 * proxima partida los rearrancan. El poll se vacia entero:
 * pad_listen de un Joy-Con ya en g_joy_polled retorna sin
 * rearrancar el timer, asi que dejar la lista lo mataba
 * para la partida siguiente. */
static void sensores_y_poll_parar(void) {
    /* r252 (01-5): un bloque active encolado antes del dealloc
     * corria despues y republicaba mandos/Switch 2 en el
     * lanzador (g_view ya nulo, pero pads_reread y
     * dm_switch2_active(1) no lo miran). Subir la generacion
     * lo caduca; el active de la partida siguiente encola el
     * suyo con generacion nueva. */
    atomic_fetch_add(&g_act_gen, 1);
    atomic_store(&g_pad_inactivo, 0);   /* r263 (01-2): la inactividad era de esta partida */
    atomic_fetch_add(&g_parada_gen, 1);   /* r255 (01-1): caduca el reset de esta partida */
    atomic_store(&g_act_reset_pendiente, 0);
    atomic_fetch_add(&g_joy_gen, 1);   /* r252 (01-1) */
    pthread_mutex_lock(&g_accel_mu);
    atomic_fetch_add(&g_accel_gen, 1);
    if (atomic_exchange(&g_accel_on, 0) && g_motion)
        [g_motion stopAccelerometerUpdates];
    pthread_mutex_unlock(&g_accel_mu);
    pthread_mutex_lock(&g_phone_mu);
    atomic_fetch_add(&g_phone_gen, 1);
    if (atomic_exchange(&g_phone_motion_on, 0) && g_motion)
        [g_motion stopDeviceMotionUpdates];
    pthread_mutex_unlock(&g_phone_mu);
    [g_joy_timer invalidate]; g_joy_timer = nil;
    [g_joy_polled removeAllObjects];
    [g_joy_keys removeAllObjects];
    [g_joy_last removeAllObjects];
    g_joy_conectados = nil;
}
static void joy_poll_start(GCController *c) {
    /* r116-16 (sospecha): scheduledTimer se agenda en
     * el runloop del hilo llamante y nada afirmaba main
     * (pad_listen llega por notificacion/init y tambien
     * desde padsChanged: de s2pad_attach/detach, hilo
     * del transporte): fuera de main el poll de 120 Hz
     * quedaba en un runloop que no corre. Re-despachar
     * a main como keyboardChanged:. */
    if (!NSThread.isMainThread) {
        /* r161 (01-5): un bloque por llamada fuera de main; el
         * transporte podia pedir el mismo mando repetido con main
         * ocupado y encolar sin cota. Un pendiente por mando (el
         * bloque lo retiene, como antes); mandos distintos no se
         * tapan entre si. */
        /* r259 (01-5): la generacion se capturaba tras anotar
         * el pendiente: un parar (dealloc en main) entre la
         * anotacion y la captura la dejaba ya subida y el
         * bloque resucitaba el poll en el lanzador, contra
         * r252 (01-1). Capturar al entrar. */
        uint64_t joy_gen = atomic_load(&g_joy_gen);   /* r259 (01-5) */
        /* r260 (01-3): el pendiente no llevaba generacion: un
         * arranque de la partida siguiente, antes de que main
         * drenara el bloque caducado de la anterior, se
         * descartaba por duplicado y ese bloque moria por
         * generacion sin rearrancar el poll. Pendiente por
         * generacion: el de otra generacion encola el suyo. */
        static NSMutableDictionary<NSValue *, NSNumber *> *joy_pending;
        NSValue *key = [NSValue valueWithPointer:(__bridge const void *)c];
        @synchronized ([DmGamepad class]) {
            if (!joy_pending) joy_pending = [NSMutableDictionary dictionary];
            if (joy_pending[key].unsignedLongLongValue == joy_gen && joy_pending[key]) return;
            joy_pending[key] = @(joy_gen);
        }
        /* r252 (01-1): el bloque podia correr tras el dealloc
         * que paro sensores/poll [r251 (01-2)] y resucitar el
         * poll de 120 Hz en el lanzador, sin vista que lo pare
         * ya. Generacion al encolar: si parar la subio, este
         * arranque era de la partida muerta; el arranque de la
         * siguiente lo rearranca por padsChanged. */
        dispatch_async(dispatch_get_main_queue(), ^{
            @synchronized ([DmGamepad class]) { if (joy_pending[key].unsignedLongLongValue == joy_gen) [joy_pending removeObjectForKey:key]; }   /* r260 (01-3): no borrar el pendiente de la generacion siguiente */
            if (joy_gen == atomic_load(&g_joy_gen)) joy_poll_start(c);
        });
        return;
    }
    if (!g_joy_polled) g_joy_polled = [NSMutableArray array];
    if (!g_joy_keys) g_joy_keys = [NSMutableArray array];   /* r151 (01-7) */
    if (!g_joy_last) g_joy_last = [NSMutableDictionary dictionary];
    if (![g_joy_polled containsObject:c]) { [g_joy_polled addObject:c]; [g_joy_keys addObject:[NSValue valueWithPointer:(__bridge const void *)c]]; }
    if (g_joy_timer) return;
    /* r266 (01-3): un Joy-Con que entra resignada la app o con
     * la pausa puesta (padsChanged no mira el foco) rearrancaba
     * el poll de 120 Hz que dm_gamepad_inactive paro, leyendo
     * sin que la entrada llegue al juego hasta el proximo
     * ciclo. Queda anotado en g_joy_polled y dm_gamepad_active
     * lo rearranca al volver, como tras el inactive. */
    if (atomic_load(&g_pad_inactivo)
            || UIApplication.sharedApplication.applicationState
                != UIApplicationStateActive) return;
    g_joy_tick = 0; g_joy_conectados = nil;   /* r158 (01-5) */
    g_joy_timer = [NSTimer scheduledTimerWithTimeInterval:1.0 / 120.0
                                                  repeats:YES
                                                    block:^(NSTimer *timer) {   /* r251 (01-5): tolerancia abajo */
        (void)timer;
        /* r150 (01-1): GCController.controllers se pedia por mando y
         * tick (120 Hz): un array nuevo y un escaneo por cada uno.
         * Una foto por tick; el conjunto no cambia dentro del tick. */
        if (!g_joy_conectados || g_joy_tick % 120 == 0) g_joy_conectados = GCController.controllers;   /* r158 (01-5) */
        g_joy_tick++;
        NSArray<GCController *> *conectados = g_joy_conectados;
        /* r152 (01-3): dos copias de array por tick a 120 Hz (la de
         * claves la añadio r151 (01-7)); fotos reutilizables que se
         * rellenan sin asignar tras el primer tick. Solo main, como
         * el timer. */
        static NSMutableArray<GCController *> *polled;
        static NSMutableArray<NSValue *> *keys;
        if (!polled) { polled = [NSMutableArray array]; keys = [NSMutableArray array]; }
        [polled removeAllObjects]; [polled addObjectsFromArray:g_joy_polled];
        [keys removeAllObjects]; [keys addObjectsFromArray:g_joy_keys];   /* r151 (01-7): misma foto, indices alineados */
        NSUInteger polled_n = polled.count, keys_n = keys.count;   /* r165 (01-5): count por mando y tick (120 Hz) */
        for (NSUInteger ji = 0; ji < polled_n; ji++) { GCController *joy = polled[ji];
            if (![conectados containsObject:joy]) {
                joy_poll_stop(joy);
                continue;
            }
            uint64_t m; float lx, ly;
            if (!pad_lone_state(joy, &m, &lx, &ly)) continue;
            /* r111-12: un eje finito enorme (perfil que
             * reporta basura) desbordaba lroundf (UB);
             * pad_lone_state solo filtraba NaN/inf. */
            joy_poll_state now = { m,
                (int32_t)lroundf(fmaxf(-4.f, fminf(4.f, lx)) * 1024),
                (int32_t)lroundf(fmaxf(-4.f, fminf(4.f, ly)) * 1024) };   /* r262 (10-2) */
            NSValue *key = ji < keys_n ? keys[ji] : [NSValue valueWithPointer:(__bridge const void *)joy];   /* r151 (01-7); r165 (01-5) */
            NSValue *prev = g_joy_last[key];
            if (prev) {
                joy_poll_state old;
                [prev getValue:&old size:sizeof old];
                if (old.m == now.m && old.x == now.x && old.y == now.y) continue;
            }
            g_joy_last[key] = [NSValue valueWithBytes:&now
                                             objCType:@encode(joy_poll_state)];
            read_pad(joy);
        }
    }];
    /* r251 (01-5): sin tolerancia el poll despertaba main
     * 120 veces/s en el instante exacto, sin poder coalescer
     * con el display link ni con otro trabajo; un decimo del
     * intervalo (0,83 ms, como el 0,1 s del contador fps de
     * r240) deja agruparlo y el poll ya cuantiza la entrada
     * a 8,3 ms. */
    /* r257 (01-1): scheduledTimer solo va en el modo por
     * defecto: durante el seguimiento de un scroll/menu el
     * poll de 120 Hz se paraba entero (el contador fps y
     * TiempoJugado ya van en common por esto mismo). */
    [NSRunLoop.mainRunLoop addTimer:g_joy_timer forMode:NSRunLoopCommonModes];
    g_joy_timer.tolerance = (1.0 / 120.0) / 10.0;
}
// Returns YES on first registration, so a controller waiting to join is logged once.
static int s2pad_blocked(void);
static BOOL pad_listen(GCController *c) {
    GCExtendedGamepad *g = c.extendedGamepad;
    if (g) {
        /* r155 (01-6): el array literal de dos botones se
         * asignaba en cada pad_listen (pads_merged lo llama para
         * todos los mandos en cada notificacion), tambien cuando
         * el mando ya escuchaba y se volvia NO justo despues. */
        /* r158 (01-1): tres busquedas en el diccionario y dos escrituras de gesto en cada pad_listen (pads_merged lo llama para todos en cada notificacion), tambien con el mando ya escuchando. */
        NSDictionary<GCInputButtonName, GCControllerButtonInput *> *botones = c.physicalInputProfile.buttons;
        GCControllerButtonInput *home = botones[GCInputButtonHome];   /* r176 (01-10): Home buscado dos veces en el diccionario por pad_listen (cada notificacion, todos los mandos) */
        if (home.preferredSystemGestureState != GCSystemGestureStateDisabled)
            home.preferredSystemGestureState = GCSystemGestureStateDisabled;
        GCControllerButtonInput *share = botones[GCInputButtonShare];
        if (share.preferredSystemGestureState != GCSystemGestureStateDisabled)
            share.preferredSystemGestureState = GCSystemGestureStateDisabled;
        // Capture / Share takes a clean in-game screenshot (front_ios.m front_screenshot_take) in place of the system gesture
        if (share && !share.pressedChangedHandler) share.pressedChangedHandler = ^(GCControllerButtonInput *b, float v, BOOL down) {
            (void)b; (void)v;
            /* r116-13: el bloqueo se comprobaba al
             * ejecutar el bloque async, no al pulsar: si
             * la alerta caia entre la pulsacion y el
             * bloque, la captura se disparaba diferida
             * (gemelo GC de r110-12/r111-17 de Switch 2);
             * si subia en ese hueco, la pulsacion se
             * perdia sin anotar. Decidir con el estado
             * al bajar, como g_s2_cap_held. */
            if (down && !s2pad_blocked()) front_screenshot_take();   /* r162 (01-1): el coalescido vive en front_screenshot_take; un bloque por pulsacion encolaba capturas identicas con main ocupado */
        };
        if (g.valueChangedHandler) return NO;
        g.valueChangedHandler = ^(GCExtendedGamepad *profile, GCControllerElement *el) {
            (void)el;
            if (profile.valueChangedHandler) read_pad(profile.controller);
        };
    } else if (pad_lone_joycon(c)) {
        // The system keeps Home and Capture for a lone Joy-Con, as before it had a game input route.
        if ([g_joy_polled containsObject:c]) return NO;
        joy_describe(c);
        __weak GCController *weak = c;
        void (^changed)(id<GCDevicePhysicalInput>, id<GCPhysicalInputElement>) =
            ^(id<GCDevicePhysicalInput> state, id<GCPhysicalInputElement> el) {
                (void)el;
                GCController *controller = weak;
                if (controller && state.elementValueDidChangeHandler) read_pad(controller);
            };
        c.input.elementValueDidChangeHandler = changed;
        c.physicalInputProfile.elementValueDidChangeHandler = changed;
        joy_poll_start(c);
    } else return NO;
    return YES;
}
static void pad_unlisten(GCController *c) {
    if (c.extendedGamepad) {
        c.extendedGamepad.valueChangedHandler = nil;
        c.physicalInputProfile.buttons[GCInputButtonShare].pressedChangedHandler = nil;
    } else if (pad_lone_joycon(c)) {
        c.input.elementValueDidChangeHandler = nil;
        c.physicalInputProfile.elementValueDidChangeHandler = nil;
        joy_poll_stop(c);
    }
}
static const char *pad_name(GCController *c) { return nombre_log(nombre_log_ns(c.vendorName).UTF8String); }  // r118-16; r147 (01-2): sin convertir el vendor entero
// Player lights of player p (pad_apple.h), and a log line when it has a player
static void pad_lights(GCController *c, int p) {
    if (dm_pad_lights(c, p)) LOG("controller '%s': player lights %d", pad_name(c), p + 1);
    else if (p >= 0) LOG("controller '%s': player lights off (only players 1-4 have them)", pad_name(c));
}
static void npad_name(int p, char *out, size_t cap) { uint32_t id = dm_player_npad(p); if (id == 0x20) snprintf(out, cap, "handheld"); else snprintf(out, cap, "%u", id); }
// Switch 2 controllers over Bluetooth LE (pad_switch2_apple.h, shared with the Mac front end): a pad is a player's controller as a GameController one is, in the same slots.
// iOS cannot give the transport this device's Bluetooth address, so a controller is used without bonding: hold Sync on it after each start of the game
static const dm_switch2_front g_s2front;
static int g_s2_off;   // the app is in the background or resigning: no Switch 2 input reaches the game
static NSString *g_padmap_last_spec;   /* r152 (01-4): ultimo spec en vivo aplicado (main) */
static void pads_start(void) {
    g_padmap_last_spec = nil;   /* r152 (01-4): el mapa de arranque pisa el en vivo; el mismo spec debe reaplicar */
    /* r219 (01-2): se parseaba en sitio sobre g_padmap sin
     * g_padmap_mu, mientras padmap_apply() lee bajo ese mutex
     * (r103: posible fuera de main): un reporte concurrente veia
     * el mapa a medias. Como dm_pad_map_set: local y publicacion
     * bajo el mutex. */
    pad_map nuevo; pad_map_default(&nuevo);
    const char *pm = getenv("DM_PAD_MAP");
    size_t pm_n; env_recortado(pm, &pm_n);   /* r140 (01-5): solo-espacios no es un mapa malformado */
    /* r145 (01-1): un mapa enorme se parseaba entero; ningun mapa
     * de botones llega a 1024 caracteres. */
    if (pm_n && strnlen(pm, 1025) > 1024) LOG("[RED] front end: DM_PAD_MAP too long; the default map stands");
    else if (pm_n) { int bad = pad_map_parse(&nuevo, pm); LOG("front end: controller buttons from DM_PAD_MAP (%s)%s", nombre_log(pm), bad ? ", malformed entries left out" : ""); }   // r119-13: %.200s acotaba pero no saneaba controles ni UTF-8
    pthread_mutex_lock(&g_padmap_mu); g_padmap = nuevo; pthread_mutex_unlock(&g_padmap_mu);   /* r219 (01-2) */
    const char *e = getenv("DM_PAD_MERGE");
    /* r117-17: cambiar DM_PAD_MERGE entre partidas
     * dejaba el estado merge guardado de la anterior:
     * un mando desconectado ya en modo slots no pasaba
     * por merge_forget y su boton resucitaba al volver
     * a merge y moverse otro mando. Al cambiar el
     * modo, limpiar el fusionado (padsChanged relee
     * los conectados y lo repuebla). */
    static int prev_merge = -1;
    g_merge = env_01("DM_PAD_MERGE", e);  /* r120-17 */
    if (prev_merge >= 0 && prev_merge != g_merge) merge_clear();
    prev_merge = g_merge;
    e = getenv("DM_PAD_PRESS_TO_JOIN"); g_press_to_join = !g_merge && env_01("DM_PAD_PRESS_TO_JOIN", e);
    LOG("front end: %s", g_merge ? "every controller is player 1 (DM_PAD_MERGE)" : "each controller is a player of its own, the touch gamepad plays with player 1");
    if (g_press_to_join) LOG("front end: a controller becomes a player at its first button press, the lowest player free (DM_PAD_PRESS_TO_JOIN)");
    if (dm_pad_letters()) LOG("front end: non-Nintendo face buttons mapped by Xbox letters (DM_PAD_LETTERS)");
    stick_deadzone_env_reset();   // r108-12: env reaplicado por partida; la cache era de la primera
    /* r120-19: DM_STICK_DEADZONE_L/R invalido caia al
     * defecto del backend en silencio; nombrarlo. */
    for (int lado = 0; lado < 2; lado++) {
        const char *nombre = lado ? "DM_STICK_DEADZONE_R"
                                  : "DM_STICK_DEADZONE_L";
        const char *valor = getenv(nombre);
        size_t valor_n; env_recortado(valor, &valor_n);   /* r140 (01-3) */
        /* r194 (01-8): un valor de mas de 256 caracteres caia al
         * defecto sin el [RED] que el invalido corto si tiene. */
        if (valor_n && (valor_n > 256
                || (!env_es(valor, "default")
                    && stick_deadzone_percent(valor) < 0)))
            LOG("[RED] front end: %s=%s no es 0..50 ni "
                "default; queda el defecto del backend",
                nombre, nombre_log(valor));
    }
    { int dzl = stick_deadzone_env(0), dzr = stick_deadzone_env(1);
      if (dzl >= 0 || dzr >= 0) LOG("front end: controller stick deadzone override: L=%d%% R=%d%% (-1 keeps backend default)", dzl, dzr); }
    if (dm_switch2_start(&g_s2front)) LOG("front end: Switch 2 controllers: hold Sync on one to use it (no bonding on iOS: again after each start)");
}
static BOOL merge_pads_left(GCController *gone) {
    if (dm_switch2_pads()) return YES;
    for (GCController *c in GCController.controllers) if (c != gone && pad_usable(c)) return YES;
    return NO;
}
// Called at start and on every connect / disconnect (gone: the controller that was just removed, nil otherwise); returns whether a controller is in use
static BOOL pads_merged(GCController *gone) {
    if (gone) { pad_lights(gone, -1); dm_motion_detach(gone, 0); merge_forget((__bridge const void *)gone); }
    BOOL any_gc = NO; int motion = 0;
    for (GCController *c in GCController.controllers) if (c != gone && pad_usable(c)) {
        if (c.motion.hasRotationRate) motion = 1;
        any_gc = YES; if (pad_listen(c)) pad_lights(c, 0);
        dm_motion_attach(c, 0);   // every controller is player 1: the last one moved drives its six-axis sensor
        read_pad(c);
    }
    if (!any_gc || !motion) dm_motion_clear(0);   // the phone's gyro (if on) takes over from its next sample
    if (!any_gc) { dm_haptics_apple_controller(0, nil); g_merge_haptic = nil; }
    else if (gone && g_merge_haptic == gone) g_merge_haptic = nil;   /* r105: el siguiente reporte reasigna */
    BOOL any = any_gc || dm_switch2_pads() != NULL;
    if (!any) merge_clear();
    return any;
}
static BOOL pads_slotted(GCController *gone) {
    NSArray<GCController *> *now = GCController.controllers; char nb[16]; BOOL waiting = NO;
    for (int p = 0; p < DM_PLAYERS; p++) { GCController *held = g_held[p];   /* r184 (01-5): g_held[p] releido en guarda, log, unlisten, luces, motion y slot por desconexion */
      if (held && (held == gone || ![now containsObject:held])) {
        npad_name(p, nb, sizeof nb); LOG("controller '%s' disconnected: player %d (npad %s) is free", pad_name(held), p + 1, nb);
        pad_unlisten(held); pad_lights(held, -1);
        dm_motion_detach(held, p);   // player 1's: the phone's gyro (if on) takes over from its next sample
        dm_haptics_apple_controller(p, nil);
        pad_slot_free(&g_slots, (__bridge const void *)held); g_held[p] = nil;
        dm_pad_set_player(p, 0, 0, 0, 0, 0);   // nothing stays pressed
      } }
    for (GCController *c in now) if (c != gone && pad_usable(c) && pad_slot_of(&g_slots, (__bridge const void *)c) < 0) {
        if (g_press_to_join) {   // a player at its first button (read_pad)
            waiting = YES;
            if (pad_listen(c)) {
                if (c.playerIndex != GCControllerPlayerIndexUnset) pad_lights(c, -1);
                LOG("controller '%s' connected: press a button to play (DM_PAD_PRESS_TO_JOIN)", pad_name(c));
            }
            continue;
        }
        int p = pad_slot_take(&g_slots, (__bridge const void *)c, pad_name(c));
        if (p < 0) {
            /* r153 (01-5): sin slot no se llama pad_listen, asi que
             * cada padsChanged: (otro mando entra/sale, Switch 2)
             * repetia luces y log del mismo mando no usado. Solo
             * la primera vez por mando (puntero retenido en el
             * array; al irse, su hueco puede reusarse y el nuevo
             * mando en esa direccion se anuncia de nuevo solo si
             * el puntero difiere o el hueco roto: parcial, es un
             * log y unas luces ya apagadas). */
            static GCController *announced[16]; static int announced_next;
            int known = 0; for (int i = 0; i < 16; i++) if (announced[i] == c) { known = 1; break; }
            if (!known) {
                announced[announced_next] = c; announced_next = (announced_next + 1) & 15;
                if (c.playerIndex != GCControllerPlayerIndexUnset) pad_lights(c, -1);
                LOG("controller '%s' connected: all %d players are taken, not used", pad_name(c), DM_PLAYERS);
            }
            continue;
        }
        g_held[p] = c; pad_listen(c); pad_lights(c, p);
        dm_motion_attach(c, p);
        npad_name(p, nb, sizeof nb); LOG("controller '%s' connected: player %d (npad %s)%s", pad_name(c), p + 1, nb, c.motion.hasRotationRate ? ", with motion (gyro)" : "");
        read_pad(c);
    }
    for (s2_pad *d = dm_switch2_pads(); d; d = d->next) if (pad_slot_of(&g_slots, d) < 0) waiting = YES;
    uint32_t slot_mask = pad_slot_mask(&g_slots); dm_pad_players(slot_mask);   /* r184 (01-5): mascara calculada otra vez al devolver */
    /* r149 (01-6): un bloque por llamada; con parpadeo de mandos y
     * main ocupado se acumulaban polls identicos. Uno en vuelo basta:
     * cp_poll relee el estado al correr. */
    static _Atomic int cp_pending;
    /* r159 (01-3): el bloque limpia pending antes de cp_poll y
     * cp_poll relee el estado al correr: con bloque en vuelo basta
     * cargar, sin exchange por padsChanged. */
    if (!atomic_load(&cp_pending) && !atomic_exchange(&cp_pending, 1))
        dispatch_async(dispatch_get_main_queue(), ^{ atomic_store(&cp_pending, 0); cp_poll(); });   // a controller came or went while the controller applet's prompt is up
    return waiting || slot_mask != 0;   /* r184 (01-5) */   // a controller waiting for its first press hides the touch gamepad too
}
// Nothing the controllers pressed stays pressed (resign active, user picker, controller prompt open); main queue
static void pads_release(void) {
    if (g_merge) { merge_clear(); return; }   // también el guardado: si no, lo mantenido resucitaba al moverse otro mando
    for (int p = 0; p < DM_PLAYERS; p++) if (g_held[p]) dm_pad_set_player(p, 0, 0, 0, 0, 0);
    for (s2_pad *d = dm_switch2_pads(); d; d = d->next) { int p = s2pad_player(d); if (p >= 0) { dm_pad_set_player(p, 0, 0, 0, 0, 0); dm_joy_set(p, 0, 0, 0, 0); dm_joy_set(p, 1, 0, 0, 0); } }
}
// Each controller read as it is now (controller prompt closed); main queue
static void pads_reread(void) {
    if (g_merge) { for (GCController *c in GCController.controllers) if (pad_usable(c)) read_pad(c); }
    else for (int p = 0; p < DM_PLAYERS; p++) if (g_held[p]) read_pad(g_held[p]);
    for (s2_pad *d = dm_switch2_pads(); d; d = d->next) s2pad_read(d);
}
- (void)padsChanged:(NSNotification *)note {
    /* r190 (01-9): sin guarda de vista vigente, una vista
     * antigua coexistente repetia el trabajo global de mandos
     * (fusion, lectura, logs) por cada notificacion. */
    if (g_view && g_view != self) return;
    GCController *c = note.object, *gone = [note.name isEqual:GCControllerDidDisconnectNotification] ? c : nil;
    if (gone) pad_unlisten(gone);   // even a controller still waiting for its first press can have a handler
    if (c) {
        BOOL usable = pad_usable(c);
        if (!usable || g_merge) LOG("controller %s: %s%s", gone ? "disconnected" : "connected", pad_name(c), usable ? "" : " (no supported gamepad profile: not used)");
    }
    BOOL any = g_merge ? pads_merged(gone) : pads_slotted(gone);
    /* r149 (01-6): un bloque por notificacion encolaba sin cota con
     * parpadeo de mandos y main ocupado; ultimo valor y un bloque. */
    static _Atomic int ui_pending, ui_any;
    atomic_store(&ui_any, any);
    /* r159 (01-3): ui_any ya guarda el ultimo valor y el bloque
     * limpia pending antes de leerlo: con bloque en vuelo su lectura
     * incluye este valor, sin exchange por notificacion. */
    if (atomic_load(&ui_pending)) return;
    if (atomic_exchange(&ui_pending, 1)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        atomic_store(&ui_pending, 0);
        BOOL latest = atomic_load(&ui_any);
        DmGamepad *v = g_view ?: self;   /* r190 (01-9): la vigente al correr, no la que encolo */
        if (v->_padConnected && !latest) v->_kbHidden = NO;
        v->_padConnected = latest;
        [v updateControlsVisibility];
    });   // the touch gamepad hides while any controller is connected or after a mapped keyboard key press; recheck the gear when controls return
}
@end

// The controller applet's prompt (front.h front_ctrl_support, ctrl_prompt.h; GitHub issue #1640), as the Mac's (front_mac.m): the game asked for more players than it sees, and
// the game's thread waits while a card is up over the game. A controller that joins meanwhile is a player at once (its first button with DM_PAD_PRESS_TO_JOIN, its connection
// without) and the count follows. A and B are GameController's buttonA and buttonB on an extended pad, or the mapped A and B of a lone Joy-Con (the joining press does not count); the card's
// Done and Cancel buttons take touches, and its scrim keeps every other touch from the game and the touch gamepad. The game gets no controller input while it is up, nor
// until the A or B that closed it is let go. A front end passes the texts in the player's language as DM_CTRL_PROMPT_TEXT (cp_text). Main thread
static ctrl_prompt g_cp; static int g_cp_confirm, g_cp_cancel, g_cp_ok;
static UIView *g_cp_view; static UILabel *g_cp_count; static UIButton *g_cp_done_btn; static dispatch_semaphore_t g_cp_done;
@interface DmCtrlPrompt : NSObject @end
@implementation DmCtrlPrompt
- (void)done { g_cp_confirm = 1; cp_poll(); }
- (void)cancel { g_cp_cancel = 1; cp_poll(); }
@end
static DmCtrlPrompt *g_cp_target;
static void cp_buttons_waiting(int *a, int *b, int *waiting);
static void cp_buttons_waiting(int *a, int *b, int *waiting) {
    /* r158 (01-4): cp_poll pedia GCController.controllers dos veces por reporte (cp_buttons y cp_waiting, dos arrays y dos barridos con la tarjeta arriba); una pasada da A/B y esperando. */
    *a = *b = 0; int n = 0; BOOL want_waiting = waiting && !g_merge;   /* r184 (01-4): waiting && !g_merge reevaluado por mando y por Switch 2 con la tarjeta arriba */
    for (GCController *c in GCController.controllers) {
        GCExtendedGamepad *g = c.extendedGamepad; BOOL usable = g != nil || pad_lone_joycon(c);   /* r175 (01-8): pad_usable volvia a pedir extendedGamepad por mando y reporte con la tarjeta arriba */
        if (g) { *a |= g.buttonA.isPressed; *b |= g.buttonB.isPressed; }
        else if (usable) {
            uint64_t m; float lx, ly;
            if (pad_lone_state(c, &m, &lx, &ly)) {
                *a |= (m & DM_BTN_A) != 0; *b |= (m & DM_BTN_B) != 0;
            }
        }
        if (want_waiting && usable && pad_slot_of(&g_slots, (__bridge const void *)c) < 0) n++;   /* r184 (01-4) */
    }
    for (s2_pad *d = dm_switch2_pads(); d; d = d->next) { s2_pad_ab(&d->st, a, b); if (want_waiting && pad_slot_of(&g_slots, d) < 0) n++; }   /* r184 (01-4) */   // Switch 2 controllers (pad_switch2_apple.h)
    if (waiting) *waiting = n;
}
/* r159 (01-1): cp_buttons/cp_waiting, sin llamantes tras la pasada unica, fuera. */
static UILabel *cp_label(const char *text, CGFloat size, UIFontWeight w, CGFloat alpha) {
    UILabel *l = [UILabel new]; l.text = @(text);
    /* r275 (10-2): la tarjeta era la unica superficie
     * UIKit con fuente fija; escala con la categoria
     * del sistema (la ventana fuerza Small para el
     * menu, como en front_scaled_font de r240), con
     * tope para que la tarjeta no desborde. */
    __auto_type tc = [UITraitCollection traitCollectionWithPreferredContentSizeCategory:UIApplication.sharedApplication.preferredContentSizeCategory];
    l.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:[UIFont systemFontOfSize:size weight:w] maximumPointSize:size * 1.6 compatibleWithTraitCollection:tc];
    l.textColor = [UIColor colorWithWhite:1 alpha:alpha];
    l.numberOfLines = 0; l.textAlignment = NSTextAlignmentCenter; return l;
}
static UIButton *cp_button(const char *title, SEL action, int primary) {
    UIButtonConfiguration *cfg = primary ? UIButtonConfiguration.filledButtonConfiguration : UIButtonConfiguration.grayButtonConfiguration;
    cfg.title = @(title); cfg.cornerStyle = UIButtonConfigurationCornerStyleCapsule; cfg.buttonSize = UIButtonConfigurationSizeLarge;
    UIButton *b = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
    /* r118-20 (sospecha): con un texto Done/Cancel
     * largo (cp_text admite 255) y FillEqually, el
     * titulo se truncaba sin reducir; defensiva:
     * encoger la fuente antes que cortar. Sin
     * confirmar en dispositivo. */
    UILabel *title_label = b.titleLabel;   /* r184 (01-6): titleLabel pedido dos veces por boton de la tarjeta */
    title_label.adjustsFontSizeToFitWidth = YES;
    title_label.minimumScaleFactor = 0.5;
    [b addTarget:g_cp_target action:action forControlEvents:UIControlEventTouchUpInside]; return b;
}
static int cp_show(void) {   // the card once per prompt; its count and its Done button follow each step. 0: no window to show it in
    const char *env = getenv("DM_CTRL_PROMPT_TEXT"); char t[CP_TEXTS][256];
    /* r145 (01-1): cp_show corre en cada paso del prompt y cp_text
     * escanea el env entero buscando separadores; un texto enorme
     * (cada campo sale truncado a 255) cae a los textos por defecto. */
    if (env && strnlen(env, 4097) > 4096) env = NULL;
    /* r148 (01-5): cp_poll llega por reporte de mando y cp_show
     * reparseaba los CP_TEXTS campos y reasignaba texto/enabled en
     * cada paso aunque nada cambiara; con la tarjeta puesta solo
     * el conteo puede cambiar. */
    if (g_cp_view && g_cp_view.window) {
        cp_text(env, CP_TEXT_COUNT, &g_cp, t[CP_TEXT_COUNT], sizeof t[CP_TEXT_COUNT]);
        /* r153 (01-9): cp_poll llega por reporte de mando y cada
         * paso convertia el conteo a NSString solo para comparar;
         * cache de bytes: mismo texto, sin conversion. */
        /* r232 (01-1): last_count_label fuerte retenia la etiqueta
         * del prompt ya cerrado (y su texto/fuente) hasta el
         * siguiente prompt; debil, muere con su tarjeta y el
         * siguiente cp_show reescribe el conteo igual (nil != la
         * etiqueta nueva). */
        static char last_count[256]; static __weak UILabel *last_count_label;
        if (last_count_label != g_cp_count || strcmp(last_count, t[CP_TEXT_COUNT])) {
            strlcpy(last_count, t[CP_TEXT_COUNT], sizeof last_count); last_count_label = g_cp_count;
            g_cp_count.text = @(t[CP_TEXT_COUNT]);
        }
        BOOL can = cp_can_confirm(&g_cp);
        if (g_cp_done_btn.enabled != can) g_cp_done_btn.enabled = can;
        return 1;
    }
    for (int i = 0; i < CP_TEXTS; i++) cp_text(env, i, &g_cp, t[i], sizeof t[i]);
    /* La ventana de la tarjeta se fue (escena desconectada): sin esto
     * cp_show solo actualizaba el texto de una vista desenganchada y
     * Done/Cancel quedaban inalcanzables el resto del prompt. Se
     * reconstruye en la ventana actual; si no hay ninguna, 0 y el
     * prompt sigue abierto (sin cierre por perder el foco, como en
     * Switch) hasta el próximo cp_poll. */
    if (g_cp_view) { [g_cp_view removeFromSuperview]; g_cp_view = nil; g_cp_count = nil; g_cp_done_btn = nil; }   /* r185 (01-8): con ventana el bloque de arriba ya retorno; aqui g_cp_view implica sin ventana */
    if (!g_cp_view) {
        UIWindow *w = g_view.window;
        /* r116-17: sin ventana del juego, la ultima
         * ventana key de cualquier escena ganaba (sin
         * break ni preferencia): con dos escenas la
         * tarjeta podia nacer en la equivocada y
         * Done/Cancel quedar fuera de la pantalla que
         * el jugador mira. Preferir la escena activa
         * en primer plano; si no, la primera key. */
        if (!w) {
            UIWindow *primeraKey = nil;
            for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
                /* r133: sin filtrar por rol, una ventana externa (TV)
                 * key podia quedarse la tarjeta interactiva, como en
                 * front_ios_top_vc (r110). */
                if (![sc isKindOfClass:UIWindowScene.class] || ![sc.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) continue;
                for (UIWindow *x in ((UIWindowScene *)sc).windows) {
                    if (!x.isKeyWindow) continue;
                    if (!primeraKey) primeraKey = x;
                    if (sc.activationState == UISceneActivationStateForegroundActive) { w = x; break; }
                }
                if (w) break;
            }
            if (!w) w = primeraKey;
        }
        if (!w) return 0;
        LOG("front end: controller prompt window %p (scene state %ld)", (void *)w, (long)w.windowScene.activationState);   // r116-17: la elegida, en el log
        if (!g_cp_target) g_cp_target = [DmCtrlPrompt new];
        UIView *scrim = [[UIView alloc] initWithFrame:w.bounds]; scrim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        scrim.backgroundColor = [UIColor colorWithWhite:0 alpha:0.6];
        /* r275 (10-2): la tarjeta bloquea el juego pero
         * VoiceOver seguia en el mando de debajo y el
         * foco no entraba; modal y foco a su titulo
         * al montarla (abajo, ya en ventana). */
        scrim.accessibilityViewIsModal = YES;
        g_cp_count = cp_label(t[CP_TEXT_COUNT], 20, UIFontWeightSemibold, 0.9);
        g_cp_done_btn = cp_button(t[CP_TEXT_DONE], @selector(done), 1);
        UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:@[g_cp_done_btn, cp_button(t[CP_TEXT_CANCEL], @selector(cancel), 0)]];
        actions.spacing = 16; actions.distribution = UIStackViewDistributionFillEqually;
        UIStackView *card = [[UIStackView alloc] initWithArrangedSubviews:@[cp_label(t[CP_TEXT_TITLE], 26, UIFontWeightBold, 1), cp_label(t[CP_TEXT_HINT], 17, UIFontWeightRegular, 0.6), g_cp_count, actions]];
        card.axis = UILayoutConstraintAxisVertical; card.spacing = 14; [card setCustomSpacing:28 afterView:g_cp_count];
        card.layoutMargins = UIEdgeInsetsMake(32, 36, 28, 36); card.layoutMarginsRelativeArrangement = YES;
        card.backgroundColor = [UIColor colorWithRed:0.10 green:0.10 blue:0.11 alpha:1]; card.layer.cornerRadius = 28;
        card.translatesAutoresizingMaskIntoConstraints = NO;
        [scrim addSubview:card];
        NSLayoutConstraint *wide = [card.widthAnchor constraintEqualToConstant:520]; wide.priority = UILayoutPriorityDefaultHigh;   // narrower on a narrow screen
        /* r117-18 (sospecha): sin tope de alto, en una
         * ventana baja (Split View / escena externa) la
         * tarjeta podia salirse por arriba/abajo y
         * Done/Cancel quedar fuera. Mismo margen que el
         * ancho; las etiquetas multilinea se comprimen. */
        [NSLayoutConstraint activateConstraints:@[[card.centerXAnchor constraintEqualToAnchor:scrim.centerXAnchor], [card.centerYAnchor constraintEqualToAnchor:scrim.centerYAnchor],
            [card.widthAnchor constraintLessThanOrEqualToAnchor:scrim.widthAnchor constant:-32],
            [card.heightAnchor constraintLessThanOrEqualToAnchor:scrim.heightAnchor constant:-32], wide]];
        [w addSubview:scrim]; g_cp_view = scrim;
        UIAccessibilityPostNotification(UIAccessibilityScreenChangedNotification, card.arrangedSubviews.firstObject);   /* r275 (10-2) */
    }
    g_cp_count.text = @(t[CP_TEXT_COUNT]);
    g_cp_done_btn.enabled = cp_can_confirm(&g_cp);
    return 1;
}
// One step of the prompt (a button, a touch on the card, a controller joining, coming or going); returns whether it keeps the game's input
static int cp_poll(void) {
    if (g_cp.phase == CP_IDLE) { prompt_bloquea_set(0); return 0; }   // r108-11
    int a, b, waiting, joined = dm_players_reported(); cp_buttons_waiting(&a, &b, &waiting);   /* r158 (01-4) */
    int confirm = g_cp_confirm, cancel = g_cp_cancel; g_cp_confirm = g_cp_cancel = 0;
    cp_phase was = g_cp.phase, ph = cp_step(&g_cp, joined, waiting, a, b, confirm, cancel);
    if (was == CP_OPEN && ph == CP_OPEN) cp_show();
    if (was == CP_OPEN && ph != CP_OPEN) {
        [g_cp_view removeFromSuperview]; g_cp_view = nil; g_cp_count = nil; g_cp_done_btn = nil;
        int cp_ok = g_cp.ok;   /* r185 (01-4): g_cp.ok para el log y otra vez para g_cp_ok al cerrar */
        LOG("front end: controller prompt closed: %d players (%s)", joined, cp_ok ? "done" : "canceled");
        /* r217 (01-3): g_cp_done quedaba apuntando al semaforo
         * ya senalado (y liberado al volver el guest); el
         * vigilante lo comparaba y un semaforo nuevo en la
         * misma direccion lo resucitaba. Se limpia antes de
         * senalar, como el resto del estado de la tarjeta. */
        g_cp_ok = cp_ok;
        dispatch_semaphore_t done = g_cp_done; g_cp_done = nil;
        dispatch_semaphore_signal(done);
        ph = cp_step(&g_cp, joined, 0, a, b, 0, 0);   // nothing held: the game has its input at once
    }
    prompt_bloquea_set(cp_blocks_input(ph));   // r108-11: shake/overlay a cero con la tarjeta arriba
    /* r241 (01-9): al abrir se solto tambien el teclado
     * (kbd_reset) y el cierre normal solo releia los mandos: una
     * tecla que siguiera puesta quedaba soltada hasta re-pulsarla
     * (el aborto sin ventana ya releia ambos, r239 (01-8)). */
    if (ph == CP_IDLE) { pads_reread(); [g_view kbdReread]; return 0; }   // each controller read as it is now
    return 1;
}
static int cp_handle_key(GCKeyCode code, BOOL pressed) {
    cp_phase ph = g_cp.phase;   /* r171 (01-3): g_cp.phase leida en la puerta y otra vez tras kbd_reset (que no la toca) */
    if (!cp_blocks_input(ph)) return 0;
    kbd_reset();
    if (pressed && ph == CP_OPEN) {   /* r171 (01-3) */
        if (code == GCKeyCodeEscape || code == GCKeyCodeKeyK) { g_cp_cancel = 1; cp_poll(); }
        else if (code == GCKeyCodeReturnOrEnter || code == GCKeyCodeKeyJ) { g_cp_confirm = 1; cp_poll(); }
    }
    return 1;
}
/* r206 (01-1): si la ventana de la tarjeta desaparecia tras abrir
 * (escena desconectada) y volvia sin evento de mando, nadie llamaba
 * cp_poll, la tarjeta no se reconstruia y el hilo guest esperaba
 * DISPATCH_TIME_FOREVER con la entrada bloqueada. Vigilante en main
 * mientras el prompt siga abierto: solo re-polla si la tarjeta no
 * tiene ventana (visible, no toca el paso ni los botones), y se
 * apaga al cerrar o al abrir otro prompt (done distinto). */
static void cp_watchdog(dispatch_semaphore_t done) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        if (g_cp.phase != CP_OPEN || g_cp_done != done) return;
        if (!g_cp_view || !g_cp_view.window) cp_poll();
        if (g_cp.phase == CP_OPEN && g_cp_done == done) cp_watchdog(done);
    });
}
int front_ctrl_support(int min, int max) {
    if (!front_metal_layer()) return -1;
    /* Desde main sería deadlock (el prompt corre en la cola
     * principal y este hilo esperaría el semáforo), igual que las
     * alertas de front_ios.m; y dos llamadas a la vez se pisaban
     * g_cp_done: la primera esperaba para siempre. */
    if ([NSThread isMainThread]) return -1;
    static _Atomic int en_curso;
    if (atomic_exchange(&en_curso, 1)) return -1;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
        prompt_bloquea_set(1);   // r108-11: antes de soltar, que el shake no republice entre medias
        [g_view reset]; kbd_reset(); dm_touch_set(NULL, 0);   // nothing the game held stays pressed while the prompt has the input
        pads_release();
        /* r159 (01-1): cp_buttons + cp_waiting barrian los mandos dos
         * veces al abrir el prompt (r158 (01-4) unifico solo cp_poll);
         * una pasada da A/B y esperando. */
        int a, b, waiting; cp_buttons_waiting(&a, &b, &waiting);
        g_cp_done = done; cp_open(&g_cp, min, max, dm_players_reported(), a, b);
        LOG("front end: controller prompt open: %d to %d players wanted, %d in, %d controllers waiting to join", min, max, g_cp.joined, waiting);
        cp_poll();
        /* Sin ventana al abrir, cp_show no mostraba nada y nadie
         * señalaba el semáforo: el hilo guest esperaba para siempre
         * (y en_curso quedaba puesto), contra el contrato de front.h
         * (-1 con no window) y sin el on_refused que sí tienen las
         * alertas bloqueantes de front_ios.m. front_metal_layer()
         * solo prueba que hay capa, no ventana. Si el primer paso ya
         * resolvió (mínimo dentro y nadie esperando), cp_poll ya
         * señaló y la fase no es CP_OPEN: eso se respeta. */
        if (g_cp.phase == CP_OPEN && !g_cp_view) {
            LOG("[RED] front end: no window for the controller prompt, answering as closed");
            g_cp.phase = CP_IDLE; g_cp_ok = -1; g_cp_done = nil;   /* r217 (01-3) */
            prompt_bloquea_set(0);   // r108-11
            /* r239 (01-8): al abrir se solto todo (reset/kbd/
             * tactil/pads_release) y el cierre normal relee los
             * mandos en cp_poll (CP_IDLE -> pads_reread); este
             * aborto sin ventana no releia nada y un mando/tecla
             * que siguiera puesto quedaba soltado hasta cambiar.
             * Rollback en orden inverso, como dm_gamepad_active. */
            pads_reread(); [g_view kbdReread];
            dispatch_semaphore_signal(done);
        } else if (g_cp.phase == CP_OPEN) cp_watchdog(done);   /* r206 (01-1) */
    });
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    int ok = g_cp_ok;
    atomic_store(&en_curso, 0);
    return ok;
}
static int s2pad_player(s2_pad *d) { return g_merge ? 0 : pad_slot_of(&g_slots, d); }
// DM_PAD_MERGE: player 1's rumble follows the controller last used, as pad_report hands it to a GameController one (as front_mac.m)
static void merge_rumble_to_s2(int on) {
    if (!g_merge || g_merge_s2_rumble == on) return;
    g_merge_s2_rumble = on; dm_haptics_apple_set_sink(0, on ? dm_switch2_rumble : NULL);
}
static int g_s2_cap_held;
static int s2_capture_down(void) {
    for (s2_pad *x = dm_switch2_pads(); x; x = x->next) if (s2_pad_capture(&x->st)) return 1;
    return 0;
}
static int s2pad_blocked(void) { return g_s2_off || cp_blocks_input(g_cp.phase) || atomic_load(&g_alerta_bloquea) > 0; }   // no input to the game (in the background, the controller prompt up, or r109-12 a blocking alert up; also gates the capture screenshot)
static void s2pad_read(s2_pad *d) {
    /* r110-12: con la alerta arriba el early-return no
     * actualizaba g_s2_cap_held: pulsar y mantener
     * Capture durante la alerta disparaba la captura al
     * soltarla (pads_reread), diferida en vez de cerrada
     * como prometia r109-12. El estado se anota igual. */
    if (g_s2_off || atomic_load(&g_alerta_bloquea) > 0) {
        g_s2_cap_held = s2_capture_down();
        return;   // r109-12: como pad_report
    }
    int cap = s2_capture_down();
    if (cap && !g_s2_cap_held && !cp_blocks_input(g_cp.phase)) front_screenshot_take();
    g_s2_cap_held = cap;
    int p = s2pad_player(d);
    uint64_t m; int32_t st[4]; if (!s2_pad_input(&d->st, &m, st)) return;
    m = padmap_apply(m);  // r103
    if (p < 0) {   // DM_PAD_PRESS_TO_JOIN=1: it joins at its first button, as a GameController one does (pad_report)
        char nb[16];
        if (!g_press_to_join || !m) return;
        const char *d_name = nombre_log(d->name);   /* r186 (01-6): nombre_log(d->name) en el alta y otra vez en cada log de la union */
        if ((p = pad_slot_take_lowest(&g_slots, d, d_name)) < 0) { static _Atomic int said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("controller '%s' (Bluetooth): a button pressed, but all %d players are taken", d_name, DM_PLAYERS); return; }   /* r153 (01-4): idem Switch 2; r160 (01-10): carga previa */
        dm_pad_players(pad_slot_mask(&g_slots)); dm_haptics_apple_set_sink(p, dm_switch2_rumble);   // its rumble goes over Bluetooth, not to a Core Haptics engine
        npad_name(p, nb, sizeof nb); LOG("controller '%s' (Bluetooth): a button pressed: player %d (npad %s)", d_name, p + 1, nb);
        [g_view padsChanged:nil];   // the touch gamepad hides
    }
    if (cp_poll()) return;   // the controller applet's prompt has the controllers (front_ctrl_support)
    if (m) merge_rumble_to_s2(1);
    if (g_merge) merge_set(d, m, st[0], st[1], st[2], st[3]); else dm_pad_set_player(p, m, st[0], st[1], st[2], st[3]);
}
static int s2pad_attach(s2_pad *d) {   // 1: kept (a player, or waiting for its first button press); 0: no free player (pad_switch2_apple.h)
    const char *d_name = nombre_log(d->name);   /* r186 (01-7): nombre_log(d->name) en el alta y otra vez en el log de conexion */
    if (g_press_to_join && !g_merge) { LOG("controller '%s' (Bluetooth) connected: press a button to play (DM_PAD_PRESS_TO_JOIN)", d_name); [g_view padsChanged:nil]; cp_poll(); return 1; }
    int p = g_merge ? 0 : pad_slot_take(&g_slots, d, d_name); char nb[16];
    if (p < 0) { LOG("controller '%s' (Bluetooth) connected: all %d players are taken, not used", d_name, DM_PLAYERS); return 0; }
    npad_name(p, nb, sizeof nb); LOG("controller '%s' (Bluetooth) connected: player %d (npad %s)", d_name, p + 1, nb);
    if (!g_merge) { dm_pad_players(pad_slot_mask(&g_slots)); dm_haptics_apple_set_sink(p, dm_switch2_rumble); }   // its rumble goes over Bluetooth, not to a Core Haptics engine
    [g_view padsChanged:nil];   // the touch gamepad hides
    cp_poll();   // one controller fewer to wait for
    return 1;
}
static void s2pad_detach(s2_pad *d) {   // d is already off the transport's list
    g_s2_cap_held = s2_capture_down();
    if (g_merge) {
        LOG("controller '%s' (Bluetooth) disconnected", nombre_log(d->name));
        if (!dm_switch2_pads()) merge_rumble_to_s2(0);
        merge_forget(d);   // suelta solo lo suyo; lo de otros mandos sigue
        if (!merge_pads_left(nil)) merge_clear();
        [g_view padsChanged:nil];
        return;
    }
    int p = pad_slot_free(&g_slots, d); char nb[16]; if (p < 0) { [g_view padsChanged:nil]; cp_poll(); return; }   // one that had not joined: one fewer waiting
    dm_haptics_apple_set_sink(p, NULL);
    npad_name(p, nb, sizeof nb); LOG("controller '%s' (Bluetooth) disconnected: player %d (npad %s) is free", nombre_log(d->name), p + 1, nb);
    dm_pad_set_player(p, 0, 0, 0, 0, 0);
    dm_pad_players(pad_slot_mask(&g_slots));
    [g_view padsChanged:nil];
    cp_poll();   // one player fewer
}
static const dm_switch2_front g_s2front = {s2pad_attach, s2pad_detach, s2pad_read, s2pad_player, s2pad_blocked, &g_padmap};

UIView *dm_gamepad_view(CGRect frame) {
    DmGamepad *v = [[DmGamepad alloc] initWithFrame:frame]; g_view = v;
    if (g_ext_wanted) [v setExtActive:YES];   // r102 (01-1): el deseo llegó antes que la vista
    return v;
}
void dm_gamepad_arrange(UIView *view, DmLayout layout) { [(DmGamepad *)view arrange:layout]; }
/* r116-15: dm_touch_ext_active/tap y dm_pad_map_set
 * re-despachaban a main, pero los demas setters
 * dm_pad_*/dm_gamepad_* tocaban la vista/UIKit y
 * NSUserDefaults en el hilo llamante y los getters
 * leian ivars sin sincronizar: un llamante Swift
 * fuera de main era UB de UIKit silenciosa. Setters:
 * re-despacho async a main (en main, como siempre,
 * sin cambio). Getters: lectura en main, sincrona
 * solo si vienen de otro hilo. */
/* r261 (01-1): dm_pad_set_en_main estatico sin llamante desde que
 * los setters van por dm_pad_bool_set_en_main/custom: fuera. */
/* r163 (01-3): los setters bool (tap/swap/feedback) encolaban un
 * bloque por llamada fuera de main, como escala/opacidad antes de
 * r161 (01-10); ultimo valor gana con un solo bloque pendiente.
 * En main se aplica en el acto, como siempre. */
static void dm_pad_bool_set_en_main(_Atomic int *want, _Atomic int *pending, bool on, void (^apply)(bool)) {
    /* r189 (01-8): aplicar en main sin anotar want dejaba que un
     * bloque pendiente fuera de main reaplicara el valor anterior
     * encima del posterior en main. */
    if (NSThread.isMainThread) { atomic_store(want, on ? 1 : 0); apply(on); return; }
    atomic_store(want, on ? 1 : 0);
    if (!atomic_load(pending) && !atomic_exchange(pending, 1))
        dispatch_async(dispatch_get_main_queue(), ^{ atomic_store(pending, 0); apply(atomic_load(want) == 1); });
}
static BOOL dm_pad_get_bool(BOOL (^get)(void)) {
    if (NSThread.isMainThread) return get();
    __block BOOL r = NO;
    dispatch_sync(dispatch_get_main_queue(), ^{ r = get(); });
    return r;
}
static int dm_pad_get_int(int (^get)(void)) {
    if (NSThread.isMainThread) return get();
    __block int r = 0;
    dispatch_sync(dispatch_get_main_queue(), ^{ r = get(); });
    return r;
}
void dm_gamepad_opmode_changed(void) {
    /* r163 (01-5): un bloque por aviso fuera de main; opmodeChanged
     * lee el opmode/tap vigentes al correr, un solo pendiente
     * aplica lo mismo. En main, como siempre. */
    if (NSThread.isMainThread) { [g_view opmodeChanged]; return; }
    static _Atomic int pending;
    if (!atomic_load(&pending) && !atomic_exchange(&pending, 1))
        dispatch_async(dispatch_get_main_queue(), ^{ atomic_store(&pending, 0); [g_view opmodeChanged]; });
}
void dm_gamepad_touch_feedback(bool on) {   /* r163 (01-3) */
    static _Atomic int want, pending;
    dm_pad_bool_set_en_main(&want, &pending, on, ^(bool v) { [g_view setTouchFeedback:v]; });
}
void dm_touch_ext_active(bool on) {   // the Swift saved-layout overlay governs (on) or this view's fixed pad does (off); main thread, like the other dm_pad_* setters
    static _Atomic int want = -1; static _Atomic int pending;   /* r189 (01-9): visibles en main para anotar want al aplicar, como 01-8 */
    if (!NSThread.isMainThread) {
        /* r156 (01-2): un bloque por llamada fuera de main aunque
         * el valor no cambiara; ultimo valor gana, un solo bloque
         * en vuelo (como dm_setting_live r148 (01-1)). */
        atomic_store(&want, on ? 1 : 0);
        /* r159 (01-5): want ya guarda el ultimo valor y el bloque
         * limpia pending antes de leerlo: con bloque en vuelo basta
         * cargar, sin exchange por llamada fuera de main. */
        if (atomic_load(&pending)) return;
        if (atomic_exchange(&pending, 1)) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            atomic_store(&pending, 0);
            BOOL v = atomic_load(&want) == 1;   /* r189 (01-9): directo, la recursion re-anotaba want y podia pisar un valor fuera de main mas nuevo */
            g_ext_wanted = v; [g_view setExtActive:v];
        });
        return;
    }
    atomic_store(&want, on ? 1 : 0);   /* r189 (01-9) */
    g_ext_wanted = on;   // r102 (01-1): vale aunque la vista aún no exista
    [g_view setExtActive:on];
}
bool dm_touch_ext_pad_connected(void) { return dm_pad_get_bool(^{ return (BOOL)(g_view && [g_view padConnected]); }); }   // a physical controller is connected: the overlay hides, as this pad does (r116-15: lectura en main)
void dm_touch_ext_tap(double x, double y) {   // short tap on a floating stick of the Swift overlay, as fractions of it: a brief game touch (extTapX:y:)
    /* r160 (01-9): fuera de main, un bloque por llamada sin
     * coalescer; un solo pendiente con el ultimo x/y, como
     * dm_pad_map_set (r155 (01-4)). */
    static double pend_x, pend_y; static int encolado;
    static pthread_mutex_t pend_mu = PTHREAD_MUTEX_INITIALIZER;
    if (!NSThread.isMainThread) {
        pthread_mutex_lock(&pend_mu); pend_x = x; pend_y = y; int ya = encolado; encolado = 1; pthread_mutex_unlock(&pend_mu);
        if (!ya) dispatch_async(dispatch_get_main_queue(), ^{
            /* r189 (01-9): un tap en main posterior retira el
             * pendiente; sin la guarda, el bloque tocaba despues
             * en las coordenadas anteriores. */
            pthread_mutex_lock(&pend_mu); int vivo = encolado; double px = pend_x, py = pend_y; encolado = 0; pthread_mutex_unlock(&pend_mu);
            if (vivo) [g_view extTapX:px y:py];   /* r189 (01-9): directo; la recursion retiraba un pendiente mas nuevo encolado entre el desbloqueo y la llamada */
        });
        return;
    }
    pthread_mutex_lock(&pend_mu); encolado = 0; pthread_mutex_unlock(&pend_mu);   /* r189 (01-9) */
    [g_view extTapX:x y:y];  // x/y en ventana (r103)
}
// The button assignment screen (Swift) writes the same DM_PAD_MAP
// string the front reads at start (input_map.h); applying it here
// makes a change in the in-game menu take effect without a restart.
// Empty/NULL is the default map. Main thread, like the dm_pad_*
// setters: pad_report and the Switch 2 read run there too.
void dm_pad_map_set(const char *spec) {
    static NSString *pendiente; static int encolado; static int aplicando;   /* r189 (01-9): visibles en main para retirar el pendiente al aplicar; aplicando distingue el bloque de una llamada externa */
    static pthread_mutex_t pendiente_mu = PTHREAD_MUTEX_INITIALIZER;
    /* r147 (01-4): un spec artesanal enorme se copiaba entero a
     * NSString fuera de main y se parseaba entero en main; el
     * arranque ya rechaza DM_PAD_MAP de mas de 1024 (pads_start).
     * En vivo se conserva el mapa vigente, como con UTF-8 invalido. */
    if (spec && strnlen(spec, 1025) > 1024) {
        static _Atomic int said_long;   /* r152 (01-4): la misma linea invalida repetida logueaba por llamada, como DM_CTL en r151 (01-6); r161 (01-1): fetch_add por llamada para siempre, cargar primero en los tres said de dm_pad_map_set */
        if (atomic_load_explicit(&said_long, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_long, 1, memory_order_relaxed) < 8)
            LOG("[RED] front end: controller buttons spec too long; keeping the current map");
        return;
    }
    if (!NSThread.isMainThread) {
        NSString *copy = spec ? [NSString stringWithUTF8String:spec] : nil;
        /* r112-19: spec no UTF-8 daba copy nil y el
         * despacho reseteaba el mapa al defecto en
         * silencio, en vez de dejar el vigente. */
        if (spec && !copy) {
            static _Atomic int said_utf8;   /* r152 (01-4): idem */
            if (atomic_load_explicit(&said_utf8, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_utf8, 1, memory_order_relaxed) < 8)
                LOG("[RED] front end: controller buttons spec is not UTF-8; keeping the current map");
            return;
        }
        /* r155 (01-4): fuera de main cada llamada copiaba el
         * spec y encolaba un bloque; la dedup de mismo spec de
         * r152 (01-4) solo actua ya en main, asi que un
         * llamante rapido acumulaba bloques en la cola. Un solo
         * bloque pendiente con el ultimo spec: el mapa final es
         * el mismo, sin aplicar los intermedios. */
        pthread_mutex_lock(&pendiente_mu);
        pendiente = copy;
        int ya = encolado; encolado = 1;
        pthread_mutex_unlock(&pendiente_mu);
        if (!ya) dispatch_async(dispatch_get_main_queue(), ^{
            /* r189 (01-9): un mapa aplicado en main retira el
             * pendiente; sin la guarda, el bloque reaplicaba el
             * mapa anterior encima del posterior. */
            pthread_mutex_lock(&pendiente_mu);
            int vivo = encolado;
            NSString *spec_p = pendiente; pendiente = nil; encolado = 0;
            pthread_mutex_unlock(&pendiente_mu);
            if (vivo) { aplicando = 1; dm_pad_map_set(spec_p.UTF8String); aplicando = 0; }   /* r189 (01-9) */
        });
        return;
    }
    /* r152 (01-4): el mismo spec repetido se reparseaba, se
     * logueaba y releia todos los mandos en cada llamada, como
     * los ajustes vivos de r150/r151. Ultimo spec aplicado (main);
     * NULL y vacio son el mismo mapa por defecto. */
    NSString *spec_s = spec ? [NSString stringWithUTF8String:spec] : @"";
    if (spec && !spec_s) {
        static _Atomic int said_utf8_main;   /* r152 (01-4): en main tampoco se decia (se parseaba como defecto) */
        if (atomic_load_explicit(&said_utf8_main, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_utf8_main, 1, memory_order_relaxed) < 8)
            LOG("[RED] front end: controller buttons spec is not UTF-8; keeping the current map");
        return;
    }
    if (!aplicando) { pthread_mutex_lock(&pendiente_mu); pendiente = nil; encolado = 0; pthread_mutex_unlock(&pendiente_mu); }   /* r189 (01-9): este mapa en main es posterior al pendiente fuera de main; el propio bloque no retira uno mas nuevo */
    if (g_padmap_last_spec && [g_padmap_last_spec isEqualToString:spec_s]) return;
    g_padmap_last_spec = spec_s;
    pad_map nuevo; pad_map_default(&nuevo);
    /* r141 (01-3): solo-espacios en vivo se parseaba como entrada
     * malformada con su [RED], aunque pads_start ya lo trata como
     * no puesto (r140 01-5) y el contrato de arriba dice que
     * vacio es el mapa por defecto. */
    size_t spec_n; env_recortado(spec, &spec_n);
    if (spec_n) {
        int bad = pad_map_parse(&nuevo, spec);
        LOG("front end: controller buttons from assignment (%s)%s", nombre_log(spec), bad ? ", malformed entries left out" : "");   // r119-13
    }
    pthread_mutex_lock(&g_padmap_mu); g_padmap = nuevo; pthread_mutex_unlock(&g_padmap_mu);  // r103 publicación atómica
    /* r114-12: un boton fisico mantenido no genera reporte
     * nuevo al cambiar el mapa en vivo: el juego seguia
     * viendo el boton segun el mapa viejo hasta soltar o
     * mover el mando. Releer como al caer una alerta; las
     * puertas de alerta/prompt viven en pad_report/
     * s2pad_read. */
    pads_reread();
}
// r114-11: ver prompt_bloquea_set. En main porque _game y
// _layout son de la vista; si otra alerta/prompt ya volvio
// a bloquear, pushGame mismo sale a cero.
static void game_touch_republish(void) {
    /* r155 (01-5): un bloque por llamada aunque ya hubiera uno
     * pendiente; pushGame lee el estado vigente al correr, asi
     * que un solo bloque en cola republica lo mismo. */
    static _Atomic int pendiente;
    /* r159 (01-5): el bloque limpia pendiente antes de pushGame y
     * pushGame lee el estado vigente: con bloque en vuelo basta
     * cargar, sin exchange por llamada. */
    if (atomic_load(&pendiente)) return;
    if (atomic_exchange(&pendiente, 1)) return;
    dispatch_async(dispatch_get_main_queue(),
                   ^{ atomic_store(&pendiente, 0); [g_view pushGame]; });
}
bool dm_pad_tap(void) { return dm_pad_get_bool(^{ return (BOOL)(g_view && [g_view tapMode]); }); }
bool dm_pad_tap_offered(void) { return dm_opmode() == 0; }
void dm_pad_tap_set(bool on) {   /* r163 (01-3) */
    static _Atomic int want, pending;
    dm_pad_bool_set_en_main(&want, &pending, on, ^(bool v) { [g_view setTapMode:v]; });
}
/* r190 (01-7): el reset de personalizacion encolado fuera de
 * main no tenia orden frente a los setters: un reset anterior
 * pisaba un ajuste posterior en main, y un setter anterior
 * encolado reaplicaba tras un reset posterior en main. Una
 * secuencia por operacion de personalizacion (swap, controles,
 * escala, opacidad, reset): en main se anota la aplicada y un
 * bloque encolado solo aplica si su ultimo valor es posterior. */
static _Atomic uint64_t g_custom_seq;
static int g_custom_pending;   /* r268 (01-1): bloques encolados, bajo g_custom_mu */
/* r231 (01-1): seq, want y want_seq se publicaban como atomicos
 * sueltos: dos llamantes fuera de main sobre el mismo setter se
 * entrelazaban (A seq 1, B seq 2 guarda valor+seq, A guarda
 * despues su valor viejo+seq 1) y el bloque en main aplicaba el
 * viejo perdiendo B, con pending ya reclamado. El mutex hace
 * atomica la tupla (seq, want, want_seq, pending) y la foto que
 * el bloque aplica; apply corre fuera, en main como siempre. */
static pthread_mutex_t g_custom_mu = PTHREAD_MUTEX_INITIALIZER;
/* r268 (01-1): la marca global aplicada de r190 descartaba
 * operaciones independientes anteriores aun encoladas (escala
 * fuera de main seq 1, opacidad en main seq 2: el bloque de la
 * escala ya no aplicaba; idem un reset encolado tras un setter
 * en main). Orden de secuencia real: cada bloque captura su
 * valor, el despacho va bajo el mutex (orden de cola = orden de
 * secuencia), en main solo se aplica en el acto sin bloques
 * pendientes y un valor coalescido posterior se reencola tras
 * lo ya encolado (un reset intermedio no lo pisa ni lo pierde). */
static void dm_pad_custom_enqueue(_Atomic int *want, _Atomic int *pending, _Atomic uint64_t *want_seq, uint64_t seq, int v, void (^apply)(int)) {
    /* g_custom_mu tomado; pending de este setter ya reclamado */
    g_custom_pending++;
    dispatch_async(dispatch_get_main_queue(), ^{
        pthread_mutex_lock(&g_custom_mu);
        g_custom_pending--; atomic_store(pending, 0);
        if (atomic_load(want_seq) != seq) {
            atomic_store(pending, 1);
            dm_pad_custom_enqueue(want, pending, want_seq, atomic_load(want_seq), atomic_load(want), apply);
        }
        pthread_mutex_unlock(&g_custom_mu);
        apply(v);
    });
}
static void dm_pad_custom_int_set(_Atomic int *want, _Atomic int *pending, _Atomic uint64_t *want_seq, int v, void (^apply)(int)) {
    pthread_mutex_lock(&g_custom_mu);
    uint64_t seq = atomic_fetch_add(&g_custom_seq, 1) + 1;
    atomic_store(want, v); atomic_store(want_seq, seq);
    if (NSThread.isMainThread && !g_custom_pending) {
        pthread_mutex_unlock(&g_custom_mu);
        apply(v); return;
    }
    if (!atomic_exchange(pending, 1))
        dm_pad_custom_enqueue(want, pending, want_seq, seq, v, apply);
    pthread_mutex_unlock(&g_custom_mu);
}
bool dm_pad_custom_offered(void) { return dm_pad_get_bool(^{ return (BOOL)(g_view && [g_view customOffered]); }); }
bool dm_pad_swap_face(void) { return dm_pad_get_bool(^{ return (BOOL)(g_view && [g_view swapFace]); }); }
void dm_pad_swap_face_set(bool on) {   /* r163 (01-3); r190 (01-7): con secuencia de personalizacion */
    static _Atomic int want, pending; static _Atomic uint64_t want_seq;
    dm_pad_custom_int_set(&want, &pending, &want_seq, on ? 1 : 0, ^(int v) { [g_view setSwapFace:v != 0]; });
}
bool dm_pad_control_shown(int control) { return dm_pad_get_bool(^{ return (BOOL)(g_view && [g_view controlShown:control]); }); }
void dm_pad_control_set(int control, bool on) {
    static _Atomic int want[P_N], pending[P_N]; static _Atomic uint64_t want_seq[P_N];   /* r189 (01-8); r190 (01-7) */
    /* r163 (01-4): un bloque por llamada fuera de main; ultimo
     * valor por control (P_N) con un pendiente por control, como
     * escala/opacidad r161 (01-10). Control fuera de rango: lo
     * descarta setControl, aqui ni se encola ni cuenta en la
     * secuencia. En main, como siempre. */
    if (control < 0 || control >= P_N) { if (NSThread.isMainThread) [g_view setControl:control shown:on]; return; }
    dm_pad_custom_int_set(&want[control], &pending[control], &want_seq[control], on ? 1 : 0,
                          ^(int v) { [g_view setControl:control shown:v != 0]; });
}
int dm_pad_scale(void) { return dm_pad_get_int(^{ return g_view ? [g_view padScale] : 100; }); }
/* r161 (01-10): fuera de main, escala/opacidad encolaban un bloque
 * por llamada aunque el valor se repitiera o ya hubiera uno en
 * vuelo (valores continuos de menu); ultimo valor gana con un solo
 * bloque pendiente, como dm_touch_ext_active (r156 (01-2)). En main
 * se aplica en el acto, como siempre. */
void dm_pad_scale_set(int pct) {
    static _Atomic int want, pending; static _Atomic uint64_t want_seq;   /* r189 (01-8); r190 (01-7) */
    if (!validScale(pct)) { if (NSThread.isMainThread) [g_view setPadScale:pct]; return; }   /* invalido: no cuenta en la secuencia */
    dm_pad_custom_int_set(&want, &pending, &want_seq, pct, ^(int v) { [g_view setPadScale:v]; });
}
int dm_pad_opacity(void) { return dm_pad_get_int(^{ return g_view ? [g_view padOpacity] : 100; }); }
void dm_pad_opacity_set(int pct) {
    static _Atomic int want, pending; static _Atomic uint64_t want_seq;   /* r189 (01-8); r190 (01-7) */
    if (!validOpacity(pct)) { if (NSThread.isMainThread) [g_view setPadOpacity:pct]; return; }
    dm_pad_custom_int_set(&want, &pending, &want_seq, pct, ^(int v) { [g_view setPadOpacity:v]; });
}
static void dm_pad_custom_reset_enqueue(_Atomic int *pending, _Atomic uint64_t *want_seq, uint64_t seq) {
    /* g_custom_mu tomado; pending ya reclamado, como el setter */
    g_custom_pending++;
    dispatch_async(dispatch_get_main_queue(), ^{
        pthread_mutex_lock(&g_custom_mu);
        g_custom_pending--; atomic_store(pending, 0);
        if (atomic_load(want_seq) != seq) {
            atomic_store(pending, 1);
            dm_pad_custom_reset_enqueue(pending, want_seq, atomic_load(want_seq));
        }
        pthread_mutex_unlock(&g_custom_mu);
        [g_view resetCustomPrefs];
    });
}
bool dm_pad_custom_changed(void) { return dm_pad_get_bool(^{ return (BOOL)(g_view && [g_view customChanged]); }); }
void dm_pad_custom_reset(void) {   /* r190 (01-7): en la misma secuencia que los setters, coalescido */
    static _Atomic int pending; static _Atomic uint64_t want_seq;
    pthread_mutex_lock(&g_custom_mu);   /* r231 (01-1): idem setters */
    uint64_t seq = atomic_fetch_add(&g_custom_seq, 1) + 1;
    atomic_store(&want_seq, seq);
    if (NSThread.isMainThread && !g_custom_pending) {   /* r268 (01-1): idem setters */
        pthread_mutex_unlock(&g_custom_mu);
        [g_view resetCustomPrefs]; return;
    }
    if (!atomic_exchange(&pending, 1))
        dm_pad_custom_reset_enqueue(&pending, &want_seq, seq);   /* r268 (01-1) */
    pthread_mutex_unlock(&g_custom_mu);
}
/* r243 (10-1): cada resign/active encolaba su bloque entero
 * (releer mandos, rearmar motion, reset/soltar) aunque main
 * estuviera ocupado y la transicion ya hubiera quedado
 * superada por la siguiente: con parpadeo de foco bajo
 * presion (compilacion de shaders, banner) main drenaba
 * una cola de trabajo identico ya caduco. Generacion por
 * transicion: el bloque solo corre si sigue siendo la
 * ultima; el estado final es el mismo (el ultimo bloque
 * relee/suelta segun el estado al correr) y lo sincrono de
 * inactive (shake/tactil a cero) va en cada llamada, como
 * antes. */
/* r252 (01-5): g_act_gen declarada junto al poll Joy-Con,
 * para que sensores_y_poll_parar pueda caducar el bloque.
 * r245 (10-3): si el bloque inactive quedaba superado por
 * el active, su [g_view reset] nunca corria y los duenos
 * tactiles/extTap de antes de resignar seguian vivos al
 * volver (un dedo que se mueve re-pulsaba sin re-tocar);
 * el resto del inactive lo rehace el active al releer.
 * El reset pendiente lo consume el bloque que corra. */
void dm_gamepad_active(void) {   // On become active: motion_apple.h, Switch 2 transport
    atomic_store(&g_pad_inactivo, 0);   /* r263 (01-2) */
    atomic_store(&g_shake_activo, 1);   // r107-12
    uint64_t gen = atomic_fetch_add(&g_act_gen, 1) + 1;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gen != atomic_load(&g_act_gen)) return;   /* r243 (10-1) */
        if (atomic_exchange(&g_act_reset_pendiente, 0))
            [g_view reset];   /* r245 (10-3) */
        /* r206 (01-2/01-3): reanudar lo pausado al resignar: el poll
         * Joy-Con de 120 Hz y los sensores de 60/100 Hz. */
        if (g_motion) {
            if (atomic_load(&g_accel_on)) g_motion.accelerometerUpdateInterval = 1.0 / 60;
            if (atomic_load(&g_phone_motion_on)) g_motion.deviceMotionUpdateInterval = 1.0 / 100;
        }
        if (g_joy_polled.count && !g_joy_timer) joy_poll_start(g_joy_polled.firstObject);
        for (GCController *c in GCController.controllers) dm_motion_rearm(c);
        /* r111-17: Capture mantenido durante el fondo
         * disparaba al volver (cap_held puesto a 0 al
         * resignar); anotar el estado antes de soltar,
         * como r110-12 con la alerta. */
        g_s2_cap_held = s2_capture_down();
        g_s2_off = 0; dm_switch2_active(1);
        /* r113-11: solo se releian los Switch 2; un mando
         * GameController mantenido durante el fondo (soltado
         * en inactive por pads_release) no genera evento al
         * volver si sigue puesto y quedaba soltado hasta
         * cambiar, como la alerta de r109-12. pads_reread
         * relee GC y Switch 2 (con sus puertas). */
        pads_reread();
        /* r116-11: el teclado se soltaba al resignar
         * (kbd_clear_locked) y al volver nadie lo
         * releia: una tecla fisica que sigue puesta no
         * genera evento nuevo y el boton no existia
         * hasta re-pulsarla, gemelo de teclado de
         * r106/r113-11. kbdReread ya gatea por
         * keyboardAllowed y Cmd. */
        [g_view kbdReread];
    });
}
void dm_gamepad_inactive(void) {   // On resign active: pause Switch 2 input until become active, and release everything held
    atomic_store(&g_pad_inactivo, 1);   /* r263 (01-2) */
    atomic_store(&g_act_reset_pendiente, 1);   /* r245 (10-3) */
    uint64_t gen = atomic_fetch_add(&g_act_gen, 1) + 1;   /* r243 (10-1) */
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gen != atomic_load(&g_act_gen)) return;   /* r243 (10-1) */
        atomic_store(&g_act_reset_pendiente, 0);   /* r245 (10-3) */
        /* r206 (01-2): el timer Joy-Con seguia a 120 Hz resignado
         * (banner/Control Center, runloop vivo) leyendo live+profile
         * sin que la entrada llegue al juego; se para y dm_gamepad_
         * active lo rearranca si aun hay mandos en el poll.
         * r206 (01-3): acelerometro (60 Hz) y device motion (100 Hz)
         * seguian muestreando con el handler descartando por
         * g_shake_activo; intervalo de 1 s mientras resigna, el de
         * siempre al volver (sin parar/rearrancar ni log nuevo). */
        [g_joy_timer invalidate]; g_joy_timer = nil;
        if (g_motion) {
            if (atomic_load(&g_accel_on)) g_motion.accelerometerUpdateInterval = 1.0;
            if (atomic_load(&g_phone_motion_on)) g_motion.deviceMotionUpdateInterval = 1.0;
        }
        g_s2_off = 1; g_s2_cap_held = s2_capture_down(); dm_switch2_active(0); [g_view reset]; pads_release();
    });   /* r111-17 */
    atomic_store(&g_shake_activo, 0);   // r107-12
    atomic_fetch_add(&g_shake_gen, 1);   // r117-15
    /* r112-12: el tactil solo se soltaba en el reset
     * async de la cola principal; este publish sincrono
     * republicaba el dedo puesto mientras tanto.
     * r116-12: ext_clear() iba antes de limpiar
     * tactil/teclado y publicaba un transitorio con el
     * dedo/tecla aun puestos; un solo bloque bajo g_mu
     * que limpia todo y publica una vez, ya a cero. */
    pthread_mutex_lock(&g_mu); ext_clear_locked(); kbd_clear_locked(); g_shake_btn = 0;
    g_touch_btn = 0; g_touch_lx = g_touch_ly = g_touch_rx = g_touch_ry = 0;
    pthread_mutex_unlock(&g_mu); dm_touch_set(NULL, 0); publish();
}
void dm_gamepad_reset(void) {   // Release everything held (e.g. an in-app alert such as front_user_select, which does not resign active); r108-11: la alerta ademas bloquea publish() con dm_gamepad_block_input hasta cerrarse (front_ios.m), reset solo no podia porque nadie lo deshacia
    /* r161 (01-4): un bloque por llamada; alertas repetidas con
     * main ocupado encolaban resets identicos sin cota. El bloque
     * pendiente corre tras la ultima llamada que lo pidio y suelta
     * lo mismo; el limpiado sincrono de abajo va en cada llamada. */
    static _Atomic int reset_pending;
    /* r255 (01-1): gemelo del bloque active de r252 (01-5) sin
     * caducar: encolado antes de parar la partida, corria en la
     * siguiente y soltaba sus mandos ya en marcha. La peticion
     * anota la partida vigente y el bloque solo suelta si sigue
     * siendo esa; una peticion de la partida nueva reanota la
     * suya y el mismo bloque pendiente la sirve. */
    atomic_store(&g_reset_para_gen, atomic_load(&g_parada_gen));
    if (!atomic_load(&reset_pending) && !atomic_exchange(&reset_pending, 1))
        dispatch_async(dispatch_get_main_queue(), ^{ atomic_store(&reset_pending, 0); if (atomic_load(&g_reset_para_gen) == atomic_load(&g_parada_gen)) { [g_view reset]; pads_release(); } });
    /* r112-12: como dm_gamepad_inactive, el tactil se
     * suelta ya, no en el reset async. r116-12: sin el
     * transitorio de ext_clear() antes de limpiar. */
    pthread_mutex_lock(&g_mu); ext_clear_locked(); kbd_clear_locked(); g_shake_btn = 0;
    g_touch_btn = 0; g_touch_lx = g_touch_ly = g_touch_rx = g_touch_ry = 0;
    pthread_mutex_unlock(&g_mu); dm_touch_set(NULL, 0); publish();
}

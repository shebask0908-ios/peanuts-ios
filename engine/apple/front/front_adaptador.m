/* Adaptador front Peanuts -> front iOS de nxnative. GPL-3.0.
 * front_user_select tiene la misma firma en nombre y distinta en ABI:
 * Peanuts pasa (names, offered, n, def) y espera índice/-1/-2;
 * nxnative pasa front_user[] y devuelve slot/CREATE/SKIP/CANCEL.
 * Aquí se convierte y se mapea el resultado; sin ventana, el picker
 * iOS devuelve CANCEL y el host de Peanuts toma el preseleccionado
 * solo con -2, así que CANCEL se traduce a -1 (cancelado), fiel. */
#include <stdatomic.h>
#include <pthread.h>   /* r126 (01-6): mutex del texto del prompt, antes del include de abajo */
#include <stdio.h>   /* r123 (01-8): fprintf en pad_letters_raw, antes del include de abajo */
#include <stdlib.h>
#include <string.h>
#include "front.h"                    /* front_user, front_user_select_ios */

/* dm_pad_letters (apple/host/dm_input.h): la caché vive aquí, en una
 * sola TU. Como static inline en el header cada TU tenía la suya y un
 * dm_pad_letters_reset en una no llegaba a las demás. 0 sin cachear,
 * 1 apagado, 2 por letra (DM_PAD_LETTERS>0 o DM_PAD_LABELLED=1),
 * 3 DM_PAD_LABELLED=2 (A/B por letra, X/Y por posición).
 * r21: el catálogo emite DM_PAD_LABELLED (conLector) pero el único
 * lector iOS era el parche de fuentes (hle_fs labels_on, y solo con
 * DM_XBOX_LABELS): los botones seguían por posición y el interruptor
 * no hacía lo que su significado promete. DM_PAD_LETTERS, si está
 * fijado, manda (es la clave que ya usaba el front). */
static _Atomic int g_pad_letters_cache;
/* r135 (01-1): sin mutex, dos hilos calculaban a la vez (log duplicado)
 * y un reset entre la lectura del env y el store quedaba pisado por el
 * valor viejo: el interruptor cambiado no se releia. Calcular y resetear
 * bajo el mismo mutex; la cache atomica sigue para la lectura rapida. */
static pthread_mutex_t g_pad_letters_mu = PTHREAD_MUTEX_INITIALIZER;
static int pn_ctl_env_get(const char *key, char *out, size_t n);   /* r255 (01-4): definida abajo, junto a la tabla de control */
static int pad_letters_raw(void) {
    int raw = atomic_load_explicit(&g_pad_letters_cache, memory_order_relaxed);
    if (raw) return raw;
    pthread_mutex_lock(&g_pad_letters_mu);
    raw = atomic_load_explicit(&g_pad_letters_cache, memory_order_relaxed);
    if (!raw) {
        /* r123 (01-8): atoi de basura ("si", "1abc", "3") caia a
         * apagado/por posicion en silencio, gemelo de front_env_01
         * r121 (01-8); solo los valores del ajuste, lo demas se
         * registra una vez (la cache ya hace de una vez). Sin LOG
         * aqui: dm_log es debil y puede no estar; fprintf como el
         * dm_log debil de abajo. */
        /* r124 (01-1): espacios alrededor (env.txt editado) o solo
         * espacios se registraban como basura y apagaban las letras,
         * mientras front_env_01/web_env_01 ya recortan y el vacio es
         * no puesto (r123 01-2). Recortar igual aqui; r124 (01-9):
         * el valor del log va saneado/acotado, no crudo. */
        /* r255 (01-4): gemelo de r253 (01-1) sin cerrar. La
         * linea viva de DM_PAD_LETTERS/DM_PAD_LABELLED hace
         * setenv bajo g_ctl_mu y resetea esta cache (r228
         * (01-1)); el getenv pelado de aqui recorria el puntero
         * contra el setenv siguiente. Copia acotada por
         * pn_ctl_env_get bajo ese mutex; 258 bytes distinguen
         * el valor de hasta 256 del largo rechazado como antes
         * y el vacio/no puesto sigue leyendose igual. */
        char letras[258], labelled[258];
        const char *e = pn_ctl_env_get("DM_PAD_LETTERS", letras, sizeof letras) ? letras : NULL;   /* r164 (01-10): labelled abajo, solo si letters no manda */
        /* valor recortado como (puntero,longitud) y copia saneada
         * solo para el log: truncar la copia no debe convertir
         * basura larga en un valor valido. r126 (01-5): el saneado
         * de r124 solo tapaba controles; el UTF-8 invalido (env.txt
         * en otra codificacion) salia crudo a stderr, como env_log
         * antes de r125 (01-7). Byte >= 0x80 a '?', como ctl_log. */
        /* r143 (01-3): CRLF de cabeza, como la cola */
        /* r145 (01-2): strlen entero de un env enorme antes de
         * saber que no es 0/1/2; pasado 256 es basura larga. */
        /* r164 (01-10): DM_PAD_LABELLED se leia y ambas copias
         * saneadas para el log se construian aunque DM_PAD_LETTERS
         * mandara y el valor fuera valido; labelled solo si hace
         * falta y saneado solo al registrar la basura. */
        /* r189 (01-6): recortar la cabeza antes de medir aceptaba
         * 256 espacios + "1" y trataba 300 espacios como no puesto,
         * mientras env_recortado/front_env_01 rechazan todo valor
         * de mas de 256 como basura larga. Medir el total primero,
         * con la misma longitud centinela. */
        #define PAD_VAL(src, ptr, len) do { const char *s_ = (src); \
            size_t tot_ = s_ ? strnlen(s_, 257) : 0; \
            if (tot_ > 256) { (ptr) = s_; (len) = 257; } \
            else { size_t h_ = 0; while (h_ < tot_ && (s_[h_] == ' ' || s_[h_] == '\t' || s_[h_] == '\r' || s_[h_] == '\n')) h_++; \
            size_t n_ = tot_ - h_; if (s_) s_ += h_; /* r190 (01-2): sin env, s_ es NULL y NULL+0 es UB formal; r208 (01-1): el comentario tras la barra cortaba la macro y no compilaba */ \
            while (n_ && (s_[n_ - 1] == ' ' || s_[n_ - 1] == '\t' || s_[n_ - 1] == '\r' || s_[n_ - 1] == '\n')) n_--; \
            (ptr) = s_; (len) = n_; } } while (0)
        #define PAD_LOG(ptr, len, logbuf) do { size_t i_ = 0; \
            for (; i_ < (len) && i_ + 1 < sizeof (logbuf); i_++) { \
                unsigned char c_ = (unsigned char)(ptr)[i_]; \
                (logbuf)[i_] = c_ < 0x20 || c_ == 0x7f || c_ >= 0x80 ? '?' : (char)c_; } \
            (logbuf)[i_] = 0; } while (0)
        const char *ep, *lp; size_t en, ln; char eb[32], lb[32];
        PAD_VAL(e, ep, en);
        #define PAD_IS(ptr, len, v) ((len) == 1 && (ptr)[0] == (v))
        if (en) {
            if (PAD_IS(ep, en, '0')) raw = 1;
            else if (PAD_IS(ep, en, '1')) raw = 2;
            else { PAD_LOG(ep, en, eb); fprintf(stderr, "[RED] front: DM_PAD_LETTERS=%s is not 0/1; using 0\n", eb); raw = 1; }
        } else {
            PAD_VAL(pn_ctl_env_get("DM_PAD_LABELLED", labelled, sizeof labelled) ? labelled : NULL, lp, ln);   /* r164 (01-10); r255 (01-4) */
            if (!ln || PAD_IS(lp, ln, '0')) raw = 1;
            else if (PAD_IS(lp, ln, '1')) raw = 2;
            else if (PAD_IS(lp, ln, '2')) raw = 3;
            else { PAD_LOG(lp, ln, lb); fprintf(stderr, "[RED] front: DM_PAD_LABELLED=%s is not 0/1/2; using 0\n", lb); raw = 1; }
        }
        #undef PAD_VAL
        #undef PAD_LOG
        #undef PAD_IS
        atomic_store_explicit(&g_pad_letters_cache, raw, memory_order_relaxed);
    }
    pthread_mutex_unlock(&g_pad_letters_mu);
    return raw;
}
int dm_pad_letters(void) { return pad_letters_raw() == 2; }
int dm_pad_labelled_mode(void) { int r = pad_letters_raw(); return r == 2 ? 1 : r == 3 ? 2 : 0; }
void dm_pad_letters_reset(void) {
    pthread_mutex_lock(&g_pad_letters_mu);   /* r135 (01-1) */
    atomic_store_explicit(&g_pad_letters_cache, 0, memory_order_relaxed);
    pthread_mutex_unlock(&g_pad_letters_mu);
}
/* firma de Peanuts declarada a mano: incluir su front.h choca con el de
 * nxnative (ambos definen dm_touch como struct anónimo) */
int front_user_select(const char *const *names, const int *offered, int n, int def);

int front_user_select(const char *const *names, const int *offered, int n, int def) {
    /* r133: sin cota, un n absurdo dimensionaba dos malloc y el bucle
     * leia names[] sin fin; misma cota 64 que front_user_select_ios. */
    if (!names || n <= 0 || n > 64) return -2;
    /* r103 (01-5): sin truncar a 16; dimensionado según n. */
    front_user *users = malloc((size_t)n * sizeof *users);
    /* r178 (01-4): idx se asignaba, se escribia y se liberaba sin
     * leerse desde que r177 (01-8) valida contra offered; fuera. */
    if (!users) return -2;
    /* r104 (01-3): def fuera de los ofrecidos dejaba el picker sin
     * preseleccionado; el primer ofrecido hace de defecto. */
    if (def < 0 || def >= n || (offered && !offered[def])) {
        def = -1;
        for (int i = 0; i < n; i++) if (!offered || offered[i]) { def = i; break; }
    }
    int m = 0;
    for (int i = 0; i < n; i++) {
        if (offered && !offered[i]) continue;
        front_user *u = &users[m];   /* r170 (01-9): users[m] recalculado en slot/open/nickname y names[i] dos veces */
        u->slot = i;
        /* r102 (01-5): el preseleccionado es el usuario abierto
         * (ListOpenUsers devuelve g_def en hle_account.c): «en uso»
         * era siempre 0 y def se ignoraba. Crear/saltar no existen
         * en el contrato de Peanuts (índice/-1/-2; los usuarios se
         * gestionan en la biblioteca), así que allow_create/skip
         * siguen a 0, fiel al original. */
        u->open = i == def;
        char *nick = u->nickname;   /* r169 (01-9); r170 (01-9) */
        const char *name = names[i];   /* r170 (01-9) */
        /* r178 (01-5): strncpy rellenaba los 32 bytes con ceros y
         * strlen(nick) reescaneaba el apodo; medir una vez acotado
         * y copiar solo eso (mismo apodo y mismo largo). */
        const char *nm = name ? name : "";
        size_t nm_len = strnlen(nm, sizeof u->nickname - 1);
        memcpy(nick, nm, nm_len); nick[nm_len] = 0;
        /* No partir un carácter UTF-8: stringWithUTF8String devolvía nil
         * y el nombre salía vacío (apodo japonés largo). */
        size_t nick_len;   /* r165 (01-10): strlen del apodo dos veces (truncado y validacion) */
        {
            size_t len = nm_len, i = len;   /* r169 (01-9); r178 (01-5): largo ya medido */
            while (i > 0 && (nick[i - 1] & 0xC0) == 0x80) i--;
            if (i > 0) {
                unsigned char lead = (unsigned char)nick[i - 1];   /* r169 (01-9): el byte anterior leido en la condicion y otra vez como lead */
                if ((lead & 0xC0) == 0xC0) {
                    size_t espera = lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : 2;
                    if (len - (i - 1) < espera) { nick[i - 1] = 0; len = i - 1; }   /* r165 (01-10) */
                }
            }
            nick_len = len;   /* r165 (01-10) */
        }
        /* r124 (01-10): un apodo con UTF-8 invalido en medio (no solo
         * partido al truncar) hacia que stringWithUTF8String diera
         * nil y el nombre saliera vacio; byte invalido a '?', la
         * secuencia valida intacta. */
        {
            /* r125 (01-8): el validador de r124 (01-10) dejaba pasar
             * secuencias overlong (E0 80..), surrogates (ED A0..) y
             * > U+10FFFF (F4 90..): stringWithUTF8String seguia
             * dando nil y el apodo salia vacio. Y un control/salto
             * en el apodo iba tal cual al titulo de la alerta.
             * Misma validacion estricta que nombre_log/env_log. */
            char *s = nick;   /* r169 (01-9) */
            size_t slen = nick_len;   /* r143 (01-1): la secuencia al final del apodo truncado a 32 leia s[i+want-1] fuera del campo nickname[33] (padding sin inicializar); r165 (01-10): longitud ya medida */
            for (size_t i = 0; i < slen;) {
                unsigned char c = (unsigned char)s[i];
                if (c < 0x80) { if (c < 0x20 || c == 0x7f) s[i] = ' '; i++; continue; }
                /* r137 (01-1): F5..FF caia en la rama de 3 bytes y pasaba por valido; stringWithUTF8String daba nil y el apodo salia vacio. */
                size_t want = c >= 0xF0 ? (c <= 0xF4 ? 4 : 0) : c >= 0xE0 ? 3 : c >= 0xC2 ? 2 : 0;
                int ok = want && i + want <= slen;   /* r143 (01-1) */
                /* r178 (01-6): las continuaciones se leian al validar
                 * y otra vez para el valor; guardarlas al validar. */
                unsigned char cont[3] = {0, 0, 0};
                for (size_t j = 1; ok && j < want; j++) { cont[j - 1] = (unsigned char)s[i + j]; ok = (cont[j - 1] & 0xC0) == 0x80; }
                if (ok && want == 3) {
                    unsigned v = ((c & 0x0F) << 12) | ((cont[0] & 0x3F) << 6) | (cont[1] & 0x3F);
                    ok = v >= 0x800 && !(v >= 0xD800 && v <= 0xDFFF);
                }
                if (ok && want == 4) {
                    unsigned v = ((c & 0x07) << 18) | ((cont[0] & 0x3F) << 12) |
                                 ((cont[1] & 0x3F) << 6) | (cont[2] & 0x3F);
                    ok = v >= 0x10000 && v <= 0x10FFFF;
                }
                if (ok) i += want; else s[i++] = '?';
            }
        }
        m++;   /* r178 (01-4) */
    }
    if (!m) { free(users); return -2; }   /* r178 (01-4) */
    int r = front_user_select_ios(users, m, 0, 0, def);
    /* r177 (01-8): idx guarda exactamente los indices ofrecidos,
     * asi que r esta en idx si y solo si es un indice ofrecido;
     * el barrido lineal por seleccion sobra. */
    int out = r >= 0 && r < n && (!offered || offered[r]) ? r : -1;   /* -1: cancelado */
    free(users);   /* r178 (01-4) */
    return out;
}

/* Applet web: web_apple.m (nxnative) reporta a dm_web_* del hle_web.c de
 * nxnative, que el núcleo de Peanuts no trae (sin front_web_open nadie abre
 * páginas). Stubs débiles para enlazar; si un hle_web real llega, gana él. */
#include <stddef.h>
#include <stdint.h>
__attribute__((weak)) void dm_web_message(const char *msg, size_t n) { (void)msg; (void)n; }
__attribute__((weak)) void dm_web_ended(uint32_t reason, const char *url) { (void)reason; (void)url; }
__attribute__((weak)) void dm_web_failed(const char *why) { (void)why; }

/* dm_players_reported (dm_input.h de nxnative) lo define ahora el
 * hle_hid.c de Peanuts contando reported() (r102, 01-2): contar
 * dm_pad_usable aquí decía los npads soportados, no los jugadores
 * conectados, y el prompt de mandos se cerraba al instante. */

/* r102 (01-2): applet de mandos. Peanuts pide front_controller_support
 * (ctrl_arg de pad_join.h, pantalla de unión L+R del launcher Android)
 * y el front iOS ya trae el prompt de nxnative front_ctrl_support
 * (DmGamepad.m: tarjeta sobre el juego, un mando que se conecta es
 * jugador, A/Listo termina con el mínimo dentro, B/Cancelar cancela,
 * el hilo guest espera). Sin este puente caía en el débil -2 de
 * hle_hid.c y un juego de 2+ jugadores recibía «cancelado» al
 * instante sin poder unir un mando. No es la pantalla L+R exacta del
 * original (orden por L+R, take-over, textos/colores por jugador
 * siguen abiertos); es la adaptación iOS con la misma espera y
 * confirmación/cancelación. Sin ventana, front_ctrl_support da -1 y
 * se devuelve -2: hle_hid responde como antes con los conectados. */
#include "pad_join.h"   /* ctrl_arg (peanuts/host) */
int dm_players_reported(void);
int front_controller_support(const void *arg, int *count) {
    const ctrl_arg *a = arg;
    int min = a ? a->min : 0;
    int max = a ? (a->single ? 1 : a->max) : 0;
    /* r103 (01-4): acotar como pad_join (0<=min<=max<=DM_PLAYERS)
     * y fijar el texto una sola vez, no setenv en cada llamada
     * desde el hilo guest. */
    if (max < 0) max = 0; if (max > 8) max = 8;   /* ocho jugadores del applet (pad_join.h) */
    if (min < 0) min = 0; if (min > max) min = max;
    /* r126 (01-6): el texto se fijaba una sola vez y con carrera:
     * texto_fijado se marcaba antes del setenv, asi que un segundo
     * hilo entraba al prompt sin texto; y un DM_CTRL_PROMPT_TEXT
     * vacio/solo-espacios contaba como puesto y el prompt salia sin
     * texto. Bajo mutex y en cada llamada: vacio es no puesto. */
    { static pthread_mutex_t texto_mu = PTHREAD_MUTEX_INITIALIZER;
      pthread_mutex_lock(&texto_mu);
      const char *t = getenv("DM_CTRL_PROMPT_TEXT");
      /* r145 (01-2): millones de espacios se escaneaban enteros
       * bajo el mutex en cada llamada al prompt.
       * r190 (01-3): la cota era 256, pero cp_show solo cae a los
       * textos por defecto pasados 4096: 257-4096 espacios
       * contaban como texto puesto y el prompt salia en blanco.
       * Escanear hasta la misma cota de cp_show. */
      size_t th = 0; while (t && th < 4096 && (*t == ' ' || *t == '\t' || *t == '\r' || *t == '\n')) { t++; th++; }
      if (!t || !*t) {
          /* r193 (01-3): si el setenv fallaba, el prompt salia sin
           * texto y sin rastro, como si el jugador lo hubiera vaciado. */
          if (setenv("DM_CTRL_PROMPT_TEXT",
                 "Jugadores necesarios: {min}\n"   /* r279 (01-3): con min 1 decia «1 jugadores» */
                 "Conecta un mando por jugador. Pulsa A para "
                 "terminar o B para cancelar.\n"
                 "Jugadores: {joined} de {min}\n"
                 "Listo\n"
                 "Cancelar", 1))
              fprintf(stderr, "[RED] DM_CTRL_PROMPT_TEXT: setenv failed, the controller prompt has no text\n");   /* dm_log aun no declarado aqui */
      }
      pthread_mutex_unlock(&texto_mu); }
    int r = front_ctrl_support(min, max);
    if (r < 0) return -2;
    int n = dm_players_reported();
    if (n < 0) n = 0;   /* r126 (01-6): un conteo negativo salia en *count con exito y min 0 */
    if (max > 0 && n > max) n = max;
    /* r104 (01-4): éxito con menos que el mínimo (mando caído entre
     * el prompt y el conteo) no arranca el modo: cancelado. */
    int ok = r == 1;   /* r168 (01-8): r == 1 comparado tres veces al cerrar */
    if (ok && n < min) { if (count) *count = 0; return 0; }
    if (count) *count = ok ? n : 0;
    return ok;
}

/* Tanda 12: símbolos que el front iOS de nxnative espera de su hle_hid.c /
 * app Swift y que el núcleo de Peanuts no define (sin desdoble Joy-Con,
 * sin applet web, sin launcher Swift de nxnative: la app es la nuestra).
 * Stubs débiles con la semántica vacía veraz; si el núcleo real llega,
 * gana él. dm_audio_input_* no va aquí: audio_input.c se copió entero. */
#include <stdbool.h>
__attribute__((weak)) void dm_joy_attach(int pad, uint32_t sides) { (void)pad; (void)sides; }
__attribute__((weak)) void dm_joy_colors(int pad, int side, const uint8_t rgb[9]) { (void)pad; (void)side; (void)rgb; }
__attribute__((weak)) void dm_joy_set(int pad, int side, uint64_t buttons, int32_t sx, int32_t sy) { (void)pad; (void)side; (void)buttons; (void)sx; (void)sy; }
__attribute__((weak)) void dm_motion_set_joy(int pad, int side, const float acc[3], const float rot[3], uint64_t sample_ns) { (void)pad; (void)side; (void)acc; (void)rot; (void)sample_ns; }
__attribute__((weak)) void dm_motion_clear_joy(int pad, int side) { (void)pad; (void)side; }
__attribute__((weak)) void dm_joy_mouse(int pad, int side, int32_t dx, int32_t dy, uint32_t state) { (void)pad; (void)side; (void)dx; (void)dy; (void)state; }
__attribute__((weak)) int dm_joy_mouse_wanted(void) { return 0; }
uint32_t dm_player_npad(int player);   /* hle_hid.c: handheld 0x20 o No1 0 segun opmode */
__attribute__((weak)) uint32_t dm_joy_npad(int player, int side) { (void)side; return dm_player_npad(player); }   /* r139 (01-2): el jugador 1 salia siempre handheld (0x20), tambien en docked/TV donde su npad es No1 (0) */
__attribute__((weak)) void dm_input_peek(uint64_t *buttons, int32_t axes[4]) {
    if (buttons) *buttons = 0;
    if (axes) axes[0] = axes[1] = axes[2] = axes[3] = 0;
}
__attribute__((weak)) void *dm_game_menu(void) { return NULL; }
__attribute__((weak)) bool dm_show_launcher(void *view_controller, void (*done)(void)) { (void)view_controller; (void)done; return false; }
__attribute__((weak)) unsigned dm_account_users_reload(void) { return 1u; }
__attribute__((weak)) int dm_account_parse_user_env(const char *value) {
    if (!value || value[0] < '1' || value[0] > '8' || value[1]) return -1;
    return value[0] - '1';
}
/* r127 (01-4): front.h declara el traspaso Mac (front_mac.m); en iOS
 * no hay execve ni Space de pantalla completa y hle_oe.c reunido no
 * trae el default debil que el comentario prometia. Debiles aqui:
 * -1 deja DM_FULLSCREEN intacto (semantica de front.h) y no-op. */
__attribute__((weak)) int front_fullscreen_handoff(void) { return -1; }
__attribute__((weak)) void front_before_exec(void) { }
/* r129 (01-3): front.h declara tambien las de pantalla de
 * front_mac.m con su semantica iOS en el comentario (capable =
 * max_fps, builtin 1, sin refresco variable ni cambio de modo,
 * nada tapado) y dm_set_game_image_header, sin definicion en el
 * front iOS ni debil aqui: un llamante reunido (nvn_mtl.m) no
 * enlazaba. Debiles con esa semantica; si el real llega, gana. */
__attribute__((weak)) int front_screen_capable_fps(void) { return front_screen_max_fps(); }
__attribute__((weak)) int front_screen_variable_refresh(void) { return 0; }
__attribute__((weak)) int front_screen_builtin(void) { return 1; }
__attribute__((weak)) void front_screen_match(int fps) { (void)fps; }
__attribute__((weak)) int front_screen_settling(void) { return 0; }
__attribute__((weak)) int front_window_covered(void) { return 0; }
__attribute__((weak)) void dm_set_game_image_header(const void *mh) { (void)mh; }
__attribute__((weak)) void front_ios_boot(void) { }
__attribute__((weak)) int front_ios_boot_ok(void) { return 0; }   /* sin main.m de nxnative: ningún juego montado aún */
__attribute__((weak)) const char *front_ios_boot_message(void) { return NULL; }
#include <stdarg.h>
#include <stdio.h>
/* r226 (01-1): sin atributo format en esta TU (la declaracion de
 * dm.h/hle.h no llega aqui) las llamadas dm_log de abajo no se
 * chequeaban contra sus argumentos. */
__attribute__((weak, format(printf, 1, 2))) void dm_log(const char *fmt, ...) {
    if (!fmt) return;
    va_list ap; va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
}
__attribute__((weak)) int dm_vi_docked_res(int *w, int *h) { (void)w; (void)h; return 0; }
__attribute__((weak)) void dm_audio_device_changed(void) { }
/* Tanda 28: audio_input.c lo llama al cambiar la ruta de entrada; su
 * definición nxnative vive en su hle_audren.c (no compilado: entra el
 * de Peanuts, donde las notificaciones de dispositivo se atan y nunca
 * se señalan). Débil no-op = comportamiento exacto de Peanuts. */
__attribute__((weak)) void dm_audio_input_device_changed(void) { }
__attribute__((weak)) void dm_haptics_set_enabled(int on) { (void)on; }
__attribute__((weak)) int dm_oe_request_exit(void (*done)(void)) { (void)done; return 0; }
__attribute__((weak)) int dm_net_dup_native(int fd, uint64_t *generation) { (void)fd; if (generation) *generation = 0; return -1; }
__attribute__((weak)) int dm_net_close_generation(int fd, uint64_t generation) { (void)fd; (void)generation; return -1; }
/* Tanda 22: dm.h de nxnative sin equivalente en Peanuts. El host
 * genérico sirve un solo programa: count 1 y by_program nunca se
 * llama (nvn_mtl.m lo guarda tras count > 1). */
__attribute__((weak)) void dm_fstep_settle(void) { }
typedef struct dm_game_s { const char *id; } dm_game_t;
__attribute__((weak)) const dm_game_t *dm_game_by_program(int index) { (void)index; return NULL; }
__attribute__((weak)) int dm_game_program_count(void) { return 1; }
__attribute__((weak)) const char *front_ios_device_check(void) { return NULL; }
__attribute__((weak)) bool front_ios_hud_enabled_from_saved_choice(void) { return false; }

/* Tanda 32 (CI #73, enlazador): servicios que el backend Metal y el
 * HLE de Peanuts esperan de piezas no compiladas aquí. Cada uno con
 * la semántica veraz de este diseño, no un stub que mienta. */
#include <stdatomic.h>

/* Cola nxnative (nvn_queue.inc): no hay scheduler aquí, el submit de
 * Peanuts es síncrono; publicar el evento es la escritura atómica con
 * fence del original, sin latch de colas aparcadas porque no existen.
 * gpu_progress solo podaba esa cola: nada que podar. */
/* r127 (02-2): debiles como el resto del bloque: si nvn_queue.inc
 * entra algun dia en la TU, su definicion real gana sin choque. */
__attribute__((weak)) void nvn_event_publish_gpu(volatile uint32_t *word, unsigned mode, uint32_t value, uint64_t fence) {
    (void)fence;
    if (!word) return;
    if (mode == 1) atomic_fetch_add_explicit((_Atomic uint32_t *)word, value, memory_order_release);
    else atomic_store_explicit((_Atomic uint32_t *)word, value, memory_order_release);
    atomic_thread_fence(memory_order_seq_cst);
}
__attribute__((weak)) void nvn_queue_gpu_progress(void) { }   /* r127 (02-2) */

/* Memoria guest en ficheros (DM_GUEST_FILE de nxnative): aquí la
 * reserva es anónima, así que 0 es la verdad y salta el mlock previo
 * de buffers compartidos. La subida de prewarm es de nxnative (Swift
 * no compilado): no-op, no se envía nada a terceros. */
int dm_guest_file_active(void) { return 0; }
void dm_prewarm_upload_schedule(void) { }

/* Orden GOB Switch 2: Peanuts lo guarda en este global (nvn_device.c
 * lo escribe desde dm_sdk_ounce) y su deswizzle lo leía; el de Apple
 * lee gob_order por textura. El global existe para el llamante; la
 * traducción del campo va en nvn_texture.c. */
int nvn_gob_switch2;

/* Familia vk_android (backend Vulkan de Android, no compilado):
 * - tex_follow modo 1: Metal ya tiene el mecanismo equivalente
 *   (registro ft + chequeo GPU-owned); 0 lo apagaría.
 * - panel_tick identidad: el periodo ya es nominal en iOS y el
 *   vsync real lo hace el display link de Metal (fallback Android).
 * - contadores a cero y líneas de log no-op: solo diagnóstico.
 * - tf_ctl_note no-op: Metal saca el layout de transform feedback
 *   de los metadatos de la librería de shaders; nadie consume la nota.
 * - GL textura: la imagen se comparte tal cual (la capa GL ya dibuja
 *   sobre MTLTexture): desc lee la MTLTexture del nombre GL y
 *   TextureInitialize la adopta por gpb_tex_init_gl/mtl_tex_init_gl.
 *   bind/release no tienen nada que soltar: la imagen vive en la tabla
 *   de seriales y la suelta gpb_tex_release.
 * - GL sync real sobre la capa GL de Apple compilada (hle_gl.m):
 *   el handle es el serial del evento compartido codificado +1
 *   (0 = fallo, como espera nvn_sync.c). */
int nvn_tex_follow(void) { return 1; }
void nvn_tex_follow_counts(uint64_t *c) { if (c) memset(c, 0, 9 * sizeof *c); }   /* NVN_TF_N */
void vka_tex_follow_line(unsigned long long frame) { (void)frame; }
void vka_panel_line(unsigned long long frame, const double *iv_ms, unsigned n, uint64_t nominal_ns, uint64_t tick_ns) {
    (void)frame; (void)iv_ms; (void)n; (void)nominal_ns; (void)tick_ns;
}
uint64_t vka_panel_tick(uint64_t period_ns) { return period_ns; }
void nvn_tf_ctl_note(const uint8_t key[8], const void *control) { (void)key; (void)control; }
#import <Metal/Metal.h>
/* nvn_texdesc (nvn_tex.h) sin incluirlo: esta TU no puede ver los
 * headers NVN de Peanuts y nxnative a la vez. Layout comprobado. */
typedef struct { int target, format, flags, samples;
                 uint32_t width, height, depth, levels, stride; int pkg_block_h; } esp_texdesc;
_Static_assert(sizeof(esp_texdesc) == 40, "nvn_texdesc != 40");
/* r261 (01-4): el tamano solo no fija el layout gemelo: un campo
 * reordenado de 4 bytes pasaba la comprobacion y escribia format/width
 * en el campo equivocado del descriptor real. Offsets fijados. */
_Static_assert(__builtin_offsetof(esp_texdesc, target) == 0 && __builtin_offsetof(esp_texdesc, format) == 4 &&
               __builtin_offsetof(esp_texdesc, flags) == 8 && __builtin_offsetof(esp_texdesc, samples) == 12 &&
               __builtin_offsetof(esp_texdesc, width) == 16 && __builtin_offsetof(esp_texdesc, height) == 20 &&
               __builtin_offsetof(esp_texdesc, depth) == 24 && __builtin_offsetof(esp_texdesc, levels) == 28 &&
               __builtin_offsetof(esp_texdesc, stride) == 32 && __builtin_offsetof(esp_texdesc, pkg_block_h) == 36,
               "esp_texdesc offsets != nvn_texdesc");
__attribute__((weak_import)) void *dm_gl_retain_texture_2d(uint32_t name);   /* r128 (02-2): mismo patron, la comprobacion de nulo exige weak_import */
int nvn_gl_tex_desc(uint32_t name, void *d) {
    if (!name || !d || !dm_gl_retain_texture_2d) return 0;
    @autoreleasepool {
        id<MTLTexture> tex = (__bridge_transfer id<MTLTexture>)dm_gl_retain_texture_2d(name);
        if (!tex) return 0;
        int format;
        switch (tex.pixelFormat) {   /* los mismos que mtl_tex_init_gl adopta */
            case MTLPixelFormatRGBA8Unorm: format = 0x25; break;       /* NVN_FORMAT_RGBA8 */
            case MTLPixelFormatRGBA8Unorm_sRGB: format = 0x38; break;  /* NVN_FORMAT_RGBA8_SRGB */
            case MTLPixelFormatR8Unorm: format = 0x1; break;           /* NVN_FORMAT_R8 */
            case MTLPixelFormatRG8Unorm: format = 0xD; break;          /* NVN_FORMAT_RG8 */
            default: return 0;
        }
        /* r149 (01-7): width/height/mipmapLevelCount son NSUInteger
         * y el cast a uint32_t truncaba en silencio una textura
         * imposible (>2^32) a un descriptor NVN plausible pero falso;
         * sin descriptor, como formato no adoptado. */
        NSUInteger tex_w = tex.width, tex_h = tex.height, tex_levels = tex.mipmapLevelCount;   /* r168 (01-7): width/height/mipmapLevelCount en la cota y otra vez al rellenar */
        if (tex_w > UINT32_MAX || tex_h > UINT32_MAX || tex_levels > UINT32_MAX) return 0;
        esp_texdesc *o = d;
        memset(o, 0, sizeof *o);   /* flags/pkg_block_h quedaban con basura del llamante */
        o->target = 0x1;   /* NVN_TEXTURE_TARGET_2D */
        o->format = format;
        o->width = (uint32_t)tex_w; o->height = (uint32_t)tex_h;   /* r168 (01-7) */
        o->depth = 1; o->levels = (uint32_t)tex_levels;
        /* r179 (01-9): samples/stride se ponian a 0 tras el memset
         * que ya los dejo a cero, como flags/pkg_block_h. */
        return 1;
    }
}
void nvn_gl_tex_bind(uint64_t serial, uint32_t name) { (void)serial; (void)name; }
void nvn_gl_tex_release(uint64_t serial) { (void)serial; }

void *dm_gl_sync_publish(uint64_t serial, int from_nvn);
int dm_gl_sync_serial(const void *sync, uint64_t *serial, int *from_nvn);
int dm_gl_wait_serial(uint64_t serial, uint64_t timeout_ns);
uint64_t nvn_gl_sync_from_gl(const void *glsync) {
    uint64_t serial; int from_nvn;
    if (!glsync || !dm_gl_sync_serial(glsync, &serial, &from_nvn)) return 0;
    return serial == UINT64_MAX ? 0 : serial + 1;   /* r138 (01-3): serial+1 envolvia a 0, el valor de fallo */
}
int nvn_gl_sync_wait(uint64_t h, uint64_t timeout_ns) {
    if (!h) return 0;
    uint64_t serial = h - 1;
    if (timeout_ns == UINT64_MAX) {   /* QueueWaitSync: esperar de verdad, en tramos */
        /* Sin tope por semántica, pero no en silencio: si el serial
         * nunca se señala (cola GL muerta), esto cuelga bajo
         * g_sub_mu y el log debe decir dónde. */
        for (int tramos = 0; !dm_gl_wait_serial(serial, 1000000000ull); tramos++)
            if (tramos == 9 || (tramos > 9 && tramos % 30 == 0))
                dm_log("[RED] espera GL sin fin: serial %llu lleva %d s sin señalarse (bajo g_sub_mu)",
                       (unsigned long long)serial, tramos + 1);
        return 1;
    }
    return dm_gl_wait_serial(serial, timeout_ns);
}
void nvn_gl_sync_free(uint64_t h) { (void)h; }   /* el handle es un serial codificado: nada que liberar */
uint64_t nvn_gl_sync_to_gl(uint64_t fence, uint32_t fenced) {
    (void)fenced;
    return (uint64_t)(uintptr_t)dm_gl_sync_publish(fence, 1);
}

// Latent undefineds the archive dead-strip hid (tanda 32 sweep; their callers are compiled but were not pulled into the app link yet):
// DM_CTL "env" lines (hle_hid.c) and the live-control switches
// (tanda 39, CI #108): upstream defines vka_env_gen / vka_env_str /
// nxhost_env_str in vk_android/vka_ctl.c, which is not compiled here
// (Vulkan/Android replay), so probe.o and hle_mod.o carried three
// undefineds once force_load retained them; their weak declarations
// do not save the link on Mach-O (weak is not weak_import in Darwin).
// Real definitions with vka_ctl.c/vka_ctlenv.h semantics: an override
// table (64 switches, key < 64, value < 256; "env KEY=" clears and
// reads as unset) read before the process environment, generation
// starting at 1 and bumped on every applied line so cached readers
// (probe.c live_env/devtools/drs_clamp, mod env_str) re-read.
// Deviations, both declared: lines apply at once on the control
// thread instead of at the next frame boundary under a submit lock
// (the Metal backend has no vka_ctl_sub hook yet), and the value also
// goes to the process environment so DM_* readers that re-read
// getenv see it (upstream avoids setenv for Bionic's environ race;
// here that was already the shipped behaviour). Online keys never
// reach here (hle_hid.c refuses them first).
#include <pthread.h>
_Atomic uint32_t vka_env_gen = 1;   // 1: zeroed caches read their switch on the first call (vka_ctl.c)
__attribute__((visibility("default"))) void nxhost_env_changed(void) { atomic_fetch_add(&vka_env_gen, 1); }
enum { PN_CTLENV_N = 64, PN_CTLENV_KEY = 64, PN_CTLENV_VAL = 256 };
static struct { char key[PN_CTLENV_KEY]; char val[PN_CTLENV_VAL]; int set; int env_ok; } g_ctl_ovr[PN_CTLENV_N];   /* r157 (01-9): env_ok = el setenv/unsetenv llego al entorno */
static int g_ctl_novr;
static pthread_mutex_t g_ctl_mu = PTHREAD_MUTEX_INITIALIZER;
static int pn_ctl_env_get(const char *key, char *out, size_t n) {   // 1 = set and not empty (vka_ctlenv_get)
    if (!key) return 0;
    size_t key_n = strnlen(key, PN_CTLENV_KEY);   /* r178 (01-8): medir la clave bajo el mutex alargaba el cerrojo en cada lectura DM_CTL; la clave es del llamante */
    pthread_mutex_lock(&g_ctl_mu);
    int novr = g_ctl_novr;   /* r180 (01-4): g_ctl_novr releido en la cota y en cada vuelta del barrido, bajo el mutex en cada lectura DM_CTL */
    if (novr < 0 || novr > PN_CTLENV_N) novr = g_ctl_novr = novr < 0 ? 0 : PN_CTLENV_N;   /* r137 (01-4): un conteo corrupto leia/escribia fuera de la tabla; r180 (01-4) */
    const char *v = NULL; int found = 0;
    /* r177 (01-9): la clave se comparaba entera contra cada
     * entrada en cada lectura; medirla una vez (acotada) y
     * comparar por rango como al guardar (r163 (01-7)). Una
     * clave de PN_CTLENV_KEY o mas no casa ninguna entrada
     * guardada (maximo PN_CTLENV_KEY - 1), como antes. */
    if (key_n < PN_CTLENV_KEY) for (int i = 0; i < novr; i++) {   /* r180 (01-4) */
        __auto_type ent = &g_ctl_ovr[i];   /* r178 (01-8): g_ctl_ovr[i] recalculado en key/set/val por entrada */
        if (!memcmp(ent->key, key, key_n) && !ent->key[key_n]) { found = 1; v = ent->set ? ent->val : NULL; break; } }
    if (!found) v = getenv(key);
    int r = v && *v;
    /* r146 (01-6): snprintf %s escaneaba un valor de entorno de
     * megabytes entero aunque n fuera pequeño; misma truncacion
     * visible copiando solo lo que cabe. */
    if (r && out && n) { size_t m = strnlen(v, n - 1); memcpy(out, v, m); out[m] = 0; }
    pthread_mutex_unlock(&g_ctl_mu);
    return r;
}
int vka_env_str(const char *key, char *out, size_t n) { return pn_ctl_env_get(key, out, n); }
__attribute__((visibility("default"))) int nxhost_env_str(const char *key, char *out, size_t n) { return pn_ctl_env_get(key, out, n); }
/* r125 (01-9): la clave/linea DM_CTL iba cruda y sin cota al log
 * (un ESC/salto inyectaba lineas, gemelo de env_log r124 (01-8));
 * copia saneada/acotada solo para registrar. */
static const char *ctl_log(const char *s) {
    static _Thread_local char buf[96];
    if (!s) s = "?";
    size_t i = 0;
    for (; i + 1 < sizeof buf; i++) {   /* r180 (01-5): s[i] en la condicion y otra vez en el cuerpo, por caracter */
        unsigned char c = (unsigned char)s[i]; if (!c) break;   /* r180 (01-5) */
        buf[i] = c < 0x20 || c == 0x7f || c >= 0x80 ? '?' : (char)c;
    }
    buf[i] = 0;
    return buf;
}
void dm_gfx_ctl_env(const char *key, const char *val) {
    /* r144 (01-8): strlen entero de una clave/valor
     * artesanal enorme antes de la cota; strnlen para
     * en la cota, el rechazo es el mismo. */
    /* r162 (01-8): strnlen de clave/valor se repetia en la cota y
     * snprintf los reescaneaba al guardar; longitudes una vez y
     * memcpy al guardar (ya acotadas). */
    size_t key_n = key ? strnlen(key, PN_CTLENV_KEY) : 0;
    size_t val_n = val ? strnlen(val, PN_CTLENV_VAL) : 0;
    if (!key || !*key || key_n >= PN_CTLENV_KEY || !val || val_n >= PN_CTLENV_VAL) {
        static _Atomic int said_long;   /* r151 (01-6): la misma linea invalida repetida logueaba por llamada; r161 (01-2): fetch_add eterno, cargar primero en los cinco said DM_CTL */
        if (atomic_load_explicit(&said_long, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_long, 1, memory_order_relaxed) < 8)
            dm_log("[RED] DM_CTL: env %s: key or value too long", ctl_log(key));
        return;
    }
    /* r83: una clave con espacios o '=' (la línea DM_CTL se parte en
     * el primer '=', pero "env  KEY =v" deja los espacios) se guardaba
     * en la tabla bajo ese nombre inusable y setenv fallaba sin
     * mirarse: el interruptor parecía aplicado (gen subía) y ningún
     * lector lo veía. Misma validación que el env.txt del arranque. */
    /* r126 (01-10): una clave que empieza por digito ("9ABC") pasaba
     * y ningun lector de env la busca asi; el env.txt del arranque
     * exige letra o '_' primero. */
    for (size_t ci = 0; ci < key_n; ci++)   /* r163 (01-7): la clave se reescaneaba entera tras medirla */
        if (!((key[ci] >= 'A' && key[ci] <= 'Z') || (key[ci] >= 'a' && key[ci] <= 'z') ||
              (ci && key[ci] >= '0' && key[ci] <= '9') || key[ci] == '_')) {
            static _Atomic int said_invalid;   /* r151 (01-6) */
            if (atomic_load_explicit(&said_invalid, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_invalid, 1, memory_order_relaxed) < 8)
                dm_log("[RED] DM_CTL: env %s: invalid key, dropped", ctl_log(key));   /* r125 (01-9) */
            return;
        }
    pthread_mutex_lock(&g_ctl_mu);
    if (g_ctl_novr < 0 || g_ctl_novr > PN_CTLENV_N) g_ctl_novr = g_ctl_novr < 0 ? 0 : PN_CTLENV_N;   /* r137 (01-4): idem, y el i == PN_CTLENV_N no atrapaba un novr mayor */
    /* r179 (01-7): g_ctl_ovr[i] recalculado en memcmp y en el
     * terminador por entrada del barrido, como pn_ctl_env_get
     * tras r178 (01-8); ent local por entrada, misma busqueda. */
    int i = 0; while (i < g_ctl_novr) { __auto_type ent_i = &g_ctl_ovr[i];
        if (!memcmp(ent_i->key, key, key_n) && !ent_i->key[key_n]) break; i++; }   /* r163 (01-7) */
    if (i == PN_CTLENV_N) {
        pthread_mutex_unlock(&g_ctl_mu);
        static _Atomic int said_full;   /* r151 (01-6) */
        if (atomic_load_explicit(&said_full, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_full, 1, memory_order_relaxed) < 8)
            dm_log("[RED] DM_CTL: env %s dropped: %d switches set live already", ctl_log(key), PN_CTLENV_N);   /* r125 (01-9) */
        return;
    }
    /* r150 (01-7): la misma linea repetida reescribia la tabla,
     * repetia setenv y subia vka_env_gen, forzando a releer a
     * todos los lectores con cache por un cambio que no lo es. */
    /* r157 (01-9): la dedup de r150 (01-7) tambien tragaba el
     * reintento tras un setenv fallido: la tabla decia puesto, el
     * entorno no, y repetir la misma linea ya no lo intentaba.
     * Solo se ataja si el entorno tambien lo tiene. */
    __auto_type ent = &g_ctl_ovr[i];   /* r171 (01-4): g_ctl_ovr[i] recalculado en la dedup y en cada escritura (i < PN_CTLENV_N ya comprobado) */
    if (i < g_ctl_novr && ent->env_ok && ent->set == (val[0] != 0) && !memcmp(ent->val, val, val_n) && !ent->val[val_n]) {   /* r163 (01-7); r171 (01-4) */
        pthread_mutex_unlock(&g_ctl_mu);
        return;
    }
    if (i == g_ctl_novr) g_ctl_novr++;
    memcpy(ent->key, key, key_n + 1);   /* r162 (01-8); r171 (01-4) */
    memcpy(ent->val, val, val_n + 1);   /* r171 (01-4) */
    ent->set = val[0] != 0;   /* r171 (01-4) */
    /* "env KEY=" limpia: unsetenv, no setenv a vacío (getenv
     * distinguía "" de no fijado y los lectores que miran NULL
     * veían la clave puesta). Dentro del mutex: fuera, dos líneas
     * DM_CTL corrían setenv contra el getenv de pn_ctl_env_get. */
    ent->env_ok = (val[0] ? setenv(key, val, 1) : unsetenv(key)) == 0;   /* r157 (01-9); r171 (01-4) */
    if (!ent->env_ok) {   /* r171 (01-4) */
        static _Atomic int said_setenv;   /* r154 (01-8): el unico log DM_CTL sin cota de r151 (01-6); repetido, logueaba por linea bajo el mutex */
        if (atomic_load_explicit(&said_setenv, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_setenv, 1, memory_order_relaxed) < 8)
            dm_log("[RED] DM_CTL: env %s: setenv failed, override table only", ctl_log(key));   /* r125 (01-9) */
    }
    pthread_mutex_unlock(&g_ctl_mu);
    /* r228 (01-1): la linea viva subia la generacion y setenv, pero
     * la cache de dm_pad_letters (DM_PAD_LETTERS/DM_PAD_LABELLED)
     * no se invalidaba nunca: el interruptor cambiado en vivo no
     * se releia hasta reiniciar. Reset solo de estas dos claves. */
    if ((key_n == 14 && !memcmp(key, "DM_PAD_LETTERS", 14)) ||
        (key_n == 15 && !memcmp(key, "DM_PAD_LABELLED", 15)))
        dm_pad_letters_reset();
    atomic_fetch_add(&vka_env_gen, 1);
}
// DM_CTL "capture"/"screenshot"/"stats" were the Vulkan replay's (vka_ctl.c): not handled here, and said so instead of falling into the key parser.
static int dm_gfx_ctl_word(const char *line, const char *word, size_t n) {   /* r167 (01-6): la frontera tras la palabra, escrita tres veces */
    if (strncmp(line, word, n)) return 0;
    char c = line[n];
    return c == 0 || c == ' ' || c == '\t' || c == '\r' || c == '\n';
}
int dm_gfx_ctl(const char *line) {
    if (!line) return 0;
    /* r124 (01-3): el prefijo sin frontera tragaba "captureX"/
     * "screenshotX" como la linea del backend Vulkan y la
     * consumia; solo la palabra, sola o con argumentos. */
    /* r126 (01-10): "stats" solo casaba exacto: "stats foo" o con
     * \r de un guion DM_CTL con CRLF no se consumia y caia en el
     * parser de claves; misma frontera que capture/screenshot. */
    /* r178 (01-10): las tres palabras se probaban con strncmp en
     * cada linea DM_CTL; capture/screenshot/stats se distinguen
     * por las dos primeras letras y solo se prueba la posible. */
    const char *palabra = NULL; size_t palabra_n = 0;
    if (line[0] == 'c') { palabra = "capture"; palabra_n = 7; }
    else if (line[0] == 's' && line[1] == 'c') { palabra = "screenshot"; palabra_n = 10; }
    else if (line[0] == 's' && line[1] == 't') { palabra = "stats"; palabra_n = 5; }
    if (palabra && dm_gfx_ctl_word(line, palabra, palabra_n)) {   /* r167 (01-6) */
        static _Atomic int said_vk;   /* r151 (01-6): idem, por linea repetida */
        if (atomic_load_explicit(&said_vk, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_vk, 1, memory_order_relaxed) < 8)
            dm_log("[RED] DM_CTL: %s is the Vulkan backend's line; the Metal backend does not take it", ctl_log(line));   /* r125 (01-9) */
        return 1;
    }
    return 0;
}
// vi vsync rate (nvn_mtl.m mtl_link_wait_vsync): 90/120 while a 90/120 fps mode holds.
// The launcher sets DM_VSYNC_HZ=120 with DM_PRESENT_HZ=120 for a 120 fps
// mode (Android fpsModeEnv), and hle_sdk16.c already ticks the vsync
// event at DM_VSYNC_HZ; mirror it here so the display-link wait counts
// the same tick. Anything else is the console's 60.
int nvn_vsync_hz(void) {
    /* r253 (01-1): getenv pelado por espera del display link
     * corria contra el setenv de dm_gfx_ctl_env (panel/DM_CTL
     * en vivo, bajo g_ctl_mu): el puntero al entorno podia
     * quedar liberado a mitad de strnlen/strtol. Copia acotada
     * por pn_ctl_env_get, que lee tabla o entorno bajo ese
     * mismo mutex; 34 bytes distinguen el valor valido de
     * hasta 32 del largo que abajo se rechaza. */
    char copia[34];
    if (!pn_ctl_env_get("DM_VSYNC_HZ", copia, sizeof copia)) return 60;
    const char *e = copia;
    /* r154 (01-9): se relee en cada espera del display link y el
     * mismo valor se recortaba y parseaba con strtol por frame.
     * Ultimo contenido (acotado a 32, como la cota de abajo) y su
     * resultado; un valor distinto se parsea como siempre. Los
     * logs de invalido ya eran una vez. */
    static _Thread_local char last_e[33]; static _Thread_local size_t last_en; static _Thread_local int last_hz, last_valid;
    const char *e0 = e; size_t en0 = strnlen(e, 33); int hz = 60;
    /* r163 (01-6): por espera del display link, strlen(last_e) y
     * un segundo strnlen(e, 33) para la misma cota ya medida. */
    if (en0 <= 32 && last_valid && last_en == en0 && !memcmp(last_e, e, en0)) return last_hz;
    /* r145 (01-3): se relee en cada espera del display link; un
     * valor enorme ("120" + millones de espacios/digitos) se
     * escaneaba entero con strtol y el recorte de cola por frame. */
    if (en0 > 32) { static _Atomic int avisado_largo;   /* r160 (01-6): valor largo no se cachea: exchange por espera; cargar primero */
      if (!atomic_load(&avisado_largo) && !atomic_exchange(&avisado_largo, 1)) dm_log("[RED] DM_VSYNC_HZ is not 15..240; using 60"); return 60; }   /* r191 (01-6) */
    /* r124 (01-2): basura o "120 " (env.txt) caia a 60 en silencio
     * y la espera del display link contaba otro tick que el evento
     * vi; recortar espacios y registrar una vez lo demas. */
    while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;   /* r144 (01-9): CRLF de cabeza; solo-CRLF logueaba [RED] en vez de no puesto */
    if (!*e) goto guardar;
    char *fin = NULL; long v = strtol(e, &fin, 10);
    while (*fin == ' ' || *fin == '\t' || *fin == '\r' || *fin == '\n') fin++;   /* r180 (01-6): strtol siempre deja fin no nulo; la guarda se re-comprobaba por espera del display link */
    /* 90 también (r22): el límite de 90 fps emite DM_VSYNC_HZ=90 y
     * devolver 60 hacía que la espera del display link contara un
     * tick distinto del evento vi, que sí va a 90 (hle_sdk16.c). */
    /* r191 (01-6): el lector del evento vi (hle_sdk16.c
     * vsync_hz) acepta 15..240, pero aqui solo 60/90/120: un
     * DM_VSYNC_HZ=100 (env.txt, o un limite capado a una
     * pantalla de otro Hz) tickeaba el evento a 100 y la espera
     * del display link contaba 60. Espejar el rango entero. */
    if (*fin == '\0' && v >= 15 && v <= 240) { hz = (int)v; goto guardar; }
    { static _Atomic int avisado;   /* r160 (01-6) */
      if (!atomic_load(&avisado) && !atomic_exchange(&avisado, 1))
          dm_log("[RED] DM_VSYNC_HZ is not 15..240; using 60"); }
guardar:
    { memcpy(last_e, e0, en0); last_e[en0] = 0; last_en = en0; last_hz = hz; last_valid = 1; }   /* r163 (01-6); r179 (01-8): en0 > 32 ya retorno arriba, la guarda se re-comprobaba por espera */
    return hz;
}
// The mod hook's viewport adjust (hle_mod.c host table): thread-local, reset by the draw that reads it; the Metal draw does not read it yet.
typedef struct { int on; float fx, fy, kx, ky; } dm_mod_vp_adjust_t;
_Static_assert(sizeof(dm_mod_vp_adjust_t) == 20 && __builtin_offsetof(dm_mod_vp_adjust_t, on) == 0 &&
               __builtin_offsetof(dm_mod_vp_adjust_t, fx) == 4 && __builtin_offsetof(dm_mod_vp_adjust_t, fy) == 8 &&
               __builtin_offsetof(dm_mod_vp_adjust_t, kx) == 12 && __builtin_offsetof(dm_mod_vp_adjust_t, ky) == 16,
               "dm_mod_vp_adjust_t layout");   /* r264 (01-2): gemelo a mano del tipo de dm_mod.h, sin fijar */
static _Thread_local dm_mod_vp_adjust_t g_vp_adjust;
dm_mod_vp_adjust_t *vka_vp_adjust_get(void) { return &g_vp_adjust; }
// The mod host table's frame and vertex hook (hle_mod.c): both lived in
// vk_android (vka_exec.c/vka_draw.c), which is not compiled here, so
// hle_mod.o carried two undefineds the archive dead-strip hid until
// ArranqueHost pulled the engine in (tanda 36 link sweep). Truthful
// Metal equivalents: the frame is the host's presented-frame count
// (dm_guest_frame, hle_os.c: it grows by one a frame, as the table
// promises), and the hook storage is real -- host_vertex_hook in
// hle_mod.c sets it and refuses a second -- but the Metal draw path
// does not call it yet, like vka_vp_adjust_get above: a mod that sets
// it is accepted and simply never invoked, never lied to about draws.
uint64_t dm_guest_frame(void);
uint64_t vka_frame(void) { return dm_guest_frame(); }
typedef void (*dm_mod_vertex_hook_t)(uint64_t vs, uint64_t vb, uint32_t stride, uint64_t ib, int itype, int32_t bv, int32_t first, int32_t count, float vpw, float vph);
dm_mod_vertex_hook_t vka_vertex_hook;

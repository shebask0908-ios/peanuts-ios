// swkbd software keyboard (system applet) → host native input box. MakePreset / SetInitialTextUtf8 / GetRequired*Size are left to run as is in the SDK,
// here we only read the ShowKeyboardArg they write and write back String per the output convention of the real swkbd applet.
// Layout sources (offsets in the sdk image the host was first written against):
//   ShowKeyboard 0x3a6770 moves KeyboardConfig field by field into the applet arguments: +0x24 title u16[65], +0xa6 subtitle u16[129], +0x1a8 hint u16[257],
//     +0x3ac maximum length, +0x3b0 minimum length, +0x3bd isUseUtf8, +0x3c0 offset of the initial text within the work buffer, +0x3c4 UTF-16 length of the initial text;
//     work buffer pointer / size at +0x4d0 / +0x4d8 (handed to the applet together with CreateLargeStorage); later SDKs move it, see swkbd_layout_read
//   SetInitialTextUtf8 0x3a74c0: UTF-8 → UTF-16 written to work buffer+offset (offset 0x14, at most 500 characters + terminating 0)
//   ReadCloseResultAndString 0x3a63f0: output storage = u32 CloseResult + text area; the text area is copied as is into String{+0 pointer, +8 capacity}, at most the capacity, which it only reads (Pikmin 4: sdk+0x39b7d0)
//   ShowKeyboard wrap-up 0x3a6acc: CloseResult == 0 (OK) → Result 0, otherwise (cancel) → 0x29F; GetRequiredStringBufferSize = 0x7D4
// A game that sets isUseUtf8 = 1 after MakePreset reads the result back as a C string; UTF-16 output is supported as well per the original convention.
// No window and DM_KBD unset: return as cancel (no popup, no hang). DM_KBD="text": no popup, return that text directly as OK (windowless testing / lockstep comparison).
#include "hle.h"
#include <stddef.h>
#include <limits.h>   /* r252 (04-2): SIZE_MAX */
#include <stdatomic.h>
#include <unistd.h>
#include "front.h"

enum { ARG_HEADER = 0x24, ARG_SUB = 0xa6, ARG_GUIDE = 0x1a8, ARG_MAXLEN = 0x3ac, ARG_MINLEN = 0x3b0, ARG_UTF8 = 0x3bd,
       ARG_INIT_OFF = 0x3c0, ARG_INIT_LEN = 0x3c4, ARG_WORKBUF = 0x4d0,
       HEADER_N = 65, SUB_N = 129, GUIDE_N = 257, TC_DIALOG = 0x7d4 };   // TC_DIALOG
#define SWKBD_RESULT_CANCELED 0x29Fu   // swkbd module 159 / description 1: the constant the SDK returns when CloseResult != 0

// the argument layout of later SDKs and the text check (issue 292)
// The end of ShowKeyboardArg moves between SDK versions: the work buffer is at +0x4d0 in the SDK the host was first written against, at +0x518 in SDK 18.3.5, where +0x4d0
// holds the text check callback's user data (STORY OF SEASONS: Grand Bazaar). The host reads these offsets off the SDK's own setters (swkbd_layout_read), which store them:
//   SetInitialTextUtf8 loads the work buffer pointer from the argument (SDK 18.3.5 sdk+0x3e38cc: ldr x9, [x20, #0x518], x20 = x0);
//   SetTextCheckCallback(arg, cb) stores cb and sets the text check flag (sdk+0x3e39c0: str x1, [x0, #0x3d8]; strb w8, [x0, #0x3d0]);
//   SetTextCheckCallback(arg, cb, user) stores cb and its user data (sdk+0x3e39e0: str x1, [x0, #0x4c8]; str x2, [x0, #0x4d0]; strb w8, [x0, #0x3d0]).
// -1 = not known (the SDK has no such setter, or its code is not the pattern above): no text check
typedef struct { int work, tc_flag, tc_cb, tc_cb_ud, tc_ud; } swkbd_layout_t;   // t_swkbd.c declares the same
swkbd_layout_t g_swkbd_layout = {ARG_WORKBUF, -1, -1, -1, -1};
/* r125 (04-5): arg/out/info/texto guest se leian y escribian en
 * sitio: al borde de pagina tumbaban el host en vez de cancelar.
 * Copia acotada como el resto de HLE. */
static int swkbd_read(const void *guest, void *out, size_t n) {
    return guest && !plat_mem_read((uint64_t)(uintptr_t)guest, out, n);
}
static int swkbd_write(void *guest, const void *in, size_t n) {
    return guest && !plat_mem_write((uint64_t)(uintptr_t)guest, in, n);
}
/* r161 (04-4): log por llamada guest sin acotar / out mudo; primeras 8 por sitio. */
#define SWK_LOG(...) do { static _Atomic unsigned said_; if (atomic_load_explicit(&said_, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_, 1, memory_order_relaxed) < 8) LOG(__VA_ARGS__); } while (0)
static int a64_is_ret(uint32_t c) { return c == 0xD65F03C0u; }
// Offset of the first "str x<rt>, [x0, #imm]" (64-bit, unsigned offset) before the first ret, -1 if none
int swkbd_a64_str_x0(const uint32_t *c, int n, int rt) {
    for (int i = 0; i < n && !a64_is_ret(c[i]); i++)
        if ((c[i] & 0xFFC00000u) == 0xF9000000u && ((c[i] >> 5) & 31) == 0 && (int)(c[i] & 31) == rt) return (int)((c[i] >> 10) & 0xFFF) * 8;
    return -1;
}
// Offset of the first "strb w<any>, [x0, #imm]" (unsigned offset) before the first ret, -1 if none
int swkbd_a64_strb_x0(const uint32_t *c, int n) {
    for (int i = 0; i < n && !a64_is_ret(c[i]); i++)
        if ((c[i] & 0xFFC00000u) == 0x39000000u && ((c[i] >> 5) & 31) == 0) return (int)((c[i] >> 10) & 0xFFF);
    return -1;
}
// Offset of the first "ldr x<any>, [x<base>, #imm]" whose base is x0 or a copy of it ("mov x<n>, x0"), -1 if none (the setter's work buffer load)
int swkbd_a64_ldr_arg(const uint32_t *c, int n) {
    uint32_t bases = 1;   // bit r: x<r> holds the argument
    for (int i = 0; i < n; i++) {
        if ((c[i] & 0xFFFFFFE0u) == 0xAA0003E0u) { bases |= 1u << (c[i] & 31); continue; }   // mov x<d>, x0 (orr x<d>, xzr, x0)
        if ((c[i] & 0xFFC00000u) == 0xF9400000u && (bases >> ((c[i] >> 5) & 31) & 1)) return (int)((c[i] >> 10) & 0xFFF) * 8;
    }
    return -1;
}
// Reads the layout off the setters' code (NULL = the SDK has no such function); offsets beyond the argument area the host knows are refused
void swkbd_layout_read(const uint32_t *init_utf8, const uint32_t *tc_cb, const uint32_t *tc_cb_ud) {
    swkbd_layout_t l = {ARG_WORKBUF, -1, -1, -1, -1};
    int w = init_utf8 ? swkbd_a64_ldr_arg(init_utf8, 64) : -1;
    if (w > ARG_INIT_LEN && w < 0x1000) l.work = w;
    if (tc_cb) { int f = swkbd_a64_strb_x0(tc_cb, 8), cb = swkbd_a64_str_x0(tc_cb, 8, 1); if (f > ARG_UTF8 && f < 0x1000 && cb > 0 && cb < 0x1000) { l.tc_flag = f; l.tc_cb = cb; } }
    if (tc_cb_ud) {
        int f = swkbd_a64_strb_x0(tc_cb_ud, 8), cb = swkbd_a64_str_x0(tc_cb_ud, 8, 1), ud = swkbd_a64_str_x0(tc_cb_ud, 8, 2);
        if (f > ARG_UTF8 && f < 0x1000 && cb > 0 && cb < 0x1000 && ud > 0 && ud < 0x1000 && (l.tc_flag < 0 || l.tc_flag == f)) { l.tc_flag = f; l.tc_cb_ud = cb; l.tc_ud = ud; }
    }
    g_swkbd_layout = l;
}


// UTF-16 (at most n units, stops at 0) → UTF-8, written to out (cap includes the terminating 0), returns the number of bytes written
static size_t u16_to_u8_inner(const uint16_t *s, size_t n, char *out, size_t cap) {
    size_t o = 0;
    for (size_t i = 0; i < n && s[i]; i++) {
        uint32_t c = s[i];
        if (c >= 0xD800 && c < 0xDC00 && i + 1 < n && s[i + 1] >= 0xDC00 && s[i + 1] < 0xE000) c = 0x10000 + ((c - 0xD800) << 10) + (s[++i] - 0xDC00);
        else if (c >= 0xD800 && c < 0xE000) c = 0xFFFD;   // r85: a lone surrogate was emitted as invalid CESU-8
        char b[4]; int k = c < 0x80 ? (b[0] = (char)c, 1) : c < 0x800 ? (b[0] = (char)(0xC0 | c >> 6), b[1] = (char)(0x80 | (c & 63)), 2)
                 : c < 0x10000 ? (b[0] = (char)(0xE0 | c >> 12), b[1] = (char)(0x80 | (c >> 6 & 63)), b[2] = (char)(0x80 | (c & 63)), 3)
                 : (b[0] = (char)(0xF0 | c >> 18), b[1] = (char)(0x80 | (c >> 12 & 63)), b[2] = (char)(0x80 | (c >> 6 & 63)), b[3] = (char)(0x80 | (c & 63)), 4);
        if (o + k + 1 > cap) break;
        memcpy(out + o, b, k); o += k;
    }
    if (cap) out[o] = 0;
    return o;
}
/* r252 (04-2): ninguno de los dos conversores era seguro con
 * entrada y salida solapadas (UTF-16->UTF-8 escribe hasta 3 bytes
 * por unidad de 2 y UTF-8->UTF-16 2 bytes por byte ASCII: la
 * escritura adelanta a la lectura y embarra el resto). Los
 * llamantes de hoy pasan buffers distintos, pero el contrato no
 * lo decia; con solape se convierte desde una foto de la entrada
 * y sin memoria para ella se devuelve vacio, no embarrado. */
size_t swkbd_u16_to_u8(const uint16_t *s, size_t n, char *out, size_t cap) {
    /* r255 (04-1): con n > SIZE_MAX/2 la deteccion de solape se
     * saltaba entera y convertia en sitio embarrando; y out+cap /
     * s+n*2 podian envolver. Solape por diferencias, sin envolver:
     * si la foto no cabe (n enorme) se devuelve vacio, como sin
     * memoria. */
    if (s && out && cap &&
        ((uintptr_t)out >= (uintptr_t)s ? (uintptr_t)out - (uintptr_t)s < n * 2 || n > SIZE_MAX / 2
                                        : (uintptr_t)s - (uintptr_t)out < cap)) {
        if (n > SIZE_MAX / 2) { out[0] = 0; return 0; }
        uint16_t *copy = malloc(n ? n * 2 : 2);
        if (!copy) { out[0] = 0; return 0; }
        memcpy(copy, s, n * 2);
        size_t o = u16_to_u8_inner(copy, n, out, cap);
        free(copy);
        return o;
    }
    return u16_to_u8_inner(s, n, out, cap);
}
// UTF-8 → UTF-16, at most max_units units (surrogate pairs are not split), written to out (cap units including the terminating 0), returns the unit count
static size_t u8_to_u16_inner(const char *s, size_t max_units, uint16_t *out, size_t cap) {
    size_t o = 0; const uint8_t *p = (const uint8_t *)s;
    while (*p) {
        // r85: overlong forms, surrogates and codepoints past U+10FFFF were
        // decoded as-is (a 4-byte lead could even forge a valid-looking pair).
        uint32_t c; int k = *p < 0x80 ? 1 : *p < 0xC2 ? 0 : *p < 0xE0 ? 2 : *p < 0xF0 ? 3 : *p < 0xF5 ? 4 : 0;
        if (!k) { c = 0xFFFD; k = 1; }
        else {
            c = k == 1 ? *p : k == 2 ? *p & 31 : k == 3 ? *p & 15 : *p & 7;
            for (int j = 1; j < k; j++) { if ((p[j] & 0xC0) != 0x80) { k = j; c = 0xFFFD; break; } c = c << 6 | (p[j] & 63); }
            if (c != 0xFFFD && ((k == 2 && c < 0x80) || (k == 3 && c < 0x800) || (k == 4 && c < 0x10000) ||
                                (c >= 0xD800 && c < 0xE000) || c > 0x10FFFF)) c = 0xFFFD;
        }
        size_t need = c >= 0x10000 ? 2 : 1;
        if (o + need > max_units || o + need + 1 > cap) break;
        if (need == 2) { c -= 0x10000; out[o++] = (uint16_t)(0xD800 | c >> 10); out[o++] = (uint16_t)(0xDC00 | (c & 0x3FF)); }
        else out[o++] = (uint16_t)c;
        p += k;
    }
    if (cap) out[o] = 0;
    return o;
}

size_t swkbd_u8_to_u16(const char *s, size_t max_units, uint16_t *out, size_t cap) {   /* r252 (04-2): idem, foto si solapa */
    if (s && out && cap) {   /* r255 (04-1): idem u16_to_u8, cap enorme saltaba la deteccion y cap*2 envolvia */
        size_t n = strlen(s) + 1;
        if ((uintptr_t)s >= (uintptr_t)out ? (uintptr_t)s - (uintptr_t)out < cap * 2 || cap > SIZE_MAX / 2
                                           : (uintptr_t)out - (uintptr_t)s < n) {
            char *copy = malloc(n);
            if (!copy) { out[0] = 0; return 0; }
            memcpy(copy, s, n);
            size_t o = u8_to_u16_inner(copy, max_units, out, cap);
            free(copy);
            return o;
        }
    }
    return u8_to_u16_inner(s, max_units, out, cap);
}

// Core (called directly by unit tests): decode the display parameters from arg, get the user text through input (returns 1 OK / 0 cancel / -1 no window), write back out per the arg convention
// The game's offline character name rule (original image, judged byte by byte): 2–15 bytes, first and last must be a "letter", '-' and '_' at most one in total, the rest must be letters. The original game only accepts ASCII letters;
// hle_charname.c also lets bytes ≥0x80 through (Chinese names), so the rule becomes: English letters or Chinese characters, at most 15 UTF-8 bytes in total (3 bytes per Chinese character, at most 5).
// While the naming panel is open the front end blocks on the spot by this rule and writes the rule in the dialog. diag.c maintains this flag from UI messages.
int g_swkbd_name_panel;
int g_swkbd_min_chars = -1;     // ≥0 = this input needs at least that many characters (ShowKeyboardArg's minimum length; the applet keeps OK disabled until the text is long enough, so the front end's box keeps itself up until then)
int g_swkbd_numeric_max = -1;   // ≥0 = this input is a quantity box, value = upper limit (set by dm_textinput.c, read by the front end input box, set back to -1 after use)
int (*g_swkbd_unfilter)(void);   // registered by the host (dm_charname_unfilter in hle_charname.c; NULL in unit tests): keyboard requests from the naming panel bypass the game's ASCII typing filter
typedef int (*swkbd_input_fn)(const char *title, const char *sub, const char *guide, const char *initial, int max_chars, char *out, int out_cap);
// the text check (issue 292); swkbd_put is the old tail of swkbd_show
// Writes text into the game's String {+0 buffer, +8 capacity} per the arg's encoding, truncated to the character limit (UTF-16 units)
static int swkbd_put(void *out, const uint8_t *arg, int32_t maxlen, const char *text) {
    uint8_t *buf; uint64_t cap;
    if (!swkbd_read(out, &buf, sizeof buf) || !swkbd_read((uint8_t *)out + 8, &cap, sizeof cap)) return 0;   /* r125 (04-5) */
    if (!buf || !cap) return 1;                              // same as the SDK: if String has no buffer, the text is not read
    /* r116 (04-4): texto compuesto en el host y devuelto con copia acotada
     * a lo que ocupa (texto + terminador, truncado a cap como antes); el
     * memset/escritura en sitio sobre el buf guest tumbaba el host si el
     * buffer cruzaba una pagina, era mas corto que su cap o de solo
     * lectura. Si no cabe en lo mapeado, 0: el llamante cancela. */
    uint16_t u16[1003]; size_t n = swkbd_u8_to_u16(text, maxlen > 0 ? (size_t)maxlen : 1002, u16, 1003);
    static uint8_t host[1002 * 3 + 2]; memset(host, 0, sizeof host); size_t len;   /* static: pila guest pequena, un teclado modal (como text/init en swkbd_show) */
    if (arg[ARG_UTF8]) {   // String's +8 stays the game's capacity: ReadCloseResultAndString only reads it (Pikmin 4's sdk+0x39b81c)
        size_t hcap = cap < sizeof host ? (size_t)cap : sizeof host;
        len = swkbd_u16_to_u8(u16, n, (char *)host, hcap) + 1;   // + terminator, dentro de cap
    } else {
        size_t u = cap / 2, k = n < u ? n : (u ? u - 1 : 0);   // whole units with room for the terminator; a 1-byte String takes none
        memcpy(host, u16, k * 2);
        len = cap < 2 ? (size_t)cap : (k + 1) * 2;
    }
    return !plat_mem_write((uint64_t)(uintptr_t)buf, host, len);
}
// The text check (SetTextCheckCallback). On hardware, when the player presses OK, the applet sends the text to the application, and the SDK's ShowKeyboard calls the game's callback
// while the keyboard stays up (SDK 18.3.5 GetInteractiveOutStorageCallback, sdk+0x3e2740): the text in the String the game gave ShowKeyboard, its +8 set to the text's size for
// the call; the callback writes a dialog text into the text check work buffer and returns 0 (accepted), 1 (show the dialog, the player edits again) or 2 (ask the player to
// confirm); the applet closes only after an accepted text. STORY OF SEASONS: Grand Bazaar decides the name in its callback: the host never called it, and every name was refused
// ("That name cannot be used", issue 292). Here the callback gets a dialog buffer of the host's
typedef uint32_t (*swkbd_tc_fn)(void *dialog, uint64_t *dialog_len, void *text);
typedef uint32_t (*swkbd_tc_ud_fn)(void *dialog, uint64_t *dialog_len, void *text, void *user);
static uint32_t swkbd_text_check(void *out, const uint8_t *arg, char *msg, size_t msg_cap) {
    const swkbd_layout_t *l = &g_swkbd_layout;
    void *cb = NULL, *cb_ud = NULL, *ud = NULL;
    if (l->tc_flag < 0 || !arg[l->tc_flag]) return 0;
    if (l->tc_cb_ud >= 0) { memcpy(&cb_ud, arg + l->tc_cb_ud, 8); memcpy(&ud, arg + l->tc_ud, 8); }
    if (l->tc_cb >= 0) memcpy(&cb, arg + l->tc_cb, 8);
    if (!cb && !cb_ud) return 0;
    static _Alignas(8) uint8_t dialog[TC_DIALOG + 4];   // one keyboard at a time (the applet is modal)
    memset(dialog, 0, sizeof dialog); uint64_t dlen = 0;
    uint64_t cap;
    if (!swkbd_read((uint8_t *)out + 8, &cap, sizeof cap)) return 0;   /* r125 (04-5) */
    uint64_t size = cap < TC_DIALOG ? cap : TC_DIALOG;   // the applet sends its whole text buffer (GetRequiredStringBufferSize, 0x7D4 bytes)
    if (!swkbd_write((uint8_t *)out + 8, &size, sizeof size)) return 0;
    uint32_t res = cb_ud ? ((swkbd_tc_ud_fn)cb_ud)(dialog, &dlen, out, ud) : ((swkbd_tc_fn)cb)(dialog, &dlen, out);   // guest code, on the thread that called ShowKeyboard (as on hardware)
    if (!swkbd_write((uint8_t *)out + 8, &cap, sizeof cap)) SWK_LOG("[RED] swkbd: the text buffer capacity was not restored after the text check");   /* r161 (04-4) */
    if (!res) LOG("swkbd: the game's text check accepted the text");
    if (arg[ARG_UTF8]) { size_t k = strnlen((const char *)dialog, TC_DIALOG); if (k >= msg_cap) k = msg_cap - 1; memcpy(msg, dialog, k); msg[k] = 0; }
    else swkbd_u16_to_u8((const uint16_t *)dialog, TC_DIALOG / 2, msg, msg_cap);
    return res;
}

Result swkbd_show(void *out, const void *arg_, swkbd_input_fn input) {
    /* r125 (04-5): snapshot acotado del ShowKeyboardArg guest hasta
     * el campo mas lejano que el layout conoce (<= 0x1000); si no se
     * puede leer entero, se cancela como sin ventana. */
    const swkbd_layout_t *lay = &g_swkbd_layout;
    size_t arg_need = ARG_INIT_LEN + 4;
    if (lay->work >= 0 && (size_t)lay->work + 8 > arg_need) arg_need = (size_t)lay->work + 8;
    if (lay->tc_flag >= 0 && (size_t)lay->tc_flag + 1 > arg_need) arg_need = (size_t)lay->tc_flag + 1;
    if (lay->tc_cb >= 0 && (size_t)lay->tc_cb + 8 > arg_need) arg_need = (size_t)lay->tc_cb + 8;
    if (lay->tc_cb_ud >= 0 && (size_t)lay->tc_cb_ud + 8 > arg_need) arg_need = (size_t)lay->tc_cb_ud + 8;
    if (lay->tc_ud >= 0 && (size_t)lay->tc_ud + 8 > arg_need) arg_need = (size_t)lay->tc_ud + 8;
    uint8_t arg_snap[0x1000];   /* en la pila grande del take-over; un ShowKeyboard anidado no pisa el snapshot */
    if (!out || arg_need > sizeof arg_snap || !swkbd_read(arg_, arg_snap, arg_need))
        return SWKBD_RESULT_CANCELED;
    const uint8_t *arg = arg_snap;
    char title[HEADER_N * 3 + 1], sub[SUB_N * 3 + 1], guide[GUIDE_N * 3 + 1];
    static char text[1002 * 3 + 1];   // off the guest stack too, as init and msg: the game's text check runs on that stack while swkbd_show is in its frame
    static char init[1002 * 3 + 1], msg[TC_DIALOG / 2 * 3 + 1];   // off the guest stack (a game thread's can be 8 KB); one keyboard at a time (the applet is modal)
    init[0] = 0;
    swkbd_u16_to_u8((const uint16_t *)(arg + ARG_HEADER), HEADER_N, title, sizeof title);
    swkbd_u16_to_u8((const uint16_t *)(arg + ARG_SUB), SUB_N, sub, sizeof sub);
    swkbd_u16_to_u8((const uint16_t *)(arg + ARG_GUIDE), GUIDE_N, guide, sizeof guide);
    int32_t maxlen, minlen, ilen, ioff; memcpy(&maxlen, arg + ARG_MAXLEN, 4); memcpy(&minlen, arg + ARG_MINLEN, 4); memcpy(&ilen, arg + ARG_INIT_LEN, 4); memcpy(&ioff, arg + ARG_INIT_OFF, 4);
    const uint8_t *work; memcpy(&work, arg + g_swkbd_layout.work, 8);   // the SDK's offset
    // Guest hostil (r19): ioff negativo o enorme e ilen sin cota leían el texto inicial fuera del work
    // buffer (y de la reserva). El inicial son como mucho 500 caracteres en el offset 0x14 del buffer.
    if (ilen > 0 && work && ioff >= 0 && ioff <= 0x10000) {
        uint16_t init_u16[502]; size_t want = ilen > 502 ? 502 : (size_t)ilen;   /* r125 (04-5) */
        if (swkbd_read(work + ioff, init_u16, want * sizeof *init_u16))
            swkbd_u16_to_u8(init_u16, want, init, sizeof init);
    }

    const char *script = getenv("DM_KBD");
    // The guest clock keeps running while the keyboard is up, as on the Switch: the applet blocks the calling thread and the game's other threads go on in real time. d2r-mobile froze it here
    // (monsters should not attack while the player typed), which left the threads that wait on the clock spinning: Octopath Traveler 0's sound stuttered and the input box lagged on an iPhone
    // (5,035 wakeups a second while the box was up, about 1,800 otherwise; 7,936 on the Mac with the box held 8 s). The iOS input box froze it a second time around its own wait (front_ios.m),
    // which kept the stutter until that went too. The inline keyboard below still freezes it: there the host's input box blocks a game that on hardware keeps running and steps by real time (Monster Hunter Rise)
    // Test switch DM_TEST_SWKBD_HOLD_MS=<ms> (with DM_KBD): the keyboard stays up that long before DM_KBD's text is returned, the way a player types into the input box (for reproducing on the Mac what the game's other threads do meanwhile)
    /* r122 (04-10): strtol sin endptr ("100junk" valia, basura 0) y
     * cache plana. Exacto 0..3600000; basura = 0 dicho en rojo. */
    static _Atomic int hold = -1;
    if (atomic_load(&hold) < 0) {
        /* r156 (04-6): sin recorte env.txt (" 100\r\n" no valia) y
         * el valor crudo se ecoaba al log con controles. */
        const char *h = getenv("DM_TEST_SWKBD_HOLD_MS"); long v = 0; int ok = 1;
        if (h) { while (*h == ' ' || *h == '\t' || *h == '\r' || *h == '\n') h++; }
        if (h && *h) { char *end = NULL; errno = 0; v = strtol(h, &end, 10); while (end && (*end == ' ' || *end == '\t' || *end == '\r' || *end == '\n')) end++; ok = !errno && end != h && !*end && v >= 0 && v <= 3600000; }
        if (!ok) { LOG("[RED] DM_TEST_SWKBD_HOLD_MS: want decimal ms 0..3600000: no hold"); v = 0; }
        int expected = -1; atomic_compare_exchange_strong(&hold, &expected, (int)v);
    }
    int hold_ms = atomic_load(&hold);
    if (script && hold_ms > 0) for (int left = hold_ms; left > 0; left -= 500) usleep((useconds_t)(left > 500 ? 500 : left) * 1000);
    // the box comes back while the game's text check refuses the text
    const char *shown_sub = sub;
    for (;;) {
        int r = script ? (snprintf(text, sizeof text, "%s", script), 1) : (g_swkbd_min_chars = minlen > 0 ? minlen : -1, input(title, shown_sub, guide, init, maxlen > 0 ? maxlen : 0, text, sizeof text));
        g_swkbd_min_chars = -1;     // the minimum length applies to this one time only
        // r19: ni el texto inicial ni el tecleado (nombre del jugador, códigos) van al log; solo longitudes
        char title_log[sizeof title];   /* r133 (04-6): el titulo guest con saltos forjaba lineas del log */
        for (size_t i = 0; i < sizeof title_log; i++) { unsigned char c = (unsigned char)title[i]; title_log[i] = c && c < 0x20 || c == 0x7f ? '?' : (char)c; if (!c) break; }
        LOG("swkbd: title '%s' initial %zu chars limit %d min %d → %s (%zu chars)", title_log, strlen(init), maxlen, minlen,
            r > 0 ? "OK" : r == 0 ? "cancel" : "no window, treated as cancel", r > 0 ? strlen(text) : (size_t)0);
        if (r <= 0) { g_swkbd_numeric_max = -1; return SWKBD_RESULT_CANCELED; }
        if (!swkbd_put(out, arg, maxlen, text)) { g_swkbd_numeric_max = -1; return SWKBD_RESULT_CANCELED; }   /* r116 (04-4): no cupo en lo mapeado, como un fallo del applet */
        uint32_t tc = swkbd_text_check(out, arg, msg, sizeof msg);
        if (tc == 0) break;
        if (tc == 2) { LOG("swkbd: the game's text check asks to confirm (%zu chars): taken as confirmed", strlen(text)); break; }   // r19: sin el texto del jugador ni el mensaje en el log
        LOG("swkbd: the game's text check refused the text (result %u)%s", tc, script ? "; DM_KBD cannot type another, treated as cancel" : ", asking again");
        if (script) { g_swkbd_numeric_max = -1; return SWKBD_RESULT_CANCELED; }
        snprintf(init, sizeof init, "%s", text);   // as on hardware: the keyboard stays up with the text, the game's message over it
        shown_sub = msg[0] ? msg : sub;
    }

    g_swkbd_numeric_max = -1;   // the numeric box mark applies to this one time only (set by dm_textinput.c before bringing up the keyboard)
    if (g_swkbd_name_panel && g_swkbd_unfilter && g_swkbd_unfilter()) LOG("swkbd: naming panel -- turned off the game's ASCII input filter on the returned string (Chinese names allowed, see hle_charname.c)");
    { const char *lag = getenv("DM_TEST_SWKBD_LAG_MS");   /* r37: negativo/enorme a useconds_t; r122 (04-10): exacto */
      if (lag) { while (*lag == ' ' || *lag == '\t' || *lag == '\r' || *lag == '\n') lag++; }   /* r156 (04-6): recorte y sin eco crudo */
      if (lag && *lag) { char *end = NULL; errno = 0; long v = strtol(lag, &end, 10); while (end && (*end == ' ' || *end == '\t' || *end == '\r' || *end == '\n')) end++;
          if (errno || end == lag || *end || v < 0 || v > 3600000) { static _Atomic int said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (04-9): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] DM_TEST_SWKBD_LAG_MS: want decimal ms 0..3600000: no lag"); }
          else for (; v > 0; v -= 500) usleep((useconds_t)(v > 500 ? 500 : v) * 1000); } }   // test: slow down "keyboard handed back → the game's thread gets the result" to verify that auto-accept does not jump the gun   // front end path cleanup (dm_cursor.c): auto-accept after the name is typed on the naming page
    return RES_OK;
}

// the layout of the SDK the game ships (swkbd_layout_read); the setters run in the SDK as they are, so their code is the SDK's
static void swkbd_layout_from_sdk(void) {
    const uint32_t *init = guest_sym("_ZN2nn5swkbd18SetInitialTextUtf8EPNS0_15ShowKeyboardArgEPKc");
    if (!init) init = guest_sym("_ZN2nn5swkbd14SetInitialTextEPNS0_15ShowKeyboardArgEPKDs");
    swkbd_layout_read(init, guest_sym("_ZN2nn5swkbd20SetTextCheckCallbackEPNS0_15ShowKeyboardArgEPFNS0_15TextCheckResultEPvPmPNS0_6StringEE"),
                      guest_sym("_ZN2nn5swkbd20SetTextCheckCallbackEPNS0_15ShowKeyboardArgEPFNS0_15TextCheckResultEPvPmRKNS0_6StringES4_ES4_"));
    const swkbd_layout_t *l = &g_swkbd_layout;
    LOG("swkbd: ShowKeyboardArg work buffer at +%#x%s; text check %s (flag +%#x, callback +%#x, with user data +%#x / +%#x)", l->work, init ? "" : " (no SetInitialText in the SDK: the default)",
        l->tc_flag >= 0 ? "called" : "not found in the SDK", l->tc_flag, l->tc_cb, l->tc_cb_ud, l->tc_ud);
}

HLE_FORCE_BIG("_ZN2nn5swkbd12ShowKeyboardEPNS0_6StringERKNS0_15ShowKeyboardArgE", "software keyboard applet → host native input box (DM_KBD gives the text directly)",
          Result, h_swkbd_Show, void *out, const void *arg) {   // big stack (DM_APPLET logs, #1336)
    DM_APPLET("software keyboard");
    static pthread_once_t once = PTHREAD_ONCE_INIT;   // the SDK's layout
    pthread_once(&once, swkbd_layout_from_sdk);
    return swkbd_show(out, arg, front_text_input);
}

// ---------- InlineKeyboard (Super Mario 3D World + Bowser's Fury) ----------
// On hardware Initialize starts a resident keyboard applet (swkbd::detail::InlineKeyboardImpl::Launch -> applet::CreateLibraryApplet); after that Calc collects its results every frame and calls the callbacks the game registered,
// Appear / Disappear / SetInputText / SetCursorPos send requests through applet storage, and GetImage takes the keyboard picture from shared memory. The host has no applet proxy: entering the save select after the character select, Initialize crashed on a null pointer in CreateLibraryApplet.
// Every entry that touches the applet is taken over here. Appear arms one request; the next Calc (on hardware the callbacks are called from Calc too) asks for the text the way ShowKeyboard does
// (DM_KBD, else the front end's input box) and hands it to the game's changed-string and enter callbacks, or calls its cancel callback (no callbacks, no input box, or the player cancelled).
// No picture (GetImage reports none). Monster Hunter Rise names the hunter, the Palico and the Palamute through it; with every Appear counted as a cancel the name box stayed empty for good
// The constructor, GetRequiredWorkBufferSize / GetImageMemoryRequirement / GetRequiredStringBufferSize and InputText::Set are pure computations and keep running in the SDK
typedef void (*ikb_cb0)(void);
// fin_init / released: callbacks the applet makes from Calc once Initialize / UnsetUserWordInfo have finished (Monster Hunter Rise, SDK 11); the host makes them on the next Calc
// The arguments of the changed-string and enter callbacks, as the game reads them (Monster Hunter Rise's callbacks main+0x6fb3910 / main+0x6fb3afc): the text inline, then its length;
// the changed-string one adds three cursor positions. AppearArg: textMaxLength at +0x20 (as libnx's SwkbdAppearArg)
typedef struct { uint16_t str[502]; int32_t length, dic_start, dic_end, cursor; } ikb_str_arg;
_Static_assert(offsetof(ikb_str_arg, length) == 0x3ec && offsetof(ikb_str_arg, cursor) == 0x3f8, "swkbd ChangedStringArg / DecidedEnterArg");
typedef void (*ikb_cb1)(const ikb_str_arg *);
// UTF-8 inline keyboard callbacks (ChangedStringArgUtf8 / DecidedEnterArgUtf8)
typedef struct { char str[2004]; int32_t length, dic_start, dic_end, cursor; } ikb_str_arg_u8;
_Static_assert(offsetof(ikb_str_arg_u8, length) == 0x7d4 && offsetof(ikb_str_arg_u8, cursor) == 0x7e0, "swkbd ChangedStringArgUtf8 / DecidedEnterArgUtf8");
typedef void (*ikb_cb1_u8)(const ikb_str_arg_u8 *);

// state: what Calc returns (nn::swkbd::State as Monster Hunter Rise reads it at main+0x6fb3e6c: it finishes an entered name only when Calc returns 1 after a non-zero value):
// 0 until initialization has finished, 1 ready / hidden, 3 shown. The hook used to return nothing, leaving w0 as whatever the host last held
static struct { const void *kb; ikb_cb0 cancel, fin_init, released, finished; ikb_cb1 enter, changed; ikb_cb1_u8 enter_u8, changed_u8; int pending, fin_init_due, released_due, finished_due, has_words, utf8_mode, max_len, state, cursor; char initial[502 * 3 + 1]; } g_ikb[4];   // r103: texto inicial/cursor   // enter_u8, changed_u8, has_words; finished: called on the Calc after Disappear (the keyboard has closed)
static pthread_mutex_t g_ikb_mu = PTHREAD_MUTEX_INITIALIZER;
static int ikb_slot(const void *kb) {   // the caller holds the lock
    if (!kb) return -1;   /* r107 (04-7): kb nulo casaba con el primer slot vacio y lo contaminaba para el primer teclado real */
    for (int i = 0; i < 4; i++) if (g_ikb[i].kb == kb) return i;
    for (int i = 0; i < 4; i++) if (!g_ikb[i].kb) { g_ikb[i].kb = kb; return i; }
    return -1;
}
/* r166 (04-4): Calc/Disappear usaban ikb_slot y registraban un
 * teclado desconocido/destruido: sondear Calc sobre 4 punteros
 * muertos llenaba la tabla y el teclado real ya no cabia (y un
 * Disappear sin Initialize dejaba finished_due). Buscar sin crear. */
static int ikb_find(const void *kb) {   // the caller holds the lock
    if (!kb) return -1;
    for (int i = 0; i < 4; i++) if (g_ikb[i].kb == kb) return i;
    return -1;
}
HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard10InitializeEPv", "inline keyboard: no applet started (the host has no applet proxy), reports success", unsigned, h_ikb_Init, void *kb, void *work) {
    (void)work; pthread_mutex_lock(&g_ikb_mu); int i = ikb_slot(kb); if (i >= 0) g_ikb[i].fin_init_due = 1; pthread_mutex_unlock(&g_ikb_mu);
    LOG("swkbd: inline keyboard Initialize %p (the host starts no applet; Appear asks for the text the way ShowKeyboard does)%s", kb, i < 0 ? "[RED] registration table full" : "");
    return i >= 0;   /* r166 (04-3): tabla llena devolvia exito y Calc quedaba en estado 0 para siempre sin decirlo al guest */
}
HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard8FinalizeEv", "inline keyboard: no applet started, nothing to close", void, h_ikb_Fin, void *kb) {
    if (!kb) return;   /* r107 (04-7): casaba con los slots vacios */
    pthread_mutex_lock(&g_ikb_mu); for (int i = 0; i < 4; i++) if (g_ikb[i].kb == kb) memset(&g_ikb[i], 0, sizeof g_ikb[i]); pthread_mutex_unlock(&g_ikb_mu);
}
HLE_FORCE("_ZN2nn5swkbd14InlineKeyboardD1Ev", "inline keyboard destructor: no applet started, only clears the registration", void, h_ikb_Dtor, void *kb) { h_ikb_Fin(kb); }
HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard24SetDecidedCancelCallbackEPFvvE", "inline keyboard: records the cancel callback", void, h_ikb_SetCancel, void *kb, ikb_cb0 fn) {
    pthread_mutex_lock(&g_ikb_mu); int i = ikb_slot(kb); if (i >= 0) g_ikb[i].cancel = fn; pthread_mutex_unlock(&g_ikb_mu);
}
#define IKB_IGNORE_CB(mangled, cname) \
    HLE_FORCE(mangled, "inline keyboard: callbacks are recorded, never called (the keyboard never confirms / edits text / moves the cursor)", void, cname, void *kb, void *fn) { (void)kb; if (fn) SWK_LOG("[RED] swkbd InlineKeyboard moved-cursor callback: never called on the host (the keyboard never moves the cursor)"); }   /* r186 (04-10): callback mudo */
IKB_IGNORE_CB("_ZN2nn5swkbd14InlineKeyboard22SetMovedCursorCallbackEPFvPKNS0_14MovedCursorArgEE", h_ikb_SetMoved)
// UTF-8 inline keyboard callback setters
IKB_IGNORE_CB("_ZN2nn5swkbd14InlineKeyboard26SetMovedCursorCallbackUtf8EPFvPKNS0_18MovedCursorArgUtf8EE", h_ikb_SetMovedU8)

HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard23SetDecidedEnterCallbackEPFvPKNS0_15DecidedEnterArgEE", "inline keyboard: records the enter callback", void, h_ikb_SetEnter, void *kb, ikb_cb1 fn) {
    pthread_mutex_lock(&g_ikb_mu); int i = ikb_slot(kb); if (i >= 0) g_ikb[i].enter = fn; pthread_mutex_unlock(&g_ikb_mu);
}
HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard24SetChangedStringCallbackEPFvPKNS0_16ChangedStringArgEE", "inline keyboard: records the changed-string callback", void, h_ikb_SetChanged, void *kb, ikb_cb1 fn) {
    pthread_mutex_lock(&g_ikb_mu); int i = ikb_slot(kb); if (i >= 0) g_ikb[i].changed = fn; pthread_mutex_unlock(&g_ikb_mu);
}
// UTF-8 enter / changed-string callback setters
HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard27SetDecidedEnterCallbackUtf8EPFvPKNS0_19DecidedEnterArgUtf8EE", "inline keyboard: records the UTF-8 enter callback", void, h_ikb_SetEnterU8, void *kb, ikb_cb1_u8 fn) {
    pthread_mutex_lock(&g_ikb_mu); int i = ikb_slot(kb); if (i >= 0) g_ikb[i].enter_u8 = fn; pthread_mutex_unlock(&g_ikb_mu);
}
HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard28SetChangedStringCallbackUtf8EPFvPKNS0_20ChangedStringArgUtf8EE", "inline keyboard: records the UTF-8 changed-string callback", void, h_ikb_SetChangedU8, void *kb, ikb_cb1_u8 fn) {
    pthread_mutex_lock(&g_ikb_mu); int i = ikb_slot(kb); if (i >= 0) g_ikb[i].changed_u8 = fn; pthread_mutex_unlock(&g_ikb_mu);
}

HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard27SetFinishedKeyboardCallbackEPFvvE", "inline keyboard: records the finished callback, called on the next Calc after Disappear", void, h_ikb_SetFinished, void *kb, ikb_cb0 fn) {
    pthread_mutex_lock(&g_ikb_mu); int i = ikb_slot(kb); if (i >= 0) g_ikb[i].finished = fn; pthread_mutex_unlock(&g_ikb_mu);
}
HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard6AppearERKNS0_9AppearArgE", "inline keyboard appears: the next Calc asks for the text (DM_KBD or the front end's input box)", void, h_ikb_Appear, void *kb, const void *arg) {
    int32_t max = 0;
    /* r133 (04-5): un AppearArg ilegible dejaba max=0 y Calc
     * pedia texto con limite 500 inventado; sin arg no se arma. */
    if (!arg || (uint64_t)(uintptr_t)arg > UINT64_MAX - 0x24 || !swkbd_read((const uint8_t *)arg + 0x20, &max, sizeof max)) { LOG("[RED] swkbd: inline keyboard Appear %p with an unreadable AppearArg: not armed", kb); return; }   /* r125 (04-5); r178 (04-9): arg+0x20 envolvia */
    // optional per-game Appear->Calc delay (default 1 tick; DM_SWKBD_INLINE_DELAY overrides)
    int delay = 1;
#ifdef DM_GAME_IKB_APPEAR_DELAY
    if (DM_GAME_IKB_APPEAR_DELAY > 1) delay = DM_GAME_IKB_APPEAR_DELAY;
#endif
    const char *env_delay = getenv("DM_SWKBD_INLINE_DELAY");
    if (env_delay) { while (*env_delay == ' ' || *env_delay == '\t' || *env_delay == '\r' || *env_delay == '\n') env_delay++; }   /* r156 (04-6) */
    if (env_delay && *env_delay) {   /* r121 (04-9): atoi enorme UB antes de acotar; basura = el defecto */
        long d = 0; int ok = 1; const char *p = env_delay;
        for (; *p && *p != ' ' && *p != '\t' && *p != '\r' && *p != '\n'; p++) { if (*p < '0' || *p > '9') { ok = 0; break; } d = d * 10 + (*p - '0'); if (d > 120) { ok = 0; break; } }
        while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++; if (*p) ok = 0;
        if (ok && d >= 1) delay = (int)d;
        else { static _Atomic int red; if (!atomic_exchange(&red, 1)) LOG("[RED] DM_SWKBD_INLINE_DELAY: expected 1..120 ticks; the default %d stands", delay); }
    }

    /* r218 (04-9): Appear usaba ikb_slot y registraba un teclado
     * desconocido o ya finalizado (resucitaba sin callbacks y
     * llenaba la tabla de 4 con punteros muertos, como Calc/
     * Disappear antes de r166). Buscar sin crear: sin Initialize
     * ni setters previos no se arma. */
    pthread_mutex_lock(&g_ikb_mu); int i = ikb_find(kb); if (i >= 0) { g_ikb[i].pending = delay; g_ikb[i].state = 3; g_ikb[i].max_len = max > 0 && max <= 500 ? max : 0; } pthread_mutex_unlock(&g_ikb_mu);
    if (i < 0) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] swkbd: inline keyboard Appear %p without Initialize (or after Finalize): not armed", kb); return; }
    LOG("swkbd: inline keyboard Appear %p (at most %d characters) → text asked for in %d tick(s)", kb, max, delay);
}
HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard9DisappearEv", "inline keyboard hidden: the finished callback follows on the next Calc", void, h_ikb_Disappear, void *kb) {
    pthread_mutex_lock(&g_ikb_mu); int i = ikb_find(kb); if (i >= 0) { g_ikb[i].pending = 0; g_ikb[i].finished_due = 1; if (g_ikb[i].state) g_ikb[i].state = 1; } pthread_mutex_unlock(&g_ikb_mu);   /* r166 (04-4) */
}
HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard4CalcEv", "inline keyboard per-frame update: a pending Appear gets the text and the game's callbacks; returns the keyboard state", int, h_ikb_Calc, void *kb) {
    ikb_cb0 fn = NULL, init = NULL, rel = NULL, fin = NULL; ikb_cb1 enter = NULL, changed = NULL;
    ikb_cb1_u8 enter_u8 = NULL, changed_u8 = NULL;   // UTF-8 callbacks
    int ask = 0, max = 0, u8 = 0, cursor = -1; char initial[502 * 3 + 1] = {0};
    pthread_mutex_lock(&g_ikb_mu); int i = ikb_find(kb);   /* r166 (04-4) */
    if (i >= 0 && g_ikb[i].fin_init_due) { if (!g_ikb[i].state) g_ikb[i].state = 1; if (g_ikb[i].fin_init) { g_ikb[i].fin_init_due = 0; init = g_ikb[i].fin_init; } }
    if (i >= 0 && g_ikb[i].released_due && g_ikb[i].released) { g_ikb[i].released_due = 0; rel = g_ikb[i].released; }
    if (i >= 0 && g_ikb[i].finished_due && g_ikb[i].finished) { g_ikb[i].finished_due = 0; fin = g_ikb[i].finished; }   /* r133 (04-8): sin callback se perdia, a diferencia de fin_init/released que esperan al setter */
    // countdown when ikb_appear_delay > 1; capture UTF-8 callbacks alongside UTF-16
    if (i >= 0 && g_ikb[i].pending > 1) { g_ikb[i].pending--; }
    else if (i >= 0 && g_ikb[i].pending == 1) { g_ikb[i].pending = 0; ask = 1; fn = g_ikb[i].cancel; enter = g_ikb[i].enter; changed = g_ikb[i].changed; enter_u8 = g_ikb[i].enter_u8; changed_u8 = g_ikb[i].changed_u8; u8 = g_ikb[i].utf8_mode; max = g_ikb[i].max_len; cursor = g_ikb[i].cursor; strlcpy(initial, g_ikb[i].initial, sizeof initial); }

    int state = i >= 0 ? g_ikb[i].state : 0;   // r85: was read after unlocking
    pthread_mutex_unlock(&g_ikb_mu);
    if (init) init();   // guest code, called on the guest thread that called Calc (as on hardware)
    if (rel) rel();
    if (fin) fin();
    if (!ask) return state;
    char text[502 * 3 + 1]; int r = 0;
    if (enter || enter_u8) {   // accept UTF-8 enter callback; as swkbd_show, DM_KBD answers without a box and the guest clock stands still while the box is up
        const char *script = getenv("DM_KBD");
        if (script) { snprintf(text, sizeof text, "%s", script); r = 1; }
        else { guest_clock_freeze_for(2, 1); r = front_text_input("", "", "", initial, max, text, sizeof text); guest_clock_freeze_for(2, 0); }   // r103: abre con el texto existente
    }
    LOG("swkbd: inline keyboard %p → %s (%zu chars)", kb, r > 0 ? "OK" : (enter || enter_u8) ? "cancel" : "no enter callback, cancel", r > 0 ? strlen(text) : (size_t)0);   // r19: sin el texto tecleado
    pthread_mutex_lock(&g_ikb_mu); if (i >= 0 && g_ikb[i].kb == kb) g_ikb[i].state = 1; pthread_mutex_unlock(&g_ikb_mu);   /* r166 (04-4) */   // the keyboard closes once the text is decided or cancelled
    if (r <= 0) { if (fn) fn(); return 1; }
    /* r107 (04-7): el arg era un estatico compartido: dos Calc
     * concurrentes de teclados distintos se pisaban el texto antes de
     * que el callback lo leyera. Vive en el heap de este Calc. */
    ikb_str_arg *a = calloc(1, sizeof *a);
    if (!a) { if (fn) fn(); return 1; }
    size_t n = swkbd_u8_to_u16(text, max > 0 ? (size_t)max : 500, a->str, 502);
    a->length = (int32_t)n; a->cursor = cursor >= 0 && cursor <= (int)n ? cursor : (int32_t)n;
    // dispatch only the UTF-8 or UTF-16 callback set based on SetUtf8Mode
    if ((changed_u8 || enter_u8) && (u8 || (!changed && !enter))) {
        ikb_str_arg_u8 *a8 = calloc(1, sizeof *a8);
        if (a8) {
            size_t nb = swkbd_u16_to_u8(a->str, n, a8->str, sizeof a8->str);
            a8->length = (int32_t)nb;
            /* r133 (04-10): el cursor UTF-8 era siempre el final,
             * ignorando el cursor guardado (unidades UTF-16):
             * convertir el prefijo hasta el cursor a bytes. */
            { char pre[2004]; a8->cursor = (int32_t)swkbd_u16_to_u8(a->str, (size_t)a->cursor, pre, sizeof pre); }   // r85: bytes, not UTF-16 units
            if (changed_u8) changed_u8(a8);
            if (enter_u8) enter_u8(a8);
            free(a8);
        } else if (fn) fn();
    } else {
        if (changed) changed(a);
        if (enter) enter(a);
    }
    free(a);
    return 1;
}
HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard29SetFinishedInitializeCallbackEPFvvE", "inline keyboard: records the finished-initialize callback, called on the next Calc after Initialize", void, h_ikb_SetFinInit, void *kb, ikb_cb0 fn) {
    pthread_mutex_lock(&g_ikb_mu); int i = ikb_slot(kb); if (i >= 0) g_ikb[i].fin_init = fn; pthread_mutex_unlock(&g_ikb_mu);
}
HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard31SetReleasedUserWordInfoCallbackEPFvvE", "inline keyboard: records the released-user-words callback, called on the next Calc after UnsetUserWordInfo", void, h_ikb_SetReleased, void *kb, ikb_cb0 fn) {
    pthread_mutex_lock(&g_ikb_mu); int i = ikb_slot(kb); if (i >= 0) g_ikb[i].released = fn; pthread_mutex_unlock(&g_ikb_mu);
}
// track whether user words were actually set (gated behind opt-in ikb_word_guard)
#ifndef DM_GAME_IKB_WORD_GUARD
#define DM_GAME_IKB_WORD_GUARD 0
#endif
HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard15SetUserWordInfoERKNS0_12UserWordInfoE", "inline keyboard user words (sent through applet storage): tracks active registration, keeps none", Result, h_ikb_SetWords, void *kb, const void *info) {
    const void *words = NULL; int32_t count = 0;
    /* r178 (04-8): exito con kb/info nulos, info ilegible o sin
     * slot: el guest creia registradas unas palabras que no estan.
     * r178 (04-9): info+offset envolvia cerca del fin guest. */
    if (!kb || !info || (uint64_t)(uintptr_t)info > UINT64_MAX - 0x14) return RES_FAIL;
    if (!swkbd_read((const uint8_t *)info + 0x08, &words, sizeof words) || !swkbd_read((const uint8_t *)info + 0x10, &count, sizeof count)) return RES_FAIL;   /* r125 (04-5) */
    pthread_mutex_lock(&g_ikb_mu); int i = ikb_slot(kb);
    if (i < 0) { pthread_mutex_unlock(&g_ikb_mu); return RES_FAIL; }
    if (i >= 0) {
        if (words && count > 0) g_ikb[i].has_words = 1;
        else { if (DM_GAME_IKB_WORD_GUARD && g_ikb[i].has_words) g_ikb[i].released_due = 1; g_ikb[i].has_words = 0; }
    }
    pthread_mutex_unlock(&g_ikb_mu);
    return RES_OK;
}
HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard17UnsetUserWordInfoEv", "inline keyboard user words released: the released callback follows on the next Calc (gated on prior SetUserWordInfo when ikb_word_guard is on)", Result, h_ikb_UnsetWords, void *kb) {
    if (!kb) return RES_FAIL;   /* r178 (04-8) */
    pthread_mutex_lock(&g_ikb_mu); int i = ikb_slot(kb);
    if (i < 0) { pthread_mutex_unlock(&g_ikb_mu); return RES_FAIL; }
    if (i >= 0 && (!DM_GAME_IKB_WORD_GUARD || g_ikb[i].has_words)) { g_ikb[i].has_words = 0; g_ikb[i].released_due = 1; }
    pthread_mutex_unlock(&g_ikb_mu);
    return RES_OK;
}

HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard25SetCustomizedDictionariesERKNS0_23CustomizedDictionarySetE", "inline keyboard dictionaries (applet storage): the host keeps none", Result, h_ikb_SetDict, void *kb, const void *d) { return kb && d ? RES_OK : RES_FAIL; }   /* r178 (04-8): exito sin teclado ni diccionario */
HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard27UnsetCustomizedDictionariesEv", "inline keyboard dictionaries: none kept", Result, h_ikb_UnsetDict, void *kb) { return kb ? RES_OK : RES_FAIL; }   /* r178 (04-8): idem */
// Appearance setters (sent to the applet with the next request): the host shows no keyboard, so they are ignored
#define IKB_IGNORE(mangled, cname, ...) HLE_FORCE(mangled, "inline keyboard appearance setting (the host does not show the keyboard, ignored)", void, cname, void *kb, __VA_ARGS__) { (void)kb; SWK_LOG("[RED] swkbd InlineKeyboard appearance setting: the host shows no inline keyboard, the setting is not kept"); }   /* r186 (04-10): setters de apariencia mudos */
IKB_IGNORE("_ZN2nn5swkbd14InlineKeyboard13SetWindowModeENS1_10WindowModeE", h_ikb_SetWinMode, int m)
IKB_IGNORE("_ZN2nn5swkbd14InlineKeyboard14SetFooterAlphaEf", h_ikb_SetFooterA, float a)
IKB_IGNORE("_ZN2nn5swkbd14InlineKeyboard14SetKeytopAlphaEf", h_ikb_SetKeyA, float a)
IKB_IGNORE("_ZN2nn5swkbd14InlineKeyboard14SetKeytopScaleEf", h_ikb_SetKeyScale, float a)
IKB_IGNORE("_ZN2nn5swkbd14InlineKeyboard18SetKeytopTranslateEff", h_ikb_SetKeyMove, float x, float y)
IKB_IGNORE("_ZN2nn5swkbd14InlineKeyboard15SetTouchEnabledEb", h_ikb_SetTouch, unsigned on)
IKB_IGNORE("_ZN2nn5swkbd14InlineKeyboard26SetHardwareKeyboardEnabledEb", h_ikb_SetHwKbd, unsigned on)
// record SetUtf8Mode so Calc dispatches only the matching callback set
HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard11SetUtf8ModeEb", "inline keyboard: records UTF-8 mode so Calc dispatches only the matching callback set", void, h_ikb_SetUtf8Mode, void *kb, unsigned on) {
    pthread_mutex_lock(&g_ikb_mu); int i = ikb_slot(kb); if (i >= 0) g_ikb[i].utf8_mode = (on & 0xff) != 0; pthread_mutex_unlock(&g_ikb_mu);   /* r178 (04-7): bool guest = byte bajo entero; 0x100 activaba UTF-8 */
}

HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard26IsUsedTouchPointByKeyboardEii", "inline keyboard touch hit test: the keyboard is never shown", unsigned, h_ikb_TouchHit, void *kb, int x, int y) { (void)kb; SWK_LOG("[RED] swkbd InlineKeyboard::IsUsedTouchPointByKeyboard %d,%d: the keyboard is never shown on the host, answering no anyway", x, y); return 0; } /* r187 (04-10) */
HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard12GetMaxHeightEv", "inline keyboard height on screen: 400 of the 720 lines (the keyboard is never shown)", int, h_ikb_MaxH, void *kb) { (void)kb; SWK_LOG("[RED] swkbd InlineKeyboard::GetMaxHeight: the keyboard is never shown on the host, answering 400 anyway"); return 400; } /* r187 (04-10) */
HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard12SetInputTextERKNS0_9InputTextE", "inline keyboard: set text, kept as the initial text", void, h_ikb_SetText, void *kb, const void *t) {
    // InputText comparte layout con el arg de callbacks (str[502] + length): validado antes de confiar
    if (!t) return;
    ikb_str_arg snap;   /* r125 (04-5): InputText guest en sitio */
    if (!swkbd_read(t, &snap, sizeof snap)) return;
    const ikb_str_arg *in = &snap;
    if (in->length < 0 || in->length > 500) return;
    pthread_mutex_lock(&g_ikb_mu); int i = ikb_slot(kb);
    if (i >= 0) { swkbd_u16_to_u8(in->str, (size_t)in->length, g_ikb[i].initial, sizeof g_ikb[i].initial); g_ikb[i].cursor = in->cursor; }
    pthread_mutex_unlock(&g_ikb_mu);
}
HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard12SetCursorPosEi", "inline keyboard: set cursor, kept for the callbacks", void, h_ikb_SetCursor, void *kb, int pos) {
    pthread_mutex_lock(&g_ikb_mu); int i = ikb_slot(kb); if (i >= 0) g_ikb[i].cursor = pos; pthread_mutex_unlock(&g_ikb_mu);
}
HLE_FORCE("_ZN2nn5swkbd14InlineKeyboard8GetImageEPvm", "inline keyboard image: none (returns false)", unsigned, h_ikb_GetImage, void *kb, void *buf, size_t n) { (void)kb; (void)buf; (void)n; SWK_LOG("[RED] swkbd InlineKeyboard::GetImage: the keyboard is never shown on the host, no image written"); return 0; } /* r187 (04-10) */
// The keyboard draws into a 1280 × 720 picture on hardware; Monster Hunter Rise makes three textures of this size for it (a 0 × 0 answer made its texture creation return null, then a null read at main+0x7713044)
HLE_FORCE("_ZNK2nn5swkbd14InlineKeyboard13GetWindowSizeEPiS2_", "inline keyboard window size: 1280 × 720 as on hardware (no picture is ever delivered)", void, h_ikb_WinSize, const void *kb, int *w, int *h) { (void)kb; int vw = 1280, vh = 720; if (!swkbd_write(w, &vw, sizeof vw) | !swkbd_write(h, &vh, sizeof vh)) SWK_LOG("[RED] swkbd InlineKeyboard::GetWindowSize: an out is not writable"); }   /* r161 (04-4) */   /* r125 (04-5) */

// test hook lookup for engine/host/tests/t_swkbd.c (built with DM_TEST_HOOKS only)
#ifdef DM_TEST_HOOKS
void *swkbd_ikb_hook(const char *name) {
    if (!strcmp(name, "Appear")) return (void *)h_ikb_Appear;
    if (!strcmp(name, "Calc")) return (void *)h_ikb_Calc;
    if (!strcmp(name, "SetEnter")) return (void *)h_ikb_SetEnter;
    if (!strcmp(name, "SetEnterU8")) return (void *)h_ikb_SetEnterU8;
    if (!strcmp(name, "SetChangedU8")) return (void *)h_ikb_SetChangedU8;
    if (!strcmp(name, "SetUtf8Mode")) return (void *)h_ikb_SetUtf8Mode;
    if (!strcmp(name, "SetReleased")) return (void *)h_ikb_SetReleased;
    if (!strcmp(name, "SetWords")) return (void *)h_ikb_SetWords;
    if (!strcmp(name, "UnsetWords")) return (void *)h_ikb_UnsetWords;
    return NULL;
}
#endif


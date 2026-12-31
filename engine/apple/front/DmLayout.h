// Where the iOS front end puts the game's picture and the touch controls (front_ios.m lays the views out, DmGamepad.m its controls): pure functions of the view's bounds,
// its safe area and an iPhone Duo's fold (UIKit's division region, which includes its interactive margins), so the Duo harness tests them without a device (dm/ios/tests/duo).
#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <string.h>   /* r126 (01-1): strlen/strncmp en dm_rotation_mask, no depender de UIKit */
#include <math.h>   /* r127 (01-7): isfinite/floor/fmin/fmax propios, no de rebote por UIKit */
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef struct { CGRect game, controls; BOOL separated, topSafeOnly, customPicture; } DmLayout;

// Rotation (DM_ROTATION, a launcher and in-game menu setting): auto, landscape or portrait. auto gives `automatic`: every orientation for the view controllers, so the app's own list
// decides, and for the app (front_ios_app_orientations) its Info.plist list for the device: the phone's portrait and two landscapes (Info.plist), the iPad's four (r131 (01-3): the comment said only landscapes; the plist and its test carry Portrait on iPhone). landscape locks the two landscapes, portrait
// upright (upside down too where the device has it: an iPad, not a Face ID iPhone)
static inline UIInterfaceOrientationMask dm_rotation_mask(const char *_Nullable value, UIInterfaceOrientationMask automatic) {
    /* r126 (01-1): r125 recortaba DM_ROTATION en dm_rotation_set, pero
     * UIKit pregunta las orientaciones antes de startGame (launcher
     * en pantalla): " portrait" de env.txt se leia auto hasta arrancar
     * el juego. Recortar aqui tambien, sin tocar el entorno. */
    if (!value) return automatic;
    /* r145 (01-4): UIKit pregunta las orientaciones a menudo; un
     * DM_ROTATION enorme se recorria entero en cada pregunta.
     * r195 (01-9): la cota de 64 dejaba fuera un «portrait» con
     * mas de 56 espacios de env.txt (dm_rotation_set acepta y
     * normaliza hasta 256 al arrancar) y UIKit lo leia auto
     * hasta entonces; la misma cota de 256, sin escanear mas. */
    size_t total = strnlen(value, 257);   /* r177 (01-6): tras la cota, strlen reescaneaba el valor en cada pregunta de orientaciones; el total ya medido menos la cabeza es el largo */
    if (total > 256) return automatic;
    size_t head = 0;
    while (value[head] == ' ' || value[head] == '\t' || value[head] == '\r' || value[head] == '\n') head++;   /* r143 (01-3) */
    value += head;
    size_t n = total - head;   /* r177 (01-6) */
    while (n && (value[n - 1] == ' ' || value[n - 1] == '\t' || value[n - 1] == '\r' || value[n - 1] == '\n')) n--;
    /* r178 (01-9): n exacto y dentro de total no hay NUL, asi que
     * memcmp da lo mismo que strncmp sin mirar el terminador, en
     * cada pregunta de orientaciones de UIKit. */
    if (n == 9 && !memcmp(value, "landscape", 9)) return UIInterfaceOrientationMaskLandscape;
    if (n == 8 && !memcmp(value, "portrait", 8)) return UIInterfaceOrientationMaskPortrait | UIInterfaceOrientationMaskPortraitUpsideDown;
    return automatic;
}

static inline UIEdgeInsets dm_game_safe_insets(CGRect bounds, UIEdgeInsets insets, BOOL duo) {
    // A non-finite inset (a corrupt safe area) must not reach UIEdgeInsetsInsetRect: it poisons every rect below
    CGFloat top = insets.top, left = insets.left, bottom = insets.bottom, right = insets.right;   /* r169 (01-2): cada inset leido en isfinite, en el signo y al devolver; bounds dos veces */
    CGFloat bw = bounds.size.width, bh = bounds.size.height;   /* r169 (01-2) */
    if (!isfinite(top) || top < 0) top = 0;   /* r138 (01-2): un inset negativo expandia el rect seguro fuera de bounds y la imagen salia de la ventana */
    if (!isfinite(left) || left < 0) left = 0;
    if (!isfinite(bottom) || bottom < 0) bottom = 0;
    if (!isfinite(right) || right < 0) right = 0;
    /* r191 (01-4): un inset finito mayor que bounds pasaba tal
     * cual: el rect seguro salia nulo/infinito y corner lo
     * multiplicaba aun mas. Acotar cada eje a bounds (si bounds
     * es finito y positivo); insets normales no cambian. */
    /* r195 (01-10): con bounds negativo o no finito los insets
     * pasaban enteros y el rect seguro salia aun mas negativo
     * (corner lo multiplicaba); sin bounds no hay inset. */
    if (isfinite(bw) && bw > 0) { if (left > bw) left = bw; if (right > bw) right = bw; } else { left = 0; right = 0; }
    if (isfinite(bh) && bh > 0) { if (top > bh) top = bh; if (bottom > bh) bottom = bh; } else { top = 0; bottom = 0; }
    BOOL duoTopOnly = duo && isfinite(bh) && isfinite(bw) && bh > bw;
    /* r192 (01-7): cada inset acotado no basta: left=right=bw
     * dejaba el ancho seguro en -bw (y corner lo multiplicaba).
     * Escalar la pareja de cada eje para que la suma quepa en
     * bounds; en Duo vertical solo viaja top, ya acotado.
     * Insets normales (suma <= bounds) no cambian. */
    if (isfinite(bw) && bw > 0 && left + right > bw) { CGFloat f = bw / (left + right); left *= f; right *= f; }
    if (!duoTopOnly && isfinite(bh) && bh > 0 && top + bottom > bh) { CGFloat f = bh / (top + bottom); top *= f; bottom *= f; }
    return duoTopOnly ? UIEdgeInsetsMake(top, 0, 0, 0) : UIEdgeInsetsMake(top, left, bottom, right);
}

// The picture's width / height before the game's first present (front.h front_picture_shape gives the layer's shape when a game sizes its vi layer)
#define DM_PICTURE_16_9 (16.0 / 9.0)

// The largest centered rectangle of the picture's shape (aspect = width / height) in b
static inline CGRect dm_aspect_fit(CGRect b, CGFloat aspect) {
    CGFloat bx = b.origin.x, by = b.origin.y, bw = b.size.width, bh = b.size.height;   /* r168 (01-4): origen/tamano releidos en la tira de 1 pt y en mid/min/max */
    CGFloat w = bw, h = bh;
    if (!isfinite(w) || !isfinite(h) || !isfinite(bx) || !isfinite(by) || !isfinite(aspect) || w <= 0 || h <= 0 || aspect <= 0) return CGRectZero;
    if (w / h > aspect) w = h * aspect; else h = w / aspect;
    w = floor(w); h = floor(h);
    /* r142 (01-1): un aspecto extremo pero positivo (una capa vi
     * de 1x10000, que front_picture_shape acepta) dejaba el lado
     * corto en 0 y la imagen desaparecia entera. Una tira de 1 pt
     * (o lo disponible si es menos) la mantiene visible; los
     * aspectos normales no cambian. */
    if (w < 1) w = fmin(1, bw);
    if (h < 1) h = fmin(1, bh);
    CGFloat x = floor(bx + bw / 2 - w / 2), y = floor(by + bh / 2 - h / 2);   /* r168 (01-4): CGRectGetMidX/Y es origen + tamano/2 */
    /* r156 (01-1): con bounds fraccionarios (x=0.9, ancho=0.5) y la
     * tira de 1 pt de r142, floor dejaba el origen fuera de bounds
     * (x=0); el rect de aspecto debe quedar contenido. */
    x = fmin(fmax(x, bx), bx + bw - w);   /* r168 (01-4): Min es el origen, Max origen + tamano */
    y = fmin(fmax(y, by), by + bh - h);
    if (!isfinite(x) || !isfinite(y)) return CGRectZero;   /* r137 (01-5): origen enorme finito, punto medio infinito */
    return CGRectMake(x, y, w, h);
}

static inline CGRect dm_horizontal_division(CGRect b, CGRect division) {
    /* r170 (01-1): origen/tamano de b y division leidos en los ocho
     * isfinite, la comparacion y otra vez en los bordes; bordes de
     * b pedidos dos veces (min/max Y en la cota de abajo). */
    CGFloat bx = b.origin.x, by = b.origin.y, bw = b.size.width, bh = b.size.height;
    CGFloat dx = division.origin.x, dy = division.origin.y, dw = division.size.width, dh = division.size.height;
    if (CGRectIsNull(division) || !isfinite(dx) || !isfinite(dy) ||
        !isfinite(dw) || !isfinite(dh) ||
        !isfinite(bx) || !isfinite(by) || !isfinite(bw) || !isfinite(bh) ||
        dw <= dh) return CGRectNull;
    // Preserve zero-height inactive folds and clip regions during display handoff.
    CGFloat bminx = CGRectGetMinX(b), bminy = CGRectGetMinY(b), bmaxx = CGRectGetMaxX(b), bmaxy = CGRectGetMaxY(b);   /* r170 (01-1) */
    CGFloat dminx = CGRectGetMinX(division), dminy = CGRectGetMinY(division);   /* r177 (01-7): bordes de division pedidos al recortar, sin locales como los de b */
    CGFloat dmaxx = CGRectGetMaxX(division), dmaxy = CGRectGetMaxY(division);
    CGFloat x = MAX(bminx, dminx);
    CGFloat y = MAX(bminy, dminy);
    CGFloat right = MIN(bmaxx, dmaxx);
    CGFloat bottom = MIN(bmaxy, dmaxy);
    /* r143 (01-6): bounds/division finitos pero enormes (origen
     * -1e308, maximo 1e308) daban right-x = inf y un controls de
     * tamano infinito en dm_layout. */
    CGFloat rw = right - x, rh = bottom - y;   /* r170 (01-1): right-x/bottom-y en la cota y otra vez al devolver; tras isfinite, rh < 0 es bottom < y */
    if (!isfinite(rw) || !isfinite(rh) ||
        rw < bw * 0.9 || rh < 0 ||
        y <= bminy || bottom >= bmaxy) return CGRectNull;
    return CGRectMake(x, y, rw, rh);
}

static inline DmLayout dm_layout(CGRect b, UIEdgeInsets insets, BOOL partiallyOpen, CGRect division, CGFloat aspect) {
    /* r137 (01-5): con b no finito, controls salia no finito y llegaba a marcos/intersecciones del front. */
    CGFloat bx = b.origin.x, by = b.origin.y, bw = b.size.width, bh = b.size.height;   /* r168 (01-5): los cuatro isfinite dos veces y origen/tamano en portrait/division/lower */
    BOOL b_finite = isfinite(bx) && isfinite(by) && isfinite(bw) && isfinite(bh);
    /* r194 (01-1): gemelo de dm_layout_pad_only (r193 (01-8)):
     * un tamano negativo finito salia en controls por la salida
     * temprana de CGRectIsEmpty. */
    DmLayout l = { dm_aspect_fit(b, aspect), b_finite && bw >= 0 && bh >= 0 ? b : CGRectZero, NO, NO, NO };
    if (CGRectIsEmpty(b) || !b_finite) return l;
    division = dm_horizontal_division(b, division);
    BOOL portrait = bh > bw;
    if (!portrait && (!partiallyOpen || CGRectIsNull(division))) return l;
    if (CGRectIsNull(division)) division = CGRectMake(bx, by + bh / 2, bw, 0);   /* r168 (01-5): CGRectGetMidY es origen + alto/2 */
    insets = dm_game_safe_insets(b, insets, NO);
    CGRect safe = UIEdgeInsetsInsetRect(b, insets);
    /* r170 (01-2): bordes de safe/division pedidos dos veces y
     * upper/lower releidos en la cota de abajo. */
    CGFloat sminx = CGRectGetMinX(safe), sminy = CGRectGetMinY(safe), smaxy = CGRectGetMaxY(safe);
    CGFloat divminy = CGRectGetMinY(division), divmaxy = CGRectGetMaxY(division);
    CGFloat uw = safe.size.width, uh = divminy - sminy, lh = by + bh - divmaxy;
    CGRect upper = CGRectMake(sminx, sminy, uw, uh);
    CGRect lower = CGRectMake(bx, divmaxy, bw, lh);   /* r168 (01-5); r170 (01-2) */
    /* r144 (01-6): bounds/division finitos enormes daban
     * upper/lower de alto inf y un controls infinito. */
    /* r170 (01-2): al llegar al ultimo termino lh ya es finito y
     * >= 0 (los anteriores cortan), asi que MinY(lower) es divmaxy. */
    if (!isfinite(uw) || !isfinite(uh) || !isfinite(lh) ||
        uw <= 0 || uh <= 0 || lh < 0 || smaxy <= divmaxy) return l;
    l.game = dm_aspect_fit(upper, aspect); l.controls = lower; l.separated = YES;
    return l;
}

// The picture is on a TV (front_ios.m DmTVSceneDelegate): the controls take the whole view and no touch goes to the game's touch screen (the game is docked there).
static inline DmLayout dm_layout_pad_only(CGRect b) { return (DmLayout){ CGRectZero, isfinite(b.origin.x) && isfinite(b.origin.y) && isfinite(b.size.width) && isfinite(b.size.height) && b.size.width >= 0 && b.size.height >= 0 ? b : CGRectZero, NO, NO, NO }; }   /* r137 (01-5): idem; r193 (01-8): un tamaño negativo finito pasaba a controls, como el marco de showHint (r192) */

// Custom landscape viewport (DM_VIEWPORT_CUSTOM): scales the fitted landscape picture to 60–100% and moves it within b by signed
// fractions of the available travel on each axis (-1 left/top, 0 center, 1 right/bottom), keeping its aspect ratio and the overlay controls in place.
// Portrait, tabletop/fold splits and TV pad-only layouts stay fitted.
static inline DmLayout dm_layout_custom_picture(DmLayout l, CGRect b, CGFloat scale, CGFloat x, CGFloat y) {
    CGFloat bx = b.origin.x, by = b.origin.y, bw = b.size.width, bh = b.size.height;   /* r169 (01-3): origen/tamano de b y de l.game releidos en isfinite, la comparacion, los bordes y freeX/freeY */
    CGFloat gx = l.game.origin.x, gy = l.game.origin.y, gw = l.game.size.width, gh = l.game.size.height;   /* r169 (01-3) */
    if (l.separated || !isfinite(bx) || !isfinite(by) || !isfinite(bw) || !isfinite(bh) ||
        !isfinite(gx) || !isfinite(gy) || !isfinite(gw) || !isfinite(gh) ||
        bw <= bh || CGRectIsEmpty(l.game)) return l;
    /* r178 (01-7): los cuatro bordes de b se pedian antes de la
     * guarda y se tiraban en separated/retrato/vacio (lo normal
     * fuera del viewport custom); tras la guarda, mismos bordes. */
    CGFloat bminx = CGRectGetMinX(b), bminy = CGRectGetMinY(b), bmaxx = CGRectGetMaxX(b), bmaxy = CGRectGetMaxY(b);   /* r169 (01-3): bordes de b en la cota y otra vez para left/top */
    if (gx < bminx || gy < bminy || gx + gw > bmaxx || gy + gh > bmaxy) return l;   /* r169 (01-3): tras IsEmpty gw/gh > 0, Min es el origen y Max origen + tamano */
    scale = isfinite(scale) ? fmin(fmax(scale, 0.6), 1) : 1;
    x = isfinite(x) ? fmin(fmax(x, -1), 1) : 0;
    y = isfinite(y) ? fmin(fmax(y, -1), 1) : 0;
    CGFloat w = gw * scale, h = gh * scale;   /* r169 (01-3) */
    CGFloat left = bminx, top = bminy;
    CGFloat freeX = fmax(bw - w, 0), freeY = fmax(bh - h, 0);
    CGRect custom = CGRectMake(left + freeX * (1 + x) / 2, top + freeY * (1 + y) / 2, w, h);
    if (!isfinite(custom.origin.x) || !isfinite(custom.origin.y)) return l;   /* r144 (01-6): origen+recorrido finitos enormes sumaban inf */
    l.game = custom;
    l.customPicture = YES;
    return l;
}

// Whether a touch at p can begin a game touch-screen contact: separated and custom-viewport layouts restrict starts to the picture rectangle
// so touches in the surrounding control margin do not send clamped edge touches to the game.
static inline BOOL dm_game_touch_begins(DmLayout l, CGPoint p) {
    return !CGRectIsEmpty(l.game) && (!(l.separated || l.customPicture) || CGRectContainsPoint(l.game, p));
}

// Whether a touch that landed beside the picture and is now at p has slid onto it
static inline BOOL dm_game_touch_enters(DmLayout l, CGPoint p) { return !CGRectIsEmpty(l.game) && CGRectContainsPoint(l.game, p); }

// A point in the view as the game's touch screen sees it: normalized on the game rectangle. Clamped to [0, 0.999].
static inline CGPoint dm_game_touch_point(CGRect game, CGPoint p) {
    CGFloat gx = game.origin.x, gy = game.origin.y, w = game.size.width, h = game.size.height;   /* r170 (01-3): origen leido en isfinite y otra vez via GetMinX/Y */
    if (!isfinite(w) || !isfinite(h) || !isfinite(gx) || !isfinite(gy) || !isfinite(p.x) || !isfinite(p.y) || w <= 0 || h <= 0) return CGPointZero;
    return CGPointMake(fmin(fmax((p.x - gx) / w, 0), 0.999), fmin(fmax((p.y - gy) / h, 0), 0.999));   /* r170 (01-3): tras la cota w/h > 0, Min es el origen */
}

#ifdef __cplusplus
extern "C" {   /* r265 (01-4): gemelo de r264 (01-1): definiciones ObjC, un includer Cxx manglaba estos simbolos */
#endif
UIView *dm_gamepad_view(CGRect frame);
void dm_gamepad_arrange(UIView *view, DmLayout layout);
void dm_gamepad_reset(void);
void dm_gamepad_active(void);   /* r207 (01-2): DmGamepad.m, llamada en front_ios.m; solo estaba declarada a mano alli */
void dm_gamepad_inactive(void);   /* r207 (01-2): idem */
void dm_gamepad_block_input(int on);   // r108-11: alerta bloqueante arriba (1) / cerrada (0); publish() sale a cero mientras tanto
void dm_gamepad_opmode_changed(void);   // the console mode changed (the in-game menu, a TV): the Tap layout exists only in handheld mode
void dm_gamepad_touch_feedback(bool on);   /* r127 (01-1): llamada en front_ios.m dm_setting_live, definida en DmGamepad.m; sin declaracion era error de compilacion */
// The saved touch layout drawn by the Swift app over the game
// (ControlesTactiles.swift): while active, DmGamepad's fixed pad
// and gear hide and unclaimed touches go to the game's touch
// screen; dm_touch_ext_set is that overlay's input source in
// DmGamepad.m's publish() (dm_input_set has one slot, shared
// with the keyboard and shake), buttons in dm_input.h bits,
// sticks ±32767, up positive. dm_gamepad_reset also clears it.
void dm_touch_ext_active(bool on);
void dm_touch_ext_set(uint64_t buttons, int32_t lx, int32_t ly, int32_t rx, int32_t ry);
bool dm_touch_ext_pad_connected(void);   // a physical controller is connected (the overlay hides, as the fixed pad does)
void dm_touch_ext_tap(double x, double y);   // short tap on the overlay's floating stick, as fractions of it: a brief game touch
void dm_pad_map_set(const char *_Nullable spec);   // the button assignment screen's DM_PAD_MAP string, applied live (empty/NULL = default; r207 (01-1): la definicion acepta NULL, la region nonnull lo negaba)

#ifdef __cplusplus
}   /* r265 (01-4) */
#endif
NS_ASSUME_NONNULL_END

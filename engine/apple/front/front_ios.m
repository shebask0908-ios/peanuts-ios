// iOS front end (the iOS implementation of front.h): a Metal view of the picture's shape (16:9, or what the game presents: front_picture_shape) + a full-screen virtual gamepad layer (DmGamepad.m). Where they go is DmLayout.h's: in landscape the picture
// is centered (black bars) and the controls are drawn over it; in portrait, or on an iPhone Duo half folded, the picture sits above the controls. With a TV connected the Metal view
// is on the TV and the phone shows the pad (DmTVSceneDelegate).
// The host runs on the big-stack thread started by main.m; front_run runs the guest directly on the calling thread.
#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>
#import <Photos/Photos.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <QuartzCore/CAMetalLayer.h>
#import <Metal/Metal.h>
#import <AVFAudio/AVFAudio.h>
#import <MediaAccessibility/MediaAccessibility.h>   /* r238 (02-6): MADimFlashingLightsEnabled, atenuar luces destellantes */
#include <errno.h>
#include <limits.h>   /* r144 (01-4): INT_MAX en screen_refresh, no de rebote por UIKit */
#include <stdint.h>   /* r191 (01-8): INT64_MAX propio, no de rebote por UIKit */
#include <stdatomic.h>   // g_screen_hz: read on the main thread, used from the render thread (front_screen_max_fps)
#include <pthread.h>   /* r259 (01-1): pareja termica since/cache */
#include <unistd.h>
#include <time.h>   /* r103 (01-8): identificador único de notificación */
#include "front.h"
#include "session_events.h"
#import "front_hdr_apple.h"
#include "hle.h"
#include "dm.h"
#include "haptics_apple.h"
#include "save_sync.h"
#include "account_users.h"
#include "dm_lan_peers.h"
#import "CloudSaves.h"

/* r261 (01-3): dm_gamepad_active/inactive declaradas a mano aqui
 * y en DmLayout.h (r207): una sola declaracion, la de DmLayout.h,
 * que esta TU importa antes de cualquier uso. */
#import "DmLayout.h"
#import "DmGameMenu.h"
#import "DmRotation.h"
#include "ios_audio_channels.h"

void front_ios_boot(void);
int front_ios_boot_ok(void);
const char *front_ios_boot_message(void);   // main.m: why a build that keeps the game files off the IPA found none usable (NULL = the generic hint)
const char *front_ios_device_check(void);   // main.m: why this device cannot run the games (its GPU has no BC textures; NULL = supported)
bool front_ios_hud_enabled_from_saved_choice(void);   // main.m: the saved choice enabled Metal's HUD at launch
bool dm_show_launcher(void *view_controller, void (*done)(void));   // Launcher.swift: false = no launcher (no dm/launcher.json, or DM_LAUNCHER=0)
void dm_prewarm_upload_schedule(void);
/* r301: minimo del teclado del juego (hle_swkbd.c lo fija
 * antes de llamar y lo restaura despues; mismo target). */
extern int g_swkbd_min_chars;

static CAMetalLayer *g_layer;
static _Atomic int g_hdr_layer_ready;   /* r151 (01-3): la capa existe (startGame); r219 (01-1): publicacion acquire/release de g_layer para lectores fuera de main */
static void front_ios_notify_setup(void);
static void front_ios_notify_ask(void);
static void front_ios_power_watch(void);
static void screen_refresh(void);
static void front_ios_audio_watch(void);
static void front_ios_audio_mute_changed(void);
static UILabel *front_ios_fps_label(void);
static void hdr_apply_want(void);   /* r107 (01-6) */
static void dm_setting_pending_apply(void);   /* r108 (01-7) */

@interface DmGameView : UIView
@property (nonatomic) CGFloat maxPixelWidth;   // 0: the screen's own pixels; a TV caps the drawable at 1920 across (tv_attach)
@property (nonatomic) BOOL noScreenSaid;   /* r160 (01-4) */
@property (nonatomic) CGFloat lastScale; @property (nonatomic) CGSize lastPx;   /* r183 (01-8): contentsScale/drawableSize pedidos a la capa en cada layout; solo este layout los fija */
@property (nonatomic, weak) UIScreen *lastScreen;   /* r158 (01-6): era un static compartido: dos vistas en pantallas distintas se pisaban y screen_refresh corria en cada layout de ambas */
@end
@implementation DmGameView
+ (Class)layerClass { return CAMetalLayer.class; }
- (instancetype)initWithFrame:(CGRect)f {
    if ((self = [super initWithFrame:f])) {
        [self registerForTraitChanges:@[UITraitDisplayScale.class] withHandler:^(id<UITraitEnvironment> environment, UITraitCollection *previous) {
            [(UIView *)environment setNeedsLayout];
        }];
        CAMetalLayer *l = (CAMetalLayer *)self.layer;
        l.device = MTLCreateSystemDefaultDevice();
        front_hdr_layer_apply(l, 0);   // the game's sRGB bytes, labelled as such (HDR output, below)
        self.lastScale = MAX(self.traitCollection.displayScale, 1); l.contentsScale = self.lastScale;   /* r183 (01-8) */ l.framebufferOnly = NO; l.opaque = YES;
        self.backgroundColor = UIColor.blackColor;
    }
    return self;
}
- (void)didMoveToWindow { [super didMoveToWindow]; [self setNeedsLayout]; screen_refresh(); }   // the phone's screen or a TV's (DmTVSceneDelegate)
- (void)layoutSubviews {   // render at the pixels of the screen the view is on (an iPad window can move to another), at most maxPixelWidth across
    [super layoutSubviews];
    CAMetalLayer *l = (CAMetalLayer *)self.layer;
    UIScreen *screen = self.window.windowScene.screen;
    /* r164 (01-6): bounds/maxPixelWidth se pedian dos veces y
     * contentsScale se releia tras fijarlo, en cada layout. */
    CGRect bounds = self.bounds; CGFloat maxPixelWidth = self.maxPixelWidth;
    CGFloat scale = screen ? screen.nativeScale : MAX(self.traitCollection.displayScale, 1);
    if (maxPixelWidth > 0) scale = MIN(scale, maxPixelWidth / MAX(bounds.size.width, 1));
    /* r143 (01-4): bounds/escala no finitos o enormes llegaban a
     * llround (UB con NaN/fuera de long long) y a un drawableSize
     * imposible; una escala diminuta dejaba contentsScale ~0.
     * Ninguna pantalla real pasa de 4x ni de 16384 px por lado. */
    if (!isfinite(scale) || scale <= 0) scale = 1;
    scale = MIN(MAX(scale, 0.01), 4);
    if (self.lastScale != scale) { self.lastScale = scale; l.contentsScale = scale; }   /* r183 (01-8) */
    /* r149 (01-1): screen_refresh en cada layout (resize animado:
     * por frame) reescaneaba escenas y releia brillo/Hz/EDR de la
     * misma pantalla; brillo, modo y Low Power ya avisan por
     * notificacion y el EDR se sondea en front_edr_poll. Solo al
     * cambiar de pantalla (iPad a otro display, TV) o sin pantalla
     * conocida todavia. */
    /* r160 (01-4): sin pantalla, lastScreen quedaba nil y cada
     * layout refrescaba; una vez hasta que aparezca/cambie. */
    if (screen != self.lastScreen || (!screen && !self.noScreenSaid)) { self.lastScreen = screen; self.noScreenSaid = screen == nil; screen_refresh(); }   /* r158 (01-6) */
    // r23: drawableSize is in pixels, not points: bounds (points) x contentsScale
    // (nativeScale, pixels per point) can land between pixels (a split-view or
    // Stage Manager window, a capped TV scale), and Metal then rounds the
    // drawable texture to an integer the present path did not ask for. Round
    // here, once, so layer, present and screenshot all agree on the size.
    CGFloat pw = bounds.size.width * scale, ph = bounds.size.height * scale;   /* r164 (01-6): contentsScale ya es scale */
    CGSize px = CGSizeMake(isfinite(pw) ? MIN(MAX(1, llround(MIN(MAX(pw, 1), 16384))   /* r189 (01-1): llround de un lado finito muy negativo era UB antes del MAX(1) */), 16384) : 1,   /* r143 (01-4) */
                           isfinite(ph) ? MIN(MAX(1, llround(MIN(MAX(ph, 1), 16384))), 16384) : 1);
    if (!CGSizeEqualToSize(self.lastPx, px)) { self.lastPx = px; l.drawableSize = px; dm_fstep_settle(); }   /* r183 (01-8) */
}
@end
static void tv_attach(void);
void front_web_reattach(void);   /* r111 (01-1): web_apple.m, la pagina sigue a la imagen al conectar/desconectar la TV */
void front_web_mute_changed(void);   /* r112 (01-5): web_apple.m, el mute vivo llega a la pagina abierta */
static void front_progress_reattach(void);   /* r112 (01-2): la caja de progreso sigue a la imagen (TV) */
static void status_toast_reattach(void);   /* r115 (01-1): el toast sigue a la imagen (TV) */
static void front_progress_layer_ready(void);   /* r115 (01-5): progreso pedido antes de existir la capa */
static void prog_layout(void);   /* r112 (01-3): recolocar tras el aspect-fit de la TV */
static void web_box_layout(void);   /* r116 (01-1): la caja web sigue el marco de la imagen */
static void handoff_reattach(void);   /* r116 (01-10): el aviso de handoff sigue a la TV */

@interface DmRootView : UIView
@end
@implementation DmRootView
+ (BOOL)requiresConstraintBasedLayout { return YES; }
- (void)updateConstraints {
#if __has_include(<UIKit/UIHingeInteraction.h>)
    if (@available(iOS 27.1, *)) {
        // Reading here registers UIKit's automatic reserved-region invalidation.
        [self reservedRegionsOfKind:UIViewReservedRegionKind.divisionRegionKind options:UIViewReservedRegionQueryOptionsIncludeInactive];
        [self setNeedsLayout];
    }
#endif
    [super updateConstraints];
}
@end

@interface DmRootVC : UIViewController
@property (nonatomic, strong) DmGameView *game;
@property (nonatomic, strong) UIView *pad;
@property (nonatomic, strong) UILabel *fps;
@property (nonatomic) BOOL launched;
@property (nonatomic) BOOL bootAlertShown;   /* r107 (01-9): una sola vez por arranque */
@property (nonatomic) BOOL startFailed;   /* r109 (01-9): dispositivo rechazado, sin reintentos que apilen el aviso */
@property (nonatomic, strong) id tv;   // the TV scene accessory's registration (iOS 27)
@property (nonatomic) BOOL customPicture;   // DM_VIEWPORT_CUSTOM: custom landscape viewport (DmLayout.h dm_layout_custom_picture)
@property (nonatomic) CGFloat pictureScale, pictureX, pictureY;
@property (nonatomic) BOOL partiallyOpen;   // an iPhone Duo's hinge half open (UIHingeInteraction, iOS 27.1)
@property (nonatomic) NSInteger hingeStatus;
@property (nonatomic, copy) NSString *layoutLog;   // the last layout line logged
#if __has_include(<UIKit/UIHingeInteraction.h>)
- (void)hingeChanged:(UIHinge *)hinge API_AVAILABLE(ios(27.1));
#endif
- (void)startGame;
- (void)showFPS:(BOOL)on;
@end
static DmRootVC *g_root;
/* r124 (01-8): el valor basura de un env iba crudo al LOG (un ESC o
 * un salto en env.txt inyectaba lineas/ANSI, gemelo de nombre_log
 * en DmGamepad.m); copia saneada y acotada, thread-local. */
static const char *env_log(const char *s) {
    static _Thread_local char bufs[2][96]; static _Thread_local int turno;
    char *buf = bufs[turno ^= 1];   /* dos en un mismo LOG no se pisan */
    if (!s) s = "?";
    /* r125 (01-7): r124 (01-8) saneaba controles pero el UTF-8
     * invalido (env.txt en otra codificacion) viajaba tal cual y
     * el log quedaba no UTF-8, como nombre_log en DmGamepad.m ya
     * evitaba. Byte invalido a '?', secuencia valida intacta y
     * sin partirla al cortar. */
    size_t i = 0, o = 0;
    while (s[i] && o + 1 < 96) {
        unsigned char c = (unsigned char)s[i];
        if (c < 0x80) { buf[o++] = c < 0x20 || c == 0x7f ? ' ' : (char)c; i++; continue; }
        /* r137 (01-1): F5..FF caia en la rama de 3 bytes (c >= 0xE0) y con dos continuaciones pasaba por valido: log/apodo no UTF-8. */
        size_t want = c >= 0xF0 ? (c <= 0xF4 ? 4 : 0) : c >= 0xE0 ? 3 : c >= 0xC2 ? 2 : 0;
        int ok = want && o + want < 96;
        /* r170 (01-4): las continuaciones se leian al validar, otra
         * vez para el valor y otra al copiar; guardarlas al validar
         * (sin leer tras el NUL: el bucle corta como antes) y copiar
         * la secuencia de una vez. */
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
        if (!ok) {
            if (want && o + want >= 96 && s[i + 1]) break;   /* no partir al cortar */
            buf[o++] = '?'; i++;
        } else {
            buf[o++] = (char)c; for (size_t j = 1; j < want; j++) buf[o++] = (char)cont[j - 1]; i += want;   /* r170 (01-4) */
        }
    }
    buf[o] = 0;
    return buf;
}
/* r146 (01-7/01-9): texto guest/handoff enorme se convertia entero
 * a NSString y se maquetaba en la alerta/aviso; se acota en bytes
 * sin partir UTF-8 (si el corte parte una secuencia, se retrocede;
 * invalido en medio sigue dando vacio, como stringWithUTF8String). */
static NSString *texto_acotado(const char *s, size_t max) {
    if (!s || !*s) return @"";
    size_t n = strnlen(s, max + 1);
    if (n <= max) return [NSString stringWithUTF8String:s] ?: @"";
    for (size_t m = max; m + 4 > max && m > 0; m--) {
        NSString *t = [[NSString alloc] initWithBytes:s length:m encoding:NSUTF8StringEncoding];
        if (t) return t;
    }
    return @"";
}
/* r153 (01-7): un ajuste vivo repetido con el mismo valor
 * invalido logueaba en cada llamada (el parseo loguea antes de
 * que el atajo de mismo valor del ajuste pueda actuar). Ultimo
 * (nombre, valor, fallback) logueado por clase; un valor
 * distinto se loguea como siempre. Main thread (ajustes/front). */
static int front_invalid_seen(const char *name, const char *value, double fallback, int is01) {
    static char last_name[2][64], last_value[2][300]; static double last_fb[2]; static int valid[2];
    const char *v = value ?: "";
    /* r154 (01-10): strlen(v) y strlcpy recorrian entero un valor
     * enorme (el que picture_number/front_env_01 acaban de acotar
     * con strnlen) solo para deduplicar el log. Todo acotado a la
     * clave guardada; 300+ sigue logueando, como el parcial r153. */
    /* r170 (01-5): la fila [is01] se recalculaba en cada acceso. */
    char *lname = last_name[is01], *lvalue = last_value[is01];
    size_t vn = strnlen(v, sizeof last_value[is01]);
    if (valid[is01] && last_fb[is01] == fallback && !strcmp(lname, name) && vn < sizeof last_value[is01] && !memcmp(lvalue, v, vn + 1)) return 1;
    strlcpy(lname, name, sizeof last_name[is01]);
    size_t keep = vn < sizeof last_value[is01] - 1 ? vn : sizeof last_value[is01] - 1;
    memcpy(lvalue, v, keep); lvalue[keep] = 0;
    last_fb[is01] = fallback; valid[is01] = 1;
    return 0;
}
static CGFloat picture_number(const char *name, const char *value, CGFloat fallback) {   /* r122 (01-10) */
    if (!value || !*value) return fallback;
    /* r123 (01-3): la cota de longitud se miraba antes de recortar
     * los espacios de r120 (01-9): un valor valido con espacios
     * alrededor pasaba de 31 y caia al defecto como basura. */
    const char *raw_value = value;
    /* r145 (01-5): strlen entero de un valor enorme antes de la
     * cota de 31 de abajo. */
    /* r164 (01-8): la longitud acotada se tiraba y strlen(value)
     * reescaneaba tras el recorte de cabeza (idem front_env_01). */
    size_t total = strnlen(value, 257);
    if (total > 256) { { if (!front_invalid_seen(name, raw_value, (double)fallback, 0)) LOG("[RED] front end: %s=%s is not a number; using %g", name, env_log(raw_value), (double)fallback); }; return fallback; }
    while (*value == ' ' || *value == '\t' || *value == '\r' || *value == '\n') { value++; total--; }   /* r143 (01-3) */
    size_t vlen = total;
    while (vlen && (value[vlen - 1] == ' ' || value[vlen - 1] == '\t' || value[vlen - 1] == '\r' || value[vlen - 1] == '\n')) vlen--;
    if (!vlen) return fallback;   /* solo espacios: no puesto, r122 (01-10) */
    /* r107 (01-7): truncar a 31 aceptaba basura tras el corte como
     * numero valido; ningun valor legitimo llega a 31 caracteres. */
    if (vlen >= 32) { { if (!front_invalid_seen(name, raw_value, (double)fallback, 0)) LOG("[RED] front end: %s=%s is not a number; using %g", name, env_log(raw_value), (double)fallback); }; return fallback; }   /* r122 (01-10) */
    /* r21: coma decimal ("0,80"): la UI emite DM_VIEWPORT_SCALE con
     * %.2f y el jugador puede fijarlo con coma en env.txt; strtod
     * paraba en la coma y el tamaño volvía al defecto en silencio. */
    /* r120 (01-9): un valor con espacios alrededor (" 0.80 ", tal
     * como queda al editar env.txt) caia al defecto en silencio:
     * strtod saltaba el inicial pero el final sobraba. */
    /* r164 (01-8): snprintf %.*s reescaneaba y strchr buscaba
     * '.' y ',' en dos pasadas; copia y una pasada. */
    char buf[32]; memcpy(buf, value, vlen); buf[vlen] = 0;   /* r123 (01-3): ya recortado */
    { char *cm = NULL; int dot = 0;
      for (size_t i = 0; i < vlen; i++) { if (buf[i] == '.') dot = 1; else if (buf[i] == ',' && !cm) cm = buf + i; }
      if (!dot && cm) *cm = '.'; }
    /* r125 (01-2): strtod aceptaba hex ("0x1p-1" = 0.5, "0x2" = 2)
     * como escala/posicion, la clase que r123 cerro en DM_SHAKE_G;
     * la UI emite decimal y el env es decimal. */
    { const char *ini = buf[0] == '+' || buf[0] == '-' ? buf + 1 : buf;
      if (ini[0] == '0' && (ini[1] == 'x' || ini[1] == 'X')) {
          { if (!front_invalid_seen(name, raw_value, (double)fallback, 0)) LOG("[RED] front end: %s=%s is not a number; using %g", name, env_log(raw_value), (double)fallback); };
          return fallback;
      } }
    char *end;
    double n = strtod(buf, &end);
    /* r122 (01-10): basura en DM_VIEWPORT_* caia al defecto en
     * silencio, como el atoi de r121 (01-8); solo-espacios es no puesto. */
    if (end == buf && !*buf) return fallback;
    if (!(end != buf && !*end && isfinite(n))) { { if (!front_invalid_seen(name, raw_value, (double)fallback, 0)) LOG("[RED] front end: %s=%s is not a number; using %g", name, env_log(value), (double)fallback); }; return fallback; }
    return n;
}
/* r121 (01-8): atoi de env/ajustes caia a 0 en silencio con basura
 * ("si", "off") y "1abc" contaba como 1; 0/1 exacto (con espacios
 * alrededor) o el defecto, registrado. */
static int front_env_01(const char *name, const char *value, int fallback) {
    if (!value) return fallback;
    size_t total = strnlen(value, 257);   /* r164 (01-8): idem picture_number */
    if (total > 256) { { if (!front_invalid_seen(name, value, (double)fallback, 1)) LOG("[RED] front end: %s=%s is not 0/1; using %d", name, env_log(value), fallback); }; return fallback; }   /* r145 (01-5) */
    while (*value == ' ' || *value == '\t' || *value == '\r' || *value == '\n') { value++; total--; }   /* r143 (01-3) */
    size_t n = total;
    while (n && (value[n - 1] == ' ' || value[n - 1] == '\t' || value[n - 1] == '\r' || value[n - 1] == '\n')) n--;
    if (!n) return fallback;   /* r123 (01-2): vacio/solo espacios es no puesto, como picture_number r122 (01-10); antes logueaba [RED] en cada arranque */
    if (n == 1 && (value[0] == '0' || value[0] == '1')) return value[0] - '0';
    { if (!front_invalid_seen(name, value, (double)fallback, 1)) LOG("[RED] front end: %s=%s is not 0/1; using %d", name, env_log(value), fallback); };
    return fallback;
}
static CGFloat g_picture_aspect = DM_PICTURE_16_9;   // the presented picture's width / height (front_picture_shape); main thread
static void launcher_done(void) { [g_root startGame]; }
@implementation DmRootVC
- (void)loadView { self.view = [DmRootView new]; }
- (void)showHint:(NSString *)text {   // why the game cannot start, centered over the black screen
    /* r111 (01-7): inset fijo de 40 en ventana de menos de 80 pt daba
     * un marco de ancho/alto negativo. */
    UIView *hintView = self.view; CGRect hintBounds = hintView.bounds;   /* r168 (01-6): self.view.bounds tres veces y self.view al anadir */
    /* r191 (01-10): con bounds NaN el marco de la etiqueta
     * salia NaN y el aviso no se veia; marco cero hasta que
     * el autoresizing lo recoloca con bounds sanos. */
    if (!isfinite(hintBounds.origin.x) || !isfinite(hintBounds.origin.y) ||
        !isfinite(hintBounds.size.width) || !isfinite(hintBounds.size.height) ||
        hintBounds.size.width < 0 || hintBounds.size.height < 0) hintBounds = CGRectZero;   /* r192 (01-10): tamano negativo finito daba marco negativo/invisible */
    CGFloat ix = fmin(40, fmax(0, hintBounds.size.width / 4)), iy = fmin(40, fmax(0, hintBounds.size.height / 4));
    UILabel *lb = [[UILabel alloc] initWithFrame:CGRectInset(hintBounds, ix, iy)];
    lb.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    lb.numberOfLines = 0; lb.textAlignment = NSTextAlignmentCenter; lb.textColor = UIColor.whiteColor;
    /* r275 (01-4): el aviso de arranque era la unica
     * etiqueta del front con fuente fija (17 por
     * defecto); con Dynamic Type grande no crecia,
     * como los overlays de r240. Mismo tope que el
     * aviso de handoff. */
    lb.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:[UIFont systemFontOfSize:17] maximumPointSize:34 compatibleWithTraitCollection:[UITraitCollection traitCollectionWithPreferredContentSizeCategory:UIApplication.sharedApplication.preferredContentSizeCategory]];
    lb.text = text; [hintView addSubview:lb];   /* r168 (01-6) */
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
#if __has_include(<UIKit/UIHingeInteraction.h>)
    if (@available(iOS 27.1, *)) {
        __weak DmRootVC *weakSelf = self;
        [self.view addInteraction:[[UIHingeInteraction alloc] initWithUpdateHandler:^(UIHingeInteraction *interaction, UIHingeInteractionUpdate *update) {
            [weakSelf hingeChanged:update.hinge];
        }]];
    }
#endif
    front_ios_power_watch();
    front_ios_notify_setup();
    if (!front_ios_boot_ok()) {   // No game files: show a hint and do not start the host
        const char *why = front_ios_boot_message();
        /* r106 (01-1): %s lee en la codificacion del sistema, no UTF-8
         * (acentos garabateados, como el apodo de front_user_select_ios). */
        [self showHint:why ? [NSString stringWithFormat:@"Archivos del juego no utilizables.\n%@", [NSString stringWithUTF8String:why] ?: @""] : @"Archivos del juego no encontrados.\nPon la carpeta RomFS en Documentos de esta app como \"romfs\" (app Archivos) y reinicia."]; return;
    }
    front_ios_audio_watch();
#if defined(__IPHONE_27_0)   // compiled only with an SDK that has the scene accessory API
    if (@available(iOS 27.0, *)) {   // iOS 27 offers a TV scene only to a registered scene accessory, no longer from the Info.plist entry alone (that path stays for iOS 26)
        UISceneConfiguration *c = [[UISceneConfiguration alloc] initWithName:@"TV" sessionRole:UIWindowSceneSessionRoleExternalDisplayNonInteractive];
        c.delegateClass = NSClassFromString(@"DmTVSceneDelegate");
        self.tv = [self registerSceneAccessory:[UISceneAccessory externalNonInteractiveSceneAccessoryWithConfiguration:c]];
    }
#endif
}
#if __has_include(<UIKit/UIHingeInteraction.h>)
- (void)hingeChanged:(UIHinge *)hinge API_AVAILABLE(ios(27.1)) {
    NSInteger status = hinge ? hinge.status : UIHingeStatusUnknown;
    /* r157 (01-4): el handler avisa por movimiento de la bisagra y
     * con el mismo status se reasignaba partiallyOpen y se pedia
     * constraints+layout por aviso; el layout solo lee status/
     * partiallyOpen (el angulo solo va al log al cambiar). */
    NSInteger cur = self.hingeStatus;   /* r169 (01-4): hingeStatus pedido en la salida temprana y otra vez al decidir el log */
    BOOL partial = status == UIHingeStatusPartiallyOpen;   /* r183 (01-7): la comparacion se hacia en la salida temprana y otra vez al asignar, por aviso de bisagra */
    if (cur == status && self.partiallyOpen == partial) return;
    if (cur != status) {
        self.hingeStatus = status;
        LOG("front end: Duo hinge status %ld, angle %.3f", (long)status, hinge.angle);
    }
    self.partiallyOpen = partial;   /* r183 (01-7) */
    UIView *view = self.view;   /* r169 (01-4): self.view dos veces al pedir constraints y layout */
    [view setNeedsUpdateConstraints];
    [view setNeedsLayout];
}
#endif
// The game view, the pad and the frame-rate counter are made once the launcher has set the switches they read (DM_SHOW_FPS, DM_METAL_HUD); the host's loading began at app launch (main.m)
- (void)startGame {
    /* r239 (01-6): con la vista ya creada, volver aqui es el
     * reintento de un front_ios_boot que no pudo crear el hilo
     * del host (estado ERROR comprometido): front_ios_boot ya
     * se guarda con g_hilo_lanzado/boot_ok, asi que con el juego
     * en marcha esto no hace nada. Antes la guarda volvia sin
     * reintentar y el reseteo de g_hilo_lanzado era inalcanzable. */
    if (self.game) { front_ios_boot(); return; }
    if (self.startFailed) return;   /* r109 (01-9) */
    /* r110 (01-3): el chequeo de dispositivo va antes de LAN/cloud/
     * cuenta: rechazado, el descubrimiento LAN seguia vivo aunque el
     * juego nunca arrancara. front_hud_env sigue antes del chequeo. */
    if (front_hud_env()) LOG("[RED] front end: DM_METAL_HUD could not be put in the MTL_HUD environment");   /* r193 (01-2) */
    const char *dev = front_ios_device_check();
    if (dev) { self.startFailed = YES; dm_session_events_end_boot_failed();   /* r109 (01-9) */ [self showHint:[NSString stringWithFormat:@"Este dispositivo no es compatible.\n%@", [NSString stringWithUTF8String:dev] ?: @""]]; return; }   // the host does not start; r106 (01-1) UTF-8, no %s
    const char *net = getenv("DM_NETWORK");
    /* r125 (01-1): "lan " / " lan" (env.txt editado) no casaba el
     * strcmp exacto y el LAN no arrancaba en silencio, y la basura
     * tampoco se registraba. Recortar y normalizar en el entorno
     * (lan_discovery.m relee DM_NETWORK con el mismo strcmp);
     * solo-espacios es no puesto, como en front_env_01. */
    if (net && strnlen(net, 257) > 256) {   /* r145 (01-6): copia/setenv de un valor enorme para acabar en no-lan */
        LOG("[RED] front end: DM_NETWORK is not lan/online; network stays off"); net = NULL;
    }
    int net_lan = 0;   /* r167 (01-2): strcmp(net, "lan") en el aviso y otra vez al arrancar el LAN */
    if (net) {
        const char *n0 = net;
        while (*net == ' ' || *net == '\t' || *net == '\r' || *net == '\n') net++;   /* r143 (01-3) */
        size_t ntotal = strlen(net), nl = ntotal;   /* r163 (01-2): strlen(net) otra vez en la condicion (idem DM_USER) */
        while (nl && (net[nl - 1] == ' ' || net[nl - 1] == '\t' || net[nl - 1] == '\r' || net[nl - 1] == '\n')) nl--;
        if (!nl) net = NULL;
        /* r191 (01-1): si malloc/setenv fallaban, net quedaba con
         * la cola de espacios y un " lan " valido se registraba
         * como basura sin arrancar LAN. El valor ya esta acotado
         * a 256: recorte en pila y juicio por el recorte local;
         * el setenv sigue normalizando para lan_discovery.m. */
        char net_trim[257];
        if (net != n0 || nl != ntotal) {
            memcpy(net_trim, net, nl); net_trim[nl] = 0;
            /* r192 (01-8): si el setenv fallaba, el juicio local
             * decia lan y se llamaba a discovery, pero
             * lan_discovery.m relee DM_NETWORK sin recortar y
             * su strcmp no casaba: LAN no arrancaba en silencio.
             * Sin normalizar el entorno, red apagada y dicho. */
            if (setenv("DM_NETWORK", net_trim, 1)) {
                LOG("[RED] front end: DM_NETWORK could not be trimmed in the environment; network stays off");
                net = NULL;
            } else net = net_trim;
        }
        if (net) { net_lan = !strcmp(net, "lan");
            if (!net_lan && strcmp(net, "online"))
                LOG("[RED] front end: DM_NETWORK=%s is not lan/online; network stays off", env_log(net)); }
    }
    if (net_lan) {
        dm_lan_apply_saved_peers();
        dm_lan_discovery_start();   // A prompt still on screen does not hold the game or clear the player's choice.
    }
    dm_cloud_saves_env();   // DM_SAVE_SYNC from the launcher's Cloud saves pick, before the game's first save mount reads it (CloudSaves.m, save_sync.h)
    /* r120 (01-8): DM_USER vacio (env.txt) contaba como puesto: la
     * cuenta guardada no se aplicaba y hle_account.c recibia "". */
    /* r121 (01-9): DM_USER con espacios (o solo espacios) contaba
     * como puesto tras r120 (01-8): ni cuenta guardada ni UID valido. */
    const char *dm_user = getenv("DM_USER");
    /* r145 (01-6): idem; un DM_USER enorme no es el UID de 32 hex
     * que lee hle_account.c, y recortarlo copiaba/setenv-eaba
     * megabytes. Queda puesto (la cuenta guardada no se aplica) y
     * el lector lo rechaza como antes. */
    if (dm_user && strnlen(dm_user, 257) <= 256) {
        const char *u0 = dm_user;
        while (*dm_user == ' ' || *dm_user == '\t' || *dm_user == '\r' || *dm_user == '\n') dm_user++;   /* r143 (01-3) */
        size_t utotal = strlen(dm_user), ul = utotal;   /* r163 (01-2) */
        while (ul && (dm_user[ul - 1] == ' ' || dm_user[ul - 1] == '\t' || dm_user[ul - 1] == '\r' || dm_user[ul - 1] == '\n')) ul--;
        if (!ul) dm_user = NULL;
        /* r191 (01-2): gemelo de DM_NETWORK: si malloc/setenv
         * fallaban, dm_user seguia puesto (la cuenta guardada no
         * se aplicaba) pero el entorno quedaba sin recortar para
         * hle_account.c. Recorte en pila (acotado a 256); si el
         * setenv falla se registra y dm_user pasa a no puesto,
         * para que la cuenta guardada si se aplique. */
        else if (dm_user != u0 || ul != utotal) {
            char user_trim[257];
            memcpy(user_trim, dm_user, ul); user_trim[ul] = 0;
            if (setenv("DM_USER", user_trim, 1)) {
                LOG("[RED] front end: DM_USER could not be trimmed in the environment; using the saved account");
                dm_user = NULL;
            }
        }
    }
    if (!dm_user) {   // saved account.user applies on DM_LAUNCHER=0 / multi-program launches too
        NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:@"account.user"];
        int slot = saved ? dm_account_parse_user_env(saved.UTF8String) : -1;
        /* r109 (01-1): slot 0 quedaba excluido y DM_USER numerico no
         * lo entiende hle_account.c, que espera el UID de 32 hex de
         * DM_USERS; se traduce el slot a la entrada correspondiente
         * de DM_USERS (sin DM_USERS el unico usuario ya es el
         * primero y no hace falta fijar nada). */
        const char *users = getenv("DM_USERS");
        if (slot >= 0 && users) {
            const char *e = users;
            /* r146 (01-2): una lista artesanal de megabytes sin
             * comas (o con el resto enorme) se recorria entera al
             * arrancar; ninguna entrada legitima (UID:nombre) pasa
             * de 4096, y el UID solo necesita sus 33 primeros. */
            for (int i = 0; i < slot && e; i++) {
                const char *comma = memchr(e, ',', strnlen(e, 4097));
                e = comma ? comma + 1 : NULL;
            }
            /* r110 (01-6): sin validar hex, un DM_USERS malformado
             * ponia un DM_USER que hle_account.c no parsea. */
            int uid_ok = e && strnlen(e, 33) == 33 && e[32] == ':';
            for (int i = 0; uid_ok && i < 32; i++)
                uid_ok = (e[i] >= '0' && e[i] <= '9') || (e[i] >= 'a' && e[i] <= 'f') || (e[i] >= 'A' && e[i] <= 'F');
            /* r194 (01-6): slot guardado y DM_USERS presente pero
             * sin traduccion (slot fuera de la lista, entrada que
             * pasa la cota de coma, UID no 32 hex): la cuenta
             * guardada no se aplicaba sin rastro; solo el fallo de
             * setenv registraba (r192 (01-9)). */
            if (!uid_ok)
                LOG("[RED] front end: saved account slot %d not in DM_USERS; the first account will be used", slot);
            else {
                char uid[33]; memcpy(uid, e, 32); uid[32] = 0;
                /* r192 (01-9): si el setenv fallaba, la cuenta
                 * guardada no se aplicaba y no quedaba rastro. */
                if (setenv("DM_USER", uid, 1))   /* r120 (01-8): sobrescribir el vacio */
                    LOG("[RED] front end: saved account could not be put in DM_USER; the first account will be used");
            }
        }
    }
    dm_rotation_set(NULL);   // the launcher's pick (Play put it in the environment), a saved one with DM_LAUNCHER=0, or an env file's
    const char *custom = getenv("DM_VIEWPORT_CUSTOM");
    self.customPicture = front_env_01("DM_VIEWPORT_CUSTOM", custom, 0);   /* r121 (01-8) */
    self.pictureScale = picture_number("DM_VIEWPORT_SCALE", getenv("DM_VIEWPORT_SCALE"), 1);
    self.pictureX = picture_number("DM_VIEWPORT_X", getenv("DM_VIEWPORT_X"), 0);
    self.pictureY = picture_number("DM_VIEWPORT_Y", getenv("DM_VIEWPORT_Y"), 0);
    __auto_type rootView = self.view; CGRect rootBounds = rootView.bounds;   /* r166 (01-1): self.view/bounds pedidos en cada paso del arranque */
    rootView.window.traitOverrides.preferredContentSizeCategory = UIContentSizeCategorySmall;   // UIKit draws the in-game menu (GameMenu.swift) in this window: it keeps one compact text size over the game, whatever the system's text size
    __auto_type game = [[DmGameView alloc] initWithFrame:rootBounds]; self.game = game;   /* r171 (01-5): self.game pedido al anadir y para la capa */
    dm_prewarm_upload_schedule();
    [rootView addSubview:game];   /* r171 (01-5) */
    g_layer = (CAMetalLayer *)game.layer;   /* r171 (01-5) */
    atomic_store_explicit(&g_hdr_layer_ready, 1, memory_order_release);   /* r151 (01-3); r219 (01-1) */
    hdr_apply_want();   /* r107 (01-6): HDR pedido antes de existir la capa se reaplica al crearla */
    front_progress_layer_ready();   /* r115 (01-5): idem el progreso de preparacion sin hook */
    if (front_env_01("DM_METAL_HUD", getenv("DM_METAL_HUD"), 0)) {   /* r121 (01-8) */ g_layer.developerHUDProperties = @{@"mode": @"default"}; LOG("front end: Metal performance HUD on (DM_METAL_HUD)"); }   // Apple's HUD over the game: frame rate, frame and GPU time, memory
    else if (front_ios_hud_enabled_from_saved_choice()) g_layer.developerHUDProperties = @{@"mode": @"disabled"};   // the launcher switched off a HUD enabled by the saved choice
    dm_haptics_apple_init();
    dm_haptics_set_enabled(front_env_01("DM_RUMBLE", getenv("DM_RUMBLE"), 1)); /* r290 (07-1): reaplicar por partida, como ganancia/minimo */
    __auto_type pad = dm_gamepad_view(rootBounds); self.pad = pad;   /* r166 (01-1); r171 (01-5): self.pad pedido tres veces */
    pad.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;   /* r171 (01-5) */
    [rootView addSubview:pad];   /* r171 (01-5) */
    const char *fps = getenv("DM_SHOW_FPS");
    [self showFPS:front_env_01("DM_SHOW_FPS", fps, [[NSBundle.mainBundle objectForInfoDictionaryKey:@"DMShowFPS"] boolValue])];   /* r121 (01-8) */
    [rootView setNeedsLayout]; [rootView layoutIfNeeded];   /* r166 (01-1) */
    UIApplication.sharedApplication.idleTimerDisabled = YES;
    tv_attach();   // a TV connected while the launcher showed
    const char *mute = getenv("DM_AUDIO_MUTE");
    if (mute) dm_audio_mute_set(front_env_01("DM_AUDIO_MUTE", mute, 0));   /* r121 (01-8) */
    dm_setting_pending_apply();   /* r108 (01-7): ajustes vivos pedidos antes de existir el juego, tras los del entorno */
    front_ios_boot();
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    UIView *view = self.view; DmGameView *game = self.game;   /* r175 (01-9): self.view/self.game/self.pad/self.fps pedidos en cada paso de cada layout */
    CGRect b = view.bounds; if (!game) return;
    CGRect division = CGRectNull;   // an iPhone Duo's fold, as UIKit reports it (iOS 27.1)
    /* r148 (01-2): la linea de log se formateaba entera en cada
     * layout (regiones incluidas) para descartarla si no cambiaba;
     * durante un resize animado eso es churn por frame en main.
     * Firma barata de las entradas del log; solo si cambia se
     * formatea (las regiones se re-consultan entonces, una vez). */
    uint64_t logSig = 1469598103934665603ull;
    #define LOG_SIG(v) do { uint64_t x_ = (uint64_t)(v); logSig = (logSig ^ x_) * 1099511628211ull; } while (0)
    #define LOG_SIG_F(f) do { double d_ = (double)(f); uint64_t x_; memcpy(&x_, &d_, sizeof x_); LOG_SIG(x_); } while (0)
    #define LOG_SIG_R(r) do { LOG_SIG_F((r).origin.x); LOG_SIG_F((r).origin.y); LOG_SIG_F((r).size.width); LOG_SIG_F((r).size.height); } while (0)
    /* r151 (01-8): las regiones se consultaban otra vez abajo si
     * cambiaba la firma del log; se guardan las de esta pasada
     * (mas de 16: se re-consulta, como antes). */
    CGRect regionFrames[16]; BOOL regionActive[16]; int nRegions = 0, regionsOverflow = 0;
#if __has_include(<UIKit/UIHingeInteraction.h>)
    if (@available(iOS 27.1, *)) {
        for (UIViewReservedRegion *region in [view reservedRegionsOfKind:UIViewReservedRegionKind.divisionRegionKind options:UIViewReservedRegionQueryOptionsIncludeInactive]) {   /* r175 (01-9) */
            /* r164 (01-5): frame/isActive se pedian tres veces por
             * region y hingeStatus/partiallyOpen cinco por layout. */
            CGRect rf = region.frame; BOOL ra = region.isActive;
            LOG_SIG_R(rf); LOG_SIG(ra);
            if (nRegions < 16) { regionFrames[nRegions] = rf; regionActive[nRegions] = ra; nRegions++; }
            else regionsOverflow = 1;
            CGRect candidate = dm_horizontal_division(b, rf);
            if (CGRectIsNull(division) && !CGRectIsNull(candidate)) division = candidate;
        }
    }
#endif
    NSInteger hingeStatus = self.hingeStatus; BOOL partiallyOpen = self.partiallyOpen;   /* r164 (01-5) */
    BOOL duoPortrait = b.size.height > b.size.width && (hingeStatus != 0 || !CGRectIsNull(division));
    UIEdgeInsets gameInsets = dm_game_safe_insets(b, view.safeAreaInsets, duoPortrait);   /* r175 (01-9) */
    BOOL onTV = game.superview != view;   // the TV's view lays the picture out; the phone is all pad
    DmLayout layout = onTV ? dm_layout_pad_only(b) : dm_layout(b, gameInsets, partiallyOpen, division, g_picture_aspect);
    if (!onTV && self.customPicture)
        layout = dm_layout_custom_picture(layout, b, self.pictureScale, self.pictureX, self.pictureY);
    /* r176 (01-8): layout.separated/customPicture/game/controls
     * releidos en la firma del log, en la linea y en el contador,
     * por layout; el layout ya no cambia en esta pasada. */
    BOOL separated = layout.separated, customPicture = layout.customPicture;
    CGRect gameRect = layout.game, controlsRect = layout.controls;
    if (!onTV && !CGRectEqualToRect(game.frame, gameRect)) game.frame = gameRect;   /* r175 (01-9) */   /* r150 (01-3): mismo marco en cada layout */
    web_box_layout();   /* r116 (01-1): retrato/viewport/aspecto: la pagina va sobre la imagen, no sobre la ventana */
    prog_layout();   /* r119 (01-8): en el telefono solo se recolocaba al llegar un aviso o pasar a la TV; girar o estrechar la ventana con el progreso puesto dejaba la caja donde estaba */
    layout.topSafeOnly = duoPortrait;
    LOG_SIG(onTV); LOG_SIG(separated); LOG_SIG(customPicture);   /* r176 (01-8) */
    LOG_SIG((uint64_t)hingeStatus); LOG_SIG(partiallyOpen);   /* r164 (01-5) */
    LOG_SIG_R(gameRect); LOG_SIG_R(controlsRect);
    static uint64_t lastLogSig; static BOOL haveLogSig;
    if (!haveLogSig || logSig != lastLogSig) {
        haveLogSig = YES; lastLogSig = logSig;
        NSMutableArray<NSString *> *regionLog = [NSMutableArray array];
        for (int i = 0; i < nRegions; i++)   /* r151 (01-8): las de la primera pasada */
            [regionLog addObject:[NSString stringWithFormat:@"%@ active=%d", NSStringFromCGRect(regionFrames[i]), regionActive[i]]];
#if __has_include(<UIKit/UIHingeInteraction.h>)
        if (regionsOverflow && @available(iOS 27.1, *)) {
            [regionLog removeAllObjects];
            for (UIViewReservedRegion *region in [view reservedRegionsOfKind:UIViewReservedRegionKind.divisionRegionKind options:UIViewReservedRegionQueryOptionsIncludeInactive])   /* r175 (01-9) */
                [regionLog addObject:[NSString stringWithFormat:@"%@ active=%d", NSStringFromCGRect(region.frame), region.isActive]];
        }
#endif
        NSString *line = [NSString stringWithFormat:@"%@, hinge %ld%s, divisions %@, picture %@, controls %@", onTV ? @"pad only (picture on the TV)" : separated ? @"split" : customPicture ? @"overlay, Custom" : @"overlay",   /* r176 (01-8) */
                          (long)hingeStatus, partiallyOpen ? " (half open)" : "", regionLog, NSStringFromCGRect(gameRect), NSStringFromCGRect(controlsRect)];   /* r164 (01-5); r176 (01-8) */
        if (![line isEqualToString:self.layoutLog]) { self.layoutLog = line; LOG("front end: layout %s", line.UTF8String); }
    }
    #undef LOG_SIG_R
    #undef LOG_SIG_F
    #undef LOG_SIG
    UIView *pad = self.pad;   /* r175 (01-9) */
    if (!CGRectEqualToRect(pad.frame, b)) pad.frame = b;   /* r150 (01-3) */
    dm_gamepad_arrange(pad, layout);
    UILabel *fps = self.fps;   /* r175 (01-9) */
    if (fps) {   // the top row's free stretch: right of DmGamepad.m's L3 key (102 + 17 of its units from the safe edge), level with − / + (22 units down); u is its unit
        CGRect s = CGRectIntersection(controlsRect, UIEdgeInsetsInsetRect(b, gameInsets));   /* r176 (01-8) */
        /* r111 (01-8, sospecha): interseccion nula (insets que se comen
         * la ventana estrecha) tiene origen infinito y el marco del
         * contador salia infinito; se cae a los controles sin inset. */
        if (CGRectIsNull(s) || CGRectIsEmpty(s)) s = controlsRect;   /* r176 (01-8) */
        CGFloat sminx = CGRectGetMinX(s), sminy = CGRectGetMinY(s), smaxx = CGRectGetMaxX(s), smaxy = CGRectGetMaxY(s);   /* r169 (01-5): bordes de s pedidos dos/tres veces por layout y tamano otra vez en el marco */
        CGFloat sw = s.size.width, sh = s.size.height;   /* r169 (01-5) */
        CGFloat u = separated ? MIN(MIN(sh / 430.0, sw / 700.0), 1.3) : MIN(b.size.height / 430.0, 1.3);   /* r176 (01-8) */
        /* r113 (01-3): en ventana estrecha x+130u+64 salia de los controles. */
        CGFloat fx = fmin(floor(sminx + 130 * u), fmax(sminx, smaxx - 64));
        /* r114 (01-1): con u<0.5 el marco salia por encima de los controles (gemelo del x de r113). */
        CGFloat fy = fmin(floor(sminy + 22 * u - 11), fmax(sminy, smaxy - 22));
        CGRect fpsFrame = CGRectMake(fx, fmax(sminy, fy), fmin(64, fmax(0, sw)), fmin(22, fmax(0, sh)));
        if (!CGRectEqualToRect(fps.frame, fpsFrame)) fps.frame = fpsFrame;   /* r175 (01-9) */   /* r150 (01-3) */
    }
}
static NSTimer *g_fps_timer;   /* r110 (01-4): apagar el contador para su timer */
- (void)showFPS:(BOOL)on {   // the frame-rate counter: DM_SHOW_FPS at Play, then the in-game menu
    __auto_type fps = self.fps;   /* r170 (01-6): self.fps/self.view pedidos en cada rama y al fijar hidden */
    if (on && !fps) { fps = front_ios_fps_label(); self.fps = fps; __auto_type view = self.view; [view addSubview:fps]; [view setNeedsLayout]; }   // above the pad, which hides while a controller is connected
    if (!on && fps) { [g_fps_timer invalidate]; g_fps_timer = nil; [fps removeFromSuperview]; self.fps = nil; fps = nil; }   /* r110 (01-4): oculto, el timer seguia despertando cada segundo */
    fps.hidden = !on;   /* r170 (01-6): nil al apagar, como self.fps */
}
- (void)viewDidAppear:(BOOL)a {
    [super viewDidAppear:a];
    int boot_ok = front_ios_boot_ok();   /* r183 (01-3): pedido en la alerta y otra vez en la guarda de lanzamiento, por aparicion */
    if (!boot_ok) {   /* r107 (01-9) */ // a slim build whose game file image is missing or another version (main.m)
        const char *why = front_ios_boot_message();   /* r170 (01-7): el mensaje se pedia en la condicion y otra vez para la alerta */
        if (why && !self.presentedViewController && !self.bootAlertShown) {
            /* r106 (01-1): @(cstr) con UTF-8 invalido lanza (r105 01-4). */
            UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Archivos del juego" message:[NSString stringWithUTF8String:why] ?: @"" preferredStyle:UIAlertControllerStyleAlert];
            [a addAction:[UIAlertAction actionWithTitle:@"Aceptar" style:UIAlertActionStyleDefault handler:nil]];
            self.bootAlertShown = YES;   /* r107 (01-9): no re-presentar en cada viewDidAppear */
            [self presentViewController:a animated:YES completion:nil];
        }
    }
    /* r239 (01-6): ya lanzado y boot_ok puede ser el reintento
     * tras no crear el hilo del host: startGame con vista solo
     * rellama a front_ios_boot (guardado); sin eso, cerrar y
     * reabrir la ventana no reintentaba nunca. */
    if (self.launched) { if (boot_ok) [self startGame]; return; }
    if (!boot_ok) return;   /* r183 (01-3) */
    self.launched = YES; g_root = self;
    if (!dm_show_launcher((__bridge void *)self, launcher_done)) [self startGame];   // the settings screen first (Launcher.swift), when the app has one
    front_ios_notify_ask();
}
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }   // Edge gestures need two swipes, to avoid accidental exits
- (BOOL)prefersStatusBarHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return dm_rotation_vc_mask(); }
@end
UIViewController *front_ios_root(void) {
    /* Uno solo, cacheado: cada llamada creaba un VC nuevo y solo el
     * que llegaba a viewDidAppear quedaba en g_root; pedirlo dos
     * veces (Swift al presentar, p. ej.) dejaba dos raíces y el
     * juego arrancaba en la que no se veía. Y en el hilo principal:
     * crear un VC fuera de main es UB de UIKit. */
    static DmRootVC *root; static _Atomic int root_ready;   /* r158 (01-8): fuera de main, dispatch_sync en cada llamada aunque la raiz ya existiera y nunca cambia; root es strong estatico y ready se publica tras crearla */
    if (atomic_load_explicit(&root_ready, memory_order_acquire)) return root;
    if ([NSThread isMainThread]) {
        if (!root) { root = [DmRootVC new]; atomic_store_explicit(&root_ready, 1, memory_order_release); }
        return root;
    }
    __block UIViewController *r = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{ r = front_ios_root(); });
    return r;
}

// Rotation (DM_ROTATION; DmRotation.h, DmLayout.h dm_rotation_mask). The phone's Info.plist lists portrait and the two landscapes (r131 (01-3): not only landscapes; the Duo's inner display follows its bounds) and the iPad's
// all four; the app delegate (main.m) answers with this, which replaces that list, so portrait can be chosen on a phone too while auto keeps each device's list
UIInterfaceOrientationMask dm_rotation_vc_mask(void) { return dm_rotation_mask(getenv("DM_ROTATION"), UIInterfaceOrientationMaskAll); }
static UIInterfaceOrientationMask plist_orientations(void) {
    /* r147 (01-5): la lista del Info.plist se recorria en cada
     * pregunta de UIKit; es del bundle y no cambia en el proceso,
     * se cachea la mascara una vez. */
    static UIInterfaceOrientationMask cached;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
    NSArray *list = nil; NSBundle *bundle = NSBundle.mainBundle;   /* r185 (01-6): mainBundle e isKindOfClass:NSArray pedidos dos veces al cachear la mascara */
    if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad) list = [bundle objectForInfoDictionaryKey:@"UISupportedInterfaceOrientations~ipad"];
    BOOL list_is_array = [list isKindOfClass:NSArray.class];
    if (!list_is_array) { list = [bundle objectForInfoDictionaryKey:@"UISupportedInterfaceOrientations"]; list_is_array = [list isKindOfClass:NSArray.class]; }
    UIInterfaceOrientationMask m = 0;
    if (list_is_array) for (id o in list) {
        if ([o isEqual:@"UIInterfaceOrientationPortrait"]) m |= UIInterfaceOrientationMaskPortrait;
        else if ([o isEqual:@"UIInterfaceOrientationPortraitUpsideDown"]) m |= UIInterfaceOrientationMaskPortraitUpsideDown;
        else if ([o isEqual:@"UIInterfaceOrientationLandscapeLeft"]) m |= UIInterfaceOrientationMaskLandscapeLeft;
        else if ([o isEqual:@"UIInterfaceOrientationLandscapeRight"]) m |= UIInterfaceOrientationMaskLandscapeRight;
    }
    cached = m ? m : UIInterfaceOrientationMaskAll;
    });
    return cached;
}
UIInterfaceOrientationMask front_ios_app_orientations(void) { return dm_rotation_mask(getenv("DM_ROTATION"), plist_orientations()); }
void dm_rotation_set(const char *value) {
    /* r125 (01-6): un valor con espacios (" portrait", env.txt o
     * ajuste guardado) se rechazaba como basura y el DM_ROTATION
     * del entorno con espacios lo leia dm_rotation_mask como auto
     * en silencio; recortar el valor y normalizar el entorno,
     * como DM_USER/DM_NETWORK. Solo-espacios es no puesto. */
    char valor_recortado[16]; size_t vl = 0;   /* r180 (01-1): largo recortado para el trio de abajo */
    /* r145 (01-7): un valor/env enorme se escaneaba entero y se
     * copiaba a NSString retenido para deduplicar el log. */
    if (value && strnlen(value, 257) > 256) {
        /* r155 (01-7): valor enorme o basura repetido por la via
         * viva logueaba por llamada, sin la cota de los demas
         * ajustes; primeras 8 de cada clase. */
        static _Atomic int said_huge;   /* r161 (01-3): fetch_add eterno, cargar primero (huge/bad) */
        if (atomic_load_explicit(&said_huge, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_huge, 1, memory_order_relaxed) < 8)
            LOG("[RED] front end: DM_ROTATION=%s is not auto/landscape/portrait; keeping %s", env_log(value), env_log(getenv("DM_ROTATION") ?: "auto"));
        value = NULL;
    }
    if (value) {
        while (*value == ' ' || *value == '\t' || *value == '\r' || *value == '\n') value++;   /* r143 (01-3) */
        vl = strlen(value);
        while (vl && (value[vl - 1] == ' ' || value[vl - 1] == '\t' || value[vl - 1] == '\r' || value[vl - 1] == '\n')) vl--;
        if (!vl) value = NULL;
        else if (vl < sizeof valor_recortado) {
            memcpy(valor_recortado, value, vl); valor_recortado[vl] = 0; value = valor_recortado;
        }
    } else {
        const char *e = getenv("DM_ROTATION");
        if (e && strnlen(e, 257) > 256) {   /* r145 (01-7): ni escaneo ni copia retenida; dm_rotation_mask ya lo lee auto */
            static int was_huge;
            if (!was_huge) { was_huge = 1; LOG("[RED] front end: DM_ROTATION=%s is not auto/landscape/portrait; using auto", env_log(e)); }
            e = NULL;
        }
        if (e) {
            const char *e0 = e;
            /* r164 (01-7): strlen(e) otra vez en la condicion de
             * normalizar y el trio auto/landscape/portrait dos
             * veces sobre el mismo valor ya copiado. */
            size_t etotal = strlen(e);
            while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') { e++; etotal--; }   /* r143 (01-3) */
            size_t el = etotal;
            while (el && (e[el - 1] == ' ' || e[el - 1] == '\t' || e[el - 1] == '\r' || e[el - 1] == '\n')) el--;
            if (!el) { if (unsetenv("DM_ROTATION")) LOG("[RED] front end: DM_ROTATION could not be cleared in the environment"); }   /* r193 (01-1): sin mirar, el valor solo-espacios seguia puesto */
            else if (el >= sizeof valor_recortado ||
                     (memcpy(valor_recortado, e, el), valor_recortado[el] = 0,
                      !((el == 4 && !memcmp(valor_recortado, "auto", 4)) || (el == 9 && !memcmp(valor_recortado, "landscape", 9)) || (el == 8 && !memcmp(valor_recortado, "portrait", 8))))) {   /* r180 (01-1): el ya es el largo exacto; strcmp reescaneaba el trio */
                /* r157 (01-8): NSString nuevo por llamada solo para
                 * deduplicar; e ya viene acotado a 256 arriba. */
                static char was_invalid[257]; static int was_invalid_valid;
                if (!was_invalid_valid || strcmp(was_invalid, e)) {
                    was_invalid_valid = 1; strlcpy(was_invalid, e, sizeof was_invalid);
                    LOG("[RED] front end: DM_ROTATION=%s is not auto/landscape/portrait; using auto", env_log(e));
                }
            }
            else if (e != e0 || el != etotal) {   /* r164 (01-7): valor_recortado ya es el valor y ya paso el trio de arriba */
                if (setenv("DM_ROTATION", valor_recortado, 1)) LOG("[RED] front end: DM_ROTATION could not be trimmed in the environment");   /* r193 (01-1) */
            }
        }
    }
    /* r123 (01-4): un valor basura ("vertical", "") se guardaba en el
     * entorno y dm_rotation_mask lo leia como auto en silencio,
     * contestando dm_setting_live que si se aplico. Solo los tres
     * valores del ajuste (DmLayout.h); lo demas se registra y no
     * pisa el valor vigente. */
    if (value && !((vl == 4 && !memcmp(value, "auto", 4)) || (vl == 9 && !memcmp(value, "landscape", 9)) || (vl == 8 && !memcmp(value, "portrait", 8)))) {   /* r180 (01-1): idem con vl; un vl >= 16 no casa ningun largo, como el strcmp sobre el resto sin recortar */
        static _Atomic int said_bad;   /* r155 (01-7) */
        if (atomic_load_explicit(&said_bad, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_bad, 1, memory_order_relaxed) < 8)
            LOG("[RED] front end: DM_ROTATION=%s is not auto/landscape/portrait; keeping %s", env_log(value), env_log(getenv("DM_ROTATION") ?: "auto"));
        value = NULL;
    }
    /* r193 (01-1): si el setenv fallaba, dm_setting_live contestaba
     * aplicado y la mascara/log seguian con el valor viejo sin rastro. */
    if (value && setenv("DM_ROTATION", value, 1)) LOG("[RED] front end: DM_ROTATION=%s could not be put in the environment; keeping %s", env_log(value), env_log(getenv("DM_ROTATION") ?: "auto"));
    const char *now = getenv("DM_ROTATION"); if (!now || !*now) now = "auto";
    /* r145 (01-7): la clave de dedup copiaba/ retenia el env entero */
    /* r157 (01-8): idem; la clave larga sigue siendo "<largo>"
     * (r114 (01-3)) sin materializar NSString por llamada. */
    static char was[65]; static int was_valid, was_long;
    int now_long = strnlen(now, 65) > 64;
    if (!was_valid || was_long != now_long || (!now_long && strcmp(was, now))) {
        was_valid = 1; was_long = now_long; if (!now_long) strlcpy(was, now, sizeof was);
        LOG("front end: rotation %s (DM_ROTATION)", env_log(now));   /* r125 (01-6): now crudo al log */
    }
    UIInterfaceOrientationMask m = dm_rotation_mask(now, plist_orientations());   /* r183 (01-2): app&vc con el mismo env: si el valor manda, ambas mascaras son esa; si es auto, vc es All y queda la del plist. Una mascara y sin re-getenv */
    for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
        if (![sc isKindOfClass:UIWindowScene.class] || ![sc.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) continue;   // not a TV's
        UIWindowScene *ws = (UIWindowScene *)sc;
        for (UIWindow *w in ws.windows) for (UIViewController *vc = w.rootViewController; vc; vc = vc.presentedViewController) [vc setNeedsUpdateOfSupportedInterfaceOrientations];
        // UIKit turns a window whose orientation the new mask leaves out only when asked: a lock chosen while upright turns the screen at once
        if (m && !(m & (1u << ws.effectiveGeometry.interfaceOrientation))) {
            /* r107 (01-8): now apunta a getenv; un setenv posterior podia
             * liberar la cadena antes de que el bloque asincrono la leyera. */
            NSString *now_s = now_long ? @"<largo>" : ([NSString stringWithUTF8String:now] ?: @"");   /* r157 (01-8): solo si hay que pedir el giro */
            [ws requestGeometryUpdateWithPreferences:[[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:m] errorHandler:^(NSError *e) {
                LOG("front end: rotation %s: the window did not turn (%s)", now_s.UTF8String, e.localizedDescription.UTF8String ?: ""); }];   /* r226 (01-3): UTF8String nulo (surrogate solitario) a %s, como r201 en gfx */
        }
    }
}

// A TV (cable or AirPlay): iOS gives the app the TV as a scene of its own instead of mirroring the phone. The game's view moves there, 16:9 fills the TV, and the game is
// docked as a Switch on its dock (1080p, the operation mode change notification); the phone keeps the pad. Unplugging puts the view back and the mode the game had before
@interface DmTVVC : UIViewController
@end
@implementation DmTVVC
- (void)viewDidLoad { [super viewDidLoad]; self.view.backgroundColor = UIColor.blackColor; }
- (void)viewDidLayoutSubviews { [super viewDidLayoutSubviews];
    /* r117 (01-5): se ponia el marco aspect-fit a TODAS las subvistas
     * (caja web, progreso, toast con constraints, handoff, destello):
     * el toast peleaba con sus constraints y el handoff dejaba de
     * cubrir la ventana. Solo la vista del juego sigue el aspecto; el
     * resto se recoloca por su camino (prog/web) o sus constraints. */
    UIView *root_view = self.view;   /* r180 (01-3): self.view pedido para bounds y otra vez para subviews en cada layout de la TV */
    CGRect root_bounds = root_view.bounds;   /* r165 (01-9): bounds y el aspect-fit por subvista del juego */
    CGRect want = dm_aspect_fit(root_bounds, g_picture_aspect);
    for (UIView *v in root_view.subviews) if ([v isKindOfClass:DmGameView.class]) {   /* r150 (01-3): idem en la TV */
        if (!CGRectEqualToRect(v.frame, want)) v.frame = want;
    }
    prog_layout(); web_box_layout(); }   /* r112 (01-3); r116 (01-1) */
@end
static UIWindow *g_tv; static int g_tv_mode_was = -1;
static NSMutableArray<UIWindow *> *g_tv_windows;   /* r108 (01-5): escenas externas conectadas, la ultima manda */
static void tv_attach(void) {
    DmGameView *v = g_root.game;
    UIView *tv_view = g_tv ? g_tv.rootViewController.view : nil;   /* r165 (01-9): rootViewController.view tres veces */
    if (!g_tv || !v || v.superview == tv_view) return;
    // at most 1080p: the game renders 1080p docked, and a 4K drawable only adds an upscale and a 4K stream (an AirPlay TV showed black, the GPU went from 15 to 60 ms a frame).
    // Taken from the picture, not the screen, so a display of another shape still gets the full 1920 pixels across the picture (DmGameView layoutSubviews applies it)
    v.maxPixelWidth = 1920;
    [tv_view addSubview:v]; [tv_view setNeedsLayout]; [g_root.view setNeedsLayout];   // the phone's pad takes the whole screen; r165 (01-9)
    front_web_reattach();   /* r111 (01-1): la caja web abierta quedaba en la jerarquia anterior (telefono u otra TV) */
    front_progress_reattach();   /* r112 (01-2) */
    status_toast_reattach();   /* r115 (01-1) */
    handoff_reattach();   /* r116 (01-10) */
    CGRect tv_bounds = g_tv.bounds;   /* r165 (01-9): bounds tres veces (aspect y log) */
    CGRect f = dm_aspect_fit(tv_bounds, g_picture_aspect); CGFloat scale = MIN(g_tv.windowScene.screen.nativeScale, 1920.0 / MAX(f.size.width, 1));
    if (g_tv_mode_was < 0) g_tv_mode_was = dm_opmode();
    dm_set_opmode(1); dm_gamepad_opmode_changed();
    LOG("front end: TV connected (%.0fx%.0f points), the picture moves there at %.0fx%.0f, console mode", tv_bounds.size.width, tv_bounds.size.height, f.size.width * scale, f.size.height * scale);
}
static void tv_detach(void) {
    DmGameView *v = g_root.game; g_tv = nil; v.maxPixelWidth = 0;
    __auto_type root_view = v ? g_root.view : nil;   /* r170 (01-10): g_root.view pedido tres veces al devolver la vista; sin v no se pide, como antes */
    if (v && v.superview != root_view) { [root_view insertSubview:v atIndex:0]; [root_view setNeedsLayout]; front_web_reattach(); }   /* r111 (01-1); r170 (01-10) */
    front_progress_reattach();   /* r112 (01-2): aunque la vista ya estuviera en el telefono */
    status_toast_reattach();   /* r115 (01-1) */
    handoff_reattach();   /* r116 (01-10) */
    if (g_tv_mode_was >= 0) { dm_set_opmode(g_tv_mode_was); g_tv_mode_was = -1; dm_gamepad_opmode_changed(); }
    LOG("front end: TV disconnected, the picture is back on the phone");
}
void front_picture_shape(int w, int h) {   // front.h: the views take the presented picture's shape (a sized vi::CreateLayer's) instead of 16:9
    if (w <= 0 || h <= 0) return;
    /* r108 (01-6): un bloque por llamada encolaba sin cota si el guest
     * avisaba cada frame con main ocupado; se guarda la ultima forma
     * pedida (empaquetada, pareja consistente) y se coalesce con
     * pending, como front_edr_poll. */
    static _Atomic uint64_t want; static _Atomic int pending;
    /* r151 (01-1): la misma forma avisada por frame encolaba un
     * bloque en main por llamada (pending solo coalesce con main
     * ocupado) para descartarla al llegar. Forma aplicada atomica
     * (16:9 al arrancar, como g_picture_aspect): misma razon y sin
     * bloque en vuelo, no se encola nada. Con bloque en vuelo se
     * actualiza want igual, para que aplique esta ultima. */
    static _Atomic uint64_t applied = (16ull << 32) | 9u;
    uint64_t packed = ((uint64_t)(uint32_t)w << 32) | (uint32_t)h;
    /* r156 (01-10): atomic_store por aviso aunque want ya valiera
     * eso (aviso por frame); solo almacenar si cambia. */
    if (atomic_load(&want) != packed) atomic_store(&want, packed);
    int pend = atomic_load(&pending);   /* r182 (01-1): pending cargado dos veces por aviso; con pend=1 el bloque en vuelo aun no limpio pending y leera want ya guardado */
    if (!pend) {
        uint64_t ap = atomic_load(&applied);
        if ((uint64_t)(uint32_t)w * (uint32_t)ap == (uint64_t)(uint32_t)h * (uint32_t)(ap >> 32)) return;
    }
    /* r157 (01-1): exchange (RMW) por aviso aunque ya hubiera un
     * bloque en vuelo; cargar primero: si pending vale 1 el bloque
     * aun no lo limpio y leera want ya almacenado (want se guarda
     * antes de cargar), asi que salir no pierde el aviso. */
    if (pend || atomic_exchange(&pending, 1)) return;   /* r182 (01-1): si otro hilo pone pending entre la carga y el exchange, este devuelve 1 y se sale igual */
    dispatch_async(dispatch_get_main_queue(), ^{
        atomic_store(&pending, 0);
        /* r152 (01-1): regresion de r151 (01-1): el bloque ya leyo
         * want (4:3) y aun no puso applied; un aviso nuevo con la
         * razon de applied (32:18 tras 16:9) salia por el atajo de
         * arriba sin encolar y el bloque dejaba 4:3 para siempre si
         * no llegaba otro aviso. Releer want tras aplicar y repetir
         * hasta que se estabilice (tope y reencolado si el guest
         * sigue cambiando la forma en otro hilo). */
        uint64_t v = 0;
        for (int iter = 0; iter < 8; iter++) {
            v = atomic_load(&want); int ww = (int)(v >> 32), hh = (int)(v & 0xffffffffu);
            CGFloat a = (CGFloat)ww / hh;
            atomic_store(&applied, v);
            if (a != g_picture_aspect) {
                g_picture_aspect = a; LOG("front end: picture shape %dx%d, the game's view follows it", ww, hh);
                [g_root.view setNeedsLayout]; if (g_tv) [g_tv.rootViewController.view setNeedsLayout];
            }
            if (atomic_load(&want) == v) return;
        }
        v = atomic_load(&want);
        front_picture_shape((int)(v >> 32), (int)(v & 0xffffffffu));
    });
}

// The settings the in-game menu offers (GameMenu.swift, from the gamepad's menu button), each taking effect while the game runs; the launcher's other settings need the next start.
// value NULL: only whether env is one of them; otherwise apply it (GameMenu.swift has saved it and put it in the environment). Console mode changes as on a Switch put in or taken out of its
// dock (the operation mode change notification); while a TV shows the picture the game stays docked, and the choice applies when the TV is unplugged
/* r157 (01-3): la clave NSString se asignaba por llamada (fuera de
 * main y sin juego) solo para buscar en el diccionario, y el valor
 * tambien aunque el par ya estuviera puesto (la dedup de r156
 * (01-3) actuaba tras asignar ambos). Claves constantes de la misma
 * lista y comparacion del valor en C antes de materializarlo. */
/* r182 (01-8): las diez claves vivas estaban escritas cuatro veces
 * (claves NSString, nombres C, largos a mano y la cadena de despacho
 * con juego); anadir o renombrar una exigia tocar los cuatro sitios
 * y olvidar uno la aceptaba encolada sin aplicarla nunca. Una sola
 * tabla: cada nombre una vez, la clave NSString y el largo derivados
 * por la macro, y el despacho con juego usa el indice ya resuelto. */
enum { DM_LIVE_VIEWPORT_CUSTOM, DM_LIVE_VIEWPORT_SCALE, DM_LIVE_VIEWPORT_X, DM_LIVE_VIEWPORT_Y,
       DM_LIVE_OPMODE, DM_LIVE_ROTATION, DM_LIVE_SHOW_FPS, DM_LIVE_TOUCH_HAPTICS, DM_LIVE_RUMBLE, DM_LIVE_AUDIO_MUTE };
#define DM_LIVE_KEY(nombre) { nombre, @nombre, sizeof nombre - 1 }
static const struct { const char *nombre; NSString *clave; size_t largo; } dm_live_keys[] = {
    DM_LIVE_KEY("DM_VIEWPORT_CUSTOM"), DM_LIVE_KEY("DM_VIEWPORT_SCALE"), DM_LIVE_KEY("DM_VIEWPORT_X"), DM_LIVE_KEY("DM_VIEWPORT_Y"),
    DM_LIVE_KEY("DM_OPMODE"), DM_LIVE_KEY("DM_ROTATION"), DM_LIVE_KEY("DM_SHOW_FPS"), DM_LIVE_KEY("DM_TOUCH_HAPTICS"),
    DM_LIVE_KEY("DM_RUMBLE"), DM_LIVE_KEY("DM_AUDIO_MUTE"),
};
#undef DM_LIVE_KEY
_Static_assert(DM_LIVE_AUDIO_MUTE + 1 == sizeof dm_live_keys / sizeof *dm_live_keys, "dm_live_keys y su enum se desincronizaron");
static int dm_setting_live_index(const char *env, size_t env_len) {   /* r179 (01-2): el llamante ya midio env acotado; r182 (01-8): indice en la tabla unica, -1 si no es viva */
    for (size_t i = 0; i < sizeof dm_live_keys / sizeof *dm_live_keys; i++)
        if (env_len == dm_live_keys[i].largo && !memcmp(env, dm_live_keys[i].nombre, env_len)) return (int)i;   /* r167 (01-8); r158 (01-7): UTF8String por clave y llamada */
    return -1;
}
static NSMutableDictionary<NSString *, NSString *> *g_setting_pending;   /* main thread; r108 (01-7) */
static NSMutableDictionary<NSString *, NSString *> *g_setting_queued;   /* r189 (01-10): a nivel de archivo para que un valor aplicado en main retire el encolado fuera de main anterior de la misma clave */
static _Atomic int g_setting_queued_pending;
static int g_setting_applying;   /* r189 (01-10): main, aplicando tanda/pendientes; no retirar un encolado mas nuevo */
bool dm_setting_live(const char *env, const char *value) {
    if (!env) return false;
    /* r145 (01-9): un valor enorme se copiaba a NSString y quedaba
     * retenido en pendientes para acabar rechazado por los
     * lectores (0/1, numero <32, rotacion <16). */
    if (value && strnlen(value, 257) > 256) return false;
    size_t env_len = strnlen(env, 65); if (env_len > 64) return false;   /* r168 (01-10): el largo ya medido acota el strcmp de cada clave en el despacho de abajo */
    /* r106 (01-6): todo lo de abajo toca UIKit (g_root, vistas,
     * dm_rotation_set) y la API no declaraba hilo; el panel Swift llama
     * en main, pero un llamante guest fuera de main era UB de UIKit.
     * Con valor se encola copia en main y se contesta si la clave es de
     * las vivas (la misma lista de abajo); sin valor solo se pregunta.
     * r107 (01-1): g_root.game se leia antes del salto a main; fuera de
     * main no se toca g_root: la pregunta se contesta por la lista y,
     * con valor, la comprobacion de game se hace ya en main. */
    if (![NSThread isMainThread]) {
        int idx = dm_setting_live_index(env, env_len);   /* r157 (01-3); r182 (01-8) */
        if (idx < 0) return false;   /* r108 (01-7) */
        NSString *e = dm_live_keys[idx].clave;   /* r182 (01-8) */
        if (!value) return true;
        /* r148 (01-1): un bloque por llamada encolaba sin cota con
         * main ocupado (llamante fuera de main repetido); se coalesce
         * por clave con el ultimo valor, como g_setting_pending, y un
         * solo bloque en vuelo aplica la tanda. */
        int invalido = 0;
        @synchronized ([NSString class]) {
            if (!g_setting_queued) g_setting_queued = [NSMutableDictionary dictionary];
            /* r156 (01-3): el mismo par ya encolado reasignaba el
             * diccionario por llamada. r157 (01-3): ni se crea el
             * NSString del valor si ya es ese. */
            NSString *old = g_setting_queued[e];
            if (!old || strcmp(old.UTF8String, value)) {
                NSString *v = [NSString stringWithUTF8String:value];
                if (!v) invalido = 1;   /* UTF-8 invalido: como antes, false y no se encola */
                else g_setting_queued[e] = v;
            }
        }
        if (invalido) return false;
        /* r159 (01-2): el valor ya quedo en queued bajo el lock y el
         * bloque limpia pending antes de copiar la tanda: si ya hay
         * bloque en vuelo, su copia incluye este valor y el exchange
         * era un RMW por llamada fuera de main. */
        if (atomic_load(&g_setting_queued_pending)) return true;
        if (atomic_exchange(&g_setting_queued_pending, 1)) return true;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSDictionary<NSString *, NSString *> *tanda;
            @synchronized ([NSString class]) {
                atomic_store(&g_setting_queued_pending, 0);
                tanda = [g_setting_queued copy];
                [g_setting_queued removeAllObjects];
            }
            g_setting_applying = 1;
            for (NSString *k in tanda) dm_setting_live(k.UTF8String, tanda[k].UTF8String);
            g_setting_applying = 0;
        });
        return true;
    }
    if (!g_root.game) {   /* r107 (01-1): ya en main; r108 (01-7): sin juego el valor no se pierde ni se contesta distinto segun el hilo */
        int idx = dm_setting_live_index(env, env_len);   /* r157 (01-3); r182 (01-8) */
        if (idx < 0) return false;
        NSString *e = dm_live_keys[idx].clave;   /* r182 (01-8) */
        if (!value) return true;
        if (!g_setting_applying) @synchronized ([NSString class]) { [g_setting_queued removeObjectForKey:e]; }   /* r189 (01-10): este valor en main es posterior al encolado fuera de main; sin retirarlo, el bloque lo reaplicaba encima */
        if (!g_setting_pending) g_setting_pending = [NSMutableDictionary dictionary];
        /* r156 (01-3): idem en pendientes sin juego. r157 (01-3):
         * comparar en C antes de crear el NSString del valor. */
        NSString *old = g_setting_pending[e];
        if (!old || strcmp(old.UTF8String, value)) {
            NSString *v = [NSString stringWithUTF8String:value];
            if (!v) return false;
            g_setting_pending[e] = v;   // el ultimo valor por clave, como el HDR reaplicado en startGame
        }
        return true;
    }
    int idx = dm_setting_live_index(env, env_len);   /* r182 (01-8): resuelto una vez; el despacho ya no re-compara el nombre */
    if (idx < 0) return false;
    if (value && !g_setting_applying) @synchronized ([NSString class]) { [g_setting_queued removeObjectForKey:dm_live_keys[idx].clave]; }   /* r189 (01-10): idem con juego */
    DmRootVC *root = g_root;   /* r185 (01-9): g_root releido en cada rama viewport/showFPS; ya hay juego (arriba), root no es nil */
    if (idx == DM_LIVE_VIEWPORT_CUSTOM)   /* r182 (01-8) */ {
        if (value) { __auto_type want = front_env_01(env, value, 0); if (root.customPicture != want) { root.customPicture = want; [root.view setNeedsLayout]; } }   /* r150 (01-6): mismo valor, sin relayout */   /* r121 (01-8) */
        return true;
    }
    if (idx == DM_LIVE_VIEWPORT_SCALE)   /* r182 (01-8) */ {
        if (value) { __auto_type want = picture_number(env, value, 1); if (root.pictureScale != want) { root.pictureScale = want; [root.view setNeedsLayout]; } }   /* r150 (01-6): mismo valor, sin relayout */
        return true;
    }
    if (idx == DM_LIVE_VIEWPORT_X)   /* r182 (01-8) */ {
        if (value) { __auto_type want = picture_number(env, value, 0); if (root.pictureX != want) { root.pictureX = want; [root.view setNeedsLayout]; } }   /* r150 (01-6): mismo valor, sin relayout */
        return true;
    }
    if (idx == DM_LIVE_VIEWPORT_Y)   /* r182 (01-8) */ {
        if (value) { __auto_type want = picture_number(env, value, 0); if (root.pictureY != want) { root.pictureY = want; [root.view setNeedsLayout]; } }   /* r150 (01-6): mismo valor, sin relayout */
        return true;
    }
    if (idx == DM_LIVE_OPMODE)   /* r182 (01-8) */ {
        if (!value) return true;
        int m = front_env_01(env, value, 0);   /* r121 (01-8) */
        /* r151 (01-5): el mismo valor repetido reaplicaba y
         * logueaba, como el viewport de r150 (01-6) en otro ajuste. */
        if (g_tv_mode_was >= 0) { if (g_tv_mode_was != m) { g_tv_mode_was = m; LOG("front end: console mode %s once the TV is unplugged (in-game menu)", m ? "docked" : "handheld"); } return true; }
        if (dm_opmode() != m) { dm_set_opmode(m); dm_gamepad_opmode_changed(); LOG("front end: console mode %s (in-game menu)", m ? "docked" : "handheld"); }
        return true;
    }
    if (idx == DM_LIVE_ROTATION)   /* r182 (01-8) */ { if (value) dm_rotation_set(value); return true; }
    /* r152 (01-5): r151 (01-5) atajo opmode/rumble/mute y r150
     * (01-6) el viewport; estos dos reaplicaban el mismo valor en
     * cada aviso (showFPS reasignaba hidden, touch feedback
     * re-despachaba a main). Ultimo aplicado, primera llamada
     * aplica: centinela -1, como rumble/mute. */
    if (idx == DM_LIVE_SHOW_FPS)   /* r182 (01-8) */ { if (value) [root showFPS:front_env_01(env, value, 0)]; return true; }   /* r121 (01-8); r189 (01-4): el dedup estatico quedaba obsoleto cuando startGame reaplicaba DM_SHOW_FPS del entorno sin pasar por aqui y el mismo valor en vivo se descartaba con el contador al contrario; showFPS ya es idempotente */
    if (idx == DM_LIVE_TOUCH_HAPTICS)   /* r182 (01-8) */ { if (value) dm_gamepad_touch_feedback(front_env_01(env, value, 0)); return true; }   /* r121 (01-8); r189 (01-5): idem 01-4, la vista nueva lee DM_TOUCH_HAPTICS al nacer y el dedup descartaba el mismo valor en vivo; el setter coalesce y es idempotente */
    if (idx == DM_LIVE_RUMBLE) { if (value) { int on = front_env_01(env, value, 0); dm_haptics_set_enabled(on); static int rumble_last = -1; if (rumble_last != on) { rumble_last = on; LOG("front end: game rumble %s (in-game menu)", on ? "on" : "off"); } } return true; } /* r290 (07-1): aplicar siempre, log deduplicado */
    if (idx == DM_LIVE_AUDIO_MUTE)   /* r182 (01-8) */ {
        if (value) {
            int m = front_env_01(env, value, 0);   /* r121 (01-8) */
            static int mute_last = -1;   /* r151 (01-5): idem rumble */
            /* r189 (01-7): startGame reaplica DM_AUDIO_MUTE del
             * entorno sin pasar por el dedup y sin avisar a la
             * sesion; el mismo valor en vivo se descartaba con el
             * silencio al contrario. Se aplica y avisa siempre
             * (la sesion ya deduplica sus setters); log deduplicado. */
            dm_audio_mute_set(m);
            if (mute_last != m) { mute_last = m; LOG("front end: sound %s (in-game menu)", m ? "muted" : "unmuted"); }
            front_ios_audio_mute_changed();
        }
        return true;
    }
    return false;
}
static void dm_setting_pending_apply(void) {   /* main thread, en startGame ya con juego; r108 (01-7) */
    if (!g_setting_pending.count) return;
    NSDictionary<NSString *, NSString *> *pending = [g_setting_pending copy];
    [g_setting_pending removeAllObjects];
    g_setting_applying = 1;   /* r189 (01-10): los pendientes son anteriores a un encolado fuera de main posterior */
    for (NSString *e in pending) dm_setting_live(e.UTF8String, pending[e].UTF8String);
    g_setting_applying = 0;
}
@interface DmTVSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (strong, nonatomic) UIWindow *window;
@end
@implementation DmTVSceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)o {
    UIWindowScene *ws = (UIWindowScene *)scene;
    ws.screen.overscanCompensation = UIScreenOverscanCompensationNone;   // fill 16:9 HDMI monitors/TVs edge-to-edge instead of UIKit's default overscan downscale
    __auto_type tvWindow = [[UIWindow alloc] initWithWindowScene:ws];   /* r166 (01-2): self.window pedido cinco veces al conectar la TV */
    self.window = tvWindow;
    tvWindow.rootViewController = [DmTVVC new];
    tvWindow.hidden = NO;   // without a window iOS goes on mirroring the phone; not key, so the phone's window keeps the keyboard
    /* r108 (01-5, sospecha confirmada en codigo): una segunda escena
     * externa robaba g_tv y al desconectarse devolvia la vista al
     * telefono aunque la primera siguiera conectada. Pila de ventanas
     * TV: manda la ultima conectada y al caer se reacopla a la anterior. */
    if (!g_tv_windows) g_tv_windows = [NSMutableArray array];
    [g_tv_windows addObject:tvWindow];   /* r166 (01-2); r182 (01-3): ventana recien creada, no puede estar ya en la pila (contiene objetos vivos retenidos): containsObject era un barrido imposible de acertar */
    g_tv = tvWindow; tv_attach();
}
- (void)sceneDidDisconnect:(UIScene *)s {
    __auto_type tvWindow = self.window;   /* r166 (01-2): idem al desconectar */
    if (!tvWindow) return;   /* r109 (01-5): removeObject:nil lanza; segunda desconexion de la misma escena */
    [g_tv_windows removeObject:tvWindow];
    if (g_tv == tvWindow) {
        if (g_tv_windows.count) { g_tv = g_tv_windows.lastObject; tv_attach(); }   /* r108 (01-5): reacoplar a la TV que sigue */
        else tv_detach();
    }
    self.window = nil;
}
@end
/* r247 (01-5): DmTVSceneDelegate solo se nombraba en el
 * Info.plist (iOS 26) y en un NSClassFromString (iOS 27), sin
 * referencia directa: con DEAD_CODE_STRIPPING la clase podia
 * caer del enlace y la escena TV nacer sin delegado. La
 * referencia directa retenida la mantiene, sin cambiar la
 * escena ni su nombre en el plist. */
__attribute__((used)) static Class dm_tv_delegate_class(void) { return [DmTVSceneDelegate class]; }

// Thermal state and screen brightness for the power and present rows every 300 frames (hle_nvn.c; its weak defaults return -1 on the Mac). thermalState: 0 nominal, 1 fair, 2 serious, 3 critical.
// Brightness is read on the main thread at start and on each change; every change of the thermal state and of Low Power Mode (which lowers the CPU clock) is logged with the time since launch
static _Atomic double g_brightness = -1;
static _Atomic uint64_t g_disp_px;   /* r130 (01-9): nativeBounds de la escena, cacheado en screen_refresh (main); front_display_pixels lo lee de cualquier hilo sin UIScreen.mainScreen (deprecado en iOS 26). r259 (01-2): pareja empaquetada, ver front_display_pixels */
static _Atomic int g_thermal_cache, g_low_power_cache, g_power_watch_on;   /* r158 (01-9): NSProcessInfo por llamada (cada 300 frames y en screen_refresh); con el watch puesto mandan sus notificaciones, sin el se lee en vivo como antes */
static _Atomic uint64_t g_thermal_since_ns;   /* r256 (02-3); r267 (02-1): reloj continuo, el enfriamiento en suspension cuenta para la calma */
/* r259 (01-1): el observer termico corre en el hilo que
 * publica (queue nil) y la resiembra en main: dos
 * thermal_store concurrentes se entrelazaban (since de uno,
 * cache del otro, o el viejo pisando al nuevo) y la pareja
 * since/cache quedaba de dos estados. Un cerrojo para la
 * pareja, en escritura y en lectura. */
static pthread_mutex_t g_thermal_mu = PTHREAD_MUTEX_INITIALIZER;
/* r262 (02-4): la cache ya es atomica y un solo valor no necesita el cerrojo de la pareja (r259 (01-1) protege since+cache al escribir y al leer since); dm_thermal_now llega por present (fstep_tick) y tomaba g_thermal_mu contra el observer termico para leer un int atomico. Quien lee la pareja (thermal_capped) ya relee th tras since (r260 (01-4)). */
int dm_thermal_now(void) { if (!atomic_load(&g_power_watch_on)) return (int)NSProcessInfo.processInfo.thermalState; return atomic_load(&g_thermal_cache); }
uint64_t dm_thermal_since_ns(void) { if (!atomic_load(&g_power_watch_on)) return 0; pthread_mutex_lock(&g_thermal_mu); uint64_t since = atomic_load(&g_thermal_since_ns); pthread_mutex_unlock(&g_thermal_mu); return since; }   /* r256 (02-3): el cap termico cuenta la calma desde el cambio real, tambien si paso sin presents (pausa) */
/* r256 (02-3): el since va antes que la cache: quien lee un
 * estado nuevo ya lee su since nuevo, nunca la calma contada
 * desde el estado anterior. */
static void thermal_store(int th) {
    pthread_mutex_lock(&g_thermal_mu);   /* r259 (01-1) */
    if (atomic_load(&g_thermal_cache) != th || !atomic_load(&g_thermal_since_ns)) {
        atomic_store(&g_thermal_since_ns, clock_gettime_nsec_np(CLOCK_MONOTONIC));   /* r267 (02-1) */
        atomic_store(&g_thermal_cache, th);
    }
    pthread_mutex_unlock(&g_thermal_mu);
}
int dm_low_power_now(void) { return atomic_load(&g_power_watch_on) ? atomic_load(&g_low_power_cache) : NSProcessInfo.processInfo.lowPowerModeEnabled; }   // the frame step does not probe in it (hle_nvn.c fstep_cpu_slowed)
double dm_brightness_now(void) { return g_brightness; }
static void front_ios_power_watch(void) {
    /* r218 (01-3): sin guarda, un segundo viewDidLoad duplicaba
     * los cuatro observers (log térmico/LPM repetido y
     * screen_refresh por aviso y copia). Ya puesto, no se repite. */
    if (atomic_load(&g_power_watch_on)) return;
    /* r130 (01-9): sin UIScreen.mainScreen (deprecado en iOS 26): screen_refresh() al final pone el brillo de la escena; hasta entonces g_brightness queda -1, como el debil de nvn_present.c */
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;   /* r169 (01-10): defaultCenter pedido en los cuatro registros y mainQueue en tres */
    NSOperationQueue *main_q = NSOperationQueue.mainQueue;   /* r169 (01-10) */
    [center addObserverForName:UIScreenBrightnessDidChangeNotification object:nil queue:main_q usingBlock:^(NSNotification *n) { (void)n;
        /* r240 (01-9): arrastrar el brillo avisa muchas veces
         * por frame y cada aviso reescaneaba escenas y releia
         * pantalla/EDR en main; un refresco por vuelta de
         * runloop basta (lee el brillo vigente al correr, como
         * front_edr_poll). Modo/Low Power siguen inmediatos. */
        static _Atomic int brillo_pending;
        if (!atomic_load(&brillo_pending) && !atomic_exchange(&brillo_pending, 1))
            dispatch_async(dispatch_get_main_queue(), ^{ atomic_store(&brillo_pending, 0); screen_refresh(); });
    }];   /* r112 (01-8): la pantalla del juego, no mainScreen */
    NSProcessInfo *info = NSProcessInfo.processInfo;   /* r171 (01-6): processInfo pedido al sembrar y en cada bloque de notificacion */
    int thermal0 = (int)info.thermalState, lpm0 = info.lowPowerModeEnabled;   /* r182 (01-4): locales para sembrar y para la linea inicial, sin releer las caches */
    thermal_store(thermal0);   /* r158 (01-9); r171 (01-6); r256 (02-3) */
    atomic_store(&g_low_power_cache, lpm0);   /* r171 (01-6) */
    atomic_store(&g_power_watch_on, 1);
    [center addObserverForName:NSProcessInfoThermalStateDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        (void)n; int thermal = (int)info.thermalState; thermal_store(thermal);   /* r256 (02-3) */   /* r171 (01-6); r182 (01-4): el log usa el valor que disparo el aviso, sin releer la cache */ LOG("front end: thermal state → %d (%.0f s after launch)", thermal, (now_ns() - g_t0_ns) / 1e9); }];
    [center addObserverForName:NSProcessInfoPowerStateDidChangeNotification object:nil queue:main_q usingBlock:^(NSNotification *n) {
        (void)n; int lpm = info.lowPowerModeEnabled; atomic_store(&g_low_power_cache, lpm);   /* r171 (01-6); r182 (01-4): idem */ LOG("front end: Low Power Mode → %s (%.0f s after launch)", lpm ? "on" : "off", (now_ns() - g_t0_ns) / 1e9); screen_refresh(); }];
    [center addObserverForName:UIScreenModeDidChangeNotification object:nil queue:main_q usingBlock:^(NSNotification *n) { (void)n; screen_refresh(); }];
    /* r241 (01-7): la siembra de arriba va antes de registrar los
     * observers y g_power_watch_on ya manda leer la cache: un
     * cambio termico/Low Power entre la siembra y el registro no
     * avisaba a nadie y la cache quedaba vieja hasta el siguiente
     * cambio (sin sondeo que lo corrija). Con los observers ya
     * puestos, resembrar: un cambio posterior lo actualiza el
     * observer y ya nadie lo pisa. */
    /* r242 (01-2): el observer termico corre en el hilo que
     * publica (queue nil), no en main: un cambio entre leer
     * thermalState y guardar la cache lo pisaba la resiembra
     * con el valor viejo, el mismo hueco que r241 cerraba.
     * Repetir hasta que lo guardado siga siendo lo vigente al
     * releer: un cambio posterior ya lo guarda el observer y
     * nadie lo pisa despues. Low Power avisa en main (este
     * hilo), pero el mismo bucle lo deja igual de cerrado. */
    for (;;) {
        thermal0 = (int)info.thermalState; lpm0 = info.lowPowerModeEnabled;
        thermal_store(thermal0);   /* r256 (02-3) */
        atomic_store(&g_low_power_cache, lpm0);
        if ((int)info.thermalState == thermal0 && info.lowPowerModeEnabled == lpm0) break;
    }
    screen_refresh();
    LOG("front end: thermal state %d, brightness %.2f, Low Power Mode %s, screen %d Hz", thermal0, g_brightness, lpm0 ? "on" : "off", front_screen_max_fps());   /* r182 (01-4) */
}

// Frame-rate counter: the frames put on screen in the last second (nvn_mtl.m counts them for NVN and for the Vulkan layer alike; frames the display link merged away are not counted).
// On when the IPA was built with it (the NSP script's SHOW_FPS / --show-fps → DMShowFPS in Info.plist); DM_SHOW_FPS=0 / 1 (the launcher, Documents/env.txt) overrides that without a rebuild,
// and the in-game menu turns it on and off ([DmRootVC showFPS:])
uint64_t mtl_present_count(void);
/* r240 (r238 02-8): los overlays del front (fps, progreso,
 * aviso, toast) llevaban fuente fija; la ventana fuerza
 * categoria Small para el menu en el juego, asi que se escala
 * con la categoria del sistema (UIApplication), con tope
 * para que el marco fijo de cada overlay no desborde. */
static id front_scaled_font(id base, CGFloat max_pt) {
    __auto_type tc = [UITraitCollection traitCollectionWithPreferredContentSizeCategory:UIApplication.sharedApplication.preferredContentSizeCategory];
    return [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:base maximumPointSize:max_pt compatibleWithTraitCollection:tc];
}
static UILabel *front_ios_fps_label(void) {
    UILabel *l = [UILabel new];
    l.font = front_scaled_font([UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold], 20); l.adjustsFontSizeToFitWidth = YES; l.minimumScaleFactor = 0.7;   /* r240 (r238 02-8) */ l.textColor = UIColor.whiteColor; l.textAlignment = NSTextAlignmentCenter;
    l.backgroundColor = [UIColor colorWithWhite:0 alpha:0.45]; l.layer.cornerRadius = 6; l.layer.masksToBounds = YES; l.userInteractionEnabled = NO;
    l.text = @"-- fps";
    __block uint64_t n0 = mtl_present_count(); __block double t0 = CACurrentMediaTime();
    __block NSString *font_cat = UIApplication.sharedApplication.preferredContentSizeCategory;   /* r241 (01-6) */
    __block long long last_fps = -1;   /* r183 (01-4): snprintf+strcmp cada segundo para el mismo entero; -1 = "-- fps" inicial */
    /* r112 (01-9): en el modo por defecto el timer se paraba durante
     * el scroll/seguimiento de un menu y la lectura saltaba a «--». */
    /* r257 (01-4): asignar sin invalidar dejaba vivo el
     * timer anterior si la etiqueta se recreaba sin pasar
     * por el apagado (vista desmontada): dos timers de 1 s
     * para siempre y el apagado solo paraba el ultimo. */
    [g_fps_timer invalidate]; g_fps_timer = nil;
    g_fps_timer = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {   /* r110 (01-4) */
        (void)t; uint64_t n = mtl_present_count(); double now = CACurrentMediaTime();
        /* r241 (01-6): la fuente escalada de r240 se fijaba al crear
         * la etiqueta, que vive hasta apagar el contador: cambiar el
         * tamano de texto del sistema en partida no la movia (el
         * toast/aviso se recrean, esta no). El timer ya corre 1 vez/s. */
        NSString *cat = UIApplication.sharedApplication.preferredContentSizeCategory;
        if (![cat isEqualToString:font_cat]) { font_cat = cat; l.font = front_scaled_font([UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold], 20); }
        double span = now - t0; double q = span >= 0.001 && span < 1.5 ? (double)(n - n0) / span : -1;
        /* r190 (01-6): si el contador retrocede/envuelve, n-n0
         * envuelve a un cociente enorme y llrint desborda (UB);
         * sin lectura, como en el tramo largo. */
        long long fps = q >= 0 && q <= 100000 ? llrint(q) : -1;   /* r183 (01-4): llrint redondea como %.0f; un tramo largo es el fondo: sin lectura (r109 (01-4)) */
        if (fps != last_fps) { last_fps = fps; l.text = fps < 0 ? @"-- fps" : [NSString stringWithFormat:@"%lld fps", fps]; }
        n0 = n; t0 = now;
    }];
    /* r240 (01-3): sin tolerancia el timer despertaba main
     * cada segundo exacto sin poder coalescer con otro trabajo;
     * la lectura ya divide por el tramo real (span) y su guarda
     * admite hasta 1,5 s, asi que 0,1 s no cambia el numero. */
    g_fps_timer.tolerance = 0.1;
    [NSRunLoop.mainRunLoop addTimer:g_fps_timer forMode:NSRunLoopCommonModes];   /* r112 (01-9) */
    LOG("front end: frame-rate counter on");
    return l;
}

// Progress screen of the prepare step (front.h front_progress): a dark view over the game's view and the pad, the title, a bar and a count, centered; UIKit views, so it draws while the game's thread waits
static UIView *g_prog; static UIView *g_prog_box; static UILabel *g_prog_count; static UIProgressView *g_prog_bar; static UILabel *g_prog_title;   /* r112 (01-2/01-3) */
/* r112 (01-2): la caja va sobre la imagen (la TV si esta alli), como la
 * pagina web de r110/r111; en el telefono-mando no se veia en la TV.
 * r112 (01-3): y se recoloca en cada aviso: creada una vez con el
 * tamano de entonces, al estrechar la ventana quedaba fuera, y sus
 * subvistas fijas (y 48/64) desbordaban una caja baja. */
static void prog_layout(void) {
    if (!g_prog || !g_prog_box) return;
    CGRect progBounds = g_prog.bounds;   /* r179 (01-5): bounds pedido dos veces (ancho y alto) en cada layout/aviso de progreso */
    CGFloat w = progBounds.size.width, h = progBounds.size.height;
    /* r191 (01-7): con w/h NaN el marco de la caja salia NaN
     * (floor((NaN-0)/2)) y la dedup nunca casaba; sin tamano
     * finito no hay nada que recolocar. */
    if (!isfinite(w) || !isfinite(h)) return;
    /* r182 (01-5): los cuatro marcos dependen solo de w/h y de la caja
     * (caja/titulo/barra/cuenta nacen y mueren juntos); con la misma
     * caja y el mismo tamano ya estan puestos. La identidad va en
     * __weak: al quitar el progreso la caja muere y el weak se anula,
     * asi una caja nueva que reutilice la direccion no hereda el
     * atajo con sus marcos a cero. */
    static __weak UIView *layout_box; static CGFloat layout_w, layout_h;
    if (layout_box == g_prog_box && layout_w == w && layout_h == h) return;
    CGFloat box_w = fmin(320, fmax(0, w - 32)), box_h = fmin(96, fmax(0, h - 16));
    /* r150 (01-4): marcos reasignados en cada layout del root/TV y
     * en cada aviso de progreso, tambien sin mover nada. */
    CGRect boxF = CGRectMake(floor((w - box_w) / 2), floor((h - box_h) / 2), box_w, box_h);
    if (!CGRectEqualToRect(g_prog_box.frame, boxF)) g_prog_box.frame = boxF;
    CGRect titleF = CGRectMake(0, fmin(4, box_h / 8), box_w, fmin(30, box_h * 0.35));
    if (!CGRectEqualToRect(g_prog_title.frame, titleF)) g_prog_title.frame = titleF;
    CGFloat bx = fmin(20, box_w / 4);
    CGRect barF = CGRectMake(bx, box_h * 0.5, fmax(0, box_w - 2 * bx), 4);
    if (!CGRectEqualToRect(g_prog_bar.frame, barF)) g_prog_bar.frame = barF;
    CGRect countF = CGRectMake(0, box_h * 0.67, box_w, fmin(22, fmax(0, box_h * 0.33)));
    if (!CGRectEqualToRect(g_prog_count.frame, countF)) g_prog_count.frame = countF;
    layout_box = g_prog_box; layout_w = w; layout_h = h;   /* r182 (01-5) */
}
static void front_progress_reattach(void) {
    if (!g_prog) return;
    UIView *host = g_root.game.superview ?: g_root.view; if (!host) return;
    if (g_prog.superview != host) [host addSubview:g_prog];
    { CGRect hostBounds = host.bounds;   /* r179 (01-6): host.bounds en la comparacion y otra vez al asignar, por reenganche */
      if (!CGRectEqualToRect(g_prog.frame, hostBounds)) g_prog.frame = hostBounds; }   /* r150 (01-4) */
    prog_layout();
}
void (*front_progress_hook)(const char *title, long done, long total);
/* r109 (01-3): un bloque por llamada encolaba sin cota con main
 * ocupado (la preparacion avisa por archivo) y la barra ensenaba
 * estados viejos; se guarda el ultimo estado y se coalesce con
 * pending, como front_edr_poll. */
static NSString *g_prog_want_title; static long g_prog_want_done, g_prog_want_total; static int g_prog_pending;
static int g_prog_deferred;   /* main thread; r115 (01-5): ultimo estado sin capa ni hook, a mostrar al crearla */
static _Atomic int g_prog_applied_valid;   /* r152 (01-2): el estado de want ya esta puesto (o diferido, o quitado) */
void front_progress(const char *title, long done, long total) {
    /* r115 (01-5, sospecha confirmada en codigo): la guarda !g_layer
     * tragaba el aviso tambien con hook, contra el contrato de front.h
     * (hook puesto antes de arrancar recibe cada llamada; la capa solo
     * existe desde startGame y el host carga desde el lanzamiento).
     * Con hook se le entrega igual; sin hook se coalesce el ultimo
     * estado y front_progress_layer_ready lo muestra al crear la capa. */
    /* r147 (01-3): un titulo enorme se convertia, retenia y
     * maquetaba entero (y el hook lo reconvertia); texto_acotado
     * como los textos de alerta de r146. NULL sigue siendo la
     * senal de quitar e invalido sigue dando vacio, no NULL. */
    /* r152 (01-2): el mismo aviso repetido reconvertia el titulo
     * (texto_acotado) y encolaba un bloque en main por llamada
     * para no cambiar nada (pending solo coalesce con main
     * ocupado), como la forma/HDR de r151. Titulo cacheado por
     * sus bytes (prefijo de 4096 si es mas largo: texto_acotado
     * solo mira eso) y mismo estado ya aplicado sin hook: no se
     * encola. Con hook se entrega cada llamada, como manda el
     * contrato de r115 (01-5). */
    NSString *tt = nil;
    void (*hook)(const char *, long, long) = front_progress_hook;   /* r219 (01-3): una sola lectura por llamada */
    @synchronized ([DmRootVC class]) {
        if (title) {
            static char raw[4096]; static size_t raw_len; static int raw_long, raw_valid;
            static NSString *raw_tt;
            size_t n = strnlen(title, 4097);
            int lng = n > 4096;
            size_t keep = lng ? 4096 : n;
            if (raw_valid && raw_long == lng && raw_len == keep && !memcmp(raw, title, keep)) tt = raw_tt;
            else {
                tt = texto_acotado(title, 4096);
                memcpy(raw, title, keep); raw_len = keep; raw_long = lng; raw_valid = 1; raw_tt = tt;
            }
        }
        if (!hook && atomic_load(&g_prog_applied_valid) && !g_prog_pending
            && tt == g_prog_want_title && done == g_prog_want_done && total == g_prog_want_total) return;
        g_prog_want_title = tt; g_prog_want_done = done; g_prog_want_total = total;
        if (hook) {
            /* r219 (01-3): el pending coalescia tambien con hook:
             * con main ocupado, los valores intermedios se perdian
             * y el hook solo recibia el ultimo, contra el contrato
             * de front.h (cada llamada). Con hook, un bloque por
             * llamada con sus valores capturados, en orden FIFO de
             * la cola principal; la coalescencia queda para la
             * pantalla propia. */
            dispatch_async(dispatch_get_main_queue(), ^{ hook(tt.UTF8String, done, total); });
            return;
        }
        if (g_prog_pending) return;
        g_prog_pending = 1;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        static BOOL prog_foco_puesto;   /* r275 (01-3) */
        NSString *tt; long done, total;
        @synchronized ([DmRootVC class]) {
            tt = g_prog_want_title; done = g_prog_want_done; total = g_prog_want_total;
            g_prog_pending = 0;
        }
        atomic_store(&g_prog_applied_valid, 0);   /* r152 (01-2): hasta que este bloque lo deje puesto */
        void (*hook)(const char *, long, long) = front_progress_hook;
        if (hook) { hook(tt.UTF8String, done, total); return; }   // the host app draws it (front.h); r115 (01-5): tambien sin capa
        if (!tt) { g_prog_deferred = 0; prog_foco_puesto = NO; [g_prog removeFromSuperview]; g_prog = nil; g_prog_box = nil; g_prog_title = nil; g_prog_bar = nil; g_prog_count = nil; atomic_store(&g_prog_applied_valid, 1); return; }   /* r112 (01-2); r115 (01-5): quitar cancela lo diferido */
        if (!g_layer) { g_prog_deferred = 1; atomic_store(&g_prog_applied_valid, 1); return; }   /* r115 (01-5): sin capa no se pinta sobre el launcher */
        g_prog_deferred = 0;
        if (!g_prog) {
            UIView *root = g_root.game.superview ?: g_root.view; if (!root) return;   /* r112 (01-2): sobre la imagen, no en el mando */
            g_prog = [[UIView alloc] initWithFrame:root.bounds]; g_prog.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            g_prog.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.94];
            /* r275 (01-3): la caja de preparacion tapa el
             * juego entero pero VoiceOver seguia
             * recorriendo lo de debajo y el foco no
             * entraba en ella; modal como los menus
             * Swift (r268) y foco a su titulo al nacer. */
            g_prog.accessibilityViewIsModal = YES;
            g_prog_box = [[UIView alloc] initWithFrame:CGRectZero];
            g_prog_title = [[UILabel alloc] initWithFrame:CGRectZero]; g_prog_title.textAlignment = NSTextAlignmentCenter; g_prog_title.textColor = UIColor.whiteColor;
            g_prog_title.font = front_scaled_font([UIFont systemFontOfSize:20 weight:UIFontWeightSemibold], 28);   /* r240 (r238 02-8) */
            g_prog_bar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
            g_prog_count = [[UILabel alloc] initWithFrame:CGRectZero]; g_prog_count.textAlignment = NSTextAlignmentCenter;
            g_prog_count.textColor = [UIColor colorWithWhite:0.72 alpha:1]; g_prog_count.font = front_scaled_font([UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightRegular], 20);   /* r240 (r238 02-8) */
            [g_prog_box addSubview:g_prog_title]; [g_prog_box addSubview:g_prog_bar]; [g_prog_box addSubview:g_prog_count]; [g_prog addSubview:g_prog_box];
            [root addSubview:g_prog];
        }
        front_progress_reattach();   /* r112 (01-2/01-3): anfitrion y tamano de ahora, no los de la creacion */
        /* r241 (01-6): idem la fuente escalada de r240, fijada al
         * crear la caja: si la categoria del sistema cambia durante
         * la preparacion, reaplicar en el siguiente aviso. */
        { static NSString *prog_cat; NSString *cat = UIApplication.sharedApplication.preferredContentSizeCategory;
          if (![cat isEqualToString:prog_cat]) { prog_cat = cat;
              g_prog_title.font = front_scaled_font([UIFont systemFontOfSize:20 weight:UIFontWeightSemibold], 28);
              g_prog_count.font = front_scaled_font([UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightRegular], 20); } }
        /* r150 (01-5): avisos repetidos con el mismo estado
         * reasignaban textos y barra (relayout de etiquetas) en main. */
        if (![g_prog_title.text isEqualToString:tt]) g_prog_title.text = tt;
        /* r275 (01-3): solo al nacer la caja (la marca
         * se apaga al quitarla); anunciar cada aviso
         * robaba el foco durante toda la preparacion. */
        if (!prog_foco_puesto) { prog_foco_puesto = YES;
            UIAccessibilityPostNotification(UIAccessibilityScreenChangedNotification, g_prog_title); }
        /* r106 (01-8): done negativo o mayor que total dejaba la barra
         * fuera de 0..1 (UIProgressView lo recorta en silencio en unas
         * versiones y lo pinta raro en otras); la cuenta se ensena tal cual. */
        float prog = total > 0 ? fminf(1, fmaxf(0, (float)done / (float)total)) : 0;
        if (g_prog_bar.progress != prog) g_prog_bar.progress = prog;   /* r150 (01-5) */
        /* r149 (01-3): localizedStringFromNumber crea un
         * NSNumberFormatter por llamada (dos por aviso, en main,
         * durante toda la preparacion); uno reutilizado, recreado
         * solo si cambia el locale. Solo main, como este bloque. */
        NSString *loc = NSLocale.currentLocale.localeIdentifier;
        /* r151 (01-4): r150 (01-5) no reasignaba el texto, pero lo
         * formateaba entero (formateador, dos NSNumber y la cadena)
         * en cada aviso repetido con el mismo done/total. */
        static long count_done, count_total; static NSString *count_loc;
        NSString *curText = g_prog_count.text;   /* r171 (01-7): g_prog_count.text leido en la condicion y otra vez al comparar */
        if (!curText || count_done != done || count_total != total || ![count_loc isEqualToString:loc]) {   /* r171 (01-7) */
            count_done = done; count_total = total; count_loc = loc;
            /* r180 (01-2): el formateador se comprobaba/recreaba en
             * cada aviso aunque la cuenta no cambiara y no hubiera
             * que formatear; solo al formatear (loc ya manda en la
             * condicion de arriba, asi que un cambio de locale
             * sigue entrando aqui). */
            static NSNumberFormatter *count_fmt; static NSString *count_fmt_locale;
            if (!count_fmt || ![count_fmt_locale isEqualToString:loc]) {
                count_fmt = [NSNumberFormatter new]; count_fmt.numberStyle = NSNumberFormatterDecimalStyle; count_fmt.locale = [NSLocale localeWithLocaleIdentifier:@"es_ES"]; /* r225 (01-3): sin fijar, con el iPhone en ingles el conteo salia «1,234 de 5,678» en medio de la UI en espanol, como las fechas/tamanos ya fijados a es_ES */
                count_fmt_locale = loc;
            }
            NSString *countText = [NSString stringWithFormat:@"%@ de %@", [count_fmt stringFromNumber:@(done)],
                                 [count_fmt stringFromNumber:@(total)]];
            if (![curText isEqualToString:countText]) g_prog_count.text = countText;   /* r150 (01-5); r171 (01-7) */
        }
        atomic_store(&g_prog_applied_valid, 1);   /* r152 (01-2) */
    });
}
static void front_progress_layer_ready(void) {   /* r115 (01-5): startGame, ya con capa */
    if (!g_prog_deferred) return;
    /* Bajo el mismo cerrojo que guarda el estado (recursivo): un aviso
     * nuevo entre la foto y la repeticion no queda tapado por ella. */
    @synchronized ([DmRootVC class]) {
        NSString *tt = g_prog_want_title; long done = g_prog_want_done, total = g_prog_want_total;
        g_prog_deferred = 0;
        atomic_store(&g_prog_applied_valid, 0);   /* r152 (01-2): diferido no es mostrado; la repeticion no debe saltarse */
        if (tt) front_progress(tt.UTF8String, done, total);
    }
}
void *front_metal_layer(void) { return atomic_load_explicit(&g_hdr_layer_ready, memory_order_acquire) ? (__bridge void *)g_layer : NULL; }   /* r219 (01-1) */
int front_display_pixels(int *w, int *h) {   // the screen in pixels, landscape (nativeBounds is portrait); any thread: the scene's nativeBounds cached by screen_refresh (r130 (01-9): UIScreen.mainScreen is deprecated in iOS 26, and the window scene is main-thread only)
    if (!w || !h) return 0;   /* r105 (01-8) */
    /* r259 (01-2): w/h eran dos atomicos sueltos: un lector
     * entre los dos stores de screen_refresh (cambio de
     * pantalla/TV) recibia el ancho nuevo con el alto viejo,
     * un tamano que ninguna pantalla tuvo. Una sola palabra. */
    uint64_t px = atomic_load_explicit(&g_disp_px, memory_order_relaxed);
    int a = (int)(px >> 32), c = (int)(px & 0xffffffffu);
    if (a <= 0 || c <= 0) return 0;
    *w = a > c ? a : c; *h = a > c ? c : a; return 1;
}
// The highest frame rate of the screen the game is shown on (front.h), which the 120 fps path needs at 120: hle_nvn.c high_cap_tick caps at 60 on a screen below 120 Hz,
// and the display link follows it (nvn_mtl.m link_range, link_sync). Read on the main thread, as the Mac front end does (front_mac.m screen_refresh), whenever it can change:
// at launch, when the game view moves to a window (the phone's, or a TV's: its own rate, as the picture is there) or lays out (an iPad window moved to another display),
// when the screen's mode changes and when Low Power Mode is turned on or off. Low Power Mode holds a ProMotion screen at 60 Hz, so the rate is 60 then, whatever
// maximumFramesPerSecond says. Before the game view has a window: the app's own scene (UIScreen.mainScreen is deprecated in iOS 26). 0 until read
static _Atomic int g_screen_hz;
int front_screen_max_fps(void) { return atomic_load_explicit(&g_screen_hz, memory_order_relaxed); }
static void hdr_screen_for(UIScreen *s);
static void screen_refresh(void) {
    UIWindowScene *ws = (g_root.game ?: g_root.view).window.windowScene;
    if (!ws) for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
        if ([s isKindOfClass:UIWindowScene.class] && [s.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) { ws = (UIWindowScene *)s; break; }
    /* r157 (01-2): stores atomicos por refresco (brillo/modo/Low
     * Power avisan seguido) aunque el valor ya fuera ese. */
    UIScreen *screen = ws ? ws.screen : nil;   /* r165 (01-8): ws.screen cuatro veces por refresco */
    if (ws) { hdr_screen_for(screen); double br = screen.brightness; if (isfinite(br) && atomic_load(&g_brightness) != br) atomic_store(&g_brightness, br); CGRect nb = screen.nativeBounds;   /* r144 (01-4): brillo NaN/inf pisaba el conocido */
        /* r142 (01-2): una escena transitoria con nativeBounds a
         * cero pisaba el tamano ya conocido y front_display_pixels
         * devolvia 0 hasta el siguiente refresco, mientras el Hz
         * de abajo si se conserva si no se puede leer. Solo se
         * guarda un tamano positivo. */
        CGFloat nbW = nb.size.width, nbH = nb.size.height;   /* r166 (01-10): width/height pedidos cuatro veces por refresco */
        if (nbW > 0 && nbH > 0 && nbW <= INT_MAX && nbH <= INT_MAX) { uint64_t px = ((uint64_t)(uint32_t)nbW << 32) | (uint32_t)nbH; if (atomic_load_explicit(&g_disp_px, memory_order_relaxed) != px) atomic_store_explicit(&g_disp_px, px, memory_order_relaxed); } }   /* r157 (01-2); r259 (01-2): pareja en un store */   /* r130 (01-9); r144 (01-4): cast a int de un lado enorme era UB */   /* r112 (01-8): con TV se leia el brillo del telefono */
    NSInteger max_hz = ws ? screen.maximumFramesPerSecond : 0;   /* r144 (01-4): idem el cast de Hz; r165 (01-8) */
    int hz = max_hz > INT_MAX ? INT_MAX : (int)max_hz;
    if (hz <= 0) return;   // no screen yet: keep what was read; r179 (01-4): dm_low_power_now se pedia antes de esta salida y se tiraba sin pantalla
    int lpm = dm_low_power_now();   /* r179 (01-4) */
    if (lpm && hz > 60) hz = 60;
    int was = atomic_load_explicit(&g_screen_hz, memory_order_relaxed);   /* r157 (01-2): exchange por refresco aunque el Hz no cambiara */
    int hz_changed = was != hz;   /* r185 (01-7): was != hz en el store y otra vez en el log por refresco */
    if (hz_changed) atomic_store_explicit(&g_screen_hz, hz, memory_order_relaxed);
    if (was && hz_changed) LOG("front end: screen %d Hz → %d Hz%s", was, hz, lpm ? " (Low Power Mode)" : "");
}
// HDR output (front.h front_layer_hdr, front_edr_poll; nvn_mtl.m, HDR output). The layer the present asks for, applied on the main thread: as in front_mac.m, each layer labelled with the
// colours its values are in, never left to the system's default: SDR is BGRA8Unorm in kCGColorSpaceSRGB (DmGameView sets it); HDR is RGBA16Float with extended range content and
// no EDR metadata in kCGColorSpaceExtendedLinearSRGB, for both HDR routes (the present writes linear BT.709 values for a PQ window too, and its colours outside BT.709 as negative
// values); leaving HDR sets kCGColorSpaceSRGB again, never NULL. The headroom of the screen the game view is on (the phone's, or a TV's) goes to the present on screen refresh (including before boot,
// so a game querying HDR once at startup sees EDR) and every 32 presents while HDR is on: UIScreen's potentialEDRHeadroom and currentEDRHeadroom (iOS 16), which UIKit reads on the main thread and posts no notification for
void mtl_present_edr(float potential, float live);   // nvn_mtl.h
static _Atomic int g_hdr_want;   // the mode the present asked for (front.h): 0 SDR, 1 HDR
static int g_hdr_mode;   // main thread: the mode the layer has
static _Atomic int g_hdr_applied = -1;   /* r151 (01-3): modo ya puesto en la capa, legible fuera de main. r242 (01-1): -1 hasta la primera aplicacion que aterriza (la SDR del init de DmGameView puede fallar al crear el espacio y startGame la reaplica aqui) */
/* r152 (01-7): el poll de cada 32 presents reenviaba el mismo
 * headroom al present en cada llamada mientras HDR estuviera
 * puesto. Ultimo enviado; hdr_apply_want lo invalida al cambiar
 * de modo, por si el present rehace su copia al cambiar la capa. */
static float g_edr_last_potential, g_edr_last_live; static int g_edr_last_valid;
static void hdr_screen_for(UIScreen *s) {   // main thread: the screen's headroom to the present
    if (!s) return;
    float potential = (float)s.potentialEDRHeadroom, live = (float)s.currentEDRHeadroom;
    /* r190 (01-4): un headroom NaN/infinito se reenviaba al
     * present y el NaN nunca casaba en la dedup de r152 (01-7),
     * asi que cada poll lo reenviaba. Se conserva el ultimo
     * valido, como el brillo en screen_refresh. */
    if (!isfinite(potential) || !isfinite(live) || potential < 0 || live < 0) return;   /* r191 (01-5): un headroom finito negativo tambien se reenviaba y quedaba en la dedup */
    if (g_edr_last_valid && potential == g_edr_last_potential && live == g_edr_last_live) return;
    g_edr_last_valid = 1; g_edr_last_potential = potential; g_edr_last_live = live;
    mtl_present_edr(potential, live);
}
static void hdr_screen(void) { hdr_screen_for((g_root.game ?: g_root.view).window.windowScene.screen); }
static void hdr_apply_want(void) {   /* main thread; r107 (01-6) */
    int m = atomic_load(&g_hdr_want);   /* r183 (01-9): carga atomica explicita, como el resto del frente */
    if (!g_layer) return;
    if (m == g_hdr_mode && atomic_load(&g_hdr_applied) == m) return;   /* r151 (01-3) */
    /* r242 (01-1): applied/mode se ponian antes de aplicar y
     * front_hdr_layer_apply puede no aplicar nada (sin espacio
     * de color): la capa quedaba en el modo viejo, el log decia
     * el nuevo y la dedup de front_layer_hdr no reintentaba
     * nunca. Solo se comprometen si la aplicacion aterriza; si
     * no, el siguiente aviso (o startGame) lo reintenta. */
    static int hdr_fail_said;
    if (!front_hdr_layer_apply(g_layer, m)) {
        if (!hdr_fail_said) { hdr_fail_said = 1; LOG("[RED] front end: the %s layer could not be applied (no colour space); keeping the previous layer and retrying on the next notice", m ? "HDR" : "SDR"); }
        return;
    }
    hdr_fail_said = 0;
    g_hdr_mode = m;
    atomic_store(&g_hdr_applied, m);
    g_edr_last_valid = 0;   /* r152 (01-7): capa nueva, reenviar el headroom aunque no cambie */
    char b[96];
    LOG("front end: %s, in %s", m ? "HDR layer (RGBA16Float, extended linear)" : "SDR layer (BGRA8Unorm)", front_hdr_space_name(g_layer.colorspace, b, sizeof b));
    hdr_screen();
}
void front_layer_hdr(int mode) {
    /* Sin el retorno temprano por «mismo modo»: si el primer aviso llegó
     * antes de existir la capa, el bloque async salía sin aplicar y
     * ningún aviso posterior con el mismo modo lo reintentaba (HDR
     * pedido y nunca puesto). El bloque ya descarta si está aplicado.
     * r107 (01-6): y si el aviso fue unico antes del arranque,
     * startGame reaplica g_hdr_want al fijar g_layer. */
    /* r123 (01-5): el contrato es 0/1 (front.h); un modo 2/-1 se
     * guardaba tal cual, hdr_apply_want lo trataba como HDR y el log
     * decia HDR sin decir que el valor no era el pedido. */
    static _Atomic int hdr_bad_said; static _Atomic int hdr_bad_mode;
    if (mode != 0 && mode != 1) {   /* r150 (01-8): un modo invalido por frame logueaba por frame */
        /* r160 (01-1): el mismo modo invalido por frame hacia un
         * RMW aunque ya estuviera dicho; cargar primero. */
        if ((!atomic_load(&hdr_bad_said) && !atomic_exchange(&hdr_bad_said, 1)) || atomic_load(&hdr_bad_mode) != mode) {
            atomic_store(&hdr_bad_mode, mode);
            LOG("[RED] front end: HDR mode %d is not 0/1; reading it as %s", mode, mode ? "HDR" : "SDR");
        }
    } else if (atomic_load(&hdr_bad_said)) atomic_store(&hdr_bad_said, 0);   /* r151 (01-2): r150 no lo reseteaba con un modo valido: el mismo invalido tras un valido ya no se logueaba, contra su «una vez por valor consecutivo»; r156 (01-10): sin store si ya vale 0 */
    int want = mode != 0;   /* r182 (01-2): mode != 0 recalculado tres veces por aviso */
    if (atomic_load(&g_hdr_want) != want) atomic_store(&g_hdr_want, want);   /* r156 (01-10) */
    /* r151 (01-3): el mismo modo ya aplicado avisado por frame
     * encolaba un bloque en main por llamada (pending solo
     * coalesce con main ocupado) para salir sin hacer nada. */
    if (atomic_load(&g_hdr_layer_ready) && atomic_load(&g_hdr_applied) == want) return;   /* r182 (01-2) */
    /* r115 (01-4): un bloque por aviso encolaba sin cota con main
     * ocupado; pending atomico como front_edr_poll. El bloque limpia
     * pending antes de aplicar, asi un aviso que llega durante la
     * aplicacion encola el suyo, y el reintento tras crear la capa
     * (startGame reaplica g_hdr_want, r107 (01-6)) no se pierde. */
    /* r157 (01-1): idem, g_hdr_want ya almacenado antes de cargar */
    static _Atomic int pending; if (atomic_load(&pending) || atomic_exchange(&pending, 1)) return;
    dispatch_async(dispatch_get_main_queue(), ^{ atomic_store(&pending, 0); hdr_apply_want(); });
}
void front_edr_poll(void) {
    /* r157 (01-1): idem, el bloque lee la pantalla al correr */
    static _Atomic int pending; if (atomic_load(&pending) || atomic_exchange(&pending, 1)) return;
    dispatch_async(dispatch_get_main_queue(), ^{ atomic_store(&pending, 0); hdr_screen(); });
}
// Offline HTML pages (web_apple.m): the page's view goes over the game view and under the gamepad, which lets touches on no control through to it while the page is
// shown (DmGamepad.m hitTest); the page takes them as a click on what they land on, and the gamepad and controllers drive it as on the Switch
static __weak UIView *g_web_box;   /* r116 (01-1): la caja puesta, para recolocarla con la imagen */
static void web_box_layout(void) {
    UIView *box = g_web_box; UIView *sup = box.superview; if (!box || !sup) return;   /* r171 (01-8): box.superview y g_root.game pedidos tres veces */
    /* r116 (01-1): el marco del juego en su supervista, no la ventana
     * entera: en retrato la imagen va arriba y los controles abajo, y
     * con viewport personalizado o aspecto no 16:9 la pagina centrada
     * en la ventana caia sobre los controles o fuera de la imagen.
     * place() encaja el 1280x720 dentro de esta caja. */
    /* r149 (01-2): asignar el mismo marco e invalidar en cada
     * layout del root/TV forzaba relayout de la caja web (place()
     * de web_apple.m) aunque la imagen no se hubiera movido. */
    __auto_type game = g_root.game;   /* r171 (01-8) */
    CGRect want = game && game.superview == sup ? game.frame : sup.bounds;   /* r171 (01-8) */
    if (!CGRectEqualToRect(box.frame, want)) { box.frame = want; [box setNeedsLayout]; }
}
void front_web_attach(UIView *box) {
    if (!box) return;   /* r136 (01-3): addSubview:nil lanza; sin caja no hay pagina que colgar */
    /* r110 (01-1): con TV la imagen (game) vive en la vista de la TV y
     * la pagina va sobre ella, no en el telefono (solo mando) con un
     * sibling que ya no esta en esa jerarquia. */
    __auto_type game = g_root.game; UIView *gsup = game.superview;   /* r171 (01-9): g_root.game pedido cuatro veces y su superview dos */
    UIView *v = gsup ?: g_root.view;   /* r171 (01-9) */
    box.autoresizingMask = UIViewAutoresizingNone;   /* r116 (01-1): el marco lo pone web_box_layout, no el autoresize contra la ventana */
    if (game && gsup == v) [v insertSubview:box aboveSubview:game]; else [v addSubview:box];   /* r171 (01-9) */
    g_web_box = box;
    web_box_layout();
}
void front_web_detach(UIView *box) { if (g_web_box == box) g_web_box = nil; }   /* r116 (01-1) */
// An app of several programs (main.m: dm/programs.txt; DM_EXEC_OUT is set only there). iOS cannot start the app's process again, so oe::ExecuteProgram records the next program and the
// app ends (hle_oe.c); the next start runs it. To spare the player a silent quit, the app names the program on screen for 1.5 s, then schedules a local notification 1 s ahead that
// opens the app again ("Tap to start …"), then ends. Notifications are asked for at the first start of such an app; a player who refuses is asked on screen to open the app again.
// An app of one program that asks to start again (oe::RequestToRelaunchApplication: Super Smash Bros. Ultimate after a language change) cannot either: it asks the player on screen to
// open it again, for 3 s, then ends. No notification there: such an app never asked for them, and a prompt now would come as the app ends
static int multi_program(void) {
    const char *e = getenv("DM_EXEC_OUT");
    /* r126 (01-7): solo-espacios contaba como multiprograma (gemelo
     * de DM_ALBUM_DIR r125): se pedian notificaciones y el handoff
     * iba por la via de notificacion en una app de un programa. */
    if (!e) return 0;
    /* r146 (01-3): millones de blancos de cabeza se escaneaban en
     * cada llamada; pasados 4096 el valor cuenta como puesto (una
     * ruta tras blancos sigue siendo multiprograma sin escanearla;
     * solo-espacios de ese tamaño es artesanal). */
    for (int i = 0; i < 4096 && (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n'); i++) e++;
    return *e != 0;
}
@interface DmNotifyDelegate : NSObject <UNUserNotificationCenterDelegate>
@end
@implementation DmNotifyDelegate
// The notification can come due before the graceful exit has ended the process: show it anyway, so it waits in the notification centre once the app is gone
- (void)userNotificationCenter:(UNUserNotificationCenter *)c willPresentNotification:(UNNotification *)n withCompletionHandler:(void (^)(UNNotificationPresentationOptions))done {
    (void)c; (void)n; done(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList);
}
@end
static DmNotifyDelegate *g_notify_delegate;
static void front_ios_notify_setup(void) {   // at each start: the delegate, and no notification left from an earlier hand-off (the app is open now)
    /* r227 (01-2): un segundo viewDidLoad en el mismo proceso
     * repetia el setup y borraba la notificacion de handoff ya
     * programada en esta sesion, como los observers de r218
     * (01-3). Una vez por proceso; si aun no es multiprograma
     * no se marca, por si DM_EXEC_OUT aparece despues. */
    static int notify_setup_on;
    if (notify_setup_on || !multi_program()) return;
    notify_setup_on = 1;
    UNUserNotificationCenter *c = UNUserNotificationCenter.currentNotificationCenter;
    DmNotifyDelegate *delegate = [DmNotifyDelegate new]; g_notify_delegate = delegate; c.delegate = delegate;   /* r172 (01-9): el delegado guardado se releia al asignarlo */
    [c removeAllPendingNotificationRequests]; [c removeAllDeliveredNotifications];
}
static void front_ios_notify_ask(void) {   // iOS asks the player only while the choice is not made, so this shows a prompt at the first start alone
    if (!multi_program()) return;
    [UNUserNotificationCenter.currentNotificationCenter requestAuthorizationWithOptions:UNAuthorizationOptionAlert | UNAuthorizationOptionSound completionHandler:^(BOOL granted, NSError *e) {
        LOG("front end: notifications %s%s%s", granted ? "allowed" : "not allowed", e ? ": " : "", e ? (e.localizedDescription.UTF8String ?: "") : ""); }];   /* r226 (01-3) */
}
static int notify_allowed(void) {
    __block UNAuthorizationStatus st = UNAuthorizationStatusNotDetermined; dispatch_semaphore_t got = dispatch_semaphore_create(0);
    [UNUserNotificationCenter.currentNotificationCenter getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *t) { st = t.authorizationStatus; dispatch_semaphore_signal(got); }];
    if (dispatch_semaphore_wait(got, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC))) return 0;
    return st == UNAuthorizationStatusAuthorized || st == UNAuthorizationStatusProvisional || st == UNAuthorizationStatusEphemeral;
}
static UIView *g_handoff;   /* r116 (01-10): el aviso puesto, para reengancharlo si la TV se conecta/desconecta durante el aviso */
static void handoff_reattach(void) {
    UIView *handoff = g_handoff;   /* r187 (01-10): g_handoff releido en guarda, superview, remove, frame y add por reenganche (TV), como status_toast_reattach en r186 (01-8) */
    if (!handoff) return;
    UIWindow *w = g_tv ?: g_root.view.window; if (!w || handoff.superview == w) return;
    [handoff removeFromSuperview];
    handoff.frame = w.bounds;
    [w addSubview:handoff];
}
static void handoff_notice(NSString *text) {   // the game is ending: no sound, and a line on a dark screen in its place
    dm_audio_suspend(1);
    /* r162 (01-3): un bloque (y una vista/etiqueta) por aviso con
     * main ocupado; el ultimo texto gana con un solo bloque en
     * vuelo, como el progreso. El suspend sincrono va en cada
     * llamada, como siempre. */
    static NSString *handoff_want; static _Atomic int handoff_pending;
    @synchronized ([DmRootVC class]) { handoff_want = text; }
    if (atomic_load(&handoff_pending) || atomic_exchange(&handoff_pending, 1)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *text;
        @synchronized ([DmRootVC class]) { text = handoff_want; handoff_want = nil; atomic_store(&handoff_pending, 0); }
        /* r113 (01-1): con TV el aviso salia en el telefono-mando y la
         * TV quedaba negra, como el progreso de r112 (01-2). */
        UIWindow *w = g_tv ?: g_root.view.window; if (!w) return;
        [g_handoff removeFromSuperview];   /* r116 (01-10): un aviso nuevo sustituye al anterior */
        UIView *o = [[UIView alloc] initWithFrame:w.bounds]; o.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        o.backgroundColor = [UIColor colorWithWhite:0 alpha:0.85];
        /* r112 (01-4): inset fijo de 40 en ventana de menos de 80 pt daba ancho negativo, como el hint de r111 */
        CGRect ob = o.bounds;   /* r167 (01-9): o.bounds pedido dos veces para la etiqueta */
        UILabel *lb = [[UILabel alloc] initWithFrame:CGRectInset(ob, fmin(40, fmax(0, ob.size.width / 4)), 0)]; lb.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        lb.numberOfLines = 0; lb.textAlignment = NSTextAlignmentCenter; lb.textColor = UIColor.whiteColor;
        lb.font = front_scaled_font([UIFont systemFontOfSize:22 weight:UIFontWeightSemibold], 34); lb.text = text;   /* r240 (r238 02-8) */
        [o addSubview:lb]; [w addSubview:o];
        g_handoff = o;   /* r116 (01-10) */
        /* r275 (01-2): gemelo del toast; el aviso de
         * reinicio dura 1,5-3 s y el proceso termina,
         * con VoiceOver no se oia que habia que abrir
         * la app otra vez. */
        UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, text);
    });
}
/* r206 (01-4): usleep volvia antes si una senal lo interrumpia y el
 * aviso se veia menos de lo prometido (o la notificacion salia
 * antes); dormir el resto, como el pacing GL/VK de r201. */
static void handoff_sleep_ms(int ms) {
    struct timespec ts = {ms / 1000, (long)(ms % 1000) * 1000000L};
    while (nanosleep(&ts, &ts) && errno == EINTR) {}
}
void front_program_handoff(int index, const char *name) {   // front.h; on the guest thread that called oe::ExecuteProgram or oe::RequestToRelaunchApplication, before the graceful exit
    if (!multi_program()) {
        handoff_notice(@"El juego se reinicia.\nAbre la app otra vez para continuar.");
        LOG("front end: the app ends to start again; the player is asked to open it again");
        handoff_sleep_ms(3000); return;   /* r119 (01-9): la cabecera dice 3 s para el aviso sin notificacion; el 1,5 s es el del handoff entre programas */
    }
    /* r105 (01-4): @(name) con UTF-8 invalido lanza excepcion; nil -> programa N.
     * r146 (01-9): un nombre guest de megabytes se convertia y
     * copiaba entero al aviso y a la notificacion. */
    NSString *nm = texto_acotado(name, 128);
    if (!nm.length) nm = [NSString stringWithFormat:@"programa %d", index];
    if (!notify_allowed()) {
        handoff_notice([NSString stringWithFormat:@"Abre la app otra vez para empezar %@.", nm]);
        LOG("front end: program %d starts at the next start of the app (notifications not allowed)", index);
        handoff_sleep_ms(1500); return;
    }
    handoff_notice([NSString stringWithFormat:@"Iniciando %@\u2026", nm]);
    handoff_sleep_ms(1500);
    UNMutableNotificationContent *c = [UNMutableNotificationContent new]; c.body = [NSString stringWithFormat:@"Toca para empezar %@", nm];
    UNNotificationRequest *r = [UNNotificationRequest requestWithIdentifier:[NSString stringWithFormat:@"dm.program.%d", index] /* r104 (01-7): único por programa */ content:c trigger:[UNTimeIntervalNotificationTrigger triggerWithTimeInterval:1.0 repeats:NO]];
    __block NSError *err = nil; dispatch_semaphore_t added = dispatch_semaphore_create(0);
    [UNUserNotificationCenter.currentNotificationCenter addNotificationRequest:r withCompletionHandler:^(NSError *e) { err = e; dispatch_semaphore_signal(added); }];
    /* r244 (01-3): programar la notificacion fallaba (o tardaba
     * mas de 2 s) y solo quedaba el log: el jugador habia visto
     * «Iniciando…», el proceso terminaba y ninguna notificacion
     * lo llamaba de vuelta. Mismo aviso en pantalla que cuando
     * las notificaciones no estan permitidas, con su espera. */
    NSString *aviso = nil;
    if (dispatch_semaphore_wait(added, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC))) {
        LOG("[RED] front end: the notification for program %d was not scheduled within 2 s", index);
        aviso = [NSString stringWithFormat:@"Abre la app otra vez para empezar %@.", nm];
    } else if (err) {
        LOG("[RED] front end: the notification for program %d could not be scheduled: %s", index, err.localizedDescription.UTF8String ?: "");   /* r226 (01-3) */
        aviso = [NSString stringWithFormat:@"Abre la app otra vez para empezar %@.", nm];
    } else LOG("front end: \"Starting %s\" shown, notification for program %d scheduled", env_log(nm.UTF8String), index);   /* r136 (01-4): nombre con salto/ESC inyectaba lineas en el log */
    if (aviso) { handoff_notice(aviso); handoff_sleep_ms(1500); }
}
void front_run(void (*guest)(void)) { if (guest) guest(); }   /* r139 (01-3): guest NULL era llamada a nulo; Already on main.m's big-stack thread */

// Topmost presented view controller of the key window (nil if there is no key window).
static UIViewController *front_ios_top_vc(void) {
    /* r111 (01-5, sospecha): en iPad multiventana cada escena de app
     * puede tener su ventana key y la primera key de la iteracion no
     * tiene por que ser la del juego; la alerta va sobre el juego. */
    UIViewController *vc = g_root.view.window.rootViewController;
    if (vc) { for (UIViewController *next; (next = vc.presentedViewController); ) vc = next; return vc; }   /* r169 (01-6): presentedViewController dos veces por paso de la cadena */
    vc = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
        /* r110 (01-9, sospecha): sin filtrar por rol, una ventana
         * externa key (la TV) recibia la alerta modal. */
        if ([s isKindOfClass:UIWindowScene.class] && [s.session.role isEqualToString:UIWindowSceneSessionRoleApplication])
            for (UIWindow *w in ((UIWindowScene *)s).windows)
                if (w.isKeyWindow) vc = w.rootViewController;
    for (UIViewController *next; (next = vc.presentedViewController); ) vc = next;   /* r169 (01-6) */
    return vc;
}

// Present a modal alert over whatever is up on the key window, on the main thread.
// If the top controller is mid-presentation or mid-dismissal (e.g. an animated "Save failed" notice
// appearing or closing), wait for its transition to finish and re-query the top controller so the
// dialog still opens cleanly instead of silently cancelling or being refused by UIKit.
// Calls on_refused if no presenter exists or UIKit refuses presentation, so blocking callers never deadlock.
static void front_ios_present_alert_try(int retries, bool reset_pad, UIAlertController *(^build)(void), void (^on_refused)(void), void (^set_out)(UIAlertController *)) {   /* r138 (01-1): bloques, no UIAlertController ** a la pila del guest */
    UIViewController *vc = front_ios_top_vc();
    /* r252 (01-3): sin presentador al arrancar (la ventana aun
     * no existe) se rechazaba en el acto y el guest recibia
     * cancelado sin que nadie viera nada, mientras que un
     * presentador sin ventana si esperaba (r120 (01-6)). La
     * misma espera acotada para los dos huecos de arranque. */
    if (!vc && retries > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            front_ios_present_alert_try(retries - 1, reset_pad, build, on_refused, set_out);
        });
        return;
    }
    if (!vc) { if (on_refused) on_refused(); return; }
    /* r120 (01-6): gemelo del panel JS de r119 (01-5): presentador
     * aun sin ventana (arranque) rechazaba la alerta en el acto y
     * el guest recibia cancelado sin que nadie viera nada; se
     * espera como en transicion. */
    if (!vc.view.window && retries > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            front_ios_present_alert_try(retries - 1, reset_pad, build, on_refused, set_out);
        });
        return;
    }
    if (vc.isBeingPresented || vc.isBeingDismissed) {
        if (retries <= 0) { if (on_refused) on_refused(); return; }
        id<UIViewControllerTransitionCoordinator> tc = vc.transitionCoordinator ?: vc.presentingViewController.transitionCoordinator;
        void (^again)(void) = ^{
            dispatch_async(dispatch_get_main_queue(), ^{
                front_ios_present_alert_try(retries - 1, reset_pad, build, on_refused, set_out);
            });
        };
        if (tc) [tc animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> ctx) { (void)ctx; again(); }];
        else dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            front_ios_present_alert_try(retries - 1, reset_pad, build, on_refused, set_out);
        });
        return;
    }
    UIAlertController *ac = build();
    if (set_out) set_out(ac);   /* r104 (01-6): para retirar al timeout; r138 (01-1): el bloque captura la __block del llamante y vive en el heap */
    if (reset_pad) dm_gamepad_reset();   // r108-11: el bloqueo de publish() lo toma el envoltorio (una vez por alerta, tambien si se rechaza)
    [vc presentViewController:ac animated:YES completion:nil];
    if (!ac.presentingViewController) { if (on_refused) on_refused(); }
}

static void front_ios_present_alert(bool reset_pad, UIAlertController *(^build)(void), void (^on_refused)(void)) {
    if (reset_pad) dm_gamepad_block_input(1);   // r108-11
    dispatch_async(dispatch_get_main_queue(), ^{
        front_ios_present_alert_try(20, reset_pad, build, on_refused, NULL);   /* r120 (01-6): hasta 1 s de ventana/transicion, como el panel JS */
    });
}
/* r104 (01-6): variante que entrega la alerta presentada. */
static void front_ios_present_alert_out(bool reset_pad, UIAlertController *(^build)(void), void (^on_refused)(void), void (^set_out)(UIAlertController *)) {
    if (reset_pad) dm_gamepad_block_input(1);   // r108-11
    dispatch_async(dispatch_get_main_queue(), ^{
        front_ios_present_alert_try(20, reset_pad, build, on_refused, set_out);   /* r120 (01-6) */
    });
}

// The account applet offers only choices allowed by the host. Native actions keep
// the choice with the player, including creation, skip and cancellation.
/* r103 (01-6): espera con techo; si la escena de la alerta muere
 * nadie señaliza y el guest colgaba para siempre. 10 min y se
 * registra como cancelación. */
/* r143 (01-10): front_ios_espera_alerta (sin _out) no tenia
 * llamantes: aviso de funcion estatica sin usar y, de usarse,
 * no balanceaba el block_input de present_alert. Fuera. */
/* r104 (01-6): al timeout se retira la alerta presentada; no queda
 * un modal mintiendo sobre un guest ya cancelado. */
static int front_ios_espera_alerta_out(dispatch_semaphore_t done, UIAlertController *(^get_out)(void)) {   /* r138 (01-1): idem, el bloque de retirada no lee la pila ya devuelta; r141 (01-2): devuelve 1 si hubo timeout */
    /* r108-11: balancea el block_input(1) de present_alert
     * (reset_pad=true en user/text/message, tambien si la
     * alerta fue rechazada: on_refused senala done). */
    int espera = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 600 * NSEC_PER_SEC));
    if (espera) {
        LOG("[RED] front end: alert wait timed out after 600 s, treating as cancelled");
        /* r242 (01-4): se desbloqueaba la entrada antes de
         * retirar el modal (async en main): el guest recibia
         * mando/teclado detras de una alerta aun puesta hasta
         * que main corriera el bloque. Desbloquear al terminar
         * la retirada, o en el bloque si ya no hay alerta. */
        dispatch_async(dispatch_get_main_queue(), ^{
            UIAlertController *ac = get_out ? get_out() : nil;
            if (ac.presentingViewController)
                [ac dismissViewControllerAnimated:YES completion:^{ dm_gamepad_block_input(0); }];
            else dm_gamepad_block_input(0);
        });
    } else dm_gamepad_block_input(0);
    return espera ? 1 : 0;
}
/* Peanuts iOS: renombrada; la firma de Peanuts (names/offered) la adapta front_adaptador.m */
int front_user_select_ios(const front_user *users, int count, int allow_create, int allow_skip, int def) {
    /* r111 (01-9): count sin cota construia una accion por usuario y
     * leia users[] sin fin; el original ofrece como mucho 8. */
    if (count < 0 || count > 64 || (count > 0 && !users)) return FRONT_USER_CANCEL;
    /* Desde el hilo principal sería deadlock: la alerta se presenta en
     * la cola principal y este hilo esperaría el semáforo para siempre. */
    if (!atomic_load_explicit(&g_hdr_layer_ready, memory_order_acquire) || [NSThread isMainThread]) return FRONT_USER_CANCEL;   /* r219 (01-1) */
    __block int result = FRONT_USER_CANCEL;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block UIAlertController *alerta_presentada = nil;
    front_ios_present_alert_out(true, ^UIAlertController *{
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Elige un usuario" message:@"Elige quién va a jugar. Cada usuario guarda su progreso por separado." preferredStyle:UIAlertControllerStyleAlert];
        int seen_slots[64], n_seen = 0;   /* r183 (01-6): un NSMutableIndexSet asignado por alerta para como mucho count (<=64) slots */
        for (int i = 0; i < count; i++) {
            const front_user *u = &users[i]; int slot = u->slot;   /* r171 (01-10): users[i] recalculado en slot/nickname/open */
            /* r108 (01-8): slot negativo colisionaba con CANCEL/CREATE/
             * SKIP y el titulo salia «usuario 0» o negativo; duplicados
             * tampoco se ofrecen dos veces. Sin ninguno valido quedan
             * solo crear/saltar/cancelar. */
            if (slot < 0) continue;
            int dup = 0; for (int j = 0; j < n_seen; j++) if (seen_slots[j] == slot) { dup = 1; break; }   /* r183 (01-6) */
            if (dup) continue;
            seen_slots[n_seen++] = slot;
            // %s reads the C string in the system encoding, not UTF-8: a Japanese nickname came out garbled. Truncated mid-character (nil), the name shows empty
            /* r106 (01-4): nickname[33] sin NUL (otro llamante que no sea
             * el adaptador) leia fuera del struct; copia acotada. */
            char nick[sizeof u->nickname + 1];   /* r171 (01-10) */
            memcpy(nick, u->nickname, sizeof u->nickname); nick[sizeof u->nickname] = 0;   /* r171 (01-10) */
            NSString *name = [NSString stringWithUTF8String:nick] ?: @"";
            /* r102 (01-5): el preseleccionado (def) se marca y es la
             * acción preferida, como el picker del original; antes
             * def se ignoraba y «en uso» era siempre falso. */
            BOOL is_def = slot == def;   /* r184 (01-7): slot == def comparado en el titulo, en «en uso» y en la accion preferida, por usuario */
            NSString *title = [NSString stringWithFormat:@"%@ (usuario %ld)%s%s", name, (long)slot + 1,   /* r109 (01-6): slot INT_MAX desbordaba slot+1 */
                               is_def ? " - preseleccionado" : "",
                               u->open && !is_def ? " - en uso" : ""];   /* r171 (01-10); r184 (01-7) */
            UIAlertAction *action = [UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                (void)a; result = slot; dispatch_semaphore_signal(done);
            }];
            [alert addAction:action];
            if (is_def) alert.preferredAction = action;   /* r184 (01-7) */
        }
        if (allow_create) [alert addAction:[UIAlertAction actionWithTitle:@"Añadir usuario" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            (void)a; result = FRONT_USER_CREATE; dispatch_semaphore_signal(done);
        }]];
        if (allow_skip) [alert addAction:[UIAlertAction actionWithTitle:@"Saltar" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            (void)a; result = FRONT_USER_SKIP; dispatch_semaphore_signal(done);
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) {
            (void)a; dispatch_semaphore_signal(done);
        }]];
        return alert;
    }, ^{
        dispatch_semaphore_signal(done);
    }, ^(UIAlertController *ac) { alerta_presentada = ac; });   /* r138 (01-1) */   /* r105 (01-1): faltaba el argumento out (r104 no compilaba) */
    /* r142 (01-3): con timeout la alerta se retira sin eleccion;
     * leer result despues competia con un handler tardio que aun
     * puede escribirlo. Cancelado, como front_message en r141. */
    if (front_ios_espera_alerta_out(done, ^UIAlertController *{ return alerta_presentada; })) return FRONT_USER_CANCEL;   /* r138 (01-1) */
    return result;
}

// Software keyboard: show a UIAlertController on the main thread, the calling thread waits for the result
int front_text_input(const char *title, const char *sub, const char *guide, const char *initial, int max_chars, char *out, int out_cap) {
    if (!atomic_load_explicit(&g_hdr_layer_ready, memory_order_acquire) || [NSThread isMainThread] || !out || out_cap <= 0) return -1;   /* main: deadlock (ver front_user_select_ios); r219 (01-1) */
    __block int r = 0; __block NSString *text = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    /* r105 (01-4): textos guest con UTF-8 invalido no lanzan (como front_message). */
    /* r106 (01-2): sub/guide iban con %s (codificacion del sistema):
     * el texto guest UTF-8 con acentos/Japones salia garabateado,
     * justo lo que r105 (01-4) arreglo en title/initial/guide-placeholder. */
    /* r146 (01-7): textos guest de megabytes se convertian y
     * maquetaban enteros en la alerta; cotas de alerta, y el
     * inicial no pasa de lo que out podria devolver ni de 64 KiB. */
    NSString *t = texto_acotado(title, 4096);
    NSString *sub_s = texto_acotado(sub, 4096);
    NSString *guide_s = texto_acotado(guide, 4096);
    /* r181 (01-7): formateo por llamada aunque sub o guide esten vacios */
    NSUInteger sub_len = sub_s.length, guide_len = guide_s.length;
    NSString *m = !sub_len ? guide_s : !guide_len ? sub_s : [NSString stringWithFormat:@"%@\n%@", sub_s, guide_s];
    NSString *init = texto_acotado(initial, (size_t)MIN(out_cap, 65536)), *ph = guide_s;
    /* r301 (01-2): g_swkbd_min_chars no lo leia nadie en iOS:
     * «Aceptar» devolvia texto mas corto que el minimo del
     * juego, cuando el applet mantiene OK deshabilitado hasta
     * alcanzarlo. La caja vuelve con lo tecleado y la nota,
     * como la re-presentacion del text check en hle_swkbd.c. */
    int min_chars = g_swkbd_min_chars;
    NSString *m_base = m;
    for (;;) {
    __block UIAlertController *alerta_presentada = nil;
    NSString *init_actual = init, *m_actual = m;
    front_ios_present_alert_out(true, ^UIAlertController *{
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:t message:m_actual preferredStyle:UIAlertControllerStyleAlert];
        /* r301 (01-1): sin apagar autocorreccion/autocapitalizacion
         * el teclado del telefono reescribia nombres y codigos del
         * juego segun su idioma; el applet no corrige y los campos
         * Swift de nombre ya usan autocorrectionDisabled. */
        [ac addTextFieldWithConfigurationHandler:^(UITextField *f) {
            f.text = init_actual; f.placeholder = ph;
            f.autocorrectionType = UITextAutocorrectionTypeNo;
            f.autocapitalizationType = UITextAutocapitalizationTypeNone;
            f.spellCheckingType = UITextSpellCheckingTypeNo;
        }];
        UITextField *field = ac.textFields.firstObject;
        [ac addAction:[UIAlertAction actionWithTitle:@"Aceptar" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { (void)x; r = 1; text = field.text; dispatch_semaphore_signal(done); }]];
        [ac addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) { (void)x; dispatch_semaphore_signal(done); }]];
        return ac;
    }, ^{
        dispatch_semaphore_signal(done);
    }, ^(UIAlertController *ac) { alerta_presentada = ac; });   /* r138 (01-1) */   /* r105 (01-1): faltaba el argumento out */
    // The guest clock keeps running meanwhile, as on the Switch (hle_swkbd.c): a freeze here as well stopped Octopath Traveler 0's frame loop for as long as the box was up and made its sound stutter
    // (4,977 ms and 2,577 ms frames, 5,181 wakeups a second). The inline keyboard freezes around its own call (hle_swkbd.c)
    /* r142 (01-3): idem en texto: con timeout no se leen r/text,
     * que un handler tardio aun puede escribir. */
    if (front_ios_espera_alerta_out(done, ^UIAlertController *{ return alerta_presentada; })) return 0;   /* r138 (01-1) */
    if (!r) return 0;
    if (min_chars <= 0 || text.length >= (NSUInteger)min_chars) break;   /* r301: minimo alcanzado */
    init = text ?: @"";
    NSString *nota = [NSString stringWithFormat:@"Mínimo %d caracteres", min_chars];
    m = m_base.length ? [NSString stringWithFormat:@"%@\n%@", m_base, nota] : nota;
    r = 0;
    done = dispatch_semaphore_create(0);
    }
    NSUInteger text_len = text.length;   /* r167 (01-3): length en los dos recortes y UTF8String dos veces en el snprintf */
    if (max_chars > 0 && text_len > (NSUInteger)max_chars) {   /* max_chars se ignoraba: el guest recibía más de lo pedido */
        NSRange corta = [text rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, (NSUInteger)max_chars)];
        text = [text substringToIndex:corta.length]; text_len = corta.length;
    }
    /* r146 (01-8): sin max_chars, pegar megabytes convertia el
     * texto entero a UTF8String y snprintf lo escaneaba entero
     * aunque out_cap fuera pequeño; out no puede guardar mas de
     * out_cap caracteres, el resto no llega al guest. */
    if (text_len > (NSUInteger)out_cap)
        text = [text substringToIndex:[text rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, (NSUInteger)out_cap)].length];
    const char *text_utf8 = text.UTF8String;   /* r167 (01-3) */
    /* r182 (01-9): snprintf escaneaba la cadena entera y strlen
     * reescaneaba lo copiado; strlcpy devuelve el largo sin truncar
     * y el copiado es ese acotado a out_cap - 1. */
    size_t copied = strlcpy(out, text_utf8 ? text_utf8 : "", (size_t)out_cap);
    size_t len = copied < (size_t)out_cap ? copied : (size_t)out_cap - 1;
    /* No partir UTF-8 al truncar a out_cap: el guest recibía bytes
     * inválidos en su buffer de texto. */
    {
        size_t i = len;   /* r182 (01-9) */
        while (i > 0 && (out[i - 1] & 0xC0) == 0x80) i--;
        if (i > 0 && (out[i - 1] & 0xC0) == 0xC0) {
            unsigned char lead = (unsigned char)out[i - 1];
            size_t espera = lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : 2;
            if (len - (i - 1) < espera) out[i - 1] = '\0';
        }
    }
    return 1;
}

// Error applet dialog (front.h): a UIAlertController on the main thread while the guest thread waits until dismissed. OK only: an iOS app does not terminate itself, and the
// player can leave a game repeating an error from the app switcher. Resets gamepad/touch inputs and guards presentation transitions/refusals via front_ios_present_alert so it never deadlocks.
int front_message(const char *title, const char *text) {
    if (!atomic_load_explicit(&g_hdr_layer_ready, memory_order_acquire) || [NSThread isMainThread]) return -1;   /* main: deadlock (ver front_user_select_ios); r219 (01-1) */
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    // stringWithUTF8String: both texts are UTF-8 (hle_err.c validates guest text) and taken as literal data; nil only on invalid UTF-8, shown empty.
    NSString *t = texto_acotado(title, 4096), *m = texto_acotado(text, 16384);   /* r146 (01-7) */
    __block int shown = 0;
    __block UIAlertController *alerta_presentada = nil;
    front_ios_present_alert_out(true, ^UIAlertController *{
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:t message:m preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"Aceptar" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { (void)x; dispatch_semaphore_signal(done); }]];
        shown = 1;
        return ac;
    }, ^{
        shown = 0;
        dispatch_semaphore_signal(done);
    }, ^(UIAlertController *ac) { alerta_presentada = ac; });   /* r138 (01-1) */   /* r105 (01-1): faltaba el argumento out (r104 no compilaba) */
    /* r141 (01-2): shown se ponia al construir la alerta; con
     * timeout la alerta se retira sin que el jugador la cierre y
     * se devolvia 1 igual, contra el contrato de front.h (1 al
     * cerrarse, -1 si no se pudo presentar/cerrar). El timeout ya
     * se registra como cancelacion en la espera. */
    if (front_ios_espera_alerta_out(done, ^UIAlertController *{ return alerta_presentada; })) return -1;   /* r138 (01-1) */
    return shown ? 1 : -1;
}

// Screenshots: the in-game menu's Take Screenshot, or a controller's Capture / Share button, captures the next presented frame asynchronously at the game's cropped presented
// resolution (before screen scaling and without touch/menu overlays; SDR games skip the inverse tone map and PQ HDR games decode to SDR through present_route into BGRA8Unorm).
// Saves directly to the Photos library (add-only permission requested on first use), falling back to DM_ALBUM_DIR (Documents/album/, visible in Files) if Photos is unavailable or denied.
static UIView *g_shot_toast;
static uint64_t g_shot_seq;
static _Atomic uint64_t g_shot_cb_seq;   /* r116 (01-5): ultima captura cuyo callback ya llego */
static NSString *shot_fallback_dir(void) {
    const char *env = getenv("DM_ALBUM_DIR");
    /* r106 (01-3): @(env) con UTF-8 invalido en DM_ALBUM_DIR lanzaba;
     * nil cae a Documentos/album como si no estuviera fijado. */
    /* r125 (01-5): solo-espacios contaba como carpeta puesta (la
     * captura caia al crear "   ") y un espacio final de env.txt
     * apuntaba a otra carpeta; recortar, y vacio es no puesto. */
    /* r145 (01-8): una ruta enorme se copiaba a NSString y se
     * intentaba crear en cada captura; ninguna ruta valida pasa
     * de PATH_MAX, y pasado eso vale el destino por defecto. */
    if (env && strnlen(env, 1025) <= 1024) {
        while (*env == ' ' || *env == '\t' || *env == '\r' || *env == '\n') env++;   /* r143 (01-3): un CRLF de cabeza era carpeta con salto */
        size_t el = strlen(env);
        while (el && (env[el - 1] == ' ' || env[el - 1] == '\t' || env[el - 1] == '\r' || env[el - 1] == '\n')) el--;
        if (el) {
            NSString *d = [[NSString alloc] initWithBytes:env length:el encoding:NSUTF8StringEncoding];
            if (d.length) return d;
        }
    }
    /* r158 (01-10): NSSearchPath en cada captura; Documents no
     * cambia en el proceso (el env de arriba si se relee, puede
     * cambiar en vivo). r159 (01-8): y la ruta album se construia
     * por captura fallback, con la cache escrita desde la cola
     * global sin sincronizar; una sola vez, ya construida. */
    /* r161 (01-9): con Documents nil, dispatch_once cacheaba nil
     * para todo el proceso y el fallback de captura no volvia a
     * intentarlo; solo se cachea una ruta valida, bajo lock. */
    static NSString *album;
    @synchronized ([DmRootVC class]) {
        if (!album.length) {
            NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
            if (docs.length) album = [docs stringByAppendingPathComponent:@"album"];
        }
        return album;
    }
}
static void shot_flash(void) {
    /* r238 (02-6): destello blanco a pantalla completa sin
     * consultar Movimiento reducido ni atenuar luces
     * destellantes; con cualquiera de los dos no hay flash
     * (el toast ya confirma la captura). Sin ellos, el de
     * siempre: paridad normal intacta. */
    if (UIAccessibility.isReduceMotionEnabled ||
        MADimFlashingLightsEnabled()) return;
    /* r113 (01-2): el destello es de la imagen; con TV iba sobre el mando. */
    __auto_type game = g_root.game; UIView *gsup = game.superview;   /* r180 (01-8): g_root.game pedido tres veces y su superview dos por destello */
    UIView *host = gsup ?: g_root.view; if (!host) return;
    /* r117 (01-6): en retrato el anfitrion es la raiz entera y el
     * destello cubria tambien los controles; va sobre el marco de la
     * imagen, como la caja web de r116 (01-1). */
    CGRect fr = game && gsup == host ? game.frame : host.bounds;   /* r180 (01-8) */
    UIView *f = [[UIView alloc] initWithFrame:fr];
    f.backgroundColor = UIColor.whiteColor; f.alpha = 0.55f; f.userInteractionEnabled = NO;
    f.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [host addSubview:f];
    [UIView animateWithDuration:0.35 animations:^{ f.alpha = 0.0f; } completion:^(BOOL done) { (void)done; [f removeFromSuperview]; }];
}
/* r115 (01-1): el toast es de la imagen, como el destello (r113
 * (01-2)) y la caja de progreso (r112 (01-2)); con TV salia en el
 * telefono-mando. Las constraints contra el anfitrion se rehacen al
 * reenganchar (las internas de la pildora sobreviven al traslado). */
static void status_toast_attach(UIView *pill, UIView *host, CGRect hb, CGFloat mx) {   /* r181 (01-2): hb/mx ya calculados por el llamante */
    UILayoutGuide *safe = host.safeAreaLayoutGuide;
    /* r113 (01-4): constantes fijas 16/40 en ventana de <32 pt de ancho
     * o <56 de alto hacian las constraints insatisfacibles. */
    CGFloat my = fmin(16, fmax(0, hb.size.height / 4));   /* r168 (01-9); r181 (01-2) */
    CGFloat ph = fmin(40, fmax(0, hb.size.height - 2 * my));
    pill.layer.cornerRadius = fmin(20, ph / 2);   /* r114 (01-2): radio 20 con ph<40 deformaba la pildora baja */
    /* r115 (01-1): la constraint de alto es de la propia pildora y
     * sobrevive al traslado; sin quitarla, reenganchar apila dos altos. */
    for (NSLayoutConstraint *c in pill.constraints) {
        id fi = c.firstItem; NSLayoutAttribute fa = c.firstAttribute;   /* r169 (01-7): firstItem/firstAttribute pedidos en cada rama por constraint */
        if (fi == pill && fa == NSLayoutAttributeHeight && !c.secondItem) c.active = NO;
        /* r118 (01-10): los margenes de la fila interna se fijaban al
         * crearla con el ancho del anfitrion de entonces; al pasar a
         * la TV (o volver) la pildora se recolocaba pero su texto
         * quedaba con el inset viejo. Se actualizan con el de ahora. */
        else if (fi != pill && fa == NSLayoutAttributeLeading) c.constant = mx;   /* r169 (01-7) */
        else if (fi != pill && fa == NSLayoutAttributeTrailing) c.constant = -mx;
    }
    [NSLayoutConstraint activateConstraints:@[
        [pill.heightAnchor constraintEqualToConstant:ph],
        [pill.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:mx], [pill.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-my],
        /* r111 (01-7): sin cota derecha, la pildora salia de la ventana estrecha y el texto quedaba cortado */
        [pill.trailingAnchor constraintLessThanOrEqualToAnchor:safe.trailingAnchor constant:-mx]]];
}
static void status_toast_reattach(void) {   /* r115 (01-1): TV conectada/desconectada con el toast puesto */
    UIView *toast = g_shot_toast;   /* r186 (01-8): g_shot_toast releido en guarda, superview, remove/add y attach */
    if (!toast) return;
    UIView *host = g_root.game.superview ?: g_root.view; if (!host || toast.superview == host) return;
    [toast removeFromSuperview]; [host addSubview:toast];
    CGRect hb = host.bounds;   /* r181 (01-2): la via de reenganche los calcula como antes */
    status_toast_attach(toast, host, hb, fmin(16, fmax(0, hb.size.width / 4)));
}
static void status_toast(NSString *text, NSString *symbol, int flash, int autohide) {
    UIView *host = g_root.game.superview ?: g_root.view; if (!host) return;   /* r115 (01-1) */
    if (flash) shot_flash();
    [g_shot_toast removeFromSuperview];
    /* r162 (01-5): la fuente y la imagen del sistema se recreaban
     * por toast (captura/guardando/saliendo); los simbolos son dos
     * constantes del front y la fuente no cambia: cache por
     * simbolo (main, como el toast). */
    id toast_font = front_scaled_font([UIFont systemFontOfSize:15 weight:UIFontWeightSemibold], 22);   /* r240 (r238 02-8): sin cache, la categoria puede cambiar entre toasts */
    static NSString *toast_sym[4]; static UIImage *toast_img[4]; static int toast_next;
    UIImage *img = nil;
    for (int i = 0; i < 4; i++) if (toast_sym[i] == symbol || [toast_sym[i] isEqualToString:symbol]) { img = toast_img[i]; break; }
    if (!img) { img = [UIImage systemImageNamed:symbol]; if (img) { toast_sym[toast_next] = symbol; toast_img[toast_next] = img; toast_next = (toast_next + 1) & 3; } }   /* r181 (01-3): un simbolo ausente ocupaba hueco y expulsaba entradas validas por toast */
    UIColor *white = UIColor.whiteColor;   /* r183 (01-5): whiteColor pedido para etiqueta e icono en cada toast */
    UILabel *label = [UILabel new]; label.text = text; label.font = toast_font; label.textColor = white;
    UIImageView *icon = [[UIImageView alloc] initWithImage:img]; icon.tintColor = white;
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[icon, label]]; row.spacing = 8; row.alignment = UIStackViewAlignmentCenter;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    static UIColor *pill_bg; if (!pill_bg) pill_bg = [UIColor colorWithWhite:0 alpha:0.7];   /* r183 (01-5): color constante recreado por toast, como la fuente de r162 (01-5) */
    UIView *pill = [UIView new]; pill.backgroundColor = pill_bg; /* r114 (01-2): radio tras ph, abajo */
    pill.userInteractionEnabled = NO; pill.translatesAutoresizingMaskIntoConstraints = NO;
    [pill addSubview:row]; [host addSubview:pill];
    CGRect hb = host.bounds; CGFloat mx = fmin(16, fmax(0, hb.size.width / 4));   /* r113 (01-4); r181 (01-2): bounds/mx una vez, attach los re-pedia */
    [NSLayoutConstraint activateConstraints:@[
        [row.leadingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:mx], [row.trailingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:-mx],
        [row.centerYAnchor constraintEqualToAnchor:pill.centerYAnchor]]];
    status_toast_attach(pill, host, hb, mx);   /* r115 (01-1); r181 (01-2) */
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    g_shot_toast = pill; pill.alpha = 0.0f;
    /* r275 (01-2): el toast era solo visual (2,2 s y
     * sin interaccion): con VoiceOver, guardar una
     * captura o salir no se oia nunca. Se anuncia el
     * mismo texto que se pinta. */
    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, text);
    [UIView animateWithDuration:0.2 animations:^{ pill.alpha = 1.0f; }];
    if (!autohide) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (g_shot_toast != pill) return;
        [UIView animateWithDuration:0.3 animations:^{ pill.alpha = 0.0f; } completion:^(BOOL done) { (void)done; if (g_shot_toast == pill) { [pill removeFromSuperview]; g_shot_toast = nil; } }];
    });
}
static void shot_toast(NSString *text, int flash) { status_toast(text, @"camera.fill", flash, 1); }
/* r107 (01-4): anunciar solo si sigue siendo la ultima captura, como
 * el camino de fallo del callback; si no, el exito de la primera
 * tapaba el «Guardando captura…» de la segunda. */
static void shot_toast_seq_main(NSString *text, uint64_t seq) {
    dispatch_async(dispatch_get_main_queue(), ^{ if (seq == g_shot_seq) shot_toast(text, 0); });
}
static NSString *shot_save_fallback(NSString *tmp) {
    /* r159 (01-8): un NSFileManager y un NSDateFormatter nuevos por
     * captura fallback; el compartido es thread-safe y el sello sale
     * de localtime_r con el mismo formato yyyy-MM-dd 'at' HH.mm.ss
     * (en_US_POSIX: digitos ASCII y hora local, como el formatter). */
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = shot_fallback_dir();
    if (!dir.length || ![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil]) {
        unlink(tmp.fileSystemRepresentation);
        return nil;
    }
    char stamp_buf[32]; struct tm tmv; time_t now = time(NULL);
    if (!localtime_r(&now, &tmv) || !strftime(stamp_buf, sizeof stamp_buf, "%Y-%m-%d at %H.%M.%S", &tmv))
        strlcpy(stamp_buf, "screenshot", sizeof stamp_buf);
    NSString *stamp = @(stamp_buf);
    const char *src = tmp.fileSystemRepresentation;
    for (int n = 1; n <= 999; n++) {
        NSString *name = n == 1 ? [NSString stringWithFormat:@"%@.png", stamp] : [NSString stringWithFormat:@"%@-%d.png", stamp, n];
        NSString *dst = [dir stringByAppendingPathComponent:name];
        const char *dst_fs = dst.fileSystemRepresentation;   /* r168 (01-3): fileSystemRepresentation de dst otra vez en el link del EXDEV */
        if (link(src, dst_fs) == 0) { unlink(src); return dst; }
        int link_errno0 = errno;   /* r184 (01-8): errno leido en cada rama tras el link, por nombre probado */
        if (link_errno0 == EEXIST) continue;
        if (link_errno0 == EXDEV) {
            /* r134: copiar directo a dst y borrarlo si la copia fallaba
             * borraba la captura de otra importacion simultanea que
             * hubiera ganado ese nombre entre el fileExists y la copia
             * (dos capturas del mismo segundo en la cola global). Copia
             * a un staging unico en la misma carpeta y link exclusivo
             * al nombre: EEXIST es seguir probando, y lo que se borra
             * al fallar es solo el staging propio (r107 (01-5): la
             * copia parcial no queda como captura). */
            NSString *staging = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@".dm-shot-%@.png", NSUUID.UUID.UUIDString]];
            if (![fm copyItemAtPath:tmp toPath:staging error:nil]) { [fm removeItemAtPath:staging error:nil]; break; }
            const char *staging_fs = staging.fileSystemRepresentation;   /* r168 (01-3): idem staging, link y unlink */
            int linked = link(staging_fs, dst_fs);
            int link_errno = errno;
            unlink(staging_fs);
            if (linked == 0) { unlink(src); return dst; }
            if (link_errno == EEXIST) continue;
            break;
        }
        break;
    }
    /* r114 (01-9): 999 nombres del mismo segundo ocupados borraban la
     * captura; un ultimo intento con sufijo unico la salva. */
    NSString *dst = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-%@.png", stamp, NSUUID.UUID.UUIDString]];
    if (link(src, dst.fileSystemRepresentation) == 0) { unlink(src); return dst; }
    if (errno == EXDEV) { if ([fm copyItemAtPath:tmp toPath:dst error:nil]) { unlink(src); return dst; } [fm removeItemAtPath:dst error:nil]; }
    unlink(src);
    return nil;
}
static void shot_finish_fallback(NSString *tmp, const char *why, int is_error, uint64_t seq) {   /* r107 (01-4) */
    NSString *saved = shot_save_fallback(tmp);
    if (saved) LOG("%sfront end: screenshot saved to Files (%s): %s", is_error ? "[RED] " : "", why, saved.fileSystemRepresentation);
    else LOG("[RED] front end: screenshot not saved (%s; fallback write failed)", why);
    shot_toast_seq_main(saved ? @"Captura guardada en Archivos" : @"Captura no guardada", seq);   /* r107 (01-4) */
}
static void shot_import_photos(CGImageRef img, uint64_t seq) {   /* r107 (01-4) */
    /* r181 (01-6): w/h solo en los logs; pedirlos al loguear (el de
     * exito retiene img para el bloque async, abajo) */
    /* r159 (01-7): NSTemporaryDirectory() y la clave de uso de Fotos
     * del Info.plist se consultaban por captura y no cambian en el
     * proceso; cacheados una vez (la cola global puede importar dos
     * capturas a la vez: dispatch_once y un atomico). */
    /* r162 (01-4): con NSTemporaryDirectory nil, dispatch_once lo
     * cacheaba para todo el proceso y la captura caia siempre a
     * "(null)dm-screenshot-..."; solo se cachea una ruta valida,
     * como el album de r161 (01-9). */
    static NSString *tmp_dir; NSString *tmp_snap;
    @synchronized ([DmRootVC class]) { if (!tmp_dir.length) tmp_dir = NSTemporaryDirectory(); tmp_snap = tmp_dir; }
    if (!tmp_snap.length) { LOG("[RED] front end: screenshot not saved (no temporary directory)"); shot_toast_seq_main(@"Captura no guardada", seq); return; }
    NSString *tmp = [tmp_snap stringByAppendingFormat:@"dm-screenshot-%@.png", NSUUID.UUID.UUIDString];
    const char *tmp_fs = tmp.fileSystemRepresentation;   /* r167 (01-4): fileSystemRepresentation dos veces aqui y otra en el unlink sincrono; el del bloque async se repide, su puntero no vive */
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)tmp_fs, (CFIndex)strlen(tmp_fs), false);
    /* r181 (01-6): UTTypePNG.identifier resuelto por captura; constante del sistema, una vez (cola global: dispatch_once) */
    static NSString *png_id; static dispatch_once_t png_once;
    dispatch_once(&png_once, ^{ png_id = UTTypePNG.identifier; });
    CGImageDestinationRef dst = url ? CGImageDestinationCreateWithURL(url, (__bridge CFStringRef)png_id, 1, NULL) : NULL;
    if (dst) CGImageDestinationAddImage(dst, img, NULL);
    BOOL wrote = dst && CGImageDestinationFinalize(dst);
    if (dst) CFRelease(dst); if (url) CFRelease(url);
    if (!wrote) {
        unlink(tmp_fs);   /* r167 (01-4) */
        LOG("[RED] front end: screenshot PNG encode failed (%zux%zu)", CGImageGetWidth(img), CGImageGetHeight(img));   /* r181 (01-6) */
        shot_toast_seq_main(@"Captura no guardada", seq);   /* r107 (01-4) */
        return;
    }
    // Guard against TCC SIGABRT in custom front ends or harnesses that omit NSPhotoLibraryAddUsageDescription
    static _Atomic int usage_ok = -1;   /* r159 (01-7) */
    int uok = atomic_load(&usage_ok);
    if (uok < 0) {
        id usage = [NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPhotoLibraryAddUsageDescription"];
        uok = [usage isKindOfClass:NSString.class] && [usage length] ? 1 : 0;
        atomic_store(&usage_ok, uok);
    }
    if (!uok) {
        shot_finish_fallback(tmp, "NSPhotoLibraryAddUsageDescription missing from Info.plist", 0, seq);
        return;
    }
    CGImageRetain(img);   /* r181 (01-6): el log de exito pide w/h en el completion, cuando el llamante ya solto img */
    void (^commit)(PHAuthorizationStatus) = ^(PHAuthorizationStatus st) {
        if (st != PHAuthorizationStatusAuthorized && st != PHAuthorizationStatusLimited) {
            CGImageRelease(img);
            shot_finish_fallback(tmp, "Photos add permission not granted", 0, seq);
            return;
        }
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            [PHAssetChangeRequest creationRequestForAssetFromImageAtFileURL:[NSURL fileURLWithPath:tmp]];
        } completionHandler:^(BOOL success, NSError *error) {
            if (success) {
                unlink(tmp.fileSystemRepresentation);
                LOG("front end: screenshot saved to Photos (%zux%zu)", CGImageGetWidth(img), CGImageGetHeight(img));   /* r181 (01-6) */
                shot_toast_seq_main(@"Captura guardada en Fotos", seq);   /* r107 (01-4) */
            } else {
                shot_finish_fallback(tmp, error.localizedDescription.UTF8String ?: "Photos import failed", 1, seq);
            }
            CGImageRelease(img);   /* r181 (01-6) */
        }];
    };
    PHAuthorizationStatus st = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelAddOnly];
    if (st == PHAuthorizationStatusNotDetermined) [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:commit];
    else commit(st);
}
static void shot_capture_cb(void *cgimage, void *ctx) {
    uint64_t seq = (uint64_t)(uintptr_t)ctx;
    /* r135 (01-9): solo crece; un callback viejo que llega tras el de
     * la captura vigente bajaba g_shot_cb_seq y el timeout de esta
     * anunciaba «no guardada» sobre su exito. */
    { uint64_t visto = atomic_load(&g_shot_cb_seq);
      while (visto < seq && !atomic_compare_exchange_weak(&g_shot_cb_seq, &visto, seq)) { } }
    if (!cgimage) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (seq == g_shot_seq) shot_toast(@"Captura no guardada", 0);
        });
        return;
    }
    CGImageRef img = CGImageRetain((CGImageRef)cgimage);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        shot_import_photos(img, seq);   /* r107 (01-4) */
        CGImageRelease(img);
    });
}
void front_screenshot_take(void) {
    if (![NSThread isMainThread]) {
        /* r162 (01-1): un bloque por llamada fuera de main (Capture
         * repetido con main ocupado) encolaba capturas sin cota del
         * mismo fotograma; una pendiente basta, en main como siempre. */
        static _Atomic int shot_pending;
        if (!atomic_load(&shot_pending) && !atomic_exchange(&shot_pending, 1))
            dispatch_async(dispatch_get_main_queue(), ^{ atomic_store(&shot_pending, 0); front_screenshot_take(); });
        return;
    }
    if (!g_root || !g_layer) return;
    /* r115 (01-10): con la app inactiva (banner, llamada) la captura
     * se perdia en silencio y el boton Capture parecia no hacer nada;
     * mismo aviso que los demas fallos de captura. */
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
        LOG("[RED] front end: screenshot not taken, the app is not active");
        shot_toast(@"Captura no guardada", 0); return;
    }
    uint64_t seq = ++g_shot_seq;
    shot_toast(@"Guardando captura…", 1);
    uint64_t cap = dm_gfx_capture_next(shot_capture_cb, (void *)(uintptr_t)seq);
    /* r106 (01-7): cap 0 = ninguna captura registrada; el toast
     * «Guardando captura…» quedaba para siempre sin callback ni timeout. */
    if (!cap) { shot_toast(@"Captura no guardada", 0); return; }
    // Cancel only if no frame presents within 3 s; once grab_capture pops the callback, cancel is a no-op and never races with the Photos permission alert.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{   /* r182 (01-7): cap ya probado no cero arriba; la guarda era una rama muerta */
        dm_gfx_capture_cancel(cap);
        /* r116 (01-5): cancelada sin fotograma (juego pausado, GPU
         * perdida) se perdia sin aviso tras el «Guardando captura…».
         * Si sigue siendo la ultima y el callback no llego (una gracia
         * corta por si ya estaba sacado de la cola), mismo toast de
         * fallo y log que los demas caminos. */
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (seq == g_shot_seq && atomic_load(&g_shot_cb_seq) != seq) {
                LOG("[RED] front end: screenshot not saved (no frame presented within 3 s)");
                shot_toast(@"Captura no guardada", 0);
            }
        });
    });
}

// Clean in-game quit (GameMenu.swift): when a game holds Horizon's exit lock (nn::oe::EnterExitRequestHandlingSection),
// deliver AppletMessage 4 (ExitRequest) and wait up to Horizon's 15 s timeout for LeaveExitRequestHandlingSection so
// buffered saves are written and committed (The Wolf Among Us Remastered, GitHub issue #4317; KINGDOM HEARTS II FINAL MIX, #4008).
// Then flush any newly committed cloud saves and run dm_host_shutdown() for a clean pipeline archive, session event and exit.
static _Atomic int g_quit_started;
static _Atomic int g_quit_finishing;
static _Atomic uint64_t g_quit_gen;
static _Atomic uint64_t g_quit_timeout_ns = 15ull * NSEC_PER_SEC;
static void ios_quit_finish(uint64_t gen) {
    if (atomic_load(&g_quit_gen) != gen || atomic_exchange(&g_quit_finishing, 1)) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (!save_sync_flush(5000))
            LOG("front end: the save did not reach the cloud before quitting; it goes at the next start");
        dm_host_shutdown("in-game quit");
    });
}
// Called on the guest thread from LeaveExitRequestHandlingSection once depth returns to 0 after message 4.
// Never returns to the guest: matches front_mac.m quit_after_unlock so the guest cannot start a second teardown
// while the background queue flushes cloud saves and shuts the host down.
static _Noreturn void ios_quit_after_unlock(void) {
    ios_quit_finish(atomic_load(&g_quit_gen));
    for (;;) pause();
}
void front_ios_quit_reset_for_test(uint64_t timeout_ns) {
    atomic_fetch_add(&g_quit_gen, 1);
    atomic_store(&g_quit_started, 0);
    atomic_store(&g_quit_finishing, 0);
    /* r191 (01-8): un timeout de test > INT64_MAX llegaba al
     * cast (int64_t)wait_ns de dispatch_time fuera de rango. */
    if (timeout_ns > (uint64_t)INT64_MAX) timeout_ns = (uint64_t)INT64_MAX;
    atomic_store(&g_quit_timeout_ns, timeout_ns ? timeout_ns : 15ull * NSEC_PER_SEC);
}
void front_ios_quit(void) {
    if (![NSThread isMainThread]) {
        /* r162 (01-2): g_quit_started solo se reclama en main; fuera
         * de main cada llamada encolaba su bloque aunque ya hubiera
         * uno en vuelo. Una pendiente basta. */
        static _Atomic int quit_pending;
        if (!atomic_load(&quit_pending) && !atomic_exchange(&quit_pending, 1))
            dispatch_async(dispatch_get_main_queue(), ^{ atomic_store(&quit_pending, 0); front_ios_quit(); });
        return;
    }
    if (!g_layer) return;
    if (atomic_exchange(&g_quit_started, 1)) return;
    uint64_t gen = atomic_load(&g_quit_gen);
    dm_gamepad_reset();
    if (!dm_oe_request_exit(ios_quit_after_unlock)) {
        status_toast(@"Saliendo…", @"rectangle.portrait.and.arrow.right", 0, 0);
        ios_quit_finish(gen);
        return;
    }
    status_toast(@"Guardando y saliendo…", @"rectangle.portrait.and.arrow.right", 0, 0);
    uint64_t wait_ns = atomic_load(&g_quit_timeout_ns);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)wait_ns),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (atomic_load(&g_quit_gen) != gen || atomic_load(&g_quit_finishing)) return;
        LOG("[RED] oe: the game did not leave the exit request handling section within %.1f s of message 4: quitting anyway, as Horizon ends it",
            wait_ns / 1e9);
        ios_quit_finish(gen);
    });
}

// Save write failed (most likely the phone's storage is full): show a notice on the main thread without blocking the game. hle_fs.c calls this when a save transaction is refused or a mount has to fall back to read-only;
// the iOS front end used not to implement it, so there was only a log line and the player never learned that progress was not being saved
/* Una sola alerta en curso: es el único aviso no bloqueante del front
 * (user/text/message esperan al guest, con lo que el propio hilo acota
 * el ritmo), y hle_fs.c avisa en cada Commit/mount rechazado — un juego
 * que reintenta guardar miles de veces con el disco lleno encolaba una
 * alerta por reintento en la cola principal, apiladas tras la primera:
 * el jugador cerraba una y salía la siguiente, sin fin. Con la guarda,
 * los reintentos mientras la alerta está puesta (o encolada) se cuentan
 * y se sueltan; al cerrarla, el siguiente fallo vuelve a avisar. */
static _Atomic int g_save_alert_up;
static _Atomic long g_save_alert_dropped;
/* r108 (01-9, sospecha confirmada en codigo): si la alerta desaparecia
 * sin handler (escena desconectada, VC desmontado por el sistema) el
 * flag quedaba a 1 para siempre y todo fallo posterior era dropped.
 * Estado 0 sin alerta, 1 encolada/sin construir, 2 construida (con la
 * alerta debil): al siguiente fallo, ya en main tras el bloque de
 * presentacion, una construida sin presentingViewController ni
 * transicion esta muerta y se limpia para volver a avisar. */
static _Atomic int g_save_alert_state;
static _Atomic int g_save_alert_check;   /* una sola comprobacion encolada, no una por reintento */
static __weak UIAlertController *g_save_alert;
static _Atomic unsigned g_save_alert_gen;   /* r258 (01-3): generacion de cierre, ver front_save_failed */
static void save_alert_done(void) {
    /* r258 (01-3): se desbloqueaba la entrada y se contaba
     * dropped antes de rearmar up (la alerta GPU lo hace al
     * reves): un fallo tras el toque de cierre pero antes
     * del rearme veia la alerta aun puesta, encolaba la
     * comprobacion y esta lo descartaba sin avisar de nuevo.
     * Rearmar primero, como la GPU; la generacion distingue
     * ese fallo del que llego con la alerta puesta. Si un
     * fallo nuevo reclama entre el rearme y el desbloqueo,
     * su bloqueo y este desbloqueo se compensan y queda el
     * de la alerta nueva. */
    atomic_fetch_add(&g_save_alert_gen, 1);
    atomic_store(&g_save_alert_state, 0); g_save_alert = nil;
    atomic_store(&g_save_alert_up, 0);
    long dropped = atomic_exchange(&g_save_alert_dropped, 0);
    dm_gamepad_block_input(0);   /* r229 (01-7): balancea el bloqueo de present_alert(true), como la alerta GPU; handler, rechazo y desvanecida pasan por aqui una vez */
    if (dropped) LOG("front end: %ld more save failures while the alert was up, not shown again", dropped);
}
void front_save_failed(int err) {
    /* r260 (01-1): r259 (01-3) capturo la generacion tras
     * mirar/reclamar up, no al llegar: un cierre entre la
     * mirada (up=1) y la captura la dejaba ya subida y el
     * fallo, llegado con la alerta puesta, se clasificaba
     * como posterior al cierre (re-aviso en vez de dropped).
     * Capturar antes de mirar up; si el cierre fue antes de
     * llegar, la generacion ya es la nueva y re-avisa. */
    unsigned gen = atomic_load(&g_save_alert_gen);   /* r260 (01-1) */
    /* r159 (01-6): reintentos con la alerta ya puesta hacian dos
     * exchange (up y check) por fallo; cargar primero y solo
     * exchange al reclamar. Ademas, si la alerta se cerraba entre la
     * carga y el exchange viejo, up volvia a 1 sin alerta y todo
     * fallo posterior caia en dropped. */
    if (atomic_load(&g_save_alert_up) || atomic_exchange(&g_save_alert_up, 1)) {
        /* r259 (01-3): la generacion se capturaba tras reclamar
         * la comprobacion: un cierre entre el reclamo y la
         * captura la dejaba ya subida y un fallo llegado con la
         * alerta puesta se clasificaba como posterior al cierre
         * (re-aviso en vez de dropped). Capturar al llegar: si
         * el cierre fue antes, la generacion ya es la nueva y
         * r258 (01-3) re-avisa igual. */
        /* generacion capturada al llegar, r260 (01-1) */
        if (atomic_load(&g_save_alert_check) || atomic_exchange(&g_save_alert_check, 1)) { atomic_fetch_add(&g_save_alert_dropped, 1); return; }
        dispatch_async(dispatch_get_main_queue(), ^{   /* r108 (01-9): tras el bloque de presentacion encolado antes */
            atomic_store(&g_save_alert_check, 0);
            UIAlertController *a = g_save_alert;
            if (atomic_load(&g_save_alert_state) == 2 && (!a || (!a.presentingViewController && !a.isBeingPresented && !a.isBeingDismissed))) {
                LOG("[RED] front end: the save-failure alert vanished without its handler, telling the player again");
                save_alert_done(); front_save_failed(err);
            /* r231 (01-3): si el jugador ya cerro la alerta antes
             * de esta comprobacion, save_alert_done ya conto y
             * reseteo dropped; sumar aqui dejaba un dropped
             * fantasma que el siguiente cierre logueaba como
             * «more save failures while the alert was up». Solo
             * cuenta si la alerta sigue en curso (estado != 0). */
            /* r253 (01-2): el dueno reclama up por exchange y
             * pone state=1 despues; una comprobacion encolada
             * en ese hueco corria antes que el bloque de
             * presentacion con state aun a 0 y este fallo no
             * contaba en dropped. Con up todavia puesto la
             * alerta sigue en curso aunque state no haya
             * llegado; si ya cerro, up vale 0 y r231 manda. */
            } else if (atomic_load(&g_save_alert_state) != 0 || atomic_load(&g_save_alert_up)) atomic_fetch_add(&g_save_alert_dropped, 1);
            /* r258 (01-3): ya cerrada al correr la comprobacion.
             * Si la generacion es la capturada, el fallo llego
             * tras el cierre (done ya subio la generacion) pero
             * antes del rearme: avisar de nuevo, no descartarlo.
             * Si cambio, llego con la alerta puesta y el cierre
             * no lo conto (encolo esta comprobacion en vez de
             * sumar dropped): decirlo aqui, sin fantasma para
             * el siguiente cierre (r231 (01-3)). */
            else if (atomic_load(&g_save_alert_gen) == gen) front_save_failed(err);
            else LOG("front end: 1 more save failure while the alert was up, not shown again");
        });
        return;
    }
    atomic_store(&g_save_alert_state, 1);
    LOG("front end: save data write failed errno=%d, telling the player", err);
    front_ios_present_alert(true, ^UIAlertController *{   /* r229 (01-7): modal sin bloquear dejaba pasar mando/shake al juego, al reves que las demas alertas */
        NSString *m = err == ENOSPC ? @"El almacenamiento está lleno y el progreso no se guardó. Libera espacio y guarda otra vez."
                                    : [NSString stringWithFormat:@"No se pudo guardar (errno %d); el progreso no se guardó.", err];
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"No se pudo guardar" message:m preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"Aceptar" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
            (void)x; save_alert_done();
        }]];
        g_save_alert = a; atomic_store(&g_save_alert_state, 2);   /* r108 (01-9) */
        return a;
    }, ^{
        LOG("[RED] front end: no window for the save-failure alert errno=%d", err);
        save_alert_done();
    });
}

// GPU access revoked (front.h): presents have stopped and the picture is
// frozen. r23 stopped the abort on iOS but left the player staring at that
// frozen picture with no reason; say it once, without blocking Metal's
// feedback queue and without taking the host app down with the guest.
static _Atomic int g_gpu_lost_alert_up;
static _Atomic int g_gpu_lost_alert_state;   /* r109 (01-7): 0 sin alerta, 1 encolada, 2 construida, como la de guardado r108 (01-9) */
static _Atomic int g_gpu_lost_alert_check;
static __weak UIAlertController *g_gpu_lost_alert;
static _Atomic unsigned g_gpu_lost_alert_gen;   /* r259 (01-4): generacion de cierre, gemela de la de guardado r258 (01-3) */
void front_gpu_lost(void) {
    unsigned gen = atomic_load(&g_gpu_lost_alert_gen);   /* r260 (01-2): al llegar, antes de mirar up, como r260 (01-1); r259 (01-4) la capturaba tras la mirada */
    if (atomic_load(&g_gpu_lost_alert_up) || atomic_exchange(&g_gpu_lost_alert_up, 1)) {   /* r159 (01-6): idem guardado */
        /* r109 (01-7, sospecha): si la alerta desaparecio sin handler
         * el flag y el bloqueo de input quedaban para siempre; al
         * siguiente aviso se comprueba, como la de guardado. */
        /* generacion capturada al llegar, r260 (01-2) */
        if (atomic_load(&g_gpu_lost_alert_check) || atomic_exchange(&g_gpu_lost_alert_check, 1)) return;   /* r159 (01-6) */
        dispatch_async(dispatch_get_main_queue(), ^{
            atomic_store(&g_gpu_lost_alert_check, 0);
            UIAlertController *a = g_gpu_lost_alert;
            if (atomic_load(&g_gpu_lost_alert_state) == 2 && (!a || (!a.presentingViewController && !a.isBeingPresented && !a.isBeingDismissed))) {
                LOG("[RED] front end: the GPU-lost alert vanished without its handler, telling the player again");
                atomic_fetch_add(&g_gpu_lost_alert_gen, 1);   /* r259 (01-4) */
                g_gpu_lost_alert = nil; atomic_store(&g_gpu_lost_alert_state, 0);
                atomic_store(&g_gpu_lost_alert_up, 0);
                dm_gamepad_block_input(0);   // balancea el bloqueo de la alerta muerta
                front_gpu_lost();
            /* r259 (01-4): gemelo sin cerrar de r258 (01-3): un
             * aviso tras el cierre pero antes del rearme veia la
             * alerta aun puesta, encolaba la comprobacion y esta
             * lo descartaba sin avisar de nuevo. Misma generacion
             * que al llegar = llego tras el cierre: re-avisar. Si
             * cambio, llego con la alerta puesta y ya se conto. */
            } else if (atomic_load(&g_gpu_lost_alert_state) == 0 && atomic_load(&g_gpu_lost_alert_gen) == gen) front_gpu_lost();
        });
        return;
    }
    atomic_store(&g_gpu_lost_alert_state, 1);
    LOG("[RED] front end: GPU access revoked, telling the player");
    front_ios_present_alert(true, ^UIAlertController *{
        UIAlertController *a = [UIAlertController
            alertControllerWithTitle:@"La GPU dejó de responder"
                             message:@"iOS revocó el acceso a la GPU de este juego y la imagen quedó congelada. Cierra el juego y vuelve a abrirlo; si se repite, revisa el log."
                      preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"Entendido"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *x) { (void)x; atomic_fetch_add(&g_gpu_lost_alert_gen, 1); g_gpu_lost_alert = nil; atomic_store(&g_gpu_lost_alert_state, 0); atomic_store(&g_gpu_lost_alert_up, 0); dm_gamepad_block_input(0); }]];   /* r259 (01-4): generacion antes de rearmar, como save_alert_done */   // r108-11; r109 (01-7); r118 (01-5): sin rearmar up, una segunda revocacion de GPU ya nunca avisaba (la de guardado si rearma en save_alert_done)
        g_gpu_lost_alert = a; atomic_store(&g_gpu_lost_alert_state, 2);   /* r109 (01-7) */
        return a;
    }, ^{
        // r99: refused is not shown; leaving the flag set silenced every later
        // attempt even once a window existed (front_save_failed resets its own).
        atomic_fetch_add(&g_gpu_lost_alert_gen, 1);   /* r259 (01-4) */
        atomic_store(&g_gpu_lost_alert_up, 0);
        g_gpu_lost_alert = nil; atomic_store(&g_gpu_lost_alert_state, 0);   /* r109 (01-7) */
        dm_gamepad_block_input(0);   // r108-11: rechazada, no quedo bloqueada
        LOG("[RED] front end: no window for the GPU-lost alert");
    });
}

// Audio session: the frames RemoteIO asks for in each callback follow the I/O buffer duration, about 21 ms by default on iOS (1024 frames at 48 kHz). The game keeps only 4 blocks × 5 ms = 20 ms in flight,
// so every callback came up 1.3 ms short and was zero-filled, about 47 gaps per second (crackling; reproducible on the Mac by forcing 1024-frame callbacks: 1999 underruns in 2000 callbacks). Ask for 5 ms and the system picks the nearest it supports;
// the category is Playback, as a game's or media app's: the ring / silent switch does not mute it (the default SoloAmbient follows the switch, which silenced the game whenever the phone was on silent) and it still interrupts other apps' audio.
// Set once at boot and again on return to the foreground (the system may reset it after an interruption)
static int g_session_off;   // the last activation failed (another app or a call still held the session): tried again when the app becomes active
// Default to stereo (2 channels, clamped to the route's maximum on mono routes): unlike macOS, iOS has no HDMI speaker-layout setting or API
// (AVAudioSession.supportedOutputChannelLayouts is empty for HDMI), and many USB-C HDMI adapters and TVs advertise 6-8 channels in EDID while only playing 2-ch LPCM.
// Set DM_AUDIO_CHANNELS=6 (or 0 / auto) for 5.1 on routes with maximumOutputNumberOfChannels >= 6. Asked at activation and on each route change (front_ios_audio_watch),
// including an explicit 2-channel request when an HDMI route opens at 6 channels on its own (GitHub issue #3826)
static void front_ios_audio_channels(AVAudioSession *s, NSString *route_port) {   /* r181 (01-5): puerto ya leido por el observador de ruta, nil = leerlo aqui */
    NSError *e = nil;
    NSInteger most = s.maximumOutputNumberOfChannels;
    const char *env = getenv("DM_AUDIO_CHANNELS");
    /* r146 (01-4): el valor crudo enorme iba al parser en cada
     * activacion/cambio de ruta (el log ya acotaba con env_log);
     * ningun valor legitimo (2/6/0/auto) pasa de 256: centinela
     * invalido corto, plan invalid_env y estereo, log del original. */
    const char *env_plan = env && strnlen(env, 257) > 256 ? "?" : env;
    NSInteger out_now = s.outputNumberOfChannels;   /* r163 (01-8): se pedia tres veces por activacion/cambio de ruta (plan, comparacion y guardado de la linea) */
    dm_ios_audio_channel_plan plan = dm_ios_audio_channel_plan_for(most, out_now, s.preferredOutputNumberOfChannels, env_plan);
    __auto_type plan_inv = plan.invalid_env; __auto_type plan_cap = plan.capped;   /* r180 (01-10): campos del plan releidos en el dedup, el guardado y los avisos por activacion/cambio de ruta */
    __auto_type plan_from = plan.from_env; __auto_type plan_want = plan.want;   /* r180 (01-10) */
    /* r111 (01-6): r110 dedupio la linea de ruta, pero estos tres
     * avisos se repetian en cada activacion/cambio de ruta. */
    /* r153 (01-8): la clave de dedup se formateaba en cada
     * activacion/cambio de ruta aunque nada cambiara; campos
     * escalares y el env acotado comparados sin formatear. */
    static int last_inv, last_cap, last_from; static long last_want; static char last_env[300]; static int chan_valid;
    const char *env_key = env_log(env ?: "");
    BOOL chan_log_new = !chan_valid || last_inv != plan_inv || last_cap != plan_cap || last_from != plan_from || last_want != (long)plan_want || strcmp(last_env, env_key);   /* r180 (01-10) */
    if (chan_log_new) { chan_valid = 1; last_inv = plan_inv; last_cap = plan_cap; last_from = plan_from; last_want = (long)plan_want; strlcpy(last_env, env_key, sizeof last_env); }   /* r180 (01-10) */
    if (plan_inv && chan_log_new)   /* r180 (01-10) */
        LOG("audio session: ignoring invalid DM_AUDIO_CHANNELS=\"%s\"; using stereo (expected 2, 6, 0, or auto)", env_key);   /* r125 (01-4); r163 (01-8): env_log otra vez, env_key ya es esa copia saneada */
    if (plan_cap && chan_log_new)   /* r180 (01-10) */
        LOG("audio session: output channels capped to 2 (%s)", plan_from ? "DM_AUDIO_CHANNELS" : "iOS default; set DM_AUDIO_CHANNELS=6 for 5.1");   /* r180 (01-10) */
    /* r115 (01-2): el error de canales colgaba del dedup del plan: si
     * la primera activacion con ese plan acertaba y una posterior con
     * el mismo plan fallaba, no se registraba nunca. Dedup propio por
     * mensaje, rearmado al acertar, como los errores de sesion de
     * r114 (01-4). */
    /* r163 (01-9): el mensaje se formateaba en cada fallo repetido
     * solo para compararlo con el ya dicho; dedup por (want,
     * descripcion) y formatear solo al decirlo, como canales/ruta. */
    static NSString *last_chan_desc; static long last_chan_want; static int last_chan_valid;
    if (plan.set_preferred && ![s setPreferredOutputNumberOfChannels:plan_want error:&e]) {   /* r180 (01-10) */
        NSString *desc = e.localizedDescription ?: @"(null)";   /* como el %@ de antes */
        if (!last_chan_valid || last_chan_want != (long)plan_want || ![desc isEqualToString:last_chan_desc]) {   /* r180 (01-10) */
            last_chan_valid = 1; last_chan_want = (long)plan_want; last_chan_desc = desc;   /* r180 (01-10) */
            LOG("[RED] audio session: %ld output channels could not be set: %s", (long)plan_want, desc.UTF8String ?: "");   /* r180 (01-10); r226 (01-3) */
        }
    } else { last_chan_valid = 0; last_chan_desc = nil; }   /* r116 (01-6): tambien cuando el plan ya no pide porque ya se esta en los canales queridos; si no, el mismo fallo mas tarde quedaba silenciado como el mismo episodio */
    /* r110 (01-8): la misma linea en cada activacion de sesion */
    /* r153 (01-8): idem la linea de ruta: comparar puerto/canales
     * sin formatear; formatear solo si cambia. */
    static char last_port[128]; static long last_out, last_most; static int route_valid;
    const char *port = (route_port ?: s.currentRoute.outputs.firstObject.portType).UTF8String ?: "(none)";   /* r181 (01-5) */
    if (!route_valid || last_out != (long)out_now || last_most != (long)most || strcmp(last_port, port)) {   /* r163 (01-8) */
        route_valid = 1; last_out = (long)out_now; last_most = (long)most; strlcpy(last_port, port, sizeof last_port);
        LOG("audio session: route %s, output channels %ld (route maximum %ld)", port, (long)out_now, (long)most);
    }
}
void front_ios_audio_session(void) {
    AVAudioSession *s = AVAudioSession.sharedInstance; NSError *e = nil;
    // Mix with other apps while muted so music or podcasts keep playing; otherwise keep exclusive Playback so the ring/silent switch does not mute the game.
    AVAudioSessionCategoryOptions opts = dm_audio_muted() ? AVAudioSessionCategoryOptionMixWithOthers : 0;
    /* r114 (01-4): los errores se repetian en cada activacion, como las
     * lineas de exito antes de r110/r111/r113; r114 (01-10): el fallo
     * de sample rate se tragaba con error:nil sin registrar. */
    /* r163 (01-9): cada fallo repetido formateaba su mensaje solo
     * para que el dedup lo descartara; dedup por (clase,
     * descripcion) y la linea se registra al decirla, la misma. */
    static NSString *last_err_desc; static int last_err_kind; __block BOOL had_err = NO;
    void (^audio_err)(int, NSString *) = ^(int kind, NSString *desc) {
        had_err = YES;
        NSString *d = desc ?: @"(null)";   /* como el %@ de antes */
        if (kind == last_err_kind && [d isEqualToString:last_err_desc]) return;
        last_err_kind = kind; last_err_desc = d;
        static const char *const kinds[] = {"", "audio session category could not be set", "audio session sample rate could not be set",
                                            "audio session I/O buffer duration could not be set", "audio session activation failed"};
        LOG("[RED] %s: %s", kinds[kind], d.UTF8String ?: "");   /* r226 (01-3) */
    };
    /* r158 (01-3): los tres setters en cada activacion aunque ya valieran eso (vuelta a primer plano, mute, reset); setActive sigue siempre, que es lo que reactiva. */
    if (![s.category isEqualToString:AVAudioSessionCategoryPlayback] || s.categoryOptions != opts) {
        if (![s setCategory:AVAudioSessionCategoryPlayback withOptions:opts error:&e]) audio_err(1, e.localizedDescription);   /* r163 (01-9) */
    }
    if (s.preferredSampleRate != 48000 && ![s setPreferredSampleRate:48000 error:&e]) audio_err(2, e.localizedDescription);   /* r163 (01-9) */
    if (s.preferredIOBufferDuration != 0.005 && ![s setPreferredIOBufferDuration:0.005 error:&e]) audio_err(3, e.localizedDescription);
    BOOL active = [s setActive:YES error:&e];
    if (!active) audio_err(4, e.localizedDescription);
    /* r115 (01-8): g_session_off solo miraba setActive; si setCategory
     * fallaba (SoloAmbient, sigue el interruptor de silencio) pero la
     * activacion acertaba, al volver a primer plano no se reintentaba
     * y el juego quedaba mudo con el telefono en silencio. Cualquier
     * paso fallido deja la sesion por reintentar. */
    g_session_off = had_err;
    if (!had_err) { last_err_kind = 0; last_err_desc = nil; }   /* r114 (01-4): una activacion limpia rearma el aviso; r163 (01-9) */
    /* r113 (01-5): la misma linea en cada activacion, como la ruta de r110 (01-8). */
    /* r155 (01-8): la clave de dedup se formateaba como
     * NSString en cada activacion aunque nada cambiara, el
     * residual de r153 (01-8) en canales/ruta. Buffer fijo y
     * strcmp; la linea registrada es la misma. */
    /* r156 (01-4): snprintf por activacion solo para comparar;
     * comparar los escalares ya redondeados como se imprimen
     * (%.0f Hz, %.2f ms) y formatear solo si la linea cambia. */
    static long long last_hz = -1, last_ms100 = -1;
    double rate = s.sampleRate, buf = s.IOBufferDuration;   /* r181 (01-4): releidos en el LOG, podian diferir de lo comparado */
    /* r190 (01-5): llrint de NaN/infinito/enorme es UB; la
     * sesion corrupta se anota como -1 y el log sigue igual. */
    long long hz = isfinite(rate) && rate >= 0 && rate < 1e9 ? llrint(rate) : -1;
    long long ms100 = isfinite(buf) && buf >= 0 && buf < 1e4 ? llrint(buf * 100000) : -1;
    if (hz != last_hz || ms100 != last_ms100) {
        last_hz = hz; last_ms100 = ms100;
        LOG("audio session: sample rate %.0f Hz, I/O buffer %.2f ms (asked for 5 ms)", rate, buf * 1000);
    }
    front_ios_audio_channels(s, nil);   /* r181 (01-5) */
}
// The channels the route takes now (hle_audio.c decides the output from it: six only when the session has six)
int dm_ios_output_channels(void) {   /* r145 (01-9): cast NSInteger->int sin cota, como screen_refresh r144 */
    NSInteger n = AVAudioSession.sharedInstance.outputNumberOfChannels;
    return n < 0 ? 0 : n > INT_MAX ? INT_MAX : (int)n;
}

// Real audio output is suspended (the silent sink paces the game) while the app is in the background or another audio session has interrupted ours (Siri, an alarm, a call).
// Without the interruption observer the AudioUnits stayed "started" while iOS no longer called them, and a game waiting for its buffers back lost its sound until restart.
// All of this runs on the main queue, like the scene callbacks
static int g_audio_bg, g_audio_intr;
static void front_ios_audio_apply(void) { dm_audio_suspend(g_audio_bg || g_audio_intr); }
static void front_ios_audio_mute_changed(void) { front_web_mute_changed();   /* r112 (01-5) */ if (!g_audio_bg && !g_audio_intr) front_ios_audio_session(); }
static BOOL front_ios_same_outputs(NSArray<AVAudioSessionPortDescription *> *previous, NSArray<AVAudioSessionPortDescription *> *current) {
    NSUInteger n_out = current.count;   /* r167 (01-5): current.count en la comparacion y por vuelta */
    if (previous.count != n_out) return NO;
    for (NSUInteger i = 0; i < n_out; i++) {
        AVAudioSessionPortDescription *a = previous[i], *b = current[i];
        if (![a.UID isEqualToString:b.UID] || ![a.portType isEqualToString:b.portType]) return NO;
    }
    return YES;
}
static void front_ios_audio_watch(void) {
    /* r218 (01-3): idem power_watch; duplicado, cada
     * interrupción/ruta/reset reactivaba la sesión y llamaba a
     * dm_audio_reset una vez por copia del observer. */
    static int audio_watch_on;
    if (audio_watch_on) return;
    audio_watch_on = 1;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:AVAudioSessionInterruptionNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        NSDictionary *info = n.userInfo;   /* r172 (01-10): userInfo pedido para tipo y razon de la interrupcion */
        NSUInteger type = [info[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue], reason = [info[AVAudioSessionInterruptionReasonKey] unsignedIntegerValue];
        if (type == AVAudioSessionInterruptionTypeBegan) { LOG("audio session: interrupted (reason %lu)", (unsigned long)reason); g_audio_intr = 1; }
        else if (type == AVAudioSessionInterruptionTypeEnded) {
            LOG("audio session: interruption ended"); g_audio_intr = 0;
            if (!g_audio_bg) front_ios_audio_session();
        } else {   /* r144 (01-5): un tipo desconocido contaba como fin y reactivaba contra la otra app */
            LOG("[RED] audio session: unknown interruption type %lu; keeping the interruption state", (unsigned long)type);
            return;
        }
        front_ios_audio_apply();
    }];
    // Reapply the channel preference first. A changed output can also interrupt callbacks at the same channel count.
    [nc addObserverForName:AVAudioSessionRouteChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        NSDictionary *info = n.userInfo;   /* r172 (01-10): userInfo pedido para razon y ruta anterior */
        NSUInteger reason = [info[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue];
        AVAudioSession *session = AVAudioSession.sharedInstance;
        AVAudioSessionRouteDescription *previous = info[AVAudioSessionRouteChangePreviousRouteKey];
        NSArray<AVAudioSessionPortDescription *> *cur_outputs = session.currentRoute.outputs;   /* r181 (01-5): la ruta se materializaba otra vez en front_ios_audio_channels para el puerto */
        BOOL moved = previous ? !front_ios_same_outputs(previous.outputs, cur_outputs)
                              : reason != AVAudioSessionRouteChangeReasonCategoryChange;
        /* r116 (01-7, sospecha): sin cambio de salidas y razon
         * CategoryChange se retornaba sin repedir canales: el mute
         * cambia la categoria (MixWithOthers) y pide los canales en el
         * acto, antes de que iOS aplique la nueva ruta, y el conteo
         * podia quedar viejo (2 en mezcla frente a 6 en exclusiva).
         * Se repiden y se avisa abajo si el conteo cambio, como en un
         * cambio de ruta. */
        int old_channels = dm_audio_route();
        front_ios_audio_channels(session, cur_outputs.firstObject.portType ?: @"(none)");   /* r181 (01-5) */
        if (moved || (session.outputNumberOfChannels >= 6 ? 6 : 2) != old_channels) {
            LOG("audio session: output route changed (reason %lu)", (unsigned long)reason);
            dm_audio_route_changed();
        }
    }];
    [nc addObserverForName:AVAudioSessionMediaServicesWereResetNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        (void)n; LOG("audio session: the media services were reset; setting the session and the outputs up again");
        /* r110 (01-5): en fondo/interrumpida no reactivar la sesion */
        if (!g_audio_bg && !g_audio_intr) front_ios_audio_session();
        dm_audio_reset();
    }];
}

// Scene lifecycle (called by SceneDelegate in main.m): 0 resign active, 1 enter background, 2 return to foreground, 3 become active.
// The screen stays on while the game is active: only touches reset the idle timer, so with a controller (or during a cutscene) the screen dimmed and locked mid-game
// Cloud saves (save_sync.h): what the game committed goes out before iOS suspends the app, without the sender's quiet wait. iOS gives a background task about half a minute
static _Atomic int g_app_background;   /* r206 (01-6): puesto en front_ios_focus_event (main), leido por la cola del flush */
static void save_sync_background(void) {
    /* r149 (01-5): cada entrada a fondo encolaba su tarea y su
     * flush de hasta 20 s; ciclos rapidos fondo/primer plano con
     * un flush en curso acumulaban flushes y background tasks.
     * Uno en vuelo y, si entra a fondo otra vez mientras tanto,
     * una repeticion al terminar (lo comprometido despues del
     * primer flush tambien sale), con una sola tarea. */
    static _Atomic int in_flight, again;
    /* r160 (01-5): con flush en vuelo, exchange por entrada a
     * fondo; cargar primero y reintentar si el flush termino
     * entre el again y la comprobacion (no perder la repeticion). */
    for (;;) {
        if (!atomic_load(&in_flight)) { if (!atomic_exchange(&in_flight, 1)) break; continue; }
        atomic_store(&again, 1);
        if (atomic_load(&in_flight)) return;
    }
    UIApplication *app = UIApplication.sharedApplication;
    __block UIBackgroundTaskIdentifier task = UIBackgroundTaskInvalid;
    void (^end)(void) = ^{ if (task != UIBackgroundTaskInvalid) { [app endBackgroundTask:task]; task = UIBackgroundTaskInvalid; } };   // on the main queue, as the expiry handler runs
    task = [app beginBackgroundTaskWithName:@"cloud save" expirationHandler:end];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        do {
            atomic_store(&again, 0);
            if (!save_sync_flush(20000)) LOG("front end: the save did not reach the cloud before the app was suspended; it goes after the next save or at the next start");
            /* r206 (01-6): ciclos rapidos fondo/primer plano ponian
             * again en cada entrada y el bucle repetia flushes de
             * hasta 20 s ya en primer plano, compitiendo con el
             * juego; repetir solo si la app sigue en fondo (la
             * siguiente entrada a fondo vuelve a pedirlo). */
        } while (atomic_load(&again) && atomic_load(&g_app_background));
        atomic_store(&in_flight, 0);
        /* Una entrada a fondo entre el ultimo again y soltar
         * in_flight puso again sin encolar nada: relanzar. */
        if (atomic_load(&again) && atomic_load(&g_app_background)) dispatch_async(dispatch_get_main_queue(), ^{ save_sync_background(); });
        dispatch_async(dispatch_get_main_queue(), end);
    });
}

/* r246 (01-3): al volver, nadie releia la pantalla ni las
 * caches termica/Low Power: brillo, Hz, EDR, modo y Low Power
 * avisan por notificacion, pero un cambio hecho con la app
 * suspendida (Low Power en Ajustes, otra pantalla/TV al
 * volver) dependia de que el aviso llegara tras la
 * reanudacion, y sin layout nuevo tampoco habia refresco.
 * Como la sesion de audio, que se reaplica al volver: releer
 * lo vigente en primer plano y en activa. La resiembra
 * repite hasta estabilizar, como r242 (01-2), porque el
 * observer termico corre fuera de main. */
static void front_ios_resume_refresh(void) {
    if (atomic_load(&g_power_watch_on)) {
        NSProcessInfo *info = NSProcessInfo.processInfo;
        for (;;) {
            int thermal = (int)info.thermalState, lpm = info.lowPowerModeEnabled;
            thermal_store(thermal);   /* r256 (02-3) */
            atomic_store(&g_low_power_cache, lpm);
            if ((int)info.thermalState == thermal && info.lowPowerModeEnabled == lpm) break;
        }
    }
    screen_refresh();
}

void front_ios_focus_event(int ev) {
    if (!g_layer) return;
    /* r227 (01-1): dm_gfx_suspend es un contador con varios
     * duenos (fondo, pausa oe, lifecycle) y el freeze va por
     * motivo: un fondo repetido (onAppear de SwiftUI que se
     * repite ya en fondo, replay del arranque) sumaba un
     * suspend que el unico primer plano no deshacia y la
     * puerta grafica quedaba cerrada; y un primer plano sin
     * fondo previo restaba el suspend de otro dueno. Solo la
     * transicion de este front toca la pareja contador/freeze;
     * el resto del evento se repite como antes. Main thread. */
    static int focus_bg;
    static int focus_inactive;   /* r252 (01-2): resign ya aplicado, no repetirlo al entrar en fondo */
    switch (ev) {
        /* r251 (01-3): al resignar (Control Center, llamada,
         * banner) el idle timer seguia desactivado y la
         * pantalla no se bloqueaba nunca con el juego en
         * pausa de foco: bateria por una pantalla encendida
         * sin nadie jugando. Se devuelve al sistema y el
         * caso 3 lo vuelve a desactivar al activarse, como
         * ya hacia tras el fondo (caso 1). */
        case 0:
            /* r252 (01-2): un 0 con focus_bg puesto no es un
             * resign: es el inactive de vuelta a primer plano
             * mal rotulado (onAppear de la ventana ya en fondo
             * manda 0, no 2). Tratarlo como resign dejaba la
             * puerta grafica cerrada y el freeze puesto hasta
             * el siguiente ciclo fondo/primer plano, porque el
             * 3 no los deshacia. Es el camino del caso 2. */
            if (focus_bg) {
                atomic_store(&g_app_background, 0);
                front_ios_resume_refresh();
                dm_gfx_suspend(0); guest_clock_freeze_for(1, 0); focus_bg = 0;
                g_audio_bg = 0; if (!g_audio_intr) front_ios_audio_session();
                front_ios_audio_apply(); dm_focus_set(2);
                break;
            }
            UIApplication.sharedApplication.idleTimerDisabled = NO; dm_movie_active(0); dm_gamepad_inactive(); focus_inactive = 1; dm_focus_set(2); break;
        case 1:
            atomic_store(&g_app_background, 1);   /* r206 (01-6) */
            UIApplication.sharedApplication.idleTimerDisabled = NO;
            /* r252 (01-2): antes del foco de fondo, como el
             * resign suelta antes del foco inactive. */
            if (!focus_bg && !focus_inactive) { dm_movie_active(0); dm_gamepad_inactive(); focus_inactive = 1; }
            dm_focus_set(3);
            g_audio_bg = 1;
            front_ios_audio_apply();
            { int first_bg = !focus_bg; focus_bg = 1;
              /* r252 (01-2): fondo sin resign previo (la ventana
               * nace en fondo y el replay del arranque solo
               * manda el 1): pelicula y mando nunca se
               * inactivaban y el decodificador podia pedir
               * hardware en segundo plano. Solo si el resign no
               * lo hizo ya; el 3 lo reactiva como siempre. */
              if (first_bg) guest_clock_freeze_for(1, 1);
              /* r263 (01-3): un fondo repetido (onAppear ya
               * en fondo) encolaba otro flush de nube de
               * hasta 20 s con su tarea de fondo; el flush
               * es de la entrada, no de cada aviso. La
               * siguiente entrada real lo vuelve a pedir. */
              if (first_bg) save_sync_background();
              if (first_bg) dm_gfx_suspend(1); }
            break;
        case 2:
            /* r252 (01-2): un 2 sin fondo previo (replay en
             * activa) bajaba el foco a inactive y reactivaba la
             * sesion de audio sin que viniera un 3 despues que
             * lo deshiciera. Sin transicion de fondo no hay
             * nada que reanudar. */
            if (!focus_bg) break;
            atomic_store(&g_app_background, 0); front_ios_resume_refresh(); if (focus_bg) { dm_gfx_suspend(0); guest_clock_freeze_for(1, 0); focus_bg = 0; } g_audio_bg = 0; if (!g_audio_intr) front_ios_audio_session();   /* r112 (01-1): volver a primer plano interrumpida reactivaba la sesion contra la otra app */ front_ios_audio_apply(); dm_focus_set(2); break;
        case 3:   // Becoming active again also ends an interruption whose "ended" never came (not every one sends it), and retries a session that would not activate on the way back
            UIApplication.sharedApplication.idleTimerDisabled = YES;
            /* r252 (01-2): activa sin pasar por el 2 (secuencia
             * 1 -> 3): la puerta grafica y el freeze del fondo
             * quedaban puestos con el juego ya en activa. El 3
             * completa la vuelta como el 2; en la secuencia
             * normal focus_bg ya es 0 y no cambia nada. */
            if (focus_bg) {
                atomic_store(&g_app_background, 0);
                dm_gfx_suspend(0); guest_clock_freeze_for(1, 0); focus_bg = 0;
                g_audio_bg = 0;
            }
            focus_inactive = 0;
            front_ios_resume_refresh();   /* r246 (01-3): tambien tras un resign sin fondo (Control Center) */
            dm_fstep_settle();   /* r246 (02-3): la pausa corta no es coste de la escena */
            if (g_audio_intr) { LOG("audio session: active again with no interruption-ended notice; resuming"); g_audio_intr = 0; g_session_off = 1; }
            if (g_session_off) front_ios_audio_session();
            front_ios_audio_apply(); dm_gamepad_active(); dm_focus_set(1); dm_movie_active(1);
            dm_prewarm_upload_schedule();
            break;
    }
}

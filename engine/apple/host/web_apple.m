// Offline HTML pages in a web view (front.h front_web_*; hle_web.c drives them): a WKWebView over the game picture, on the Mac (front_mac.m) and the iPhone (front_ios.m) alike.
// The page is served from its HtmlDocument folder through a scheme of its own (dmweb://doc/<document path>), so its scripts may read its other files (the pause menu's sounds
// are XMLHttpRequests). A script at document start gives it the Switch browser's JavaScript extension and controller (SHIM below): window.nx (addEventListener("message"),
// sendMessage, endApplet, the footer's setAssign / unsetAssign, playSystemSe silent, playReport's counters dropped, anything else at any depth a logged no-op),
// navigator.getGamepads as the browser maps the controller (the standard mapping: 0 B, 1 A, 2 Y, 3 X, 4 L, 5 R, 6 ZL, 7 ZR, 8 −, 9 +, 10 / 11 stick presses, 12-15 up down
// left right), and key events: the D-pad and the left stick are the arrow keys with key repeat, and the browser's spatial navigation as their default action (the focus moves
// to the nearest focusable element that way, unless the page prevented the key or moved the focus itself); at load the first element in tab order takes the focus. A runs the assigned footer callback or sends
// keyCode 32 (as the pause menu reads it) and clicks the focused link or button when the page does not take it. B goes back, or ends the page from its first one
// (exit reason 1), unless the page took B over with nx.footer. The page ends when it loads a URL under its callback URL (exit reason 3), or when it calls window.close()
// (exit reason 4, no last URL); other URLs outside the document are refused.
// Input: hle_hid.c's state while the page is shown (dm_input_peek: the keyboard, every controller, DM_CTL), sent to the page 60 times a second; buttons held when it appears count
// only once released. A click or touch on the page focuses what it lands on and presses A there. The page is transparent where it draws nothing, over the game's picture; its
// 1280x720 is fitted to the game's 16:9 picture. Its sounds follow the host's audio (DM_AUDIO; silent on the Mac by default)
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
typedef UIView DmView;
#else
#import <Cocoa/Cocoa.h>
typedef NSView DmView;
#endif
#import <WebKit/WebKit.h>
#include "dm.h"
#include "dm_input.h"
#include "front.h"
#include <limits.h>   /* r116 (01-8): LLONG_MAX */

void front_web_attach(DmView *box);   // front_mac.m / front_ios.m: puts the page's view over the game picture (main thread)
void front_web_detach(DmView *box);   // and takes it away again, handing the keyboard focus back to the game
int dm_audio_muted(void);             // hle_audio.c: process-wide mute (DM_AUDIO_MUTE / live toggle)

static NSString *const SHIM = @R"JS(
(function () {
  if (window.__dm) return;
  var cfg = window.__dm_cfg || {};
  /* r122 (01-3): un iframe creado tras silenciar nacia con el cfg del
   * arranque (muted viejo); hereda el mute vivo del padre. */
  try { if (window.parent !== window && window.parent.__dm_cfg) cfg.muted = !!window.parent.__dm_cfg.muted; } catch (e) {}
  var txt = function (v) { try { return String(v); } catch (e) { return '[sin texto]'; } };   /* r122 (01-9) */
  /* r121 (01-2): el corte a 4000 de r120 (01-5) solo estaba en
   * console.*: un error/once enorme viajaba entero al host. Todo log
   * se corta en post; msg es del guest y va entero. */
  var post = function (m) { try { if (m && m.k === 'log' && typeof m.d === 'string' && m.d.length > 4000) m = {k: 'log', d: m.d.slice(0, 4000)}; window.webkit.messageHandlers.dm.postMessage(m); } catch (e) {} };
  ['log', 'warn', 'error'].forEach(function (k) {
    var f = console[k];
    /* r120 (01-5): String() de un objeto sin prototipo lanzaba dentro
     * del console de la pagina, y un argumento enorme iba entero al
     * host antes del corte de r119 (01-6). */
    console[k] = function () { var d; try { d = k + ': ' + Array.prototype.map.call(arguments, function (a) { try { return String(a); } catch (e) { return '[sin texto]'; } }).join(' '); } catch (e) { d = k + ': [sin texto]'; } post({k: 'log', d: d.slice(0, 4000)}); return f.apply(console, arguments); };
  });
  window.addEventListener('error', function (e) { post({k: 'log', d: 'error: ' + (e.message || 'sin mensaje') + ' (' + (e.filename || '') + ':' + (e.lineno || 0) + ')'}); });   /* r121 (01-2) */
  var seen = Object.create(null);   /* r121 (01-3): claves de la pagina (__proto__/constructor) rompian el diccionario */
  var once = function (key, text) { if (!seen[key]) { seen[key] = 1; post({k: 'log', d: text}); } };
  // What the host does not implement is a logged no-op, at any depth (nx.playReport.incrementCounter as much as nx.foo): a function whose own properties are such no-ops too
  var noop = function (name) {
    var f = function () { once(name, 'nx.' + name + ' is not implemented by the host; ignored'); };
    return new Proxy(f, {get: function (t, p) { return p in t || typeof p !== 'string' || p === 'then' || p === 'toJSON' ? t[p] : noop(name + '.' + p); }});
  };
  var stub = function (o, prefix) {
    return new Proxy(o, {get: function (t, p) { return p in t || typeof p !== 'string' || p === 'then' || p === 'toJSON' ? t[p] : noop(prefix + p); }});
  };
  var nop = function () {};
  // The footer's buttons: true = the browser's own action (B: back), false = none (unsetAssign), a function = the page's
  var assign = Object.assign(Object.create(null), {B: true});   /* r121 (01-3) */
  var listeners = Object.create(null);   /* r121 (01-3): addEventListener('__proto__') lanzaba en indexOf */
  var nx = {
    /* r120 (01-4): el mismo listener dos veces recibia cada mensaje
     * dos veces; el navegador lo registra una. */
    addEventListener: function (t, f) { t = txt(t); var l = listeners[t] = listeners[t] || [];   /* r122 (01-9): Symbol/objeto sin texto lanzaba */ if (typeof f === 'function' && l.indexOf(f) < 0) l.push(f); },
    removeEventListener: function (t, f) { t = txt(t); listeners[t] = (listeners[t] || [])   /* r122 (01-9) */.filter(function (x) { return x !== f; }); },
    /* r121 (01-1): gemelo del console de r120 (01-5): String() de un
     * objeto sin prototipo lanzaba y el mensaje no llegaba. */
    sendMessage: function (s) { post({k: 'msg', d: txt(s)}); return true; },   /* r122 (01-9): mismo txt */
    endApplet: function () { post({k: 'end', r: 0}); },
    setCursorScrollSpeed: nop,
    // The browser's system sounds (focus moves, decisions, the footer: SeWebNaviFocus, SeWebLinkDecide, SeFooterDecideBack…) are the web applet's own data, which the host
    // does not have: silent
    playSystemSe: function (name) { name = txt(name); once('se ' + name, 'nx.playSystemSe("' + name + '"): the host has no system sounds; silent'); },   /* r122 (01-9): Symbol lanzaba en la concatenacion */
    // Play reports are the console's usage telemetry: nothing to send them to
    playReport: stub({setCounterSetIdentifier: nop, incrementCounter: nop}, 'playReport.'),
    footer: stub({
      setAssign: function (b, label, fn) { assign[txt(b)] = typeof fn === 'function' ? fn : true; },   /* r122 (01-9) */
      unsetAssign: function (b) { assign[txt(b)] = false; },   /* r122 (01-9) */
      setFixed: function () {}
    }, 'footer.')
  };
  window.nx = stub(nx, '');
  // The browser's own close(): the Switch's web applet ends with exit reason 4 (window closed, no last URL). Pages use it as their confirm button with no navigation
  window.close = function () { post({k: 'end', r: 4}); };

  // Sounds follow the host's audio: every connection to the speakers goes through one master gain per context, whose value follows the mute
  // (the sounds still play and end, for pages that wait for them)
  if (window.AudioNode) {   /* r112 (01-5): siempre instalado; r116 (01-2): el gain va siempre en la ruta, no solo si ya estaba silenciado al conectar */
    var connect = AudioNode.prototype.connect, disconnect = AudioNode.prototype.disconnect, quiet = new WeakMap(), gains = [];
    var master = function (dst) {
      gains = gains.filter(function (g) { return g.context.state !== 'closed'; });   /* r117 (01-4): gains retenia cada contexto creado por la pagina para siempre; solo __dm_mute podaba los cerrados */
      var g = quiet.get(dst.context);
      if (!g) { g = dst.context.createGain(); g.gain.value = cfg.muted ? 0 : 1; connect.call(g, dst); quiet.set(dst.context, g); gains.push(g); }
      return g;
    };
    AudioNode.prototype.connect = function (dst) {
      if (dst instanceof AudioDestinationNode) {
        var args = [master(dst)];
        if (arguments.length > 1) args.push(arguments[1]);
        if (arguments.length > 2) args.push(arguments[2]);
        connect.apply(this, args);
        return dst;
      }
      return connect.apply(this, arguments);
    };
    AudioNode.prototype.disconnect = function (dst) {   /* r116 (01-2): disconnect(destination) desconecta del gain maestro, que es donde la fuente quedo conectada */
      if (dst instanceof AudioDestinationNode && quiet.get(dst.context)) {
        var args = Array.prototype.slice.call(arguments); args[0] = quiet.get(dst.context);
        return disconnect.apply(this, args);
      }
      return disconnect.apply(this, arguments);
    };
    window.__dm_mute = function (m) {   /* r116 (01-2): el mute vivo alcanza el grafo ya conectado, en los dos sentidos */
      cfg.muted = !!m;
      gains = gains.filter(function (g) { return g.context.state !== 'closed'; });
      gains.forEach(function (g) { try { g.gain.value = m ? 0 : 1; } catch (e) {} });
      /* r121 (01-7): el mute vivo solo se evaluaba en el frame
       * principal: el media y el grafo de un iframe seguian sonando.
       * Cada frame trata su media (marcando solo lo que silencia,
       * r119 (01-4)) y reenvia a sus subframes del mismo origen. */
      document.querySelectorAll('audio,video').forEach(function (el) {
        if (m) { if (!el.muted) { el.muted = true; if (el.dataset) el.dataset.dmMuted = '1'; } }
        else if (el.dataset && el.dataset.dmMuted) { el.muted = false; delete el.dataset.dmMuted; }
      });
      for (var i = 0; i < window.frames.length; i++) { try { var fr = window.frames[i]; if (fr.__dm_mute) fr.__dm_mute(m); } catch (e) {} }
    };
    /* r119 (01-4): un elemento ya mudo por la pagina se marcaba
     * dmMuted igual y al desilenciar el host lo desmudecia contra la
     * pagina; solo se marca lo que el host silencia. */
    document.addEventListener('play', function (e) { if (cfg.muted && !e.target.muted) { e.target.muted = true; if (e.target.dataset) e.target.dataset.dmMuted = '1'; } }, true);   /* r112 (01-5) */
    /* r117 (01-3): un elemento media fuera del documento (new Audio())
     * no recibe el evento play en document ni lo alcanza el
     * querySelectorAll del mute vivo: sonaba silenciado y seguia mudo
     * al desilenciar. play() aplica el mute como el listener. */
    if (window.HTMLMediaElement) { var play = HTMLMediaElement.prototype.play;
      HTMLMediaElement.prototype.play = function () {
        if (cfg.muted && !this.muted) { this.muted = true; if (this.dataset) this.dataset.dmMuted = '1'; }   /* r119 (01-4) */
        /* r126 (01-2): con el host silenciado y el elemento ya mudo
         * por el host, el else desilenciaba en el segundo play(). */
        else if (!cfg.muted && this.dataset && this.dataset.dmMuted) { this.muted = false; delete this.dataset.dmMuted; }
        return play.apply(this, arguments);
      }; }
  }
  // The page's look as on the Switch: no focus ring when it asks for none, a sans-serif default with the button icons of the Nintendo extension font (the host's stand-in,
  // at their private-use code points), and its :focus rules on the focused element whether or not the window is focused (WebKit matches :focus only in the key window,
  // and on the iPhone the web view never takes the keyboard): each such rule is copied for [data-dm-focus], which follows the focus
  var style = function () {
    var m = document.querySelector('meta[name="focus-ring-visibility"]'), s = document.createElement('style');
    s.textContent = '@font-face{font-family:"dm-nx-ext";src:url("/__dm_font/nintendo_ext.ttf");unicode-range:U+E000-E1FF}' +
      'html{font-family:"dm-nx-ext",-apple-system,"Helvetica Neue",Helvetica,Arial,sans-serif;-webkit-tap-highlight-color:transparent;-webkit-user-select:none;-webkit-touch-callout:none}' +
      (m && m.content === 'hidden' ? ':focus,:focus-visible,[data-dm-focus]{outline:none!important}' : '');   /* r116 (01-4) */
    (document.head || document.documentElement).insertBefore(s, (document.head || document.documentElement).firstChild);
  };
  var mark = function (el) {
    var o = document.querySelectorAll('[data-dm-focus]');
    for (var i = 0; i < o.length; i++) if (o[i] !== el) o[i].removeAttribute('data-dm-focus');
    /* r116 (01-4): :focus-within se espeja a [data-dm-focus-within] en el elemento y sus ancestros */
    o = document.querySelectorAll('[data-dm-focus-within]');
    for (i = 0; i < o.length; i++) o[i].removeAttribute('data-dm-focus-within');
    if (el && el !== document.body && el !== document.documentElement && el.setAttribute) {
      el.setAttribute('data-dm-focus', '');
      for (var a = el; a && a.setAttribute; a = a.parentElement) a.setAttribute('data-dm-focus-within', '');
    }
  };
  // The button icons in any font: on the Switch a character no font of the page's list has comes from the system's fonts, the extension font among them, so a page may name
  // a family that does not exist (Mario Kart 8 Deluxe's footer: "none,NintendoExt0003") or its own font without the icons ("FontB",NintendoExt003). WebKit falls back to macOS's
  // fonts instead, which have no such glyphs (an empty box). Each family the page names that is its own (@font-face) or not installed here gets the host's extension font for
  // U+E000-E1FF as a face of that family, before the page's rules, so a page font that has the glyph still draws it; installed fonts (Arial, Helvetica) are left alone
  var GENERIC = /^(serif|sans-serif|monospace|cursive|fantasy|system-ui|math|emoji|fangsong|-apple-system|ui-.*|inherit|initial|unset|revert|revert-layer)$/i;
  var families = function (v, into) {
    (v || '').split(',').forEach(function (f) { f = f.trim().replace(/^(['"])(.*)\1$/, '$2'); if (f && !GENERIC.test(f)) into[f] = into[f] || 1; });
  };
  var installed = function (f) {   // a font of that name on this system: text measures differently from the generic family alone
    var c = installed.c || (installed.c = document.createElement('canvas').getContext('2d')), t = 'mmmmmmmmmmlli0WQ', g = ['monospace', 'serif'];
    return g.some(function (b) { c.font = '72px ' + b; var w = c.measureText(t).width; c.font = '72px ' + JSON.stringify(f) + ',' + b; return c.measureText(t).width !== w; });
  };
  /* r120 (01-2): una hoja deshabilitada o cuyo medio no casa ahora
   * (print, otra orientacion) se espejaba igual: su :focus y sus
   * fuentes se pintaban en pantalla contra la pagina. */
  var sheetLive = function (sh) {
    if (sh.disabled) return false;
    var mt = sh.media && sh.media.mediaText;
    return !mt || !window.matchMedia || window.matchMedia(mt).matches;
  };
  var importLive = function (r) {   /* r120 (01-2): el medio del propio @import */
    var mt = r.media && r.media.mediaText;
    return !mt || !window.matchMedia || window.matchMedia(mt).matches;
  };
  var extFaces = function (rules, named, own, seen) {   /* r120 (01-1): seen, hojas importadas ya descendidas */
    seen = seen || new Set();
    for (var i = 0; i < rules.length; i++) {
      var r = rules[i];
      if (window.CSSFontFaceRule && r instanceof CSSFontFaceRule) families(r.style.getPropertyValue('font-family'), own);
      else if (r.style) families(r.style.fontFamily, named);
      /* r119 (01-2): un @import no tiene cssRules propios, su hoja
       * cuelga de styleSheet: sus familias y su :focus no se veian. */
      /* r120 (01-1): un @import circular (a importa b, b importa a)
       * recursaba sin fin y tumbaba el shim; r120 (01-2): la hoja
       * importada deshabilitada o de otro medio tampoco se espeja. */
      if (r.styleSheet && r.styleSheet.cssRules && !seen.has(r.styleSheet) && sheetLive(r.styleSheet) && importLive(r)) { seen.add(r.styleSheet); try { extFaces(r.styleSheet.cssRules, named, own, seen); } catch (e) {} }
      if (r.cssRules) extFaces(r.cssRules, named, own, seen);
    }
  };
  var mirrored = new WeakSet();   /* r117 (01-7): hojas ya espejadas, para no duplicar al re-espejar las anadidas tras load */
  var mirrorEls = [];   /* r122 (01-2): {sh, el} copia generada por hoja, para sustituirla/retirarla */
  var linkWatched = new WeakSet();   /* r119 (01-1): <link> con su load ya escuchado */
  var facesDone = Object.create(null);   /* r118 (01-1): familias con su @font-face ya puesto; las inline se reescanean en cada mirror */
  var mirror = function () {
    var walk = function (rules, seen, out) {   /* r120 (01-1): seen, como en extFaces; r122 (01-2): out por hoja */
      seen = seen || new Set();
      for (var i = 0; i < rules.length; i++) {
        var r = rules[i];
        /* r116 (01-4): :focus-visible y :focus-within se copiaban sin espejar y no casaban nunca, como :focus antes del espejo */
        /* r117 (01-8): el reemplazo tambien tocaba un ":focus" dentro de
         * una cadena del selector (a[title=":focus"]) y la regla dejaba
         * de casar; las cadenas entrecomilladas van intactas. */
        if (r.selectorText && r.selectorText.indexOf(':focus') >= 0) out.push(r.cssText.replace(/"[^"]*"|'[^']*'|:focus-visible(?![-\w])|:focus-within(?![-\w])|:focus(?![-\w])/g, function (m) {
          return m.charAt(0) === '"' || m.charAt(0) === "'" ? m : m === ':focus-within' ? '[data-dm-focus-within]' : '[data-dm-focus]';
        }));
        /* r115 (01-9): solo @media se descendia; un :focus dentro de
         * @supports/@layer no se espejaba y el foco no se pintaba. Toda
         * regla de grupo se reenvuelve con su prelude (el cssText hasta
         * la primera llave: @media/@supports/@layer ...). */
        /* r119 (01-2): @import, como en extFaces: la hoja importada
         * no esta en document.styleSheets ni tiene cssRules propios. */
        else if (r.styleSheet && r.styleSheet.cssRules && !seen.has(r.styleSheet) && sheetLive(r.styleSheet) && importLive(r)) { seen.add(r.styleSheet); try { walk(r.styleSheet.cssRules, seen, out); } catch (e) {} }   /* r120 (01-1/01-2) */
        else if (r.cssRules) { var pre = (r.cssText || '').slice(0, (r.cssText || '').indexOf('{')).trim();
          var k = out.length; walk(r.cssRules, seen, out);
          /* r122 (01-5): CSS anidado (a { &:focus {} }): el prelude es
           * el selector padre, no un @; sin reenvolver, el &:focus
           * espejado quedaba suelto y no casaba nunca. */
          if (out.length > k && pre) out.splice(k, 0, pre + '{'), out.push('}'); }
      }
    };
    var named = Object.create(null), own = Object.create(null);   /* r121 (01-3): familia constructor/__proto__ nunca entraba */
    /* r121 (01-4): las hojas adoptadas no estan en styleSheets y su
     * :focus no se espejaba nunca. */
    var sheets = Array.prototype.slice.call(document.styleSheets);
    if (document.adoptedStyleSheets) sheets = sheets.concat(Array.prototype.slice.call(document.adoptedStyleSheets));
    var host = document.head || document.documentElement;   /* r119 (01-3) */
    /* r122 (01-2): la copia generada de una hoja deshabilitada o
     * retirada del documento seguia aplicando su :focus, y al
     * re-espejar (CSSOM/texto/href) se apilaba otra copia sin retirar
     * la vieja: un deleteRule no deshacia nada. Una copia por hoja,
     * sustituida en su sitio y retirada con su hoja. */
    mirrorEls = mirrorEls.filter(function (e) {
      if (sheets.indexOf(e.sh) >= 0 && sheetLive(e.sh)) return true;
      e.el.remove(); mirrored.delete(e.sh); return false;
    });
    for (var i = 0; i < sheets.length; i++) { var sh = sheets[i];
      if (mirrored.has(sh)) continue;
      if (!sheetLive(sh)) continue;   /* r120 (01-2): sin marcar: al habilitarla o casar su medio se espeja entonces */
      mirrored.add(sh);
      /* r119 (01-1): el observador dispara al anadir el <link>, antes
       * de que su CSS llegue: la hoja vacia quedaba marcada en
       * mirrored y al cargar nadie re-espejaba su :focus. Al load se
       * desmarca y se re-espeja (y se vuelve a escuchar, por si el
       * href cambia despues). */
      if (sh.ownerNode && sh.ownerNode.tagName === 'LINK' && !linkWatched.has(sh)) { linkWatched.add(sh);
        (function (sheet, node) { node.addEventListener('load', function () { linkWatched.delete(sheet); mirrored.delete(sheet); mirror(); }, {once: true}); })(sh, sh.ownerNode); }
      var out = [];
      try { walk(sh.cssRules, null, out); extFaces(sh.cssRules, named, own); } catch (e) {}
      var prev = null;
      mirrorEls = mirrorEls.filter(function (e) { if (e.sh === sh) { prev = e; return false; } return true; });
      if (out.length && host) {
        var el = document.createElement('style'); el.textContent = out.join('\n');
        if (prev && prev.el.isConnected) prev.el.replaceWith(el); else host.appendChild(el);
        if (el.sheet) mirrored.add(el.sheet);
        mirrorEls.push({sh: sh, el: el});
      } else if (prev) prev.el.remove();
    }
    var inl = document.querySelectorAll('[style]');
    for (i = 0; i < inl.length; i++) families(inl[i].style.fontFamily, named);
    /* r122 (01-2): la copia de cada hoja se puso arriba, en su sitio. */
    /* r118 (01-1): sin dedup, una familia en un style inline se
     * re-anadia en cada mirror y su <style> nuevo re-disparaba el
     * MutationObserver: bucle sin fin de mirror/DOM creciendo. */
    var faces = Object.keys(named).concat(Object.keys(own)).filter(function (f, k, a) { return a.indexOf(f) === k && !facesDone[f] && (own[f] || !installed(f)); }).map(function (f) { facesDone[f] = 1;
      return '@font-face{font-family:' + JSON.stringify(f) + ';src:url("/__dm_font/nintendo_ext.ttf");unicode-range:U+E000-E1FF}';
    });
    if (faces.length && host) { var e = document.createElement('style'); e.textContent = faces.join('\n'); host.insertBefore(e, host.firstChild); if (e.sheet) mirrored.add(e.sheet); }   /* r119 (01-3) */
    mark(document.activeElement);
    first();
  };
  /* r121 (01-4): insertRule/deleteRule/replace/replaceSync no mutan
   * el DOM: el observador nunca re-espejaba ese :focus. Se desmarca
   * la hoja y se re-espeja tras el cambio CSSOM. */
  if (window.CSSStyleSheet && CSSStyleSheet.prototype) {
    ['insertRule', 'deleteRule', 'replace', 'replaceSync'].forEach(function (name) {
      var orig = CSSStyleSheet.prototype[name];
      if (typeof orig !== 'function' || orig.__dm) return;
      var wrapped = function () {
        var sheet = this, r = orig.apply(this, arguments);
        var again = function () { mirrored.delete(sheet); setTimeout(mirror, 0); };
        if (r && typeof r.then === 'function') r.then(again, function () {}); else again();
        return r;
      };
      wrapped.__dm = 1;
      try { CSSStyleSheet.prototype[name] = wrapped; } catch (e) {}
    });
  }
  /* r122 (01-6): asignar document.adoptedStyleSheets no muta el DOM:
   * una hoja adoptada tras load nunca se espejaba. */
  try {
    var ad = Object.getOwnPropertyDescriptor(Document.prototype, 'adoptedStyleSheets');
    if (ad && ad.set && ad.configurable) Object.defineProperty(Document.prototype, 'adoptedStyleSheets', {
      configurable: true, enumerable: ad.enumerable,
      get: function () { return ad.get.call(this); },
      set: function (v) { ad.set.call(this, v); setTimeout(mirror, 0); }
    });
  } catch (e) {}
  document.addEventListener('focus', function (e) { mark(e.target); }, true);
  document.addEventListener('blur', function () { setTimeout(function () { mark(document.activeElement); }, 0); }, true);
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', style); else style();
  window.addEventListener('load', mirror);
  /* r117 (01-7): una hoja anadida tras load (style/link dinamico) nunca
   * se espejaba y su :focus no se pintaba; se re-espeja solo lo nuevo. */
  if (window.MutationObserver) new MutationObserver(function (ms) {
    for (var i = 0; i < ms.length; i++) {
      /* r118 (01-8): el texto de un <style> ya espejado cambiado
       * despues (textContent=) no se re-espejaba: la hoja quedaba en
       * mirrored con las reglas viejas. Se desmarca y se re-espeja. */
      if (ms[i].type === 'characterData') {
        var par = ms[i].target.parentElement;
        if (par && par.tagName === 'STYLE' && par.sheet) { mirrored.delete(par.sheet); setTimeout(mirror, 0); return; }
        continue;
      }
      /* r120 (01-2): habilitar una hoja o cambiar su medio/href no
       * anade nodos: sin mirar atributos nunca se re-espejaba. */
      if (ms[i].type === 'attributes') {
        var t = ms[i].target;
        if (t && (t.tagName === 'STYLE' || t.tagName === 'LINK')) { if (t.sheet) mirrored.delete(t.sheet); setTimeout(mirror, 0); return; }
        continue;
      }
      for (var j = 0; j < ms[i].addedNodes.length; j++) {
        var n = ms[i].addedNodes[j];
        /* r118 (01-8): una hoja dentro de un contenedor anadido de
         * una vez tampoco se veia: solo el nodo directo se miraba. */
        if (n.tagName === 'STYLE' || n.tagName === 'LINK' ||
            (n.querySelector && n.querySelector('style,link'))) { setTimeout(mirror, 0); return; }
      }
    }
  }).observe(document.documentElement, {childList: true, subtree: true, characterData: true, attributes: true, attributeFilter: ['disabled', 'media', 'href', 'rel']});   /* r120 (01-2) */

  // The controller: host bits (nn::hid::NpadButton: A0 B1 X2 Y3 LS4 RS5 L6 R7 ZL8 ZR9 +10 −11 left12 up13 right14 down15) in the standard mapping's order
  var STD = [1, 0, 3, 2, 6, 7, 8, 9, 11, 10, 4, 5, 13, 15, 12, 14];
  var cur = 0, unread = 0, axes = [0, 0, 0, 0];
  var pad = function () {
    var b = cur | unread; unread = 0;
    return {id: 'Nintendo Switch Controller', index: 0, connected: true, mapping: 'standard', timestamp: performance.now(),
            buttons: STD.map(function (k) { var p = (b >> k & 1) === 1; return {pressed: p, touched: p, value: p ? 1 : 0}; }), axes: axes.slice()};
  };
  try { Object.defineProperty(Navigator.prototype, 'getGamepads', {configurable: true, value: function () { return [pad(), null, null, null]; }}); } catch (e) {}

  // The Switch browser's spatial navigation: the D-pad moves the focus to the nearest focusable element in its direction, as the default action of the arrow key, so a page
  // that prevents the key (Mario Kart 8 Deluxe's Info pages turn Left / Right off) or moves the focus in its own handler (their wrap from the last entry to the first) keeps
  // what it did. With nothing in that direction the box the focus is in, or the page, scrolls. A synthetic key event has no default action in WebKit, so the host does it.
  // At load the first element in tab order takes the focus when the page gave it to none, as on the Switch, where there is always a focused element for A to press
  var FOCUSABLE = 'a[href],area[href],button,input,select,textarea,iframe,summary,[tabindex],[contenteditable]';
  var focused = function () { var a = document.activeElement; return a && a !== document.body && a !== document.documentElement ? a : null; };
  var candidates = function () {
    return Array.prototype.filter.call(document.querySelectorAll(FOCUSABLE), function (el) {
      if (el.tabIndex < 0 || el.disabled || (el.closest && el.closest('[inert]'))) return false;
      /* r122 (01-7): un descendiente de fieldset[disabled] no lleva
       * disabled propio y entraba como candidato (salvo el primer
       * legend, que el navegador deja vivo), y visibility:collapse
       * tampoco se ve. */
      var fs = el.closest && el.closest('fieldset[disabled]');
      if (fs) { var lg = el.closest('legend');
        if (!(lg && lg.parentElement === fs && fs.querySelector(':scope > legend') === lg)) return false; }
      var r = el.getBoundingClientRect(); if (r.width <= 0 || r.height <= 0) return false;
      var vis = getComputedStyle(el).visibility;
      return vis !== 'hidden' && vis !== 'collapse';
    });
  };
  var take = function (el) { el.focus(); return document.activeElement === el; };
  var firstDone = false;   /* r120 (01-3): el foco inicial es una vez, al cargar */
  var first = function () {
    /* r120 (01-3): mirror() llama a first() en cada mutacion: si la
     * pagina quitaba el foco a proposito, la siguiente hoja anadida
     * se lo devolvia al primer elemento. */
    if (firstDone) return;
    if (focused()) { firstDone = true; return; }
    var c = candidates().map(function (el, i) { return {el: el, k: el.tabIndex > 0 ? el.tabIndex : 1e9, i: i}; });
    c.sort(function (a, b) { return a.k - b.k || a.i - b.i; });   // positive tab indices first, in order; then document order
    for (var i = 0; i < c.length; i++) if (take(c[i].el)) { firstDone = true; return; }
  };
  var navigate = function (dx, dy) {
    var cur = focused(), w = innerWidth, h = innerHeight;
    // No focus: from the viewport's edge facing the direction
    var f = cur ? cur.getBoundingClientRect() : {left: dx < 0 ? w : 0, right: dx > 0 ? 0 : w, top: dy < 0 ? h : 0, bottom: dy > 0 ? 0 : h};
    var fc = dx ? (f.top + f.bottom) / 2 : (f.left + f.right) / 2;
    var best = candidates().filter(function (el) { return el !== cur; }).map(function (el) {
      var c = el.getBoundingClientRect();
      // Ahead: its far edge past the focus's far edge and its centre past the focus's centre
      var ahead = dx > 0 ? c.right > f.right && c.left + c.right > f.left + f.right : dx < 0 ? c.left < f.left && c.left + c.right < f.left + f.right :
                  dy > 0 ? c.bottom > f.bottom && c.top + c.bottom > f.top + f.bottom : c.top < f.top && c.top + c.bottom < f.top + f.bottom;
      if (!ahead) return null;
      var gap = Math.max(0, dx > 0 ? c.left - f.right : dx < 0 ? f.left - c.right : dy > 0 ? c.top - f.bottom : f.top - c.bottom);
      var lap = dx ? Math.min(c.bottom, f.bottom) - Math.max(c.top, f.top) : Math.min(c.right, f.right) - Math.max(c.left, f.left);
      var off = Math.abs((dx ? (c.top + c.bottom) / 2 : (c.left + c.right) / 2) - fc);
      // The CSS spatial navigation draft's weights: off to the side counts 30 times going left or right, twice going up or down; among those in line, the most centred
      return {el: el, s: gap + Math.max(0, -lap) * (dx ? 30 : 2) + off / 1000};
    }).filter(Boolean).sort(function (a, b) { return a.s - b.s; });
    for (var i = 0; i < best.length; i++) if (take(best[i].el)) return;
    for (var b = cur && cur.parentElement; b && b !== document.body && b !== document.documentElement; b = b.parentElement) {
      var s = getComputedStyle(b), o = dx ? s.overflowX : s.overflowY;
      if ((o === 'auto' || o === 'scroll') && (dx ? b.scrollWidth > b.clientWidth : b.scrollHeight > b.clientHeight)) { b.scrollBy(dx * 64, dy * 64); return; }
    }
    window.scrollBy(dx * 64, dy * 64);
  };
  var NAV = {37: [-1, 0], 38: [0, -1], 39: [1, 0], 40: [0, 1]};

  var KEYS = {37: ['ArrowLeft', 'ArrowLeft'], 38: ['ArrowUp', 'ArrowUp'], 39: ['ArrowRight', 'ArrowRight'], 40: ['ArrowDown', 'ArrowDown'], 32: [' ', 'Space']};
  var target = function () { var a = document.activeElement; return a && a !== document.documentElement ? a : document.body || document.documentElement; };
  var downAt = {};   /* r118 (01-4): donde cayo cada keydown, para su keyup */
  var key = function (type, code, repeat, at) {
    var e = new KeyboardEvent(type, {key: KEYS[code][0], code: KEYS[code][1], bubbles: true, cancelable: true, repeat: !!repeat});
    Object.defineProperty(e, 'keyCode', {get: function () { return code; }});
    Object.defineProperty(e, 'which', {get: function () { return code; }});
    /* r118 (01-4): la flecha mueve el foco al navegar y el keyup
     * caia en el elemento nuevo (keyup sin keydown alli, y el de
     * origen sin keyup nunca). El keyup va al destino del keydown
     * si sigue en el documento; el repeat no lo pisa. */
    var t;
    if (type === 'keydown') { t = at || target(); if (!repeat && !downAt[code]) downAt[code] = t; }
    /* r121 (01-10): un destino explicito del keyup manda sobre el
     * guardado (pressA lo pasa cuando el keydown solto el elemento). */
    else { var stored = downAt[code]; delete downAt[code];
      t = at ? (at.isConnected ? at : target()) : (stored && stored.isConnected ? stored : target()); }
    var was = document.activeElement, r = t.dispatchEvent(e);
    if (type === 'keydown' && NAV[code] && r && document.activeElement === was) navigate(NAV[code][0], NAV[code][1]);
    if (cfg.debug && type === 'keydown') { var a = document.activeElement; post({k: 'log', d: 'key ' + code + ' at ' + (t.id || t.tagName) + ' -> focus ' + (a && (a.id || a.tagName)) + (a && a.matches(':focus') ? ' (:focus)' : ' (not :focus)') + ' hasFocus ' + document.hasFocus()}); }
    return r;
  };
  var clickable = function (el) { return el && el.closest && el.closest('a[href],button,input,select,textarea,label,summary,[onclick]'); };
  var pressA = function (at, fromClick) {
    var el = at || target(), was = document.activeElement, go = key('keydown', 32, false, el);
    /* r121 (01-10): el keyup caia en el elemento que el keydown
     * quito o desenfoco; va al foco actual en ese caso. */
    if (el.isConnected && document.activeElement === was) key('keyup', 32, false, el);
    else key('keyup', 32, false, target());
    /* r120 (01-10): si el keydown movio el foco o quito el elemento,
     * el click caia igual sobre el de antes (doble accion); en el
     * navegador la activacion por espacio exige el mismo foco. */
    if (go && !fromClick && el.isConnected && document.activeElement === was && clickable(el)) el.click();
  };
  var footer = function (b) {
    var a = assign[b];
    /* r122 (01-4): un callback del footer que lanzaba se llevaba por
     * delante los demas botones del mismo poll (cur ya actualizado). */
    if (typeof a === 'function') { try { a(); } catch (e) { post({k: 'log', d: 'error: footer ' + b + ': ' + txt(e && e.message || e)}); } return; }
    if (a !== true || b !== 'B') return;
    post({k: 'back'});   // the web view knows whether there is a page to go back to (history.length also counts the pages ahead, after a back)
  };
  // Arrow keys from the D-pad and the left stick (half way), repeated after `delay` frames every `pulse` frames while held
  var DIRS = [[37, 12, 0, -1], [38, 13, 1, -1], [39, 14, 0, 1], [40, 15, 1, 1]];   // key, host bit, axis, its sign (the page's axes: right and down positive)
  var delay = cfg.repeat_delay || 30, pulse = cfg.repeat_pulse || 6, held = {};
  var dirs = function (b) {
    var d = 0;
    DIRS.forEach(function (x, i) { if ((b >> x[1] & 1) || axes[x[2]] * x[3] > 0.5) d |= 1 << i; });
    return d;
  };
  var lastDirs = 0;
  window.__dm = {
    pad: function (b, lx, ly, rx, ry) {
      var was = cur, down = b & ~was;
      cur = b; unread |= down;
      axes = [lx / 32767, -ly / 32767, rx / 32767, -ry / 32767].map(function (v) { return Math.max(-1, Math.min(1, v)); });   /* r112 (01-6): -32768 daba -1.00003, fuera de [-1,1] del Gamepad */
      var d = dirs(b), now = performance.now();
      DIRS.forEach(function (x, i) {
        var on = d >> i & 1, before = lastDirs >> i & 1;
        if (on && !before) { held[x[0]] = now + delay * 1000 / 60; key('keydown', x[0]); }
        if (!on && before) { delete held[x[0]]; key('keyup', x[0]); }
      });
      lastDirs = d;
      if (down & 1) {
        /* r113 (01-6): unsetAssign('A') no desasignaba: pressA iba igual. */
        if (typeof assign.A === 'function') footer('A');
        else if (assign.A !== false) pressA();
      }
      if (down & 2) footer('B');
      if (down & 4) footer('X');
      if (down & 8) footer('Y');
      if (down & 0x40) footer('L');
      if (down & 0x80) footer('R');
      if (down & 0x100) footer('ZL');   /* r114 (01-6): ZL/ZR asignados nunca se llamaban */
      if (down & 0x200) footer('ZR');
      if (down & 0x400) footer('Plus');
      if (down & 0x800) footer('Minus');
    },
    /* r119 (01-10): un listener anadido durante el reparto recibia
     * el mismo mensaje en curso; se reparte sobre una foto. */
    /* r120 (01-4): la foto de r119 (01-10) tambien entregaba a un
     * listener quitado durante el reparto antes de su turno. */
    recv: function (s) { (listeners.message || []).slice().forEach(function (f) { if ((listeners.message || []).indexOf(f) < 0) return; try { f({type: 'message', data: s}); } catch (e) { console.error(e && e.message); } }); },
    show: function () {
      /* r118 (01-3): las flechas mantenidas se borraban sin keyup:
       * al reaparecer la pagina el handler la seguia creyendo
       * pulsada (soltada mientras estaba oculta, nadie lo conto). */
      Object.keys(held).forEach(function (k) { key('keyup', +k); });
      lastDirs = 0; held = {}; cur = unread = 0; axes = [0, 0, 0, 0]; }   /* r117 (01-2): los ejes quedaban con el stick mantenido y getGamepads lo ensenaba pese a la mascara */
  };
  var tick = function () {
    var now = performance.now();
    Object.keys(held).forEach(function (k) { if (now >= held[k]) { held[k] = now + pulse * 1000 / 60; key('keydown', +k, true); } });
    requestAnimationFrame(tick);
  };
  requestAnimationFrame(tick);
  // A click or a touch: what it lands on takes the focus and A is pressed there (pages made for the controller act on A alone)
  document.addEventListener('click', function (e) {
    var el = clickable(e.target) || (e.target && e.target.closest && e.target.closest('[tabindex]'));
    if (!e.isTrusted || !el) return;
    if (el.focus) el.focus();
    pressA(el, true);
  }, true);
})();
)JS";

@interface DmWebBox : DmView <WKNavigationDelegate, WKUIDelegate>   /* r116 (01-9) */
@property (nonatomic, strong) WKWebView *web;
@property (nonatomic, copy) NSString *dir, *callback, *top;   // top: the document path's first folder
@property (nonatomic) BOOL shown, loaded, closed, loading, muted;   /* r122 (01-3): mute vivo, para reaplicarlo al navegar */   /* r109 (01-8): navegacion en curso, los mensajes se encolan */
@property (nonatomic) BOOL doc_failed;   /* r115 (01-6): documento principal 404, fallo encolado */
@property (nonatomic) int log_n;   /* r118 (01-9): cota de logs de ESTA pagina, no del proceso */
@property (nonatomic, strong) NSMutableArray<NSString *> *pending;   // content messages sent before the page loaded
@property (nonatomic, strong) NSTimer *timer;
#if TARGET_OS_IPHONE
@property (nonatomic, strong) id obsActiva, obsInactiva;   /* r270 (02-1): foco para parar/rearrancar el poll */
#endif
#if TARGET_OS_IPHONE
@property (nonatomic, weak) UIAlertController *panelAlert;   /* r248 (01-1): panel JS puesto, para retirarlo al cerrar la caja */
@property (nonatomic, copy) void (^panelCancel)(void);   /* r248 (01-1): contestar el panel como cancelado, una sola vez */
#endif
@property (nonatomic) uint64_t mask, last_b; @property (nonatomic) int32_t last_ax0, last_ax1, last_ax2, last_ax3;
@property (nonatomic) uint32_t mask_ax;   /* r115 (01-3): ejes mantenidos al aparecer, un bit por eje */
- (void)cancelPanel;   /* r248 (01-1): en Mac el panel es modal sincrono, sin nada que retirar */
- (void)place;   /* r111 (01-1): front_web_reattach */
- (void)remaskInput;   /* r116 (01-3) */
@end
// The configuration keeps its scheme and message handlers: they reach the page's view weakly, or every page shown would stay in memory with its view
@interface DmWebRelay : NSObject <WKScriptMessageHandler, WKURLSchemeHandler>
@property (nonatomic, weak) DmWebBox *box;
@end
@interface DmWebBox ()
- (void)serve:(id<WKURLSchemeTask>)t;
- (void)script:(WKScriptMessage *)m;
@end
@implementation DmWebRelay
- (void)webView:(WKWebView *)wv startURLSchemeTask:(id<WKURLSchemeTask>)t {
    (void)wv; DmWebBox *b = _box;
    if (b) [b serve:t];
    else { [t didFailWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil]]; }
}
- (void)webView:(WKWebView *)wv stopURLSchemeTask:(id<WKURLSchemeTask>)t { (void)wv; (void)t; }
- (void)userContentController:(WKUserContentController *)uc didReceiveScriptMessage:(WKScriptMessage *)m { (void)uc; [_box script:m]; }
@end
static DmWebBox *g_box;          // the page shown (main thread)
static _Atomic int g_touch;      // a page is shown: touches on no control of the iPhone's gamepad go to it (front_web_touch)
int front_web_touch(void) { return g_touch; }

/* r120 (01-7): cortar a 4000 con substringToIndex: podia partir un
 * par sustituto (emoji en el borde): el panel salia con texto
 * invalido y el log, vacio. Corte por secuencias compuestas. */
static NSString *trunc4000(NSString *s) {
    if (!s || s.length <= 4000) return s ?: @"";
    return [s substringToIndex:[s rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 4000)].length];
}
/* r126 (01-9): el mensaje del panel cancelado iba crudo y sin cota
 * al LOG (ESC/salto inyectaban lineas y un mensaje enorme lo
 * inundaba), gemelo de env_log; el panel si lo ensena recortado
 * con trunc4000. Solo para registrar. */
static NSString *panel_log(NSString *s) {
    return [[trunc4000(s) componentsSeparatedByCharactersInSet:NSCharacterSet.controlCharacterSet] componentsJoinedByString:@" "];
}
static NSString *json(NSString *s) {   // a JavaScript string literal
    NSData *d = [NSJSONSerialization dataWithJSONObject:@[s ?: @""] options:0 error:nil];
    NSString *a = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
    return a ? [a substringWithRange:NSMakeRange(1, a.length - 2)] : @"\"\"";   // a string the serializer refuses reads as empty
}
static NSString *mime(NSString *ext) {
    NSDictionary *m = @{@"html": @"text/html", @"htm": @"text/html", @"css": @"text/css", @"js": @"text/javascript", @"json": @"application/json", @"png": @"image/png",
                        @"jpg": @"image/jpeg", @"jpeg": @"image/jpeg", @"gif": @"image/gif", @"webp": @"image/webp", @"svg": @"image/svg+xml", @"wav": @"audio/wav",
                        @"mp3": @"audio/mpeg", @"ogg": @"audio/ogg", @"m4a": @"audio/mp4", @"mp4": @"video/mp4", @"webm": @"video/webm", @"woff": @"font/woff",
                        /* r111 (01-4): sin su MIME, un modulo .mjs se rechaza y el .wasm no compila en streaming */
                        @"mjs": @"text/javascript", @"wasm": @"application/wasm", @"avif": @"image/avif", @"bmp": @"image/bmp", @"ico": @"image/x-icon",
                        @"opus": @"audio/opus", @"flac": @"audio/flac", @"aac": @"audio/aac", @"mov": @"video/quicktime",
                        @"woff2": @"font/woff2", @"ttf": @"font/ttf", @"otf": @"font/otf", @"txt": @"text/plain", @"xml": @"application/xml"};
    return m[ext.lowercaseString] ?: @"application/octet-stream";
}

/* r123 (01-1): DM_AUDIO/DM_WEB_LOG con basura ("si") caia a atoi=0
 * en silencio (sonido apagado sin una linea), gemelo de front_env_01
 * r121 (01-8) en el front; 0/1 exacto o el defecto, registrado. */
static int web_env_01(const char *name, int fallback) {
    const char *value = getenv(name);
    if (!value) return fallback;
    while (*value == ' ' || *value == '\t') value++;
    size_t n = strlen(value);
    while (n && (value[n - 1] == ' ' || value[n - 1] == '\t' || value[n - 1] == '\r' || value[n - 1] == '\n')) n--;
    if (!n) return fallback;
    if (n == 1 && (value[0] == '0' || value[0] == '1')) return value[0] - '0';
    {   /* r124 (01-9): valor crudo al LOG (ESC/salto de env.txt), gemelo de env_log r124 (01-8) */
        /* r125 (01-7): y el UTF-8 invalido tambien viajaba tal
         * cual, como en env_log; byte invalido a '?'. */
        char buf[96]; size_t i = 0, o = 0;
        while (value[i] && o + 1 < sizeof buf) {
            unsigned char c = (unsigned char)value[i];
            if (c < 0x80) { buf[o++] = c < 0x20 || c == 0x7f ? ' ' : (char)c; i++; continue; }
            size_t want = c >= 0xF0 && c <= 0xF4 ? 4 : c >= 0xE0 ? 3 : c >= 0xC2 ? 2 : 0;
            int ok = want && o + want < sizeof buf;
            for (size_t j = 1; ok && j < want; j++) ok = ((unsigned char)value[i + j] & 0xC0) == 0x80;
            if (ok && want == 3) {
                unsigned v = ((c & 0x0F) << 12) | (((unsigned char)value[i + 1] & 0x3F) << 6) | ((unsigned char)value[i + 2] & 0x3F);
                ok = v >= 0x800 && !(v >= 0xD800 && v <= 0xDFFF);
            }
            if (ok && want == 4) {
                unsigned v = ((c & 0x07) << 18) | (((unsigned char)value[i + 1] & 0x3F) << 12) |
                             (((unsigned char)value[i + 2] & 0x3F) << 6) | ((unsigned char)value[i + 3] & 0x3F);
                ok = v >= 0x10000 && v <= 0x10FFFF;
            }
            if (!ok) {
                if (want && o + want >= sizeof buf && value[i + 1]) break;
                buf[o++] = '?'; i++;
            } else {
                for (size_t j = 0; j < want; j++) buf[o++] = value[i++];
            }
        }
        buf[o] = 0;
        LOG("[RED] web: %s=%s is not 0/1; using %d", name, buf, fallback);
    }
    return fallback;
}
@implementation DmWebBox
- (instancetype)initWithDir:(NSString *)dir callback:(NSString *)cb opts:(dm_web_opts)o {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    _dir = dir; _callback = cb; _pending = [NSMutableArray array];
    WKWebViewConfiguration *c = [WKWebViewConfiguration new];
    DmWebRelay *relay = [DmWebRelay new]; relay.box = self;
    [c setURLSchemeHandler:relay forURLScheme:@"dmweb"];
    c.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;
#if TARGET_OS_IPHONE
    c.allowsInlineMediaPlayback = YES;
#endif
    int sound = web_env_01("DM_AUDIO", TARGET_OS_IPHONE) && !dm_audio_muted(); _muted = !sound;   /* r122 (01-3); r123 (01-1) */   // as hle_audio.c real_audio + mute
    NSString *cfg = [NSString stringWithFormat:@"window.__dm_cfg={muted:%s,repeat_delay:%u,repeat_pulse:%u,debug:%s};", sound ? "false" : "true", o.repeat_delay, o.repeat_pulse, web_env_01("DM_WEB_LOG", 0) ? "true" : "false"];   /* r123 (01-1) */
    [c.userContentController addUserScript:[[WKUserScript alloc] initWithSource:[cfg stringByAppendingString:SHIM] injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:NO]];
    [c.userContentController addScriptMessageHandler:relay name:@"dm"];
    _web = [[WKWebView alloc] initWithFrame:CGRectMake(0, 0, 1280, 720) configuration:c];
    _web.navigationDelegate = self;
    _web.uiDelegate = self;   /* r116 (01-9): window.open y alert/confirm/prompt de la pagina */
#if TARGET_OS_IPHONE
    _web.opaque = NO; _web.backgroundColor = UIColor.clearColor; _web.scrollView.backgroundColor = UIColor.clearColor;
    _web.scrollView.scrollEnabled = NO; _web.scrollView.bounces = NO; _web.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    self.backgroundColor = UIColor.clearColor; self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
#else
    [_web setValue:@NO forKey:@"drawsBackground"];   // transparent where the page draws nothing
    self.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
#endif
    [self addSubview:_web];
    [self setHiddenState:YES];
    return self;
}
- (void)setHiddenState:(BOOL)h {   // hidden: not drawn and takes no input, but still in the window, so its scripts and timers run at full speed while it loads
#if TARGET_OS_IPHONE
    self.alpha = h ? 0 : 1;
    /* r275 (04-1): oculta solo con alpha, VoiceOver
     * recorria la pagina invisible mientras cargaba
     * y tras cerrarla; visible, es modal sobre el
     * juego y el foco entra en ella al mostrarse. */
    self.accessibilityElementsHidden = h;
    self.accessibilityViewIsModal = !h;
    if (!h) UIAccessibilityPostNotification(UIAccessibilityScreenChangedNotification, _web);
#else
    self.alphaValue = h ? 0 : 1;
#endif
}
// The page's 1280x720 fitted into the 16:9 picture the present centres in the view
- (void)place {
    CGSize b = self.bounds.size; if (b.width < 1 || b.height < 1) return;
    double w = b.width, h = b.height; if (w / h > 16.0 / 9.0) w = h * 16.0 / 9.0; else h = w * 9.0 / 16.0;
    CGRect r = CGRectMake(floor((b.width - w) / 2), floor((b.height - h) / 2), w, h);
#if TARGET_OS_IPHONE
    _web.transform = CGAffineTransformIdentity; _web.bounds = CGRectMake(0, 0, 1280, 720);   // laid out at the Switch's size and scaled, so the page's viewport is 1280 wide
    _web.center = CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r)); _web.transform = CGAffineTransformMakeScale(w / 1280, h / 720);
#else
    _web.frame = r; _web.pageZoom = w / 1280;
#endif
}
#if TARGET_OS_IPHONE
- (void)layoutSubviews { [super layoutSubviews]; [self place]; }
- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)e { return _shown ? [super hitTest:p withEvent:e] : nil; }
#else
- (void)resizeSubviewsWithOldSize:(NSSize)s { [super resizeSubviewsWithOldSize:s]; [self place]; }
- (NSView *)hitTest:(NSPoint)p { return _shown ? [super hitTest:p] : nil; }
#endif

// The document's files; anything else is not served
- (void)serve:(id<WKURLSchemeTask>)t {
    NSURL *u = t.request.URL; NSString *rel = [u.path stringByStandardizingPath];
    while ([rel hasPrefix:@"/"]) rel = [rel substringFromIndex:1];
    NSString *f = [_dir stringByAppendingPathComponent:rel];
    /* Prefijo léxico sin frontera ni symlinks: un symlink dentro del
     * documento que apuntara fuera se servía, y un hermano con
     * prefijo común casaba. Resuelto + frontera "/". */
    NSString *dirR = [[_dir stringByResolvingSymlinksInPath] stringByStandardizingPath];
    BOOL (^inside)(NSString *) = ^BOOL(NSString *path) {
        NSString *p = [[path stringByResolvingSymlinksInPath] stringByStandardizingPath];
        if ([dirR isEqualToString:@"/"]) return [p hasPrefix:@"/"];   /* "//" como prefijo rechazaba todo hijo de la raíz */
        return [p isEqualToString:dirR] || [p hasPrefix:[dirR stringByAppendingString:@"/"]];
    };
    /* r116 (01-8): un archivo de mas de 256 MB se servia 404 como
     * inexistente, sin poder buscar por Range. Ahora se sirve desde el
     * archivo en trozos (entero o el rango pedido), con la memoria
     * acotada al trozo; 404 solo si no hay archivo regular que servir.
     * FIFO/device: fileSize 0 pasaba y la lectura se bloqueaba o leia
     * sin fin; solo regular. */
    __block long long file_len = -1;   /* el bloque regular lo escribe */
    BOOL (^regular)(NSString *) = ^BOOL(NSString *path) {
        NSDictionary *at = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
        if (!at || ![at.fileType isEqualToString:NSFileTypeRegular]) return NO;
        file_len = at.fileSize > (unsigned long long)LLONG_MAX ? LLONG_MAX : (long long)at.fileSize;
        return YES;
    };
    NSString *chosen = nil;
    /* r121 (01-6): r114 (01-8) veto la navegacion a otro host, pero
     * un subrecurso a dmweb://otro/ se servia igual desde aqui. */
    if (![u.host.lowercaseString isEqualToString:@"doc"]) {
        LOG("[RED] web: the page asked for %s, which is not the document host", u.absoluteString.UTF8String);
    } else if ([rel isEqualToString:@"__dm_font/nintendo_ext.ttf"]) {   // the Nintendo extension font (button icons): the host's stand-in, as the shared font service gives it (hle_sdk16.c)
        const char *e = getenv("DM_SHARED_FONT_EXT"), *fd = getenv("DM_FONT_DIR");
        /* r125 (01-10): un env vacio contaba como puesto: con
         * DM_SHARED_FONT_EXT="" no se miraba DM_FONT_DIR, y con
         * DM_FONT_DIR="" la ruta salia relativa al cwd. Vacio es
         * no puesto, como en el resto de lectores.
         * r126 (01-4): solo-espacios o con espacio final (env.txt)
         * seguia contando como puesto y apuntaba a otra ruta, como
         * DM_ALBUM_DIR antes de r125 (01-5); recortar igual. */
        NSString *(^env_path)(const char *) = ^NSString *(const char *v) {
            if (!v) return nil;
            while (*v == ' ' || *v == '\t') v++;
            size_t n = strlen(v);
            while (n && (v[n - 1] == ' ' || v[n - 1] == '\t' || v[n - 1] == '\r' || v[n - 1] == '\n')) n--;
            return n ? [[NSString alloc] initWithBytes:v length:n encoding:NSUTF8StringEncoding] : nil;
        };
        NSString *ep = env_path(e), *fdp = env_path(fd);
        /* r107 (01-2): @(cstr) con UTF-8 invalido lanza, no da nil. */
        f = (ep ? ep : fdp ? [fdp stringByAppendingPathComponent:@"nintendo_ext.ttf"] : nil) ?: @"";   // @"": no path, or one that is not UTF-8, is not found
        if (regular(f)) chosen = f;
    } else if (rel.length && inside(f)) {   /* r107 (01-3): «..» subcadena rechazaba a..b.png; inside() ya resuelve .. reales */
        if (regular(f)) chosen = f;
        // A relative URL that climbs out of the document's folder (the pause menu's stylesheet, css/index.css, names ../../img/ for the images in the folder's img/): the Switch
        // finds it inside the document's folder, and so does the host
        if (!chosen && _top.length && ![rel hasPrefix:[_top stringByAppendingString:@"/"]]) {
            NSString *g = [[_dir stringByAppendingPathComponent:_top] stringByAppendingPathComponent:rel];
            /* El fallback no comprobaba prefijo: un _top con .. (o
             * rel ya filtrado pero _top no) servia fuera del documento. */
            if (inside(g) && regular(g)) { chosen = g; static int n; if (n++ < 4) LOG("web: %s found in the document's folder as %s/%s", u.absoluteString.UTF8String, _top.UTF8String, rel.UTF8String); }
        }
    }
    NSFileHandle *fh = chosen ? [NSFileHandle fileHandleForReadingAtPath:chosen] : nil;
    if (chosen && !fh) chosen = nil;   /* r116 (01-8): existia al mirar y ya no se puede abrir: 404 como inexistente */
    /* r112 (01-7): Range se ignoraba y todo iba 200 entero: un video
     * de la pagina no podia buscar (seek) y WebKit pedia el archivo
     * entero otra vez. Un solo rango bytes=a-b / a- / -n, como HTTP. */
    NSInteger status = chosen ? 200 : 404;
    long long len = chosen ? file_len : 0, body_lo = 0, body_hi = len - 1;
    NSMutableDictionary *hdrs = [NSMutableDictionary dictionaryWithDictionary:
        @{@"Content-Type": mime(f.pathExtension), @"Accept-Ranges": @"bytes"}];
    NSString *range = chosen ? [t.request valueForHTTPHeaderField:@"Range"] : nil;
    if (range && [range hasPrefix:@"bytes="] && ![range containsString:@","]) {
        NSArray<NSString *> *parts = [[range substringFromIndex:6] componentsSeparatedByString:@"-"];
        /* r126 (01-3): decimalDigitCharacterSet acepta digitos no
         * ASCII (p. ej. arabigos) y longLongValue los lee como 0:
         * bytes=<digito arabigo>-<digito arabigo> servia 206 del
         * primer byte en vez de ignorar el rango invalido. Y un
         * numero con ceros a la izquierda y mas de 18 digitos
         * ("000...0") se leia como enorme: 416 en vez de 0. Solo
         * digitos ASCII y el valor sin ceros a la izquierda. */
        BOOL (^num)(NSString *) = ^BOOL(NSString *x) {
            if (!x.length) return NO;
            for (NSUInteger i = 0; i < x.length; i++) { unichar c = [x characterAtIndex:i]; if (c < '0' || c > '9') return NO; }
            return YES;
        };
        NSString *(^sin_ceros)(NSString *) = ^NSString *(NSString *x) {
            NSUInteger i = 0; while (i + 1 < x.length && [x characterAtIndex:i] == '0') i++;
            return i ? [x substringFromIndex:i] : x;
        };
        long long lo = -1, hi = len - 1; BOOL range_valid = NO;
        if (parts.count == 2 && num(parts[0]) && (!parts[1].length || num(parts[1]))) {
            NSString *p0 = sin_ceros(parts[0]), *p1 = parts[1].length ? sin_ceros(parts[1]) : parts[1];
            /* r114 (01-7): un inicio con mas digitos que long long desbordaba longLongValue y caia en 200 entero, no 416. */
            lo = p0.length > 18 ? len : p0.longLongValue; if (p1.length) hi = p1.length > 18 ? hi : MIN(hi, p1.longLongValue);
            range_valid = !p1.length || p1.length > 18 || (p0.length <= 18 && p1.longLongValue >= p0.longLongValue);
        } else if (parts.count == 2 && !parts[0].length && num(parts[1])) {
            NSString *p1 = sin_ceros(parts[1]);
            if (p1.length > 18 || p1.longLongValue > 0) {   /* r119 (01-7): el sufijo enorme se leia con longLongValue antes de mirar su longitud, al reves que el inicio tras r114 (01-7) */
                lo = p1.length > 18 ? 0 : MAX(0LL, len - p1.longLongValue);   /* r114 (01-7): sufijo enorme = archivo entero */
                range_valid = YES;
            }
        }
        /* r113 (01-8): un rango invalido (fin<inicio, sufijo 0) se ignora
         * con 200 entero, no 416; 416 solo si empieza fuera del archivo.
         * r115 (01-7): con archivo vacio hi quedaba -1 y un rango valido
         * (bytes=0-0, bytes=-5) caia en 200; empieza fuera: 416 */0. */
        if (lo >= 0 && range_valid && lo >= len) {
            status = 416; body_lo = 0; body_hi = -1;
            hdrs[@"Content-Range"] = [NSString stringWithFormat:@"bytes */%lld", len];
        } else if (lo >= 0 && hi >= lo) {
            status = 206; body_lo = lo; body_hi = hi;
            hdrs[@"Content-Range"] = [NSString stringWithFormat:@"bytes %lld-%lld/%lld", lo, hi, len];
        }
    }
    long long body_len = body_hi >= body_lo ? body_hi - body_lo + 1 : 0;
    hdrs[@"Content-Length"] = [NSString stringWithFormat:@"%lld", body_len];
    NSHTTPURLResponse *r = [[NSHTTPURLResponse alloc] initWithURL:u statusCode:status HTTPVersion:@"HTTP/1.1" headerFields:hdrs];
    if (!chosen && [u.host.lowercaseString isEqualToString:@"doc"]) LOG("[RED] web: the page asked for %s, which its document does not have", u.absoluteString.UTF8String);   /* r121 (01-6): el host ajeno ya se registro arriba */
    [t didReceiveResponse:r];
    BOOL short_read = NO;   /* r117 (01-10): el archivo encogio tras mirarlo */
    if (fh && body_len > 0) {   /* r116 (01-8): en trozos de 1 MB, sin cargar el archivo entero */
        @try {
            [fh seekToFileOffset:(unsigned long long)body_lo];
            long long left = body_len;
            while (left > 0) {
                NSData *chunk = [fh readDataOfLength:(NSUInteger)MIN(left, 1LL << 20)];
                if (!chunk.length) { short_read = left > 0; break; }   /* r117 (01-10): entregar menos que Content-Length y didFinish dejaba a WebKit esperando/error generico */
                [t didReceiveData:chunk];
                left -= (long long)chunk.length;
            }
        } @catch (NSException *e) { short_read = YES;   /* r118 (01-2): la excepcion al leer caia en didFinish con menos bytes que Content-Length, como el archivo encogido de r117 (01-10) */
            LOG("[RED] web: reading %s failed (%s)", u.absoluteString.UTF8String, e.reason.UTF8String ?: "-"); }
    } else [t didReceiveData:[NSData data]];
    [fh closeFile];
    if (short_read) { LOG("[RED] web: %s shrank while serving it", u.absoluteString.UTF8String);
        [t didFailWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNetworkConnectionLost userInfo:nil]]; }
    else [t didFinish];   // NOLINT(clang-analyzer-nullability.NullablePassedToNonnull): the request's own URL and a constant status line always make a response
    /* r115 (01-6): el 404 del documento principal no es fallo de
     * navegacion: didFinishNavigation lo daba por cargado en blanco y
     * el guest esperaba a una pagina inexistente. Como fallo, una
     * sola vez (failed: guarda _closed), para que responda el stand-in. */
    /* r122 (01-8): un subrecurso a la misma URL del documento (fetch
     * de si misma) con 404 cerraba el applet ya cargado; solo la
     * navegacion (primera carga o en curso) es fallo del documento. */
    if (!chosen && (!_loaded || _loading) && t.request.mainDocumentURL && [t.request.mainDocumentURL isEqual:u]) {
        _doc_failed = YES;   /* antes de que didFinishNavigation pueda darlo por cargado */
        dispatch_async(dispatch_get_main_queue(), ^{
            [self failed:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorFileDoesNotExist
                userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"the document %@ does not exist", u.absoluteString]}]];
        });
    }
}

/* r116 (01-9): sin WKUIDelegate, window.open devolvia null sin navegar
 * y alert/confirm/prompt no se mostraban (confirm como cancelado).
 * window.open va en la misma pagina, como target=_blank (r111 (01-3));
 * los paneles JS se responden con una alerta nativa en espanol, y sin
 * presentador se contestan como cancelado, registrado. */
- (WKWebView *)webView:(WKWebView *)wv createWebViewWithConfiguration:(WKWebViewConfiguration *)c forNavigationAction:(WKNavigationAction *)a windowFeatures:(WKWindowFeatures *)wf {
    (void)wv; (void)c; (void)wf;
    NSURL *u = a.request.URL;
    if (u && ![u.absoluteString isEqualToString:@"about:blank"]) [_web loadRequest:a.request];   // decidePolicyForNavigationAction veta lo de fuera del documento, como un enlace
    else { static int n; if (n++ < 4) LOG("web: window.open without a document URL: no new page in the offline browser"); }
    return nil;
}
#if TARGET_OS_IPHONE
- (UIViewController *)panelPresenter {
    /* r117 (01-1): con la imagen en la TV la caja vive en la ventana de
     * la TV (escena no interactiva): el panel JS se presentaba alli, sin
     * forma de tocarlo, y el completion nunca llegaba (pagina colgada).
     * El panel va en la ventana de la app (telefono), como las alertas
     * del front (front_ios_top_vc evita el rol externo). */
    UIViewController *vc = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
        if ([s isKindOfClass:UIWindowScene.class] && [s.session.role isEqualToString:UIWindowSceneSessionRoleApplication])
            for (UIWindow *w in ((UIWindowScene *)s).windows) {
                /* r119 (01-5): una ventana key sin root pisaba el
                 * presentador ya encontrado con nil. */
                UIViewController *r = w.rootViewController;
                if (r && (w.isKeyWindow || !vc)) vc = r;
            }
    if (!vc) vc = self.window.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;   /* r118 (01-7): en transicion no es nil: presentPanel espera, como front_ios_present_alert */
}
/* r248 (01-1): el panel puesto no se guardaba en ningun sitio:
 * cerrar la caja (callback/end/back/fallo o front_web_close)
 * dejaba la alerta modal huerfana sobre el juego y el completion
 * de WebKit sin contestar hasta que el jugador la tocara. Se
 * guarda alerta y cancelacion con guarda de una sola vez: al
 * cerrar se retira y se contesta como cancelado, y el toque
 * posterior (o el reintento ya encolado) no contesta dos veces. */
- (void)cancelPanel {
    UIAlertController *panel = _panelAlert;
    void (^cancel)(void) = _panelCancel;
    if (panel.presentingViewController) [panel dismissViewControllerAnimated:NO completion:nil];
    if (cancel) cancel();
}
- (void)presentPanel:(void (^)(UIViewController *, void (^)(void)))present cancel:(void (^)(void))cancel retries:(int)r {
    __block int answered = 0;
    void (^finish)(void) = ^{
        if (answered) return; answered = 1;
        self.panelCancel = nil; self.panelAlert = nil;
    };
    void (^cancelOnce)(void) = ^{
        if (answered) return; answered = 1;
        self.panelCancel = nil; self.panelAlert = nil;
        cancel();
    };
    self.panelCancel = cancelOnce;
    [self presentPanelTry:^(UIViewController *vc) { present(vc, finish); }
                   cancel:cancelOnce retries:r];
}
- (void)presentPanelTry:(void (^)(UIViewController *))present cancel:(void (^)(void))cancel retries:(int)r {
    /* r121 (01-5): pagina cerrada mientras el panel esperaba
     * presentador: se contesta cancelado, no se presenta huerfano. */
    if (_closed) { cancel(); return; }
    /* r118 (01-7): un panel JS pedido mientras el VC de arriba se
     * presentaba/despedia se contestaba cancelado en el acto (confirm
     * como Cancelar sin que nadie tocara nada), al reves que las
     * alertas del front, que reintentan tras la transicion. */
    UIViewController *vc = [self panelPresenter];
    if (!vc) { cancel(); return; }
    /* r119 (01-5): un presentador cuya vista aun no esta en ventana
     * (arranque, escena sin aparecer) rechazaba la presentacion en
     * silencio y el completion del panel JS no llegaba nunca: la
     * pagina quedaba colgada. Se espera como en transicion. */
    if (((vc.isBeingPresented || vc.isBeingDismissed) || !vc.view.window) && r > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            [self presentPanelTry:present cancel:cancel retries:r - 1];   /* r248 (01-1) */
        });
        return;
    }
    if (vc.isBeingPresented || vc.isBeingDismissed || !vc.view.window) { LOG("[RED] web: JS panel presenter not ready, answered as cancelled"); cancel(); return; }   /* r119 (01-5) */
    present(vc);
}
- (void)webView:(WKWebView *)wv runJavaScriptAlertPanelWithMessage:(NSString *)msg initiatedByFrame:(WKFrameInfo *)fr completionHandler:(void (^)(void))done {
    (void)wv; (void)fr;
    [self presentPanel:^(UIViewController *vc, void (^finish)(void)) {
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"" message:trunc4000(msg) preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"Aceptar" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { (void)x; done(); finish(); }]];   /* r248 (01-1) */
        self.panelAlert = ac;
        [vc presentViewController:ac animated:YES completion:nil];
    } cancel:^{ LOG("[RED] web: alert panel with no presenter: %s", panel_log(msg).UTF8String ?: ""); done(); } retries:20];   /* r118 (01-7) */
}
- (void)webView:(WKWebView *)wv runJavaScriptConfirmPanelWithMessage:(NSString *)msg initiatedByFrame:(WKFrameInfo *)fr completionHandler:(void (^)(BOOL))done {
    (void)wv; (void)fr;
    [self presentPanel:^(UIViewController *vc, void (^finish)(void)) {
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"" message:trunc4000(msg) preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"Aceptar" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { (void)x; done(YES); finish(); }]];   /* r248 (01-1) */
        [ac addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) { (void)x; done(NO); finish(); }]];
        self.panelAlert = ac;
        [vc presentViewController:ac animated:YES completion:nil];
    } cancel:^{ LOG("[RED] web: confirm panel with no presenter, answered as cancelled: %s", panel_log(msg).UTF8String ?: ""); done(NO); } retries:20];   /* r118 (01-7) */
}
- (void)webView:(WKWebView *)wv runJavaScriptTextInputPanelWithPrompt:(NSString *)prompt defaultText:(NSString *)def initiatedByFrame:(WKFrameInfo *)fr completionHandler:(void (^)(NSString *))done {
    (void)wv; (void)fr;
    [self presentPanel:^(UIViewController *vc, void (^finish)(void)) {
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"" message:trunc4000(prompt) preferredStyle:UIAlertControllerStyleAlert];
        [ac addTextFieldWithConfigurationHandler:^(UITextField *f) { f.text = def; }];
        [ac addAction:[UIAlertAction actionWithTitle:@"Aceptar" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { (void)x; done(ac.textFields.firstObject.text ?: @""); finish(); }]];   /* r248 (01-1) */
        [ac addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) { (void)x; done(nil); finish(); }]];
        self.panelAlert = ac;
        [vc presentViewController:ac animated:YES completion:nil];
    } cancel:^{ LOG("[RED] web: prompt panel with no presenter, answered as cancelled: %s", panel_log(prompt).UTF8String ?: ""); done(nil); } retries:20];   /* r118 (01-7) */
}
#else
- (void)cancelPanel {}   /* r248 (01-1) */
- (void)webView:(WKWebView *)wv runJavaScriptAlertPanelWithMessage:(NSString *)msg initiatedByFrame:(WKFrameInfo *)fr completionHandler:(void (^)(void))done {
    (void)wv; (void)fr;
    NSAlert *al = [NSAlert new]; al.messageText = trunc4000(msg); [al addButtonWithTitle:@"Aceptar"];
    [al runModal]; done();
}
- (void)webView:(WKWebView *)wv runJavaScriptConfirmPanelWithMessage:(NSString *)msg initiatedByFrame:(WKFrameInfo *)fr completionHandler:(void (^)(BOOL))done {
    (void)wv; (void)fr;
    NSAlert *al = [NSAlert new]; al.messageText = trunc4000(msg);
    [al addButtonWithTitle:@"Aceptar"]; [al addButtonWithTitle:@"Cancelar"];
    done([al runModal] == NSAlertFirstButtonReturn);
}
- (void)webView:(WKWebView *)wv runJavaScriptTextInputPanelWithPrompt:(NSString *)prompt defaultText:(NSString *)def initiatedByFrame:(WKFrameInfo *)fr completionHandler:(void (^)(NSString *))done {
    (void)wv; (void)fr;
    NSAlert *al = [NSAlert new]; al.messageText = trunc4000(prompt);
    NSTextField *f = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 260, 24)]; f.stringValue = def ?: @"";
    al.accessoryView = f;
    [al addButtonWithTitle:@"Aceptar"]; [al addButtonWithTitle:@"Cancelar"];
    done([al runModal] == NSAlertFirstButtonReturn ? f.stringValue : nil);
}
#endif
- (void)webView:(WKWebView *)wv decidePolicyForNavigationAction:(WKNavigationAction *)a decisionHandler:(void (^)(WKNavigationActionPolicy))done {
    (void)wv; NSString *u = a.request.URL.absoluteString;
    /* r123 (01-7): una accion sin URL (u nil) caia hasta el LOG final
     * con %s de nil y el callback se miraba sobre nil; se rechaza
     * registrada, como lo de fuera del documento. */
    if (!u.length) { LOG("[RED] web: a navigation action without a URL: refused"); done(WKNavigationActionPolicyCancel); return; }
    /* r102 (04-9): prefix with a boundary. Plain hasPrefix ended the
     * applet on ".../finXYZ" for a ".../fin" callback, with that URL as
     * the last URL; the callback itself, a subpath, a query or a
     * fragment still end it, as before. */
    BOOL callback_hit = _callback.length && [u hasPrefix:_callback] &&
        (u.length == _callback.length || [_callback hasSuffix:@"/"] ||
         [@"/" @"?#" containsString:[u substringWithRange:NSMakeRange(_callback.length, 1)]]);
    if (callback_hit) {   // the page's end: the URL is its last URL
        done(WKNavigationActionPolicyCancel);
        if (!_closed) { _closed = YES; [self stopInput]; [self cancelPanel]; [self setHiddenState:YES]; _shown = NO; g_touch = 0; dm_web_ended(3, u.UTF8String); }   /* r248 (01-1) */
        return;
    }
    NSString *s = a.request.URL.scheme.lowercaseString;
    /* r114 (01-8): dmweb://otro/... servia el documento igual; solo el host doc es el documento. */
    if ([s isEqualToString:@"dmweb"] && ![a.request.URL.host.lowercaseString isEqualToString:@"doc"]) { LOG("web: the page went to %s: refused (not the document host)", u.UTF8String); done(WKNavigationActionPolicyCancel); return; }
    /* r117 (01-9): data:/blob: en el marco principal sacaban la pagina
     * de su documento (contra la cabecera: fuera del documento se
     * rechaza); en un subframe (iframe) siguen valiendo. */
    /* r118 (01-6): about:blank en el marco principal tambien sacaba
     * la pagina de su documento (en blanco, el guest esperando),
     * como data:/blob: en r117 (01-9); en subframe sigue valiendo. */
    /* r122 (01-1): target=_blank (targetFrame nulo) no es el marco
     * principal para isMainFrame, y el data:/blob:/about: acababa
     * cargado en el principal por la rama de abajo. */
    if (([s isEqualToString:@"data"] || [s isEqualToString:@"blob"] || [s isEqualToString:@"about"]) && (!a.targetFrame || a.targetFrame.isMainFrame)) {
        LOG("web: the page went to a %s: URL: refused (offline pages stay in their document)", s.UTF8String);
        done(WKNavigationActionPolicyCancel); return;
    }
    if ([s isEqualToString:@"dmweb"] || [s isEqualToString:@"about"] || [s isEqualToString:@"data"] || [s isEqualToString:@"blob"]) {
        /* r111 (01-3): sin WKUIDelegate, un enlace target=_blank
         * (targetFrame nulo) no navegaba a ninguna parte; en el
         * navegador original va en la misma pagina. */
        if (!a.targetFrame) { done(WKNavigationActionPolicyCancel); [_web loadRequest:a.request]; return; }
        done(WKNavigationActionPolicyAllow); return;
    }
    LOG("web: the page went to %s: refused (offline pages stay in their document)", u.UTF8String);
    done(WKNavigationActionPolicyCancel);
}
- (void)webView:(WKWebView *)wv didStartProvisionalNavigation:(WKNavigation *)n { (void)wv; (void)n; _loading = YES; }   /* r109 (01-8) */
- (void)webView:(WKWebView *)wv didFinishNavigation:(WKNavigation *)n {
    (void)wv; (void)n; _loading = NO;   /* r109 (01-8): tambien tras la primera carga, vaciar la cola en la pagina nueva */
    if (_closed || _doc_failed) return;   /* r115 (01-6): documento 404 ya fallado, no darlo por cargado ni vaciar la cola en blanco */
    [self remaskInput];   /* r116 (01-3): lo mantenido al llegar a la pagina nueva se reenmascara como al aparecer, y el ultimo estado enviado se reinicia */
    /* r122 (01-3): la pagina nueva nace con el cfg del arranque; si el
     * mute cambio desde entonces, sonaba silenciada (o al reves). */
    [_web evaluateJavaScript:[NSString stringWithFormat:@"window.__dm_mute&&__dm_mute(%@)", _muted ? @"true" : @"false"] completionHandler:nil];
    _loaded = YES;
    for (NSString *m in _pending) [self deliver:m];
    [_pending removeAllObjects];
}
- (void)failed:(NSError *)e {   /* r108 (01-3): primer fallo cierra/oculta y avisa una sola vez, como proceso terminado; r109 (01-2): tambien tras cargar */
    /* r111 (01-2): una navegacion sustituida por otra (doble toque,
     * B durante la carga) falla con NSURLErrorCancelled y cerraba el
     * applet entero como si la pagina hubiera fallado. */
    if ([e.domain isEqualToString:NSURLErrorDomain] && e.code == NSURLErrorCancelled) return;
    if (_closed) return;
    _loading = NO;
    _closed = YES; [self stopInput]; [self cancelPanel]; [self setHiddenState:YES]; _shown = NO; g_touch = 0;   /* r248 (01-1) */
    dm_web_failed(e.localizedDescription.UTF8String);
}
- (void)webView:(WKWebView *)wv didFailProvisionalNavigation:(WKNavigation *)n withError:(NSError *)e { (void)wv; (void)n; [self failed:e]; }
- (void)webView:(WKWebView *)wv didFailNavigation:(WKNavigation *)n withError:(NSError *)e { (void)wv; (void)n; [self failed:e]; }
- (void)webViewWebContentProcessDidTerminate:(WKWebView *)wv { (void)wv; LOG("[RED] web: the page's process ended"); if (!_closed) { _closed = YES; [self stopInput]; [self cancelPanel]; [self setHiddenState:YES]; _shown = NO; g_touch = 0; dm_web_ended(4, NULL); }   /* r248 (01-1) */ }   /* r108 (01-2): mismo cierre visual que callback/back/end */

- (void)script:(WKScriptMessage *)m {
    if (_closed || ![m.body isKindOfClass:NSDictionary.class]) return;
    NSDictionary *b = m.body; NSString *k = b[@"k"];
    /* r96: k/r con otro tipo JSON (número, diccionario) lanzaban
     * NSInvalidArgumentException en isEqualToString:/intValue y la
     * página tumbaba el host con un postMessage. */
    if (![k isKindOfClass:NSString.class]) return;
    /* r110 (01-2): d no textual construia su description entera */
    if ([k isEqualToString:@"msg"] && [b[@"d"] isKindOfClass:NSString.class]) { const char *s = [b[@"d"] UTF8String] ?: ""; dm_web_message(s, [b[@"d"] lengthOfBytesUsingEncoding:NSUTF8StringEncoding]); }   /* r114 (01-5): strlen cortaba en un NUL incrustado; dm_web_message recibe n */
    else if ([k isEqualToString:@"back"] && _web.canGoBack) [_web goBack];   // B: back, or the end from the first page (exit reason 1)
    else if ([k isEqualToString:@"back"]) { _closed = YES; [self stopInput]; [self cancelPanel]; [self setHiddenState:YES]; _shown = NO; g_touch = 0; dm_web_ended(1, NULL); }   /* r248 (01-1) */
    else if ([k isEqualToString:@"end"]) {   /* r108 (01-4): solo enteros 0-4 (razones del host); -1/enorme/fraccion cae a 0 */
        double r = [b[@"r"] isKindOfClass:NSNumber.class] ? [b[@"r"] doubleValue] : 0;
        _closed = YES; [self stopInput]; [self cancelPanel]; [self setHiddenState:YES]; _shown = NO; g_touch = 0;   /* r248 (01-1) */
        dm_web_ended(r >= 0 && r <= 4 && r == (double)(int)r ? (uint32_t)r : 0, NULL);
    }
    else if ([k isEqualToString:@"log"] && [b[@"d"] isKindOfClass:NSString.class]) {
        /* r119 (01-6): la cota era de lineas, no de bytes: 200 logs
         * enormes de la pagina iban enteros al log, y _log_n++ sin
         * techo desbordaba con millones de mensajes. Como los
         * paneles JS, 4000 caracteres por linea. */
        if (_log_n < 200) { _log_n++; LOG("web: page %s", trunc4000(b[@"d"]).UTF8String ?: ""); }   /* r120 (01-7) */
    }   /* r110 (01-2); r118 (01-9): el static era del proceso */
}
- (void)deliver:(NSString *)m { [_web evaluateJavaScript:[NSString stringWithFormat:@"window.__dm&&__dm.recv(%@)", json(m)] completionHandler:nil]; }
- (void)send:(NSString *)m {
    if (_loaded && !_loading) [self deliver:m];   /* r109 (01-8): navegando, encolar para la pagina nueva */
    else if (_pending.count < 1024) [_pending addObject:m];   /* sin cota: mensajes antes de cargar (o si nunca carga) = memoria sin fin */
    else { static int n; if (n++ < 4) LOG("[RED] web: pending messages over 1024 before load, dropping"); }
}

// Input while shown: hle_hid.c's state (the keyboard, every controller, DM_CTL) at 60 Hz, sent when it changes; buttons held as the page appears are left out until released
- (void)poll {
    uint64_t b; int32_t a[4]; dm_input_peek(&b, a);
    _mask &= b; b &= ~_mask;
    /* r115 (01-3): la mascara de entrada cubria botones, no ejes: un
     * stick mantenido al aparecer generaba flechas al instante. Cada
     * eje enmascarado cuenta solo al volver a la zona muerta. */
    /* r125 (01-10): abs(INT32_MIN) es UB si un eje llega al
     * extremo; comparar contra la zona muerta sin abs. */
    for (int i = 0; i < 4; i++) if (_mask_ax >> i & 1) { if (a[i] > -DM_STICK_MAX / 8 && a[i] < DM_STICK_MAX / 8) _mask_ax &= ~(1u << i); a[i] = 0; }
    for (int i = 0; i < 4; i++) if (a[i] > -DM_STICK_MAX / 8 && a[i] < DM_STICK_MAX / 8) a[i] = 0;   // a resting stick
    if (b == _last_b && a[0] == _last_ax0 && a[1] == _last_ax1 && a[2] == _last_ax2 && a[3] == _last_ax3) return;
    _last_b = b; _last_ax0 = a[0]; _last_ax1 = a[1]; _last_ax2 = a[2]; _last_ax3 = a[3];
    [_web evaluateJavaScript:[NSString stringWithFormat:@"window.__dm&&__dm.pad(%llu,%d,%d,%d,%d)", (unsigned long long)b, a[0], a[1], a[2], a[3]] completionHandler:nil];
}
- (void)remaskInput {   /* r116 (01-3): botones y ejes mantenidos cuentan solo al soltarse, como al aparecer la pagina */
    uint64_t b; int32_t a[4]; dm_input_peek(&b, a); _mask = b; _last_b = 0; _last_ax0 = _last_ax1 = _last_ax2 = _last_ax3 = 0;
    _mask_ax = 0; for (int i = 0; i < 4; i++) if (a[i] >= DM_STICK_MAX / 8 || a[i] <= -DM_STICK_MAX / 8) _mask_ax |= 1u << i;   /* r115 (01-3); r125 (01-10): sin abs */
    [_web evaluateJavaScript:@"window.__dm&&__dm.show()" completionHandler:nil];
}
#if TARGET_OS_IPHONE
/* r270 (02-1): gemelo del poll Joy-Con y del tick de rumble
 * de r266 (01-3/02-2): resignada la app (banner, Centro de
 * Control) el poll de 60 Hz seguia despertando main leyendo
 * dm_input_peek sin que la entrada llegue a la pagina, y
 * startInput en inactiva lo arrancaba igual. Se para al
 * resignar y se rearranca al volver si la pagina sigue
 * mostrada; stopInput (cierre) retira los observadores. */
- (void)vigilarFoco {
    if (_obsActiva) return;
    __weak DmWebBox *me = self;
    _obsInactiva = [NSNotificationCenter.defaultCenter
        addObserverForName:UIApplicationWillResignActiveNotification
        object:nil queue:NSOperationQueue.mainQueue
        usingBlock:^(NSNotification *n) {
            (void)n; [me.timer invalidate]; me.timer = nil;
        }];
    _obsActiva = [NSNotificationCenter.defaultCenter
        addObserverForName:UIApplicationDidBecomeActiveNotification
        object:nil queue:NSOperationQueue.mainQueue
        usingBlock:^(NSNotification *n) {
            (void)n;
            if (me.shown && !me.closed) [me startInput];
        }];
}
#endif
- (void)startInput {
    [self remaskInput];
    __weak DmWebBox *me = self;
#if TARGET_OS_IPHONE
    [self vigilarFoco];
    if (UIApplication.sharedApplication.applicationState
            != UIApplicationStateActive) {
        [_timer invalidate]; _timer = nil; return;
    }
#endif
    /* r266 (02-3): asignar sin invalidar dejaba vivo el
     * timer anterior si startInput se repetia sin stopInput
     * (dos polls de 60 Hz y el apagado solo paraba el ultimo),
     * como el contador fps de r257 (01-4). Y sin tolerancia
     * despertaba main en el instante exacto 60 veces/s; un
     * decimo del intervalo lo deja coalescer, como el poll
     * Joy-Con, y la entrada ya se cuantiza a 16,7 ms. */
    [_timer invalidate];
    _timer = [NSTimer timerWithTimeInterval:1.0 / 60 repeats:YES block:^(NSTimer *t) { (void)t; [me poll]; }];
    _timer.tolerance = (1.0 / 60.0) / 10.0;
    [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
}
- (void)stopInput {
    [_timer invalidate]; _timer = nil;
#if TARGET_OS_IPHONE
    if (_obsActiva) [NSNotificationCenter.defaultCenter
        removeObserver:_obsActiva];   /* r270 (02-1) */
    if (_obsInactiva) [NSNotificationCenter.defaultCenter
        removeObserver:_obsInactiva];
    _obsActiva = nil; _obsInactiva = nil;
#endif
}
- (void)close {
    _closed = YES; [self stopInput]; [self cancelPanel]; _shown = NO; g_touch = 0;   /* r248 (01-1) */
    [_web.configuration.userContentController removeScriptMessageHandlerForName:@"dm"];
    [_web stopLoading]; _web.navigationDelegate = nil; _web.uiDelegate = nil;   /* r116 (01-9) */
    front_web_detach(self); [self removeFromSuperview];
}
@end

int front_web_open(const char *dir, const char *path, const char *callback, int hidden, const dm_web_opts *opts) {
    if (!dir || !path || !callback) return -1;   /* @(NULL) lanzaba excepción */
    /* r125 (01-10): dir vacio escapaba del documento: en serve:,
     * dirR="" y el prefijo de frontera era "/" a secas, que casa
     * con cualquier ruta absoluta resuelta, asi que la pagina
     * podia leer fuera de su carpeta. Sin dir/path no hay
     * documento: -1 y responde el stand-in, como sin ventana. */
    if (!*dir || !*path) { LOG("[RED] web: document dir/path empty, page not opened"); return -1; }
    if (!front_metal_layer()) return -1;   // no window: the stand-in answers
    /* r106 (01-5): @(cstr) con UTF-8 invalido del guest lanzaba
     * excepcion (r105 01-4 en el front); sin ruta legible, -1 como
     * sin ventana y el stand-in responde. */
    NSString *d = [NSString stringWithUTF8String:dir], *p = [NSString stringWithUTF8String:path], *cb = [NSString stringWithUTF8String:callback];
    if (!d || !p || !cb) return -1;
    dm_web_opts o = opts ? *opts : (dm_web_opts){0, 0};
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_box) { [g_box close]; g_box = nil; }
        DmWebBox *box = g_box = [[DmWebBox alloc] initWithDir:d callback:cb opts:o];
        NSArray *parts = [p componentsSeparatedByString:@"/"]; if (parts.count > 1) box.top = parts[0];
        front_web_attach(box);
        [box place];
        /* r108 (01-1): URLFragmentAllowed dejaba pasar ? y #: a?b.html cargaba como dmweb://doc/a con query y serve daba 404.
         * r113 (01-7): pero el contrato (front.h) es path con su query:
         * codificarla como nombre de archivo daba 404 a index.html?x=1.
         * Se codifica la ruta y la query/fragmento van como tales. */
        NSMutableCharacterSet *path_ok = [NSCharacterSet.URLPathAllowedCharacterSet mutableCopy];
        [path_ok removeCharactersInString:@"?#"];
        NSRange cut = [p rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"?#"]];
        NSString *doc = cut.location == NSNotFound ? p : [p substringToIndex:cut.location];
        NSString *tail = cut.location == NSNotFound ? @"" : [p substringFromIndex:cut.location];
        NSString *q = [doc stringByAddingPercentEncodingWithAllowedCharacters:path_ok];
        NSMutableCharacterSet *tail_ok = [NSCharacterSet.URLQueryAllowedCharacterSet mutableCopy]; [tail_ok addCharactersInString:@"#"];
        NSString *t = [tail stringByAddingPercentEncodingWithAllowedCharacters:tail_ok];
        [box.web loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:[[@"dmweb://doc/" stringByAppendingString:q ?: @""] stringByAppendingString:t ?: @""]]]];   // NOLINT(clang-analyzer-nullability.NullablePassedToNonnull): percent-encoded, it always parses; a path that does not encode reaches the [RED] line of a page not found
        if (!hidden) { box.shown = YES; g_touch = 1; [box setHiddenState:NO]; [box startInput]; }
    });
    return 0;
}
void front_web_show(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        DmWebBox *b = g_box; if (!b || b.closed || b.shown) return;
        b.shown = YES; g_touch = 1; [b setHiddenState:NO];
#if !TARGET_OS_IPHONE
        [b.window makeFirstResponder:b.web];   // the page's focused element shows as focused only in the window's focused view (the game's key monitor still takes the keys)
#endif
        [b startInput];
    });
}
void front_web_send(const char *msg, size_t n) {
    if (!msg && n) return;
    NSString *m = [[NSString alloc] initWithBytes:msg length:n encoding:NSUTF8StringEncoding] ?: @"";
    dispatch_async(dispatch_get_main_queue(), ^{ if (g_box && !g_box.closed) [g_box send:m]; });
}
// DM_CTL "webshot <path>": the page as a PNG (Mac; a screenshot of the game has only the game's picture)
void front_web_shot(const char *path) {
#if !TARGET_OS_IPHONE
    /* r123 (01-6): @(path) con NULL o UTF-8 invalido lanzaba, como
     * los @(cstr) de r105/r106 en el front y la web. */
    NSString *p = path ? [NSString stringWithUTF8String:path] : nil;
    if (!p.length) { LOG("[RED] webshot: no path"); return; }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_box) { LOG("webshot: no page"); return; }
        [g_box.web takeSnapshotWithConfiguration:nil completionHandler:^(NSImage *im, NSError *e) {
            NSData *tiff = im.TIFFRepresentation;
            NSBitmapImageRep *r = tiff ? [[NSBitmapImageRep alloc] initWithData:tiff] : nil;
            NSData *d = [r representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
            if (![d writeToFile:p atomically:YES]) LOG("[RED] webshot: nothing written to %s (%s)", p.UTF8String, e.localizedDescription.UTF8String ?: "-");
        }];
    });
#else
    (void)path;
#endif
}
void front_web_close(void) { dispatch_async(dispatch_get_main_queue(), ^{ if (g_box) { [g_box close]; g_box = nil; } }); }
/* r111 (01-1): la TV se conecta/desconecta con la pagina abierta: la
 * caja sigue a la imagen (front_web_attach ya elige el anfitrion
 * actual de la vista del juego, r110 (01-1)). Solo si sigue puesta:
 * una pagina terminada y oculta no resucita en la otra pantalla. */
/* r112 (01-5): el mute se leia solo al abrir la pagina (cfg.muted):
 * silenciar en el menu con la pagina abierta la dejaba sonando, y
 * desilenciar no la devolvia. DM_AUDIO=0 sigue mandando. */
void front_web_mute_changed(void) {
    int muted = !(web_env_01("DM_AUDIO", TARGET_OS_IPHONE) && !dm_audio_muted());   /* r123 (01-1) */
    dispatch_async(dispatch_get_main_queue(), ^{
        DmWebBox *b = g_box; if (!b || b.closed) return;
        b.muted = muted;   /* r122 (01-3): para la siguiente navegacion */
        [b.web evaluateJavaScript:[NSString stringWithFormat:
            @"window.__dm_mute?window.__dm_mute(%@):(window.__dm_cfg&&(window.__dm_cfg.muted=%@));document.querySelectorAll('audio,video').forEach(function(el){"
                        "if(%@){if(!el.muted){el.muted=true;if(el.dataset)el.dataset.dmMuted='1';}}"   /* r119 (01-4): no marcar lo que la pagina ya tenia mudo */
            "else if(el.dataset&&el.dataset.dmMuted){el.muted=false;delete el.dataset.dmMuted;}});",
            muted ? @"true" : @"false", muted ? @"true" : @"false", muted ? @"true" : @"false"] completionHandler:nil];   /* r116 (01-2) */
    });
}
void front_web_reattach(void) {
    DmWebBox *b = g_box;
    if (b && !b.closed && b.superview) { front_web_attach(b); [b place]; }
}

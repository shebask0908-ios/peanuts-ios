// NVN programs: shader keys, the program keys table
#include "nvn_internal.h"

// ---------- Programs ----------
static void pk_drop(const prog_t *p);   // program keys by serial (below)
static void pk_drop_snap(const prog_t *snap, const void *owner);   /* r130 (03-5): serial de la foto, identidad del objeto guest */
static int pk_entry_owned_by_snap(const prog_t *snap, const void *owner);   /* r223 (03-1) */
/* r130 (03-5): builder/objeto programa y device guest en sitio
 * (residual r129 + Initialize/Finalize/SetShaders/SetSampleShading).
 * Snapshot acotado; Initialize solo devuelve 1 si el objeto aterriza
 * entero, y SetShaders entrega el objeto compuesto antes de soltar
 * las claves viejas (si no aterriza, el programa queda como estaba). */
/* r154 (03-2): Initialize/Finalize/SetShaders reescribian el objeto
 * guest entero desde una foto sin serializar: un SetShaders
 * concurrente con Finalize resucitaba el magic PROG (serial nuevo,
 * claves vivas) tras el finalize, y dos SetShaders se pisaban.
 * Un mutex serializa el RMW del host; mutacion directa guest =
 * TOCTOU (parcial). Orden: g_prog_mu -> g_sub_mu/g_pk_mu. */
static pthread_mutex_t g_prog_mu = PTHREAD_MUTEX_INITIALIZER;
static int prog_snap(const NVNprogram *p, prog_t *h) { return p && !plat_mem_read((uint64_t)(uintptr_t)p, h, sizeof *h) && h->magic == MAGIC('P', 'R', 'O', 'G'); }
static int dev_snap_ok(const NVNdevice *d) { dev_t_ h; return d && !plat_mem_read((uint64_t)(uintptr_t)d, &h, sizeof h) && h.magic == MAGIC('D', 'E', 'V', 0); }
NVN(nvnProgramInitialize, NVNboolean, NVNprogram *p, NVNdevice *d) {
    if (!p || !dev_snap_ok(d)) { LOG8("[RED] ProgramInitialize without a live device: no program"); return 0; }   /* r126 (03-7); r130 (03-5); r189 (03-10): rechazo mudo, como DeviceInitialize antes de r188 */
    pthread_mutex_lock(&g_prog_mu);   /* r154 (03-2) */
    prog_t old; int had = prog_snap(p, &old);
    prog_t nh = {0}; nh.magic = MAGIC('P', 'R', 'O', 'G');
    if (plat_mem_write((uint64_t)(uintptr_t)p, &nh, sizeof nh)) { pthread_mutex_unlock(&g_prog_mu); LOG8("[RED] ProgramInitialize: the program object is not writable: no program"); return 0; }   /* r190 (03-9): rechazo mudo */
    if (had) { prog_t oc = old; if (pk_entry_owned_by_snap(&oc, p)) gpb_prog_release(&oc); pk_drop_snap(&oc, p); }   /* r106; r223 (03-1): una copia no retira el serial del dueno vivo */
    pthread_mutex_unlock(&g_prog_mu);
    return 1;
}
uint32_t prog_code_len(const prog_t *p, unsigned st);   // below; r104 lo usa prog_key para nombrar la etapa sin código
static int pk_owned_by(const prog_t *p);
NVN(nvnProgramFinalize, void, NVNprogram *p) { pthread_mutex_lock(&g_prog_mu); prog_t h; if (!prog_snap(p, &h)) { pthread_mutex_unlock(&g_prog_mu); LOG8("[RED] ProgramFinalize on a program that is not live: nothing finalized"); return; }   /* r130 (03-5); r154 (03-2); r189 (03-10) */
    /* r218 (03-2): el magic se limpiaba despues de forget/release/
     * pk_drop: si la escritura fallaba el log decia "stays live"
     * pero las claves y el programa host ya estaban soltados, y un
     * segundo Finalize repetia la liberacion sobre el mismo serial.
     * Reclamar el magic primero; si no aterriza, no se suelta nada
     * y el Finalize puede reintentarse. */
    { uint32_t z = 0; if (plat_mem_write((uint64_t)(uintptr_t)p, &z, sizeof z)) { pthread_mutex_unlock(&g_prog_mu); LOG8("[RED] nvnProgramFinalize: the magic clear is not writable: the program stays live"); return; } }   /* r161 (03-6) */
    pthread_mutex_lock(&g_sub_mu); gpb_prog_forget(&h, pk_entry_owned_by_snap(&h, p) ? h.serial : 0); pthread_mutex_unlock(&g_sub_mu);   /* r223 (03-1) */
    if (pk_entry_owned_by_snap(&h, p)) gpb_prog_release(&h); pk_drop_snap(&h, p);   /* r223 (03-1): copia/forjado sin entrada no pre-retira un serial ajeno o futuro */
    pthread_mutex_unlock(&g_prog_mu);
}
// a program's per-stage keys (side table: the program's serial → host object; bit i of ok = stage i computed). Kept by serial, as the replay keeps the program's resolved
// shaders (vka_shader.c pr_find), not by the NVNprogram's address (nvn_progkeys.h): keyed by address, a copy of the object had no keys and made them at its first draw
// from the control section, which NVN guarantees only during SetShaders: Ori and the Will of the Wisps (Unity 2018.4) drew with copies whose sections it had reused, and
// 32 vertex shaders got keys no split has. owner: the object SetShaders ran on (nvn_pk_may_drop)
typedef struct { uint8_t key[6][8]; uint8_t ok; const prog_t *owner; uint32_t ncode[6]; uint8_t ncode_ok; int refs; } prog_keys_t;   // refs (r102): la tabla tiene una y cada pk_get da otra; pk_drop solo retira la de la tabla   // ncode: each stage's code length, read while the control section is valid (prog_code_len, tanda 32)
static pthread_mutex_t g_pk_mu = PTHREAD_MUTEX_INITIALIZER; static plat_ptrmap_t *g_pk;   // a dedicated table (keys not shared with other side tables)
static unsigned g_pk_n;   /* r190 (03-5): entradas indexadas vivas, g_pk_mu */
static const void *pk_id(const prog_t *p) { return nvn_pk_id(p->serial); }
// r102: pk_get devolvía el puntero soltando el lock y los llamantes lo
// usaban fuera; un Finalize/SetShaders concurrente (pk_drop) lo liberaba
// debajo (UAF). Ahora cada pk_get entrega una referencia que el llamante
// suelta con pk_release; pk_drop retira la entrada y suelta solo la
// referencia de la tabla, así el objeto vive hasta el último usuario.
static prog_keys_t *pk_get(const prog_t *p, int make) {
    if (!p) return NULL;   /* r92 */
    pthread_mutex_lock(&g_pk_mu);
    if (!g_pk) g_pk = plat_ptrmap_create();
    if (!g_pk) { pthread_mutex_unlock(&g_pk_mu); return NULL; }   /* r92: create fallido, get/set sobre NULL */
    prog_keys_t *k = (prog_keys_t *)plat_ptrmap_get(g_pk, pk_id(p));
    /* r190 (03-5): seriales forjados sin fin (prog_key/pk_copy sobre
     * objetos guest mutados) creaban entradas nunca liberadas sin
     * tope, como las copias de progsnap antes de r149. Pasado el tope
     * la entrada vive solo para el llamante (refs sin tabla, el
     * camino OOM de r148) y la clave se rehace en cada uso. */
    if (!k && make) { k = calloc(1, sizeof *k); if (k && g_pk_n >= (1u << 18)) {
        k->refs = 1; unsigned kept = g_pk_n; pthread_mutex_unlock(&g_pk_mu);
        static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] BindProgram/program keys: %u key entries kept; later programs recompute their keys", kept);
        return k;
    } if (k) {
        /* r148 (03-9): plat_ptrmap_set descarta en silencio si la
         * tabla esta llena y no pudo crecer (OOM): refs contaba la
         * referencia de una tabla que no lo guarda, pk_release la
         * dejaba en 1 y la entrada se fugaba por programa. Solo
         * cuenta si quedo guardado; si no, vive lo que dure el
         * llamante y el siguiente pk_get lo rehace. */
        plat_ptrmap_set(g_pk, pk_id(p), k);
        k->refs = plat_ptrmap_get(g_pk, pk_id(p)) == k ? 1 : 0;
        if (k->refs) g_pk_n++;   /* r190 (03-5) */
    } }   /* r92: calloc nulo se guardaba y luego se desreferenciaba */
    if (k) k->refs++;
    pthread_mutex_unlock(&g_pk_mu);
    return k;
}
static void pk_release(prog_keys_t *k) {
    if (!k) return;
    pthread_mutex_lock(&g_pk_mu);
    int ultimo = --k->refs == 0;
    pthread_mutex_unlock(&g_pk_mu);
    if (ultimo) free(k);
}
// Whether p may drop the keys its serial finds (as pk_drop decides); also when there are none left
static int pk_owned_by(const prog_t *p) {
    if (!p) return 1;   /* r92 */
    pthread_mutex_lock(&g_pk_mu);
    prog_keys_t *k = g_pk ? (prog_keys_t *)plat_ptrmap_get(g_pk, pk_id(p)) : NULL; int r = !k || nvn_pk_may_drop(k->owner, p);
    pthread_mutex_unlock(&g_pk_mu);
    return r;
}
// The keys SetShaders made for p's serial, copied for a BindProgram record (nvn_progsnap.h); 0 = none
uint8_t pk_copy(const prog_t *p, uint8_t key[6][8]) {
    if (!p || !key) return 0;   /* r92 */
    pthread_mutex_lock(&g_pk_mu);
    prog_keys_t *k = g_pk ? (prog_keys_t *)plat_ptrmap_get(g_pk, pk_id(p)) : NULL; uint8_t ok = k ? k->ok : 0;
    if (k) memcpy(key, k->key, sizeof k->key);
    pthread_mutex_unlock(&g_pk_mu);
    return ok;
}
static void pk_drop(const prog_t *p) {
    if (!p) return;   /* r92 */
    pthread_mutex_lock(&g_pk_mu);
    prog_keys_t *k = g_pk ? (prog_keys_t *)plat_ptrmap_get(g_pk, pk_id(p)) : NULL;
    int ultimo = 0;
    if (k && nvn_pk_may_drop(k->owner, p)) { plat_ptrmap_remove(g_pk, pk_id(p)); if (g_pk_n) g_pk_n--; ultimo = --k->refs == 0; }   /* r190 (03-5) */
    pthread_mutex_unlock(&g_pk_mu);
    if (ultimo) free(k);
}
/* r130 (03-5): como pk_drop/pk_owned_by pero el serial sale de una
 * foto host y la identidad comparada es la del objeto guest. */
static void pk_drop_snap(const prog_t *snap, const void *owner) {
    if (!snap) return;
    pthread_mutex_lock(&g_pk_mu);
    prog_keys_t *k = g_pk ? (prog_keys_t *)plat_ptrmap_get(g_pk, pk_id(snap)) : NULL;
    int ultimo = 0;
    if (k && nvn_pk_may_drop(k->owner, owner)) { plat_ptrmap_remove(g_pk, pk_id(snap)); if (g_pk_n) g_pk_n--; ultimo = --k->refs == 0; }   /* r190 (03-5) */
    pthread_mutex_unlock(&g_pk_mu);
    if (ultimo) free(k);
}
/* r223 (03-1): sin entrada de claves no hay dueno que soltar:
 * darlo por propio (nada que retirar de
 * la tabla), y usarlo para gpb_prog_release/forget dejaba que una
 * copia finalizada/reinicializada retirara los bindings y el serial
 * del programa vivo del dueno (las claves si se conservaban), y que
 * un objeto forjado con un serial futuro lo pre-retirara antes de
 * que un programa legitimo lo recibiera. Solo suelta quien tiene
 * entrada de claves y es su dueno. r224 (03-2): una entrada sin
 * dueno (claves de captura, o creada por prog_key para un objeto
 * con magic PROG) contaba como propia de cualquiera via
 * nvn_pk_may_drop y un forjado con un serial futuro la creaba y
 * pre-retiraba ese serial; sin dueno no se suelta backend (las
 * claves si se pueden retirar, pk_drop_snap). Un programa
 * legitimo cuya entrada no quedo guardada (tope/OOM de pk_get) o
 * quedo sin dueno no suelta: su entrada backend queda en cache,
 * sin tocar la de nadie. */
static int pk_entry_owned_by_snap(const prog_t *snap, const void *owner) {
    if (!snap || !owner) return 0;
    pthread_mutex_lock(&g_pk_mu);
    prog_keys_t *k = g_pk ? (prog_keys_t *)plat_ptrmap_get(g_pk, pk_id(snap)) : NULL; int r = k && k->owner == owner;
    pthread_mutex_unlock(&g_pk_mu);
    return r;
}

// mapped = 1: computed only when the code area is in a registered memory pool (at SetShaders: Mario sets some programs with an unmapped address first and fills it in before the first draw)
// The control section's bytes in the key and the code area's length. NVN: +0x704 is the code area's length; +0x20 holds the section's own length: sections of at least
// 0x880 bytes (all of Mario's, Engage's, Dread's and 13 Sentinels') use the first 0x880; SDK 10's 3D World has 0x850-byte ones followed by other data, so only their own
// length is used (shader_split.py ctl_len). NVN2 (Switch 2, version 0xc9 at +4): the code area's length at +0x44; the key takes the first 0x48 bytes (through the shader's
// own hash at +0x20 and the code lengths), +0x30 hashed as zero: Donkey Kong Bananza's BNSH files hold the section's length there (0xd8, 0xd0 in effects), agl's BAHS 0, also in memory
#define NVN2_KEY_CTL 0x48
static int nvn2_ctl(const uint8_t *c) { uint32_t magic, ver; memcpy(&magic, c, 4); memcpy(&ver, c + 4, 4); return magic == 0x98761234u && ver == 0xc9; }
void nvn_ctl_lens(const void *control, uint32_t *nctl, uint32_t *ncode) {
    if (!control || !nctl || !ncode) { if (nctl) *nctl = 0; if (ncode) *ncode = 0; return; }   /* r92 */
    /* r112: desreferenciaba la seccion guest a ciegas (+0x704) antes
     * de keys_hash, que si la copia protegida (r107): un control sin
     * mapear tumbaba el host en SetShaders en vez de diferir la clave.
     * Copia protegida; ilegible = longitudes 0. */
    uint8_t c[0x708]; uint32_t own;
    *nctl = *ncode = 0;
    if (plat_mem_read((uint64_t)(uintptr_t)control, c, NVN2_KEY_CTL)) return;
    if (nvn2_ctl(c)) { memcpy(ncode, c + 0x44, 4); *nctl = NVN2_KEY_CTL; return; }
    if (plat_mem_read((uint64_t)(uintptr_t)control + NVN2_KEY_CTL, c + NVN2_KEY_CTL, sizeof c - NVN2_KEY_CTL)) return;
    memcpy(ncode, c + 0x704, 4);
    memcpy(&own, c + 0x20, 4);
    *nctl = own >= 0x760 && own < 0x880 ? own : 0x880;
}
static int keys_hash(const NVNshaderData *sd, int mapped, uint8_t out[8]) {
    uint32_t ncode = 0, nctl; void *mb; uint64_t mo;
    if (!sd || !out || !sd->control) return 0;   /* r92 */
    /* r107 (03-1): la seccion de control solo esta garantizada durante
     * SetShaders; la via de reserva de prog_key la desreferenciaba en el
     * primer draw (hasta 0x880 bytes) y caia hasheando memoria guest sin
     * mapear de un programa finalizado/reutilizado. Se copia con
     * plat_mem_read (por trozos: una seccion NVN2 es 0x48 y una de
     * 0x850 no exige leer 0x880) y si no es legible la clave se difiere,
     * como en SetShaders. */
    uint8_t ctlbuf[0x880];
    if (plat_mem_read((uint64_t)(uintptr_t)sd->control, ctlbuf, NVN2_KEY_CTL)) return 0;
    if (nvn2_ctl(ctlbuf)) { memcpy(&ncode, ctlbuf + 0x44, 4); nctl = NVN2_KEY_CTL; }
    else {
        uint32_t own; memcpy(&own, ctlbuf + 0x20, 4);
        nctl = own >= 0x760 && own < 0x880 ? own : 0x880;
        uint32_t need = nctl > 0x708 ? nctl : 0x708;   // +0x704: la longitud del codigo
        if (plat_mem_read((uint64_t)(uintptr_t)sd->control + NVN2_KEY_CTL, ctlbuf + NVN2_KEY_CTL, need - NVN2_KEY_CTL)) return 0;
        memcpy(&ncode, ctlbuf + 0x704, 4);
    }
    int code = sd->data && ncode && ncode < (1u << 24);
    // r104: con ncode > 0 y sin código (data nulo) la clave era solo
    // la sección de control y prog_key la publicaba como definitiva:
    // dos shaders con la misma sección y distinto código compartían
    // librería. Sin código no hay clave; se reintenta al siguiente
    // draw, cuando el juego lo haya rellenado. (ncode == 0 sigue
    // hasheando solo control: pendiente de confirmar contra
    // shader_split.py del original, que no está en el árbol.)
    if (ncode && !sd->data) return 0;
    if (mapped && !(code && (gpb_addr(sd->data, ncode, &mb, &mo) || nvn_shader_code_readable(sd->data, ncode)))) return 0;   // (a shader-code pool not placed: guest memory, read here as placed memory is)
    uint8_t md[32]; plat_sha256_t hc; plat_sha256_init(&hc);
    // Profile key shader_key_skip: bytes of the control section hashed as zeros (shader_split.py key_ctl). Batman: Arkham Knight's engine shares one control section among shaders whose
    // sections differ only in GLSLC's compile information (+0x778..+0x791, +0x7d0..+0x7e7): it hands a program the section of an earlier shader with the same rest, so the bytes there name another shader
    if (nvn2_ctl(ctlbuf)) {
        memset(ctlbuf + 0x30, 0, 4);
        plat_sha256_update(&hc, ctlbuf, NVN2_KEY_CTL);
    } else if (DM_GAME_SHADER_KEY_SKIP_LEN && DM_GAME_SHADER_KEY_SKIP_OFF <= nctl && DM_GAME_SHADER_KEY_SKIP_LEN <= nctl - DM_GAME_SHADER_KEY_SKIP_OFF) {
        memset(ctlbuf + DM_GAME_SHADER_KEY_SKIP_OFF, 0, DM_GAME_SHADER_KEY_SKIP_LEN);
        plat_sha256_update(&hc, ctlbuf, nctl);
    } else plat_sha256_update(&hc, ctlbuf, nctl);
    if (ncode >= (1u << 24)) { static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] nvn shader code %u bytes: outside the program key hash (collision possible)", ncode); plat_sha256_update(&hc, &ncode, 4); }   // r103
    /* r128 (03-7): el codigo se hasheaba guest en sitio (hasta 16 MiB
     * desreferenciados): la comprobacion gpb_addr/readable no ata el
     * rango, y un desmapeo o reutilizacion entre ella y el hash
     * tumbaba el host o metia memoria ajena en la clave. Snapshot
     * acotado por trozos con plat_mem_read alimentando el SHA, como
     * la seccion de control; si un trozo no aterriza, clave diferida
     * (return 0, se reintenta al siguiente draw). */
    if (code) {
        uint8_t chunk[64 << 10];
        for (uint32_t done = 0; done < ncode;) {
            uint32_t want = ncode - done > sizeof chunk ? (uint32_t)sizeof chunk : ncode - done;
            if (plat_mem_read(sd->data + done, chunk, want)) return 0;
            plat_sha256_update(&hc, chunk, want);
            done += want;
        }
    }
    plat_sha256_final(md, &hc); memcpy(out, md, 8);
    return 1;
}
// the Android replay notes what a shader's control section says it captures by transform feedback (vka_tf.c), where the shader's key is made: the section
// is only guaranteed valid during SetShaders
void nvn_tf_ctl_note(const uint8_t key[8], const void *control);
// whether nvnProgramSetShaders made the stage's key (prog_key would otherwise hash the stage's code now, which is not known to be readable or
// written yet at that time: the reason the key is left to the first draw). For the Android replay's program list (vka_shader.c gpb_prog_prefetch)
int prog_key_ready(const prog_t *pg, unsigned st) { prog_t ph; if (!pg || plat_mem_read((uint64_t)(uintptr_t)pg, &ph, sizeof ph) || ph.magic != MAGIC('P','R','O','G') || st >= ph.nstage || st >= 6) return 0;   /* r119 (03-7); r131 (03-3): magic/nstage guest en sitio */
    prog_keys_t *k = pk_get(&ph, 0); if (!k) return 0;
    pthread_mutex_lock(&g_pk_mu); int r = (k->ok >> st & 1) != 0; pthread_mutex_unlock(&g_pk_mu);
    pk_release(k); return r; }
int prog_key(const prog_t *pg, unsigned st, uint8_t key[8]) {
    /* r131 (03-3): p puede ser el programa guest (replay sin copia)
     * y se desreferenciaba en sitio (magic/nstage/sd): foto host
     * entera; una copia PRGS host se lee igual por plat_mem_read. */
    prog_t ph; const prog_t *p = &ph;
    if (!pg || !key || st >= 6 || plat_mem_read((uint64_t)(uintptr_t)pg, &ph, sizeof ph)) return 0;
    if (nvn_prog_snap_key(p, st, key)) return 1;   // a BindProgram record's copy carries the keys SetShaders made
    /* r119 (03-7): sin magic de programa ni de copia (finalizado o
     * nunca inicializado) no se hashea su sd rancia ni se resucita
     * su entrada de claves; la copia PRGS si puede hashear. */
    if (!nvn_prog_is_program(p) || st >= p->nstage) return 0;
    prog_keys_t *k = pk_get(p, 1); if (!k) return 0;   /* r92: k nulo (calloc) desreferenciado */
    // a stage without a control section has no key (0: the replay skips the program's draws); it used to get key 0, logged as a missing shader 0000000000000000
    // r102: el hash se calcula en local fuera del lock y se publica bajo
    // g_pk_mu; dos prog_key simultáneos de la misma etapa ya no escriben
    // la misma clave sin sincronizar (el perdedor usa la ya publicada).
    pthread_mutex_lock(&g_pk_mu); int lista = (k->ok >> st & 1) != 0; if (lista) memcpy(key, k->key[st], 8); pthread_mutex_unlock(&g_pk_mu);
    if (!lista) {
        uint8_t propia[8];
        if (!keys_hash(&p->sd[st], 1, propia)) {   /* r107 (03-1): mismo criterio mapped que SetShaders; sin mapear, clave diferida en vez de hashear memoria sin colocar */
            // r104: nombrar la etapa una vez si falta el código
            if (!p->sd[st].data && prog_code_len(p, st)) {
                static _Atomic unsigned said;
                if (!(atomic_fetch_or(&said, 1u << st) & (1u << st)))
                    LOG("[RED] nvn program stage %u: %u bytes of shader code declared but no code address yet; key deferred", st, prog_code_len(p, st));
            }
            pk_release(k); return 0;
        }
        nvn_tf_ctl_note(propia, p->sd[st].control); /* transform feedback layout (above) */
        pthread_mutex_lock(&g_pk_mu);
        if (!(k->ok >> st & 1)) { memcpy(k->key[st], propia, 8); k->ok |= (uint8_t)(1u << st); }
        memcpy(key, k->key[st], 8);
        pthread_mutex_unlock(&g_pk_mu);
    }
    pk_release(k);
    return 1;
}
// The Android frame replayer (vka_replay.c): a captured program's stage keys (its shader data is not in the capture)
void nvn_prog_keys_set(const prog_t *p, const uint8_t key[6][8], uint8_t ok) { prog_keys_t *k = key ? pk_get(p, 1) : NULL;
    if (k) { pthread_mutex_lock(&g_pk_mu); memcpy(k->key, key, sizeof k->key); k->ok = (uint8_t)(ok & 0x3f); pthread_mutex_unlock(&g_pk_mu); pk_release(k); } }   /* r92; r180 (03-7): bits 6/7 de ok viajaban a pk_copy como etapas que no existen */
/* r117 (03-7): dump/trace eran estaticos pelados leidos/escritos por
 * cada SetShaders: dos hilos a la primera vez se pisaban (carrera de
 * datos sobre el puntero trace). Una sola lectura, con pthread_once. */
static int g_prog_dump; static const char *g_prog_trace; static pthread_once_t g_prog_diag_once = PTHREAD_ONCE_INIT;
/* r141 (03-6): recorte de env.txt; " 1"/"1\r\n" caian en rojo y
 * apagado, y g_prog_trace apuntaba a la cadena de getenv (un
 * setenv posterior la liberaba). */
static int prog_env_es(const char *e, const char *v) {
    if (!e || strnlen(e, 257) > 256) return 0;   /* r197 (03-7): duplicaba nvn_env_es sin su cota r195; recorte/strlen escaneaban un env enorme entero por un bool corto */
    while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;   /* r146 (03-9): CRLF inicial de env.txt */
    size_t n = strlen(e);
    while (n && (e[n - 1] == ' ' || e[n - 1] == '\t' || e[n - 1] == '\r' || e[n - 1] == '\n')) n--;
    return n == strlen(v) && !strncmp(e, v, n);
}
static int prog_env_vacio(const char *e) {
    if (!e) return 1;
    if (strnlen(e, 257) > 256) return 0;   /* r197 (03-7) */
    while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;
    return !*e;
}
static void prog_diag_init(void) {
    /* r124 (03-2): SHDUMP era por mera presencia: =0/=false tambien
     * guardaba copias de control nunca liberadas en cada SetShaders.
     * Bool exacto, apagado por defecto; basura en rojo y apagado. */
    const char *e = getenv("DM_NVN_SHDUMP");
    g_prog_dump = prog_env_es(e, "1") || prog_env_es(e, "true") || prog_env_es(e, "on");
    if (!prog_env_vacio(e) && !g_prog_dump && !prog_env_es(e, "0") && !prog_env_es(e, "false") && !prog_env_es(e, "off"))
        LOG("[RED] DM_NVN_SHDUMP: not a boolean (want 1/true/on or 0/false/off); off");
    const char *t = getenv("DM_NVN_PROGTRACE");
    if (t && strnlen(t, 8193) > 8192) { LOG("[RED] DM_NVN_PROGTRACE: key list too long; trace off"); t = NULL; }   /* r197 (03-7): la lista se copiaba entera y prog_trace_has la escaneaba en cada SetShaders (claves de 16: 8192 sobra) */
    if (!prog_env_vacio(t)) {
        while (*t == ' ' || *t == '\t' || *t == '\r' || *t == '\n') t++;   /* r146 (03-9) */
        size_t n = strlen(t);
        while (n && (t[n - 1] == ' ' || t[n - 1] == '\t' || t[n - 1] == '\r' || t[n - 1] == '\n')) n--;
        char *copy = malloc(n + 1);
        /* r172 (03-8): sin memoria la copia no se hacia y el trace
         * pedido quedaba apagado en silencio. */
        if (copy) { memcpy(copy, t, n); copy[n] = 0; g_prog_trace = copy; }
        else LOG("[RED] DM_NVN_PROGTRACE: no memory for the key list; trace off");
    }
}
/* r124 (03-2): la clave debia ser un token entero de la lista por
 * comas; strstr la casaba como subcadena de una clave mas larga. */
static int prog_trace_has(const char *trace, const char key[17]) {
    size_t klen = 16;
    for (const char *p = trace; *p;) {
        const char *comma = strchr(p, ',');
        size_t len = comma ? (size_t)(comma - p) : strlen(p);
        while (len && (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')) { p++; len--; }   /* r141 (03-6): CRLF de env.txt */
        while (len && (p[len - 1] == ' ' || p[len - 1] == '\t' || p[len - 1] == '\r' || p[len - 1] == '\n')) len--;
        /* r172 (03-7): la clave se genera en minusculas y la lista
         * es hex: un token en mayusculas no casaba nunca y el
         * trace pedido no salia, sin decirlo. */
        if (len == klen) { size_t i = 0; while (i < klen && (p[i] == key[i] || (p[i] >= 'A' && p[i] <= 'F' && p[i] + 32 == key[i]))) i++; if (i == klen) return 1; }
        if (!comma) break;
        p = comma + 1;
    }
    return 0;
}
static NVNboolean prog_set_shaders_inner(NVNprogram *p, int n, const NVNshaderData *sd) {   /* r154 (03-2): bajo g_prog_mu (wrapper abajo) */
    prog_t old;   /* r130 (03-5): objeto guest en sitio */
    if (!p || (n > 0 && !sd)) return 0;
    if (!prog_snap(p, &old)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-5): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] ProgramSetShaders on a program without its magic (finalized or never initialized): dropped"); return 0; }   /* r155 (03-9) */
    if (n < 0 || n > 6) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-5): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] ProgramSetShaders stage count %d", n); return 0; }   /* r155 (03-9) */
    /* r117 (03-6): el array sd guest se leia en sitio (memcpy y sd[i]
     * en el bucle de claves): uno al borde de pagina o sin mapear
     * tumbaba el host en vez de rechazar el SetShaders entero, y las
     * claves podian salir de un array cambiado a mitad. Copia
     * protegida primero; ilegible = no se toca el programa. */
    NVNshaderData sd_copy[6];
    if (n && plat_mem_read((uint64_t)(uintptr_t)sd, sd_copy, (size_t)n * sizeof *sd)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-5): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] ProgramSetShaders: the shader data array is not readable whole: dropped"); return 0; }   /* r155 (03-9) */
    sd = sd_copy;
    /* r107 (03-4): no mutar el objeto ni soltar las claves viejas hasta
     * tener la entrada de claves del serial nuevo; si pk_get se queda
     * sin memoria, el programa queda como estaba. */
    uint64_t serial_nuevo = nvn_new_serial();
    prog_t nh = old; nh.nstage = n; memcpy(nh.sd, sd, n * sizeof *sd); if (n < 6) memset(nh.sd + n, 0, (6 - n) * sizeof *sd); nh.serial = serial_nuevo;   /* r180 (03-5): al encoger n quedaban las sd viejas tras nstage y la identidad del programa (memcmp de las 6) dependia de su historia */
    prog_keys_t *k_nueva = pk_get(&nh, 1);
    if (!k_nueva) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-5): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] ProgramSetShaders: no memory for the program keys"); return 0; }   /* r158 (03-6): log por llamada guest sin acotar, como los de r155 */
    if (plat_mem_write((uint64_t)(uintptr_t)p, &nh, sizeof nh)) { pk_drop_snap(&nh, p); pk_release(k_nueva); static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-5): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] ProgramSetShaders: the program object is not writable whole: dropped"); return 0; }   /* r158 (03-6) */   /* r130 (03-5) */
    { prog_t oc = old; if (pk_entry_owned_by_snap(&oc, p)) gpb_prog_release(&oc); pk_drop_snap(&oc, p); }   /* r223 (03-1) */
    // The keys are computed here (see prog_key in nvn_obj.h): the control section is only guaranteed valid during this call; the code area lives in a memory pool and stays valid while the program is in use
    pthread_once(&g_prog_diag_once, prog_diag_init);   /* r117 (03-7) */
    int dump = g_prog_dump; const char *trace = g_prog_trace;
    prog_keys_t *k = k_nueva;   /* r107 (03-4): ya obtenida arriba, antes de mutar */
    // r102: publicar bajo g_pk_mu (otro hilo puede ya ver la entrada por
    // el serial nuevo); el hash, en local fuera del lock.
    pthread_mutex_lock(&g_pk_mu);
    k->ok = 0; k->owner = (const prog_t *)p;   // the record's owner (identity only, never dereferenced here)
    k->ncode_ok = 0;
    for (int i = 0; i < n; i++) if (sd[i].control) { uint32_t nctl; nvn_ctl_lens(sd[i].control, &nctl, &k->ncode[i]); if (nctl) k->ncode_ok |= (uint8_t)(1u << i); }   /* r112: ilegible no se marca */
    pthread_mutex_unlock(&g_pk_mu);
    for (int i = 0; i < n; i++) {
        uint8_t propia[8]; int hecha = keys_hash(&sd[i], 1, propia);
        if (hecha) { pthread_mutex_lock(&g_pk_mu); memcpy(k->key[i], propia, 8); k->ok |= (uint8_t)(1u << i); pthread_mutex_unlock(&g_pk_mu);
            nvn_tf_ctl_note(propia, sd[i].control); /* transform feedback layout (above) */ }
        // Diagnostic: trace the loader of selected shader keys (comma-separated hex).
        if (trace && hecha) {
            char key[17]; for (int j = 0; j < 8; j++) snprintf(key + j * 2, 3, "%02x", propia[j]);
            if (prog_trace_has(trace, key)) {
                LOG("[nvn] ProgramSetShaders key=%s control=%p code=%#llx", key, sd[i].control, (unsigned long long)sd[i].data);
                dm_backtrace((uint64_t)__builtin_frame_address(0));
            }
        }
        // DM_NVN_SHDUMP (debugging): keep a copy of the control section so the replay layer can save shaders missing from the map (never freed)
        // (an NVN2 section is 0xd8 bytes: only those are read, the rest of the copy is zero; a Maxwell one is 0x880 or more)
        /* r150 (03-8): copias nunca liberadas sin tope (un bucle
         * guest de SetShaders con SHDUMP agotaba memoria host) y, si
         * el writeback del puntero host fallaba, la copia se fugaba
         * igual y nh (prefetch) divergia del objeto guest. Tope de
         * copias; sin aterrizar en el objeto no hay copia. El
         * puntero host en el objeto guest es el mecanismo del dump
         * opt-in y se queda. */
        if (dump && sd[i].control) { static _Atomic unsigned dump_n;
            /* r151 (03-8): el tope se consumia tambien si calloc/la
             * lectura/el writeback fallaban: 4096 fallos guest
             * apagaban el dump sin guardar ni una copia. Reservar y
             * devolver la reserva si la copia no queda. */
            /* r170 (03-10): sin carga previa, pasado el tope cada
             * llamada seguia sumando y al envolver el unsigned se
             * reabrian las copias; la devolucion de reserva de
             * r151 se conserva dentro de la rama. */
            if (atomic_load_explicit(&dump_n, memory_order_relaxed) < 4096 && atomic_fetch_add_explicit(&dump_n, 1, memory_order_relaxed) < 4096) { void *c = calloc(1, 0x880); int kept = 0;   /* r112: copia protegida, como keys_hash */
            if (c) { uint8_t hd[NVN2_KEY_CTL];
                size_t len = !plat_mem_read((uint64_t)(uintptr_t)sd[i].control, hd, sizeof hd) && nvn2_ctl(hd) ? 0xd8 : 0x880;
                if (!plat_mem_read((uint64_t)(uintptr_t)sd[i].control, c, len) &&
                    !plat_mem_write((uint64_t)(uintptr_t)p + offsetof(prog_t, sd) + (size_t)i * sizeof(NVNshaderData) + offsetof(NVNshaderData, control), &c, sizeof c)) { nh.sd[i].control = c; kept = 1; }
                else free(c);   /* r130 (03-5); r150 (03-8) */ }
            if (!kept) atomic_fetch_sub_explicit(&dump_n, 1, memory_order_relaxed); }
            else { static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] DM_NVN_SHDUMP: 4096 control copies kept; later ones are not"); } }
    }
    OLOG("ProgramSetShaders %p n=%d data0=%#llx", (void *)p, n, n ? (unsigned long long)sd[0].data : 0ull);
    pk_release(k);
    gpb_prog_prefetch(&nh);   /* r130 (03-5): foto host, no el objeto guest */
    return 1;
}

NVN(nvnProgramSetShaders, NVNboolean, NVNprogram *p, int n, const NVNshaderData *sd) {
    pthread_mutex_lock(&g_prog_mu); NVNboolean r = prog_set_shaders_inner(p, n, sd); pthread_mutex_unlock(&g_prog_mu); return r;   /* r154 (03-2) */
}
// nvnProgramSetShadersExt (NVN 55): each stage is 0x18 bytes = NVNshaderData{data, control} + one 8-byte extension field (filled from SMBW main 0x1074ff0).
// The host identifies stages by the control section and does not use the extension field: convert to plain NVNshaderData and hand it to SetShaders.
typedef struct { NVNbufferAddress data; const void *control; uint64_t ext; } shader_data_ext;
NVN_NOPROTO(nvnProgramSetShadersExt, NVNboolean, NVNprogram *p, int n, const shader_data_ext *sd) {
    if (!p || (n > 0 && !sd)) { LOG8("[RED] ProgramSetShadersExt refused (%s): no shaders set", p ? "no shader data" : "no program"); return 0; } /* r187 (03-6): rechazo/respuesta muda, ver ronda-187 */   /* r92 */
    if (n < 0 || n > 6) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-6): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] ProgramSetShadersExt stage count %d", n); return 0; }   /* r155 (03-9) */
    /* r117 (03-6): idem SetShaders, el array ext guest en sitio. */
    shader_data_ext sd_copy[6];
    if (n && plat_mem_read((uint64_t)(uintptr_t)sd, sd_copy, (size_t)n * sizeof *sd)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-6): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] ProgramSetShadersExt: the shader data array is not readable whole: dropped"); return 0; }   /* r155 (03-9) */
    sd = sd_copy;
    NVNshaderData plain[6];
    for (int i = 0; i < n; i++) { plain[i].data = sd[i].data; plain[i].control = sd[i].control; if (sd[i].ext) ONCE_LOG("ProgramSetShadersExt extension field nonzero (%#llx): unused by the host", (unsigned long long)sd[i].ext); }
    return h_nvnProgramSetShaders(p, n, plain);
}

// NVN2 (Switch 2) creates programs from a builder: SetDefaults, SetDevice, SetShaders(count, NVNshaderData[]) and then nvnProgramInitializeFromBuilder (Donkey Kong Bananza). The stages are
// 16-byte {data, control} pairs as in NVN, so initializing from the builder is nvnProgramInitialize + nvnProgramSetShaders. The builder only keeps the caller's array, which the game keeps
// until it initializes the program (its stack frame), as other NVN builders keep their pointers
typedef struct { NVNdevice *dev; const NVNshaderData *sd; int n; } prog_builder_t;
static pthread_mutex_t g_prb_mu = PTHREAD_MUTEX_INITIALIZER;   /* r166 (03-5): ver prb_load */
NVN_NOPROTO(nvnProgramBuilderSetDefaults, void, void *b) { if (!b) LOG8("[RED] ProgramBuilderSetDefaults with no builder: defaults not set"); else { pthread_mutex_lock(&g_prb_mu);   /* r166 (03-5) */ prog_builder_t h = {0}; if (plat_mem_write((uint64_t)(uintptr_t)b, &h, sizeof h)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-6): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] nvnProgramBuilderSetDefaults: the builder is not writable: defaults not set"); } pthread_mutex_unlock(&g_prb_mu); } }   /* r158 (03-7): el fallo se callaba y el builder conservaba sd/n anteriores */   /* r129 (03-3): defaults compuestos en host y entregados acotados; el memset guest en sitio tumbaba el host con un builder corto/solo-lectura/al borde de pagina */
/* r166 (03-5): idem texture/sampler/view (nvn_texture.c): el RMW del
 * program builder sin serializar perdia dev o sd/n entre dos setters
 * concurrentes y InitializeFromBuilder podia ver la foto a medias.
 * prb_load toma el mutex y prb_store lo suelta; defaults (store sin
 * load) e Initialize (prb_load_ro) toman y sueltan el mismo. */
static __thread int t_prb_held;
static int prb_load(const void *b, prog_builder_t *h) { pthread_mutex_lock(&g_prb_mu); if (!b || plat_mem_read((uint64_t)(uintptr_t)b, h, sizeof *h)) { pthread_mutex_unlock(&g_prb_mu); LOG8("[RED] nvnProgramBuilder setter: the builder is not readable: nothing set"); return 0; } t_prb_held = 1; return 1; } /* r187 (03-6): rechazo/respuesta muda, ver ronda-187 */   /* r130 (03-5) */
static int prb_load_ro(const void *b, prog_builder_t *h) { pthread_mutex_lock(&g_prb_mu); int ok = b && !plat_mem_read((uint64_t)(uintptr_t)b, h, sizeof *h); pthread_mutex_unlock(&g_prb_mu); if (!ok) LOG8("[RED] ProgramInitializeFromBuilder: the builder is not readable: not initialized"); return ok; } /* r187 (03-6): rechazo/respuesta muda, ver ronda-187 */
static void prb_store(void *b, const prog_builder_t *h) { if (!t_prb_held) pthread_mutex_lock(&g_prb_mu); t_prb_held = 0; if (!b) LOG8("[RED] nvnProgramBuilder setter with no builder: nothing set"); else if (plat_mem_write((uint64_t)(uintptr_t)b, h, sizeof *h)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-6): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] nvnProgramBuilder setter: the builder is not writable: the previous device/shaders stay"); } pthread_mutex_unlock(&g_prb_mu); }   /* r158 (03-7) */
NVN_NOPROTO(nvnProgramBuilderSetDevice, void, void *b, NVNdevice *d) { prog_builder_t h; if (prb_load(b, &h)) { h.dev = dev_snap_ok(d) ? d : NULL; prb_store(b, &h); } }
NVN_NOPROTO(nvnProgramBuilderSetShaders, void, void *b, int n, const NVNshaderData *sd) {
    prog_builder_t h; if (!prb_load(b, &h)) return;
    if (n < 0 || n > 6 || (n > 0 && !sd)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-6): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] ProgramBuilderSetShaders stage count %d%s: builder left without shaders", n, n > 0 && !sd ? " with no shader data" : ""); h.n = 0; h.sd = NULL; prb_store(b, &h); return; }   /* r155 (03-9) */
    h.n = n; h.sd = sd; prb_store(b, &h); }
NVN_NOPROTO(nvnProgramInitializeFromBuilder, NVNboolean, NVNprogram *p, const void *b) {
    if (!p || !b) { LOG8("[RED] ProgramInitializeFromBuilder refused (%s): not initialized", p ? "no builder" : "no program"); return 0; } /* r187 (03-6): rechazo/respuesta muda, ver ronda-187 */   /* r92 */
    /* r126 (03-7): el builder guest se leia en sitio (n/sd/dev): uno
     * corto o sin mapear tumbaba el host. Copia host acotada. */
    prog_builder_t ob; if (!prb_load_ro(b, &ob)) return 0;   /* r166 (03-5) */
    const prog_builder_t *o = &ob;
    if (o->n < 0 || o->n > 6 || (o->n > 0 && !o->sd)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-6): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] ProgramInitializeFromBuilder stage count %d: not initialized", o->n); return 0; }   /* r155 (03-9) */   /* r107 (03-4): antes de Initialize, no a medias */
    /* r119 (03-7): si SetShaders falla el programa quedaba inicializado
     * vacio pese al 0 devuelto; se finaliza para no dejarlo a medias. */
    if (!h_nvnProgramInitialize(p, o->dev)) return 0;
    if (o->n && !h_nvnProgramSetShaders(p, o->n, o->sd)) { h_nvnProgramFinalize(p); return 0; }
    return 1;
}

// nvnProgramSetSampleShading (NVN 53+): whether the program's fragment shader runs once per sample of a multisampled target. Metroid Prime Remastered sets it on its programs
// (modes 0, 1 and 2, from CGraphicsDeviceContext's sample shading state). Metal has no such switch: a fragment function runs per sample when it reads the sample index ([[sample_id]],
// what PIXLD.MYINDEX translates to) or interpolates at a sample, and once per pixel otherwise, so the mode is not applied; on the single-sample targets met so far the two agree
NVN_NOPROTO(nvnProgramSetSampleShading, NVNboolean, NVNprogram *p, int mode) { prog_t h; if (!prog_snap(p, &h)) { LOG8("[RED] ProgramSetSampleShading on a program that is not live: refused"); return 0; } /* r187 (03-6): rechazo/respuesta muda, ver ronda-187 */   /* r130 (03-5) */
    /* r178 (03-7): un modo fuera de los 0/1/2 observados devolvia
     * exito igual que uno valido. Sin modo conocido, fallo. */
    if (mode < 0 || mode > 2) { LOG8("[RED] nvnProgramSetSampleShading mode %d: refused", mode); return 0; }
    ONCE_LOG("nvnProgramSetSampleShading mode %d: Metal shades per sample only where the shader reads the sample index", mode); return 1; }

// A stage's code length (the Metal backend's upscaler colour detection): from the cache SetShaders filled while the control section was valid,
// never read back from the section afterwards. 0 when it was not cached (the caller falls back).
uint32_t prog_code_len(const prog_t *pg, unsigned st) {
    prog_t ph; if (!pg || plat_mem_read((uint64_t)(uintptr_t)pg, &ph, sizeof ph) || !nvn_prog_is_program(&ph) || st >= 6 || st >= ph.nstage) return 0;   /* r119 (03-7); r131 (03-3); r180 (03-6): sin el nstage, una etapa ausente devolvia el ncode cacheado de un SetShaders anterior */
    prog_keys_t *k = pk_get(&ph, 0);
    if (!k) return 0;
    pthread_mutex_lock(&g_pk_mu); uint32_t r = (k->ncode_ok >> st & 1) ? k->ncode[st] : 0; pthread_mutex_unlock(&g_pk_mu);
    pk_release(k); return r;
}

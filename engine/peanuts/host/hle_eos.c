// The offline Epic Online Services stand-in (eos_standin.h): on for every game whose modules include the EOS SDK (loader.c eos_sdk_in_modules: a refused online-SDK row in
// nro.tsv, or an NRO that exports EOS_Platform_Create), DM_EOS_STANDIN=0 keeps such a game on the refused-load path (RegisterModuleInfo and LoadModule fail, every EOS_* import a
// stub that returns 0), DM_EOS_STANDIN=1 turns it on whatever the modules. Its calls arrive through the unimplemented-import stubs (hle.c unimpl_c): an EOS_* import no module
// defines is a named stub, and with the stand-in on that stub answers from here. nn::ro's side (LoadModule of the SDK succeeding without loading it, LookupModuleSymbol giving the
// same stubs) is in hle_ro.c. One log line names each stood-in call, with its answer, the first time it is called; the first completions a Tick calls are logged too
#include "hle.h"
#if defined(__unix__) || defined(__APPLE__)
size_t strnlen(const char *, size_t);   /* r198 (04-8): -std=c11 estricto no la declara sin feature macros */
#endif
#include "eos_standin.h"
#include <stdatomic.h>

static pthread_mutex_t g_eos_mu = PTHREAD_MUTEX_INITIALIZER;
static eos_state g_eos;

int eos_standin_on(void) {
    /* r91: plain statics raced between guest threads (ro and the stubs
     * ask at once): torn env, the log line twice or never. */
    static _Atomic int env = -2, logged;
    int ev = atomic_load_explicit(&env, memory_order_relaxed);
    if (ev == -2) { const char *e = getenv("DM_EOS_STANDIN");
        if (e && strnlen(e, 257) > 256) e = "largo";   /* r198 (04-8): recorte/strlen escaneaban un env enorme entero por un 0/1; cae al [RED]/automatico como la basura */
        /* r150 (04-7): sin recorte, "1\r\n" de env.txt caia a
         * automatico en vez de forzado (y "0\r\n" no apagaba). */
        if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; }
        size_t en = e ? strlen(e) : 0;
        while (en && (e[en - 1] == ' ' || e[en - 1] == '\t' || e[en - 1] == '\r' || e[en - 1] == '\n')) en--;
        int v = en == 1 && e[0] == '1' ? 1 : en == 1 && e[0] == '0' ? 0 : -1;   /* r113: solo 0/1 exactos, el resto automatico */
        /* r116 (04-9): publicar una sola vez (CAS desde -2); dos hilos
         * publicaban el mismo valor y logged podia ganar la carrera. */
        if (atomic_compare_exchange_strong_explicit(&env, &ev, v, memory_order_relaxed, memory_order_relaxed)) { ev = v;
            /* r158 (04-1): un valor no 0/1 ("2", "true") caia a
             * automatico en silencio, contra el bool exacto del resto
             * de env: el forzado pedido no existia sin decirlo. */
            if (en && v < 0) LOG("[RED] DM_EOS_STANDIN: want 0 or 1; automatic (on when the modules include the EOS SDK)"); } }
    int on = ev >= 0 ? ev : eos_sdk_in_modules();
    /* r116 (04-9): logged solo se consume cuando se loguea algo (env
     * forzado o automatico encendido); antes una primera llamada con el
     * automatico apagado consumia el aviso para siempre. */
    if ((ev >= 0 || on) && !atomic_exchange_explicit(&logged, 1, memory_order_relaxed)) {
        if (ev >= 0) LOG("EOS stand-in %s (DM_EOS_STANDIN=%d)%s", on ? "on" : "off", ev, on ? ": EOS_* calls get offline answers" : ": an EOS SDK the game ships is refused, as before");
        else LOG("EOS stand-in on: the game's modules include the Epic Online Services SDK, its EOS_* calls get offline answers (DM_EOS_STANDIN=0 refuses the SDK instead)");
    }
    return on;
}

uint64_t eos_standin_call(const char *name, const uint64_t *regs, int first) {
    pthread_mutex_lock(&g_eos_mu);
    unsigned full = g_eos.exhausted, dropped0 = g_eos.dropped;
    eos_answer a = eos_standin_answer(name, regs, &g_eos);
    full = !full && g_eos.exhausted;   // the first refusal for want of a local object
    unsigned dropped = g_eos.dropped - dropped0;
    pthread_mutex_unlock(&g_eos_mu);
    /* r188 (04-8): las completions descartadas (release/shutdown/
     * plataforma muerta) solo subian el contador dropped, que
     * nadie leia: el guest esperaba un delegate que no llegaba
     * sin una linea. Acotado. */
    if (dropped) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] EOS stand-in: %s dropped %u queued completion(s) (their delegates are not called)", name ? name : "(null)", dropped); }
    /* r126 (04-1): la escritura del out guest, acotada; si no
     * aterriza no se finge el resultado y el objeto creado se suelta. */
    if (a.wr_len && plat_mem_write(a.wr_addr, &a.wr_val, a.wr_len)) {
        if (a.wr_obj) { pthread_mutex_lock(&g_eos_mu); eos_obj_free(&g_eos, a.wr_obj); pthread_mutex_unlock(&g_eos_mu); }
        a.value = EOS_R_InvalidParameters; a.what = "EOS_InvalidParameters (output not writable)";
    }
    if (!name) name = "(null)";   // r91: the answer handles a null name, the log lines did not
    if (first) LOG("EOS stand-in: %s → %#llx, %s", name, (unsigned long long)a.value, a.what);
    /* r170 (04-3): full solo detecta la transicion a agotado: si
     * el guest libera uno y vuelve a agotarlos, la linea "first
     * case" se repetia sin tope en bucle. Una sola vez. */
    if (full) { static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] EOS stand-in: %s: all %d local objects (searches, modifications, file transfers) are in use, the game released none of them; refused (first case)", name, EOS_MAX_OBJ); }
    if (a.nrun) {   // the delegates are the game's code: called outside the lock, since they may call the SDK again
        static _Atomic int shown;   // r91: Tick on two platforms raced the counter
        /* r135 (04-9): el fetch_add corria en cada Tick para siempre,
         * tambien pasado el tope de 16: el contador envolvia int (UB)
         * tras ~2^31 entregas. Solo se cuenta hasta el tope. */
        for (unsigned i = 0; i < a.nrun; i++) {
            /* r171 (04-6): un CAS perdido por contencion cortaba el
             * log de esta y las siguientes entregas aunque quedara
             * presupuesto de 16. Reintentar con el valor nuevo. */
            int s = atomic_load_explicit(&shown, memory_order_relaxed);
            while (s < 16 && !atomic_compare_exchange_weak_explicit(&shown, &s, s + 1, memory_order_relaxed, memory_order_relaxed)) {}
            if (s >= 16) break;
            LOG("EOS stand-in: %s calls %s's completion with %s", name, a.run[i].name, eos_result_name((uint32_t)a.run[i].res));
        }
        eos_standin_deliver(a.run, a.nrun);
    }
    return a.value;
}

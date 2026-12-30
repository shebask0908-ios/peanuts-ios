// Bootstrap: after loading the modules, initialize the SDK runtime in the real order of nn::init::Start (sdk+0x2b0470) in the SDK, then enter nnMain.
#include "dm.h"
#include "front.h"
#include "pack_modules.h"
#include "game_args.h"
#include "../gfx/nvn/dmsh_chain.h"
#include <stdatomic.h>
#include <sys/resource.h>
#include <unistd.h>
void probe_install(void); void hid_keys_init(void); void stubs_report(void); void crash_install(void); void guest_thread_init(void); void guest_gate_stack(int own_stack, int reserved); uint32_t svc_thread_main_init(void);
typedef void (*fn0)(void); typedef void (*fn2)(uint64_t, uint64_t); typedef void (*fnp)(void *);
static void *req(const char *n){ void *p=guest_sym(n); if(!p) die("missing symbol %s", n); return p; }

// Game arguments: argv[0] is fixed to "game", and whatever follows "--" is appended as is (else the profile's game_args), then DM_GAME_ARGS_ADD's words (on a real device nn::init takes them from the process argument area and hands them to the SDK through SetHostArgc/Argv)
static char *g_argv[64] = {"game"}; static int g_argc = 1;
/* r170 (04-9): palabras de una lista de argumentos (los mismos
 * delimitadores que game_args_add), para decir cuantas caen por
 * el tope de 63 en vez de perderlas en silencio. */
static int game_args_words(const char *s) { int n = 0, in = 0; for (; s && *s; s++) { int d = *s == ' ' || *s == '\t' || *s == '\r' || *s == '\n'; if (!d && !in) n++; in = !d; } return n; }

static void guest_main(void) {
    guest_thread_init();
    guest_gate_stack(0, 0);   // the guest code runs on this thread's own stack: its SVCs get a stack of their own
    { void dm_oodle_serve_maybe(int); dm_oodle_serve_maybe(0); }   // DM_OODLE_SERVE tool mode: the game's own Oodle decoder over stdin / stdout (hle_oodle.c, exits when the input ends)
    uint32_t hmain = svc_thread_main_init();   // Main thread handle: x0 of nnosInitialize (stored in an sdk global, used by ThreadManagerImplByHorizon); x1 = pointer to the argument area
    // Copy Start step by step: _init_libc1 = __nnmusl_init_locks (initializes the stdio etc. locks as recursive locks; skipping it self-deadlocks on nested locking in putc) + __init_ssp.
    // The three callbacks passed in by rtld: A only sets an rtld flag (skipped), B = each module's DT_INIT (before nnMain), C = destructors (not done)
    ((fn0)req("_init_libc0"))();
    LOG(">>> nnosInitialize"); ((fn2)req("nnosInitialize"))(hmain, 0);
    // Redirect a legacy fixed stack range after Horizon initialization.
    { void dm_legacy_stack_region(void); dm_legacy_stack_region(); }
    ((fn0)req("_init_libc1"))();
    LOG(">>> nninitInitializeSdkModule"); ((fn0)req("nninitInitializeSdkModule"))();
    // The game arguments are in place before nninitStartup, as on hardware (nn::os takes them from the process argument area in nnosInitialize): Unreal Engine's nninitStartup
    // (Octopath Traveler 0, main+0x12afc) reads -SwitchVirtualAddressSpaceSize= and its other memory options there
    ((fnp)req("_ZN2nn2os11SetHostArgcEi"))((void *)(uint64_t)g_argc);
    ((fnp)req("_ZN2nn2os11SetHostArgvEPPc"))(g_argv);
    LOG(">>> nninitStartup"); ((fn0)req("nninitStartup"))();
    ((fn0)req("_init_libc2"))();
    run_module_inits();   // rtld callback B: each module's DT_INIT (global constructors)
    { void dm_guest_spawn_selftest(void); dm_guest_spawn_selftest(); }   // DM_GUEST_SPAWN_TEST self-test of host-created guest threads (hle_guestthread.c)
    { void dm_oodle_serve_maybe(int); dm_oodle_serve_maybe(1); }   // DM_OODLE_SERVE with a decoder that needs the game's malloc (LZ5, hle_oodle.c)
    { void dm_oodle_job_maybe(void); dm_oodle_job_maybe(); }   // DM_OODLE_JOB: decode a job file with the game's own Oodle and exit (hle_oodle.c, for the offline shader tools)
    LOG(">>> nnMain"); ((fn2)req("nnMain"))((uint64_t)g_argc, (uint64_t)g_argv);
    LOG("nnMain returned");
}

struct dm_flags g_flag;
uint64_t g_t0_ns;
/* r21: "=0" y "=" apagan, no encienden. Estos interruptores se
 * documentan "=1"/"when set" y el jugador los fija a 0 en el
 * catálogo/env.txt para apagar un diagnóstico que el perfil o
 * fastboot encendió; por presencia, apagarlo lo encendía (log por
 * SVC/archivo/import, con su coste en cada frame). */
static int env_on(const char *k) {
    /* r152 (04-4): "0\r\n"/" 0"/"false" encendian el diagnostico
     * que =0 debe apagar. Recorte y apagado exacto. */
    const char *e = getenv(k);
    if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; }
    size_t n = e ? strlen(e) : 0;
    while (n && (e[n - 1] == ' ' || e[n - 1] == '\t' || e[n - 1] == '\r' || e[n - 1] == '\n')) n--;
    return n && !(n == 1 && e[0] == '0') && !(n == 5 && !strncmp(e, "false", 5)) && !(n == 3 && !strncmp(e, "off", 3));
}
static void flags_init(void) {
    g_flag.thr = env_on("DM_THR"); g_flag.svc = env_on("DM_SVC"); g_flag.fs = env_on("DM_FS");
    g_flag.dbg = env_on("DM_DBG"); g_flag.imports = env_on("DM_IMPORTS");
    g_flag.bootprof = env_on("DM_BOOTPROF");
}

// Zero point of the boot timeline = process creation time (p_starttime from sysctl KERN_PROC_PID, wall clock) converted to the now_ns monotonic time base; same definition on Mac / iOS
static uint64_t proc_start_mono_ns(void) {
    uint64_t mono = now_ns(); int64_t age = plat_process_age_ns();
    /* r170 (04-6): una edad mayor que el reloj monotonico (bases
     * distintas) envolvia a un g_t0 futuro enorme y los instantes
     * relativos al arranque no llegaban nunca. Saturar al origen. */
    return age > 0 ? ((uint64_t)age < mono ? mono - (uint64_t)age : 0) : mono;
}

// Host loading (independent of UIKit / Metal): read the NSO, relocate, forced take-over, probes / tick gate / keys, start prefetch. By default it runs synchronously in main;
// the iOS front end can call dm_host_preload_start(same arguments) at the very start of the App's main() so that it runs first on a background thread, in parallel with the UIKit startup chain (⓪ + ① ≈ max(UIKit chain, host loading)).
static pthread_key_t g_race_keys[512];
static unsigned g_race_n, g_race_want;
static void *keyrace_thread(void *unused);
// DM_FASTBOOT=1 (test runs): sets the profile's fastboot_env switches (KEY=VALUE, separated by spaces), the scripted input and markers that take a run to its test scene as fast as the
// game allows, without overriding a switch the environment (or env.txt) already sets. One line in env.txt instead of a list of presses each agent copies
static void fastboot_apply(void) {
    const char *e = getenv("DM_FASTBOOT");   /* r95: vacío encendía fastboot */
    /* r153 (04-10): strcmp crudo: "0\r\n" no apagaba y " 1" de
     * env.txt encendia igual que basura. Recorte; solo-espacios y
     * "0" apagan. */
    if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; }
    size_t en = e ? strlen(e) : 0;
    while (en && (e[en - 1] == ' ' || e[en - 1] == '\t' || e[en - 1] == '\r' || e[en - 1] == '\n')) en--;
    if (!en || (en == 1 && e[0] == '0')) return;
    if (!*DM_GAME_FASTBOOT_ENV) { LOG("[RED] DM_FASTBOOT: the game profile has no fastboot_env"); return; }
    char *s = strdup(DM_GAME_FASTBOOT_ENV), *save = NULL;
    /* r170 (04-7): strdup fallido, token sin '=' y setenv fallido
     * se callaban y el log decia que el interruptor estaba puesto. */
    if (!s) { LOG("[RED] DM_FASTBOOT: no memory for fastboot_env; not applied"); return; }
    for (char *kv = strtok_r(s, " ", &save); kv; kv = strtok_r(NULL, " ", &save)) {
        char *eq = strchr(kv, '='); if (!eq) { LOG("[RED] DM_FASTBOOT: token without '=' in fastboot_env, skipped"); continue; } *eq = 0;
        if (!strncmp(kv, "PN_ONLINE", 9) || !strncmp(kv, "PN_NEXTENDO_", 12)) { LOG("[RED] DM_FASTBOOT: %s: online play's keys are the launcher's, not taken", kv); continue; }   // (dev.peanuts.online.OnlineEnv)
        int had = getenv(kv) != NULL; int set_ok = had || !setenv(kv, eq + 1, 0);
        if (set_ok) LOG("DM_FASTBOOT: %s=%s%s", kv, had ? getenv(kv) : eq + 1, had ? " (set by the environment, kept)" : "");
        else LOG("[RED] DM_FASTBOOT: %s could not be set", kv);
    }
    free(s);
}
static void host_preload(int argc, char **argv) {
#ifdef DM_RUNTIME_PROFILE   // the generic host (-PnxGenericHost=true): load the title's profile before anything below reads
    // DM_GAME_* (a profile/schema mismatch is a hard stop, never a silent default). DM_PROFILE_PATH is set by the launcher (GameActivity/PackService) beside DM_ROMFS;
    // DM_PROFILE_SEED (optional) is the same title's vk_prewarm.bin copy, "" when it has none.
    { const char *pp = getenv("DM_PROFILE_PATH");
      if (!pp || !*pp) die("[RED] DM_RUNTIME_PROFILE build with no DM_PROFILE_PATH: the generic host has no game profile to load");
      const char *err = profile_rt_load(pp);
      if (err) die("[RED] profile: %s (%s)", err, pp);
      { char ov[256]; profile_rt_env_overrides(ov, sizeof ov); if (*ov) LOG("profile: environment overrides %s", ov); }
      const char *sw = profile_rt_load_seed(getenv("DM_PROFILE_SEED"));
      if (sw) LOG("[RED] %s", sw);
    }
#endif
    g_t0_ns = proc_start_mono_ns();
    fastboot_apply();
    flags_init();
    if (argc < 2) die("usage: dmhost <dir> [mod...] [-- game arguments...]");
    // Time zone: the game converts absolute time to local time along two paths, both ending in the host libc -- nn::time::ToCalendarTime (hle_time.c, localtime_r) and the guest libc's
    // localtime_r / mktime (hle_table.c wires them straight to the host). So only when the host follows the system time zone do the original game's screens (chronicle discovery time etc.) show this machine's time.
    // Only deterministic comparison (DM_FIXED_TIME) pins it to UTC: the same replay must convert to the same calendar time on this machine (UTC+8) and on the second Mac (UTC+9)
    { const char *ft = getenv("DM_FIXED_TIME"); if (ft && *ft) setenv("TZ", "UTC", 1); }   /* r21: vacío no es epoch 0 */
    // Open file limit: the soft limit starts at 256 on iOS (and in a default macOS shell), while the game's file handles, the RomFS archives, save transactions and Metal caches share it. Raise it to 4096 (as far as the hard limit allows)
    struct rlimit rl; if (!getrlimit(RLIMIT_NOFILE, &rl) && rl.rlim_cur < 4096) {
        rlim_t was = rl.rlim_cur; rl.rlim_cur = rl.rlim_max < 4096 ? rl.rlim_max : 4096;
        if (setrlimit(RLIMIT_NOFILE, &rl)) LOG("open file limit %llu could not be raised", (unsigned long long)was);
    }
    crash_install();
    {   // Which build this is: the commit the packer stamped into the app (DMCommit; a run outside an app has none), the shader chain the host loads, the profile
        char cs[64] = "not recorded"; plat_build_commit(cs, sizeof cs);
        LOG("build: commit %s, shader chain %s, profile %s", cs, DMSH_CHAIN, DM_GAME_ID);
    }
    const char *race = getenv("DM_TEST_KEYRACE");
    /* r152 (04-4): sin recorte y con eco crudo en el [RED]. */
    if (race) { while (*race == ' ' || *race == '\t' || *race == '\r' || *race == '\n') race++; }
    size_t racen = race ? strlen(race) : 0;
    while (racen && (race[racen - 1] == ' ' || race[racen - 1] == '\t' || race[racen - 1] == '\r' || race[racen - 1] == '\n')) racen--;
    if (racen) {
        /* r122 (04-10): strtoul sin endptr, truncado a unsigned antes
         * de acotar y negativo envolvia a 512: el test arrancaba con
         * otro valor. Exacto 0..512; basura no arranca dicho. */
        char *end = NULL; errno = 0;
        unsigned long v = strtoul(race, &end, 10);
        if (errno || end == race || end != race + racen || race[0] == '-' || race[0] == '+' || v > 512)
            LOG("[RED] DM_TEST_KEYRACE: want a decimal count 0..512: not started");   /* r152 (04-4) */
        else {
            g_race_want = (unsigned)v;
            pthread_t th;
            if (pthread_create(&th, NULL, keyrace_thread, NULL)) die("DM_TEST_KEYRACE cannot start its thread");
            pthread_detach(th);
        }
    }
    { void dm_term_install(void); dm_term_install(); }   // SIGTERM graceful exit (hle_lifecycle.c)
    { void crash_set_dump_hook(void (*)(void)); void svc_thread_dump(void); crash_set_dump_hook(svc_thread_dump); }   // Dump guest thread state on a crash
    { void crash_set_thread_line(int (*)(char *, size_t)); int svc_thread_crashed(char *, size_t); crash_set_thread_line(svc_thread_crashed); }   // and name the thread that crashed
    const char *names[argc + DM_GAME_NMOD]; int n = 0;
    int i = 2;
    for (; i < argc && strcmp(argv[i], "--"); i++) names[n++] = argv[i];
    if (i < argc && !strcmp(argv[i], "--")) { int dropped = 0; for (i++; i < argc; i++) { if (g_argc < 63) g_argv[g_argc++] = argv[i]; else dropped++; }
        if (dropped) LOG("[RED] game arguments: %d past the 63 limit dropped", dropped); }   /* r170 (04-9) */
    else if (*DM_GAME_ARGS) {   // no "--" on the command line (the iOS app, the NSP script's Mac runs): the game profile's game_args, split at spaces
        char *s = strdup(DM_GAME_ARGS);
        if (!s) die("game arguments allocation failed");   /* r37: strtok(NULL) */
        /* r170 (04-9): strtok solo por espacios dejaba tab/CRLF
         * pegados a la palabra (game_args_add ya los separa) y las
         * palabras pasadas de 63 caian sin decirlo. */
        int antes = g_argc, words = game_args_words(s);
        g_argc = game_args_add(g_argv, g_argc, 63, s);
        LOG("game arguments from the game profile: %s", DM_GAME_ARGS);
        if (antes + words > g_argc) LOG("[RED] game arguments: %d from the game profile past the 63 limit dropped", antes + words - g_argc);
    }
    const char *add = getenv("DM_GAME_ARGS_ADD");   // run-time arguments after those (the Android launcher's engine settings, profile key scene_arg; game_args.h)
    /* r197 (04-9): un valor enorme se duplicaba y game_args_words/
     * game_args_add lo escaneaban entero por 63 palabras como
     * mucho; pasado 8192 no se anade nada, dicho. */
    { size_t al = 0; if (add) while (al <= 8192 && add[al]) al++;
      if (al > 8192) { LOG("[RED] DM_GAME_ARGS_ADD: too long; no arguments added"); add = NULL; } }
    if (add && *add) { char *dup = strdup(add);   /* r137 (04-10): sin copia, game_args_add no anadia nada y el log decia que si; y el valor se ecoaba entero */
        if (dup) { int antes = g_argc, words = game_args_words(dup); g_argc = game_args_add(g_argv, g_argc, 63, dup); LOG("game arguments added: %d (DM_GAME_ARGS_ADD)", g_argc - antes);
            if (antes + words > g_argc) LOG("[RED] game arguments: %d from DM_GAME_ARGS_ADD past the 63 limit dropped", antes + words - g_argc); }   /* r170 (04-9) */
        else LOG("[RED] DM_GAME_ARGS_ADD: out of memory; no arguments added"); }
    static char pm[512];   // an Android pack names the modules it was made with (pack.tsv "modules"): a game whose registered builds have different module sets loads those of its dump's build
    if (!n) n = pack_modules(argv[1], pm, sizeof pm, names, DM_GAME_NMOD);
#ifdef DM_RUNTIME_PROFILE   // the generic host reads the profile's own module list instead of a static const initialized from the macro
    if (!n) { for (int k = 0; k < (int)DM_GAME_NMOD; k++) names[n++] = g_profile.modules[k]; }
#else
    if (!n) { static const char *def[] = DM_GAME_MODULES; for (int k = 0; k < DM_GAME_NMOD; k++) names[n++] = def[k]; }   // default module list from the game profile's modules (Mario: main sdk)
#endif
    load_modules(argv[1], names, n);
    dm_cheats_init();   // the Atmosphère cheat files for this build (hle_cheats.c): picked by first 16 hex digits of main's build ID, which the loader knows now
    dm_sdk_major();   // logs the SDK version, which SDK-dependent behaviour follows (loader.c)
    uint64_t ta = now_ns();
    probe_install();   // DM_PROBE probes (for diagnostics)
    hid_keys_init();   // DM_KEYS scripted input
    uint64_t tb = now_ns();
    stubs_report();
    if (g_flag.bootprof) LOG("① breakdown (after loading): probes / keys %.1f ms, stub report %.1f ms", (tb - ta) / 1e6, (now_ns() - tb) / 1e6);
    { void loader_hash_log(void); loader_hash_log(); }   // DM_LOADHASH=1: address-independent hash of the load result (loader.c)
    { void dm_ue_malloc_install(void); dm_ue_malloc_install(); }   // Unreal's allocator on a host malloc zone, for the builds whose constructor call is cut (hle_uemalloc.c)
    dm_mod_load();   // a mod library only for a gate the loaded modules name and nothing serves (hle_mod.c); none in the usual run
}
/* claimed: main ya reclamó la carga síncrona (r20). Sin él, la ventana
 * que bootea entre PREPARADO y dm_host_preload_start entraba en main,
 * cargaba síncrono, y luego preload_start lanzaba una SEGUNDA carga
 * concurrente (módulos/env/handlers por duplicado). joined: el join de
 * la precarga se hace una sola vez entre main y dm_host_preload_wait. */
static struct { int argc; char **argv; pthread_t th; int started, claimed, joined; pthread_mutex_t mu; } g_pre = { .mu = PTHREAD_MUTEX_INITIALIZER };
static void *preload_thread(void *a) { (void)a; host_preload(g_pre.argc, g_pre.argv); return NULL; }
static void *keyrace_thread(void *unused) {
    (void)unused;
    for (unsigned i = 0; i < g_race_want; i++) if (pthread_key_create(&g_race_keys[g_race_n++], NULL)) break;
    return NULL;
}
// Start host loading early. When to call: as one of the first things in the process (iOS: in the App's main() before entering UIApplicationMain); the environment variables loading needs must already be set
// (DM_ROMFS / DM_SAVE / DM_TEMP etc. and the cwd -- loading and the prefetch start read them); the arguments must be identical, item by item, to those of the later dm_main (a difference reports a failure and exits).
// May be called only once; if not called, loading is synchronous inside main and behavior is exactly as before this call existed. Does not depend on UIKit / Metal.
void dm_host_preload_start(int argc, char **argv) {
    // The whole setup under the mutex, started published last: the flag used
    // to be exchanged first, so a main() racing the setup (ArranqueHost sets
    // PREPARADO before calling this, and the window may boot the host thread
    // meanwhile) joined a pthread_t nobody had written yet and read argc/argv
    // half-copied.
    pthread_mutex_lock(&g_pre.mu);
    if (g_pre.started || g_pre.claimed) { pthread_mutex_unlock(&g_pre.mu); return; }   /* r20: main ya carga síncrono */
    char **copy = calloc((size_t)argc + 1, sizeof(char *));
    if (!copy) die("dm_host_preload_start: cannot copy the arguments");
    for (int i = 0; i < argc; i++) { copy[i] = strdup(argv[i]); if (!copy[i]) die("dm_host_preload_start: cannot copy the arguments"); }
    g_pre.argc = argc; g_pre.argv = copy;
    pthread_attr_t a; pthread_attr_init(&a); pthread_attr_setstacksize(&a, 8 << 20);
    if (pthread_create(&g_pre.th, &a, preload_thread, NULL)) die("dm_host_preload_start: cannot start the thread");
    pthread_attr_destroy(&a);
    g_pre.started = 1;
    pthread_mutex_unlock(&g_pre.mu);
}
/* Espera a que la precarga (si la hay) termine; idempotente. ArranqueHost
 * lo llama antes de mutar env/cwd en un reintento: la precarga del intento
 * anterior puede seguir leyendo el entorno (r20). Si main reclamó la
 * carga síncrona no hay hilo que esperar. */
void dm_host_preload_wait(void) {
    pthread_mutex_lock(&g_pre.mu);
    int join = g_pre.started && !g_pre.joined;
    pthread_t th = g_pre.th;
    if (join) g_pre.joined = 1;
    pthread_mutex_unlock(&g_pre.mu);
    if (join) pthread_join(th, NULL);
}
int main(int argc, char **argv) {
    if (env_on("DM_PRELOAD")) dm_host_preload_start(argc, argv);   // Exercise the early-start path on Mac (on iOS it is called from the App's main())
    pthread_mutex_lock(&g_pre.mu);
    int pre_started = g_pre.started;
    int pre_argc = g_pre.argc; char **pre_argv = g_pre.argv;
    if (!pre_started) g_pre.claimed = 1;   /* r20: reclamar antes de soltar el cerrojo */
    pthread_mutex_unlock(&g_pre.mu);
    if (pre_started) {
        dm_host_preload_wait();
        int same = argc == pre_argc; for (int i = 0; same && i < argc; i++) same = !strcmp(argv[i], pre_argv[i]);
        if (!same) die("[RED] dm_host_preload_start arguments differ from main's");
        void crash_thread_init(void); crash_thread_init();   // The signal alternate stack is per thread: loading installed it on another thread, so add it for this thread
        LOG("host loading already finished early in the background (dm_host_preload_start)");
    } else host_preload(argc, argv);
    { void dm_fps_state_apply(void); dm_fps_state_apply(); }   // frame rate and render scale into the frame step state page (loader.c): the iOS launcher sets them after the loading began
    front_run(guest_main);
    return 0;
}

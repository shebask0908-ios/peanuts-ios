#include "PeanutsMotor.h"
#include "ArranqueHost.h"

/* r200 (01-8): pn_arranque_ruta_registro, declarada en
 * ArranqueHost.h desde r205 (01-10). */

#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <TargetConditionals.h>
#include <libkern/OSCacheControl.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#if !TARGET_OS_OSX
#include <os/proc.h>   /* os_proc_available_memory: iOS/tvOS/watchOS/visionOS */
#endif
#endif

/*
 * Puente Swift<->motor (tandas 5-6, estado veraz y sonda después).
 *
 * El motor entero enlaza en el target PeanutsMotor (núcleo C de
 * Peanuts 0.2.3 + mitad Apple/Metal de nxnative + terceros, shim
 * gpb_*->mtl_* reconciliado con traductor de records). El arranque
 * real va por ArranqueHost (pn_arranque_preparar, env.txt en sus
 * parámetros) y la construcción por el constructor; este puente da
 * versión, estado (el del host), parada, registro y la sonda
 * JIT/memoria. r27/r102: aplicar-env y construir/lanzar se
 * retiraron (sin llamadores; solo guardaban el env en una lista
 * muerta y decían que el arranque no estaba cableado, ya falso).
 */

/* Registro del puente. Todo bajo g_mu. */
static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;

static char g_registro[8192];
static size_t g_registro_n;

/* La línea se capa al tamaño del buffer antes de copiar: una línea
 * más larga que el registro entero entra truncada, nunca desborda. */
static void registrar(const char *linea) {
    if (!linea) return;
    size_t n = strlen(linea);
    if (n > sizeof g_registro - 1) n = sizeof g_registro - 1;
    pthread_mutex_lock(&g_mu);
    if (g_registro_n + n >= sizeof g_registro) g_registro_n = 0;
    memcpy(g_registro + g_registro_n, linea, n);
    g_registro_n += n;
    g_registro[g_registro_n] = '\0';
    pthread_mutex_unlock(&g_mu);
}

const char *pn_motor_version_original(void) {
    return "0.2.3-1";
}

const char *pn_motor_version_puente(void) {
    return "2";
}

pn_motor_estado_t pn_motor_estado(void) {
    /* El arranque ya está cableado (ArranqueHost): el estado es el
     * del host, no un «enlazado sin arranque» fijo. */
    switch (pn_arranque_estado()) {
        case PN_ARRANQUE_EN_MARCHA: return PN_MOTOR_ESTADO_EN_MARCHA;
        case PN_ARRANQUE_ERROR: return PN_MOTOR_ESTADO_ERROR;
        case PN_ARRANQUE_PREPARADO:
        case PN_ARRANQUE_TERMINADO:
        case PN_ARRANQUE_SIN_PREPARAR:
        default: return PN_MOTOR_ESTADO_LISTO;
    }
}

const char *pn_motor_estado_texto(void) {
    if (pn_arranque_estado() == PN_ARRANQUE_SIN_PREPARAR)
        return "Motor enlazado y listo para jugar";
    return pn_arranque_estado_texto();
}

pn_motor_resultado_t pn_motor_parar(char *error, size_t capacidad_error) {
    /* Parada segura real: salida limpia del host (no vuelve si hay
     * juego en marcha, como en el original). */
    registrar("[puente] parar pedido\n");
    pn_arranque_resultado_t r = pn_arranque_parar(error, capacidad_error);
    return r == PN_ARRANQUE_OK ? PN_MOTOR_OK : PN_MOTOR_NO_EN_MARCHA;
}

size_t pn_motor_registro(char *buffer, size_t capacidad) {
    /* r200 (01-8): esto solo servia el buffer del puente
     * (lineas de sonda/parar); el registro del motor que la
     * cabecera promete («tal cual lo emite el host») vive en
     * el archivo de log que ArranqueHost abrio y dup2 a
     * stdout/stderr, y nadie lo leia de vuelta: compartir el
     * registro mandaba dos lineas de sonda y ninguna del
     * juego, y toda la redaccion de PuenteMotor (mp:/disc:/
     * online:/entorno) era codigo muerto. Se sirve el
     * puente y despues el archivo; si no cabe entero va la
     * cola del archivo (lo ultimo que paso), no la cabeza,
     * y el retorno sigue siendo el total para la nota de
     * truncado de Swift. */
    char puente[sizeof g_registro];
    pthread_mutex_lock(&g_mu);
    size_t pn = g_registro_n;
    memcpy(puente, g_registro, pn);
    pthread_mutex_unlock(&g_mu);

    const char *ruta = pn_arranque_ruta_registro();
    int fd = ruta ? open(ruta, O_RDONLY | O_NOFOLLOW |
                               O_NONBLOCK | O_CLOEXEC) : -1;
    size_t flen = 0;
    if (fd >= 0) {
        struct stat st;
        if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) &&
            st.st_size > 0)
            flen = (size_t)st.st_size;
    }
    size_t total = pn + flen;
    if (buffer != NULL && capacidad > 0) {
        size_t hueco = capacidad - 1;
        size_t copiar = pn < hueco ? pn : hueco;
        memcpy(buffer, puente, copiar);
        size_t resto = hueco - copiar;
        if (fd >= 0 && resto && flen) {
            size_t leer = flen < resto ? flen : resto;
            size_t desde = flen - leer;
            if (lseek(fd, (off_t)desde, SEEK_SET) >= 0) {
                size_t hecho = 0;
                while (hecho < leer) {
                    ssize_t k = read(fd, buffer + copiar + hecho,
                                     leer - hecho);
                    if (k < 0 && errno == EINTR) continue;
                    if (k <= 0) break;
                    hecho += (size_t)k;
                }
                /* Cola a media linea: fuera el trozo inicial
                 * o la primera linea compartida sale cortada
                 * (y un patron de redaccion por linea puede
                 * no casar en ella). */
                if (desde && hecho) {
                    /* r201 (01-4): buscar el salto solo en los
                     * primeros 4096 dejaba una linea parcial
                     * mas larga sin su prefijo (mp:/disc:/...),
                     * y los patrones de redaccion por linea no
                     * casaban en ella. Se busca en todo el
                     * trozo; sin salto, el parcial se descarta. */
                    char *nl = memchr(buffer + copiar, '\n', hecho);
                    if (nl) {
                        size_t salto = (size_t)(nl - (buffer + copiar)) + 1;
                        memmove(buffer + copiar, buffer + copiar + salto,
                                hecho - salto);
                        hecho -= salto;
                    } else {
                        hecho = 0;
                    }
                }
                copiar += hecho;
            }
        }
        /* r202 (01-5): un NUL en el log del host cortaba
         * el registro compartido ahi (textoDeBufferC lee
         * hasta el primer cero) y se perdia todo lo
         * posterior; se sirve como '?' y el resto llega. */
        for (size_t i = 0; i < copiar; i++)
            if (!buffer[i]) buffer[i] = '?';
        buffer[copiar] = '\0';
    }
    if (fd >= 0) close(fd);
    return total;
}

/* ---- Sonda JIT/memoria ----
 * mmap RW -> escribir una función generada (mov w0,#42; ret) ->
 * mprotect RX -> invalidar icache -> ejecutarla y comprobar el 42;
 * aparte, alias vm_remap RW del mismo contenido. Cada paso deja
 * veredicto: si mprotect se deniega no se ejecuta nada, y la
 * ejecución va tras sigsetjmp con manejadores de SIGBUS/SIGSEGV para
 * que un fallo al ejecutar sea un veredicto, no la muerte del proceso
 * (un SIGKILL de firma de código no se puede interceptar, pero ese
 * camino lo corta antes el mprotect denegado). La sonda se serializa
 * con su propio mutex por los manejadores de señal, y su resultado
 * ejecutable se cachea: repetirla con el juego en marcha sustituiría
 * los manejadores de crash/dirty del host durante la ventana de la
 * prueba, y un fallo de otro hilo caería en el manejador de la sonda.
 * La memoria sí se remide en cada llamada. */
static pthread_mutex_t g_sonda_mu = PTHREAD_MUTEX_INITIALIZER;
static sigjmp_buf g_sonda_salto;
static volatile sig_atomic_t g_sonda_armada;
/* Hilo dueño y manejadores previos: la ventana de la sonda sustituye
 * SIGBUS/SIGSEGV de todo el proceso, y un fallo de OTRO hilo en esa
 * ventana no debe saltar al sigjmp_buf de la sonda (UB: saltaría en el
 * hilo ajeno con la pila de este) ni morir en _exit tapando la cadena
 * crash/dirty del host. Solo el hilo sonda salta; el resto se entrega
 * al manejador previo como si la sonda no estuviera. */
static pthread_t g_sonda_hilo;
static struct sigaction g_sonda_previa_bus, g_sonda_previa_segv;

static void sonda_manejador(int sig, siginfo_t *info, void *ctx) {
    if (g_sonda_armada && pthread_equal(pthread_self(), g_sonda_hilo))
        siglongjmp(g_sonda_salto, 1);
    const struct sigaction *previa =
        sig == SIGBUS ? &g_sonda_previa_bus : &g_sonda_previa_segv;
    /* r83: SIG_DFL/SIG_IGN viven en la misma unión que sa_sigaction y
     * pueden venir con SA_SIGINFO puesto: mirando la bandera primero,
     * un previo SIG_DFL se tragaba el fallo ajeno (el hilo volvía a
     * la instrucción que falló y re-fallaba en bucle) y un SIG_IGN se
     * llamaba como función en la dirección 1. */
    /* r105: SIG_IGN previo no se devuelve tal cual: en
     * una senal sincrona (SIGBUS/SIGSEGV de otro hilo)
     * volver re-ejecuta la instruccion que fallo y el
     * hilo gira para siempre dentro de la ventana de la
     * sonda. Cae al camino sin manejador: defecto y
     * re-disparo, como habria muerto sin sonda. */
    if (previa->sa_handler != SIG_IGN
        && previa->sa_handler != SIG_DFL
        && (previa->sa_flags & SA_SIGINFO)
        && previa->sa_sigaction) {
        previa->sa_sigaction(sig, info, ctx);
        return;
    }
    if (previa->sa_handler && previa->sa_handler != SIG_DFL
        && previa->sa_handler != SIG_IGN) {
        previa->sa_handler(sig);
        return;
    }
    /* Sin manejador previo: restaurar el defecto y re-disparar, para
     * que el fallo ajeno muera como habría muerto sin sonda. */
    signal(sig, SIG_DFL);
    raise(sig);
    _exit(128 + sig);
}

static void sonda_detalle(pn_motor_sonda_t *s, const char *motivo) {
    /* Techo aproximado: huella + disponible. Sin él, «900 MB
     * disponibles» no dice si es el techo ampliado casi lleno
     * o el normal; con él se ve el límite que iOS aplica. */
    uint64_t techo = s->huella_fisica && s->memoria_disponible
        ? s->huella_fisica + s->memoria_disponible : 0;
    snprintf(s->detalle, sizeof s->detalle,
             "JIT ejecutable: %s; arena del loader: %s; "
             "resellado: %s; alias RW: %s; alias de página RX: %s; "
             "memoria disponible: %llu MiB; huella física: "
             "%llu MiB; techo aprox.: %llu MiB%s%s",
             s->ejecutar ? "sí" : "no",
             s->arena_ok ? "sí" : "no",
             s->resellado_ok ? "sí" : "no",
             s->alias_rw ? "sí" : "no",
             s->alias_rx_rw ? "sí" : "no",
             (unsigned long long)(s->memoria_disponible >> 20),
             (unsigned long long)(s->huella_fisica >> 20),
             (unsigned long long)(techo >> 20),
             motivo && *motivo ? ". " : "",
             motivo ? motivo : "");
}

/* Ejecuta la función generada en p tras el mismo guardián de
 * señales de la sonda de una página: 1 si devuelve lo esperado. */
static int sonda_ejecutar_en(uint8_t *p, int esperado) {
    struct sigaction sa, vieja_bus, vieja_segv;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = sonda_manejador;
    sa.sa_flags = SA_SIGINFO;
    sigemptyset(&sa.sa_mask);
    g_sonda_hilo = pthread_self();
    /* r244 (10-3): la consulta previa sin comprobar dejaba
     * vieja_* sin inicializar si fallaba: el manejador
     * entregaba el fallo ajeno a una struct basura y la
     * restauracion instalaba eso. Sin previa legible no se
     * ejecuta, como sin manejadores. */
    if (sigaction(SIGBUS, NULL, &vieja_bus) != 0 ||
        sigaction(SIGSEGV, NULL, &vieja_segv) != 0)
        return 0;
    g_sonda_previa_bus = vieja_bus;
    g_sonda_previa_segv = vieja_segv;
    if (sigaction(SIGBUS, &sa, NULL) != 0 ||
        sigaction(SIGSEGV, &sa, NULL) != 0) {
        struct sigaction actual;
        if (sigaction(SIGBUS, NULL, &actual) == 0 &&
            (actual.sa_flags & SA_SIGINFO) &&
            actual.sa_sigaction == sonda_manejador)
            sigaction(SIGBUS, &vieja_bus, NULL);
        if (sigaction(SIGSEGV, NULL, &actual) == 0 &&
            (actual.sa_flags & SA_SIGINFO) &&
            actual.sa_sigaction == sonda_manejador)
            sigaction(SIGSEGV, &vieja_segv, NULL);
        return 0;
    }
    g_sonda_armada = 1;
    int ok = 0;
    if (sigsetjmp(g_sonda_salto, 1) == 0)
        ok = ((int (*)(void))(void *)p)() == esperado;
    g_sonda_armada = 0;
    struct sigaction actual;
    if (sigaction(SIGBUS, NULL, &actual) == 0 &&
        (actual.sa_flags & SA_SIGINFO) &&
        actual.sa_sigaction == sonda_manejador)
        sigaction(SIGBUS, &vieja_bus, NULL);
    if (sigaction(SIGSEGV, NULL, &actual) == 0 &&
        (actual.sa_flags & SA_SIGINFO) &&
        actual.sa_sigaction == sonda_manejador)
        sigaction(SIGSEGV, &vieja_segv, NULL);
    return ok;
}

static void sonda_escribir_fn(uint8_t *p, int valor) {
#if defined(__aarch64__)
    uint32_t fn[2] = {0x52800000u | ((uint32_t)valor << 5),
                      0xd65f03c0u};   /* mov w0,#valor; ret */
    memcpy(p, fn, sizeof fn);
#elif defined(__x86_64__)
    uint8_t fn[6] = {0xb8, (uint8_t)valor, 0, 0, 0, 0xc3};
    memcpy(p, fn, sizeof fn);
#else
    (void)p; (void)valor;
#endif
}

static int g_sonda_cache_ok;
static pn_motor_sonda_t g_sonda_cache;
static char g_sonda_cache_motivo[160];
static struct timespec g_sonda_cache_cuando;   /* monotónico, r102 */

static double sonda_cache_edad_s(void) {
    struct timespec ahora;
    clock_gettime(CLOCK_MONOTONIC, &ahora);
    return (double)(ahora.tv_sec - g_sonda_cache_cuando.tv_sec)
        + (double)(ahora.tv_nsec - g_sonda_cache_cuando.tv_nsec) / 1e9;
}

pn_motor_resultado_t pn_motor_sonda(pn_motor_sonda_t *salida) {
    if (!salida) return PN_MOTOR_ARGUMENTO_INVALIDO;
    memset(salida, 0, sizeof *salida);
    char motivo[160] = "";

    pthread_mutex_lock(&g_sonda_mu);

    long pg = sysconf(_SC_PAGESIZE);
    size_t pagina = pg > 0 ? (size_t)pg : 16384;

    /* r102 (01-6): la caché no es para siempre fuera de partida.
     * Un éxito viejo (el JIT pudo perderse, p. ej. se cerró el
     * depurador que lo adjunta en LiveContainer) se re-sonda a
     * los 10 min, y un fallo cacheado con el juego en marcha deja
     * de valer cuando ya no hay partida. Con el juego preparado/
     * en marcha no se re-sonda: pisaría la cadena de señales del
     * host, que es por lo que se cacheaba. */
    if (g_sonda_cache_ok
        && pn_arranque_estado() != PN_ARRANQUE_EN_MARCHA
        && pn_arranque_estado() != PN_ARRANQUE_PREPARADO
        && (!g_sonda_cache.ejecutar
            || sonda_cache_edad_s() > (g_sonda_cache.alias_rx_rw
                                       ? 600 : 60)))
        g_sonda_cache_ok = 0;

    if (g_sonda_cache_ok) {
        /* Solo se cachea el veredicto ejecutable (JIT + alias): la
         * memoria de abajo se remide siempre. */
        salida->mmap_rw = g_sonda_cache.mmap_rw;
        salida->mprotect_rx = g_sonda_cache.mprotect_rx;
        salida->ejecutar = g_sonda_cache.ejecutar;
        salida->alias_rw = g_sonda_cache.alias_rw;
        salida->arena_ok = g_sonda_cache.arena_ok;
        salida->resellado_ok = g_sonda_cache.resellado_ok;
        salida->alias_rx_rw = g_sonda_cache.alias_rx_rw;
        snprintf(motivo, sizeof motivo, "%s", g_sonda_cache_motivo);
        goto memoria;
    }

    /* 1) mmap RW + función generada + mprotect RX + icache + ejecutar
     * y comprobar su retorno: un `ret` pelado también «funcionaría»
     * si la página contuviera ceros interpretados o no se hubiera
     * escrito de verdad; el 42 prueba escritura, sellado e icache. */
    uint8_t *p = mmap(NULL, pagina, PROT_READ | PROT_WRITE,
                      MAP_PRIVATE | MAP_ANON, -1, 0);
    if (p == MAP_FAILED) {
        snprintf(motivo, sizeof motivo, "mmap RW denegado (%s)",
                 strerror(errno));
    } else {
        salida->mmap_rw = 1;
#if defined(__aarch64__)
        uint32_t fn[2] = {0x52800540u, 0xd65f03c0u};   /* mov w0,#42; ret */
        memcpy(p, fn, sizeof fn);
#elif defined(__x86_64__)
        uint8_t fn[6] = {0xb8, 42, 0, 0, 0, 0xc3};     /* mov eax,42; ret */
        memcpy(p, fn, sizeof fn);
#else
        snprintf(motivo, sizeof motivo,
                 "arquitectura sin `ret` conocido para la sonda");
#endif
#if defined(__aarch64__) || defined(__x86_64__)
        if (mprotect(p, pagina, PROT_READ | PROT_EXEC) != 0) {
            snprintf(motivo, sizeof motivo,
                     "mprotect RX denegado (%s): sin JIT ejecutable",
                     strerror(errno));
        } else {
            salida->mprotect_rx = 1;
#if defined(__APPLE__)
            sys_icache_invalidate(p, pagina);
#else
            __builtin___clear_cache((char *)p, (char *)p + pagina);
#endif
            struct sigaction sa, vieja_bus, vieja_segv;
            memset(&sa, 0, sizeof sa);
            sa.sa_sigaction = sonda_manejador;
            sa.sa_flags = SA_SIGINFO;
            sigemptyset(&sa.sa_mask);
            g_sonda_hilo = pthread_self();
            /* Previas consultadas ANTES de instalar: instalando y
             * copiando después había una ventana con el manejador de
             * la sonda puesto y g_sonda_previa_* aún con el valor de
             * la sonda anterior (o cero): un fallo de otro hilo ahí
             * se entregaba a un manejador que ya no era el vigente. */
            /* r244 (10-3): idem sonda_ejecutar_en. */
            int previa_ok = sigaction(SIGBUS, NULL, &vieja_bus) == 0 &&
                sigaction(SIGSEGV, NULL, &vieja_segv) == 0;
            if (previa_ok) {
                g_sonda_previa_bus = vieja_bus;
                g_sonda_previa_segv = vieja_segv;
            }
            if (!previa_ok || sigaction(SIGBUS, &sa, NULL) != 0 ||
                sigaction(SIGSEGV, &sa, NULL) != 0) {
                /* Sin manejadores no se ejecuta: sería morir, no veredicto.
                 * Restaurar solo el que quedó nuestro, como abajo: el
                 * otro pudo cambiarlo el host entre medias. */
                struct sigaction actual;
                /* r244 (10-3): sin previa legible no se instalo
                 * nada y vieja_* puede no valer: no restaurar. */
                if (previa_ok && sigaction(SIGBUS, NULL, &actual) == 0 &&
                    (actual.sa_flags & SA_SIGINFO) &&
                    actual.sa_sigaction == sonda_manejador)
                    sigaction(SIGBUS, &vieja_bus, NULL);
                if (previa_ok && sigaction(SIGSEGV, NULL, &actual) == 0 &&
                    (actual.sa_flags & SA_SIGINFO) &&
                    actual.sa_sigaction == sonda_manejador)
                    sigaction(SIGSEGV, &vieja_segv, NULL);
                snprintf(motivo, sizeof motivo,
                         "no se pudieron instalar los manejadores de la sonda");
                munmap(p, pagina);
                goto alias;
            }
            g_sonda_armada = 1;
            if (sigsetjmp(g_sonda_salto, 1) == 0) {
                int valor = ((int (*)(void))(void *)p)();
                salida->ejecutar = valor == 42;
                if (!salida->ejecutar)
                    snprintf(motivo, sizeof motivo,
                             "la función generada devolvió %d, no 42: "
                             "la página RX no contiene lo escrito", valor);
            } else {
                snprintf(motivo, sizeof motivo,
                         "ejecutar la página RX falló con señal: "
                         "sin JIT ejecutable");
            }
            g_sonda_armada = 0;
            /* Restaurar solo si sigue siendo el nuestro: si el host
             * instaló su cadena durante la ventana, restaurar la
             * previa la borraba (crash/dirty sin manejador). */
            struct sigaction actual;
            if (sigaction(SIGBUS, NULL, &actual) == 0 &&
                (actual.sa_flags & SA_SIGINFO) &&
                actual.sa_sigaction == sonda_manejador)
                sigaction(SIGBUS, &vieja_bus, NULL);
            if (sigaction(SIGSEGV, NULL, &actual) == 0 &&
                (actual.sa_flags & SA_SIGINFO) &&
                actual.sa_sigaction == sonda_manejador)
                sigaction(SIGSEGV, &vieja_segv, NULL);
        }
#endif
        munmap(p, pagina);
    }

alias:
    /* 2) Alias vm_remap RW: escribir por el alias se ve en el origen. */
#if defined(__APPLE__)
    uint8_t *origen = mmap(NULL, pagina, PROT_READ | PROT_WRITE,
                           MAP_PRIVATE | MAP_ANON, -1, 0);
    if (origen != MAP_FAILED) {
        vm_address_t alias = 0;
        vm_prot_t cur = 0, max = 0;
        kern_return_t kr = vm_remap(mach_task_self(), &alias,
                                    (vm_size_t)pagina, 0,
                                    VM_FLAGS_ANYWHERE, mach_task_self(),
                                    (vm_address_t)origen, FALSE,
                                    &cur, &max, VM_INHERIT_NONE);
        if (kr == KERN_SUCCESS &&
            vm_protect(mach_task_self(), alias, (vm_size_t)pagina, FALSE,
                       VM_PROT_READ | VM_PROT_WRITE) == KERN_SUCCESS) {
            /* Por vm_write, no desreferenciando el alias: si el alias
             * no fuera escribible de verdad, el toque directo era un
             * SIGBUS sin manejador (muerte) en vez de un veredicto. */
            uint8_t marca = 0x5a;
            if (vm_write(mach_task_self(), alias, (vm_offset_t)&marca, 1)
                    == KERN_SUCCESS)
                salida->alias_rw = origen[0] == 0x5a;
        }
        if (alias) vm_deallocate(mach_task_self(), alias, (vm_size_t)pagina);
        munmap(origen, pagina);
    }
    if (!salida->alias_rw && !*motivo)
        snprintf(motivo, sizeof motivo, "alias vm_remap RW no disponible");
#endif

    /* 2b) Miniatura del loader (loader.c arena_reserve/map_image/
     * xmod): reserva PROT_NONE de varias páginas, MAP_FIXED RW
     * dentro, sellado RX, ejecución, alias RW de esa página RX
     * (cheats/hooks) y reapertura RW + resellado RX del texto ya
     * ejecutado. La sonda de una página no probaba nada de esto;
     * si la miniatura falla, el detalle lo dice en Ayuda y en el
     * registro antes de que el loader muera sin mensaje. No es
     * una puerta nueva: el arranque sigue exigiendo solo el JIT
     * ejecutable, hasta verla en el iPhone de Sebastian. */
#if defined(__aarch64__) || defined(__x86_64__)
    {
        uint8_t *arena = mmap(NULL, pagina * 4, PROT_NONE,
                              MAP_PRIVATE | MAP_ANON, -1, 0);
        if (arena != MAP_FAILED) {
            uint8_t *mod = mmap(arena + pagina, pagina * 2,
                                PROT_READ | PROT_WRITE,
                                MAP_PRIVATE | MAP_ANON | MAP_FIXED,
                                -1, 0);
            if (mod == arena + pagina) {
                sonda_escribir_fn(mod, 42);
                if (mprotect(mod, pagina,
                             PROT_READ | PROT_EXEC) == 0) {
#if defined(__APPLE__)
                    sys_icache_invalidate(mod, pagina);
#else
                    __builtin___clear_cache((char *)mod,
                                            (char *)mod + pagina);
#endif
                    salida->arena_ok =
                        sonda_ejecutar_en(mod, 42);
#if defined(__APPLE__)
                    if (salida->arena_ok) {
                        vm_address_t alias = 0;
                        vm_prot_t cur = 0, max = 0;
                        if (vm_remap(mach_task_self(), &alias,
                                     (vm_size_t)pagina, 0,
                                     VM_FLAGS_ANYWHERE,
                                     mach_task_self(),
                                     (vm_address_t)mod, FALSE,
                                     &cur, &max,
                                     VM_INHERIT_NONE)
                                == KERN_SUCCESS &&
                            vm_protect(mach_task_self(), alias,
                                       (vm_size_t)pagina, FALSE,
                                       VM_PROT_READ | VM_PROT_WRITE)
                                == KERN_SUCCESS) {
                            /* Escribir el mismo byte por el
                             * alias: prueba escritura sin
                             * cambiar el código sellado. */
                            uint8_t mismo = mod[0];
                            salida->alias_rx_rw =
                                vm_write(mach_task_self(), alias,
                                         (vm_offset_t)&mismo, 1)
                                == KERN_SUCCESS;
                        }
                        if (alias)
                            vm_deallocate(mach_task_self(), alias,
                                          (vm_size_t)pagina);
                    }
#endif
                    if (salida->arena_ok &&
                        mprotect(mod, pagina,
                                 PROT_READ | PROT_WRITE) == 0) {
                        sonda_escribir_fn(mod, 43);
                        if (mprotect(mod, pagina,
                                     PROT_READ | PROT_EXEC) == 0) {
#if defined(__APPLE__)
                            sys_icache_invalidate(mod, pagina);
#else
                            __builtin___clear_cache(
                                (char *)mod, (char *)mod + pagina);
#endif
                            salida->resellado_ok =
                                sonda_ejecutar_en(mod, 43);
                        }
                    }
                }
            }
            munmap(arena, pagina * 4);
        }
        if (!salida->arena_ok && !*motivo)
            snprintf(motivo, sizeof motivo,
                     "la arena del loader (reserva PROT_NONE + "
                     "MAP_FIXED + sellado RX) no se pudo probar");
        else if (salida->arena_ok && !salida->alias_rx_rw &&
                 !*motivo)
            /* r107-14: sin motivo propio, el detalle decia
             * «alias de pagina RX: no» sin causa y ese parcial
             * se cachea 60 s. */
            snprintf(motivo, sizeof motivo,
                     "alias RW de la pagina RX (cheats/hooks) "
                     "no se pudo probar");
        else if (salida->arena_ok && !salida->resellado_ok &&
                 !*motivo)
            snprintf(motivo, sizeof motivo,
                     "reabrir y resellar texto ya ejecutado "
                     "no se pudo probar");
    }
#endif

    /* Solo se cachea el éxito (o el fallo con el juego ya en marcha,
     * cuando repetir pisaría la cadena de señales del host): un fallo
     * antes de arrancar puede ser JIT aún no adjunto por LiveContainer,
     * y cachearlo condenaba el proceso a «sin JIT» para siempre aunque
     * el JIT llegara después. */
    if (salida->ejecutar && salida->alias_rw && salida->arena_ok &&
        salida->resellado_ok) {
        /* r103: también el parcial sin alias_rx_rw se cachea;
         * la lectura lo caduca a los 60 s (abajo), no reinstala
         * manejadores en cada apertura de Ayuda. */
        g_sonda_cache = *salida;
        snprintf(g_sonda_cache_motivo, sizeof g_sonda_cache_motivo, "%s", motivo);
        g_sonda_cache_ok = 1;
        clock_gettime(CLOCK_MONOTONIC, &g_sonda_cache_cuando);
    } else if (pn_arranque_estado() == PN_ARRANQUE_EN_MARCHA ||
               pn_arranque_estado() == PN_ARRANQUE_PREPARADO) {
        g_sonda_cache = *salida;
        snprintf(g_sonda_cache_motivo, sizeof g_sonda_cache_motivo, "%s", motivo);
        g_sonda_cache_ok = 1;
        clock_gettime(CLOCK_MONOTONIC, &g_sonda_cache_cuando);
    }

memoria:
    /* 3) Memoria: disponible antes de que el sistema mate el proceso
     * y huella física actual. */
#if defined(__APPLE__) && !TARGET_OS_OSX
    salida->memoria_disponible = (uint64_t)os_proc_available_memory();
#endif
#if defined(__APPLE__)
    task_vm_info_data_t info;
    mach_msg_type_number_t cnt = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO,
                  (task_info_t)&info, &cnt) == KERN_SUCCESS)
        salida->huella_fisica = (uint64_t)info.phys_footprint;
#endif

    sonda_detalle(salida, motivo);
    pthread_mutex_unlock(&g_sonda_mu);

    char linea[384];
    snprintf(linea, sizeof linea, "[puente] sonda: %s\n", salida->detalle);
    registrar(linea);
    return PN_MOTOR_OK;
}

uint64_t pn_motor_huella_fisica(void) {
#if defined(__APPLE__)
    task_vm_info_data_t info;
    mach_msg_type_number_t cnt = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO,
                  (task_info_t)&info, &cnt) == KERN_SUCCESS)
        return (uint64_t)info.phys_footprint;
#endif
    return 0;
}

void pn_motor_soltar_presion_memoria(void) {
#if defined(__APPLE__)
    malloc_zone_pressure_relief(NULL, 0);
#endif
}

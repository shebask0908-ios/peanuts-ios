import Foundation

/// Puente Swift <-> motor (engine/puente/PeanutsMotor.h).
///
/// El motor real (núcleo Peanuts 0.2.3 + mitad Apple/Metal de
/// nxnative) enlaza en la app y el arranque real es
/// `ArranqueJuego.preparar` (VentanaJuego.swift → ArranqueHost.c):
/// ahí el env.txt se aplica con setenv antes de la precarga del
/// host, así que los DM_* llegan a los getenv del motor. Este
/// puente da estado/sonda/registro/parada y,
/// con el juego en marcha, aplica en vivo lo que el motor relee
/// (`aplicarEnVivo`) y lee los contadores reales de fotogramas
/// (`fotogramasPresentados`, `tiemposFotograma`). Construir va
/// por ConstructorJuego y jugar por ArranqueJuego.preparar; no
/// hay construir/lanzar con solo el title ID (r102: eran
/// envolturas muertas que devolvían «sin arranque»).
enum PuenteMotor {
    struct Resultado {
        let codigo: Int32
        let mensaje: String
        var esCorrecto: Bool { codigo == PN_MOTOR_OK.rawValue }
        var noEnlazado: Bool { codigo == PN_MOTOR_NO_ENLAZADO.rawValue }
    }

    static var versionOriginal: String {
        String(cString: pn_motor_version_original())
    }

    static var estadoTexto: String {
        String(cString: pn_motor_estado_texto())
    }

    /// El motor enlaza en la app.
    static var enlazado: Bool {
        pn_motor_estado() != PN_MOTOR_ESTADO_NO_ENLAZADO
    }

    /// Sonda JIT/memoria del puente: veredicto en español, sin matar
    /// el proceso si el JIT no está disponible.
    struct Sonda {
        let jitEjecutable: Bool
        let aliasRW: Bool
        /// Miniatura del loader: arena PROT_NONE +
        /// MAP_FIXED + sellado RX, resellado tras ejecutar
        /// y alias RW de una página RX (cheats/hooks).
        let arenaOK: Bool
        let reselladoOK: Bool
        let aliasRxRW: Bool
        let memoriaDisponible: UInt64
        let huellaFisica: UInt64
        /// Huella + disponible: el techo que iOS aplica,
        /// para saber si el disponible es del límite
        /// ampliado o del normal casi lleno.
        var techoAproximado: UInt64 {
            // r136 (01-2): suma con saturacion; dos UInt64
            // corruptos del puente atrapaban al pintar Ayuda.
            huellaFisica > 0 && memoriaDisponible > 0
                ? (huellaFisica > UInt64.max - memoriaDisponible
                    ? UInt64.max
                    : huellaFisica + memoriaDisponible) : 0
        }
        let texto: String
    }

    static func sonda() -> Sonda {
        var cruda = pn_motor_sonda_t()
        _ = pn_motor_sonda(&cruda)
        // Redactado como el registro: el detalle se enseña y
        // se comparte desde Ayuda (sonda JIT/memoria).
        let detalle = redactar(
            withUnsafeBytes(of: &cruda.detalle) { crudo in
                textoDeBufferC(Array(crudo.bindMemory(to: CChar.self)))
            })
        let jit = cruda.ejecutar != 0
        let alias = cruda.alias_rw != 0
        let texto = detalle.isEmpty
            ? "Sonda sin veredicto: el puente no devolvió detalle."
            : detalle
        return Sonda(jitEjecutable: jit,
                     aliasRW: alias,
                     arenaOK: cruda.arena_ok != 0,
                     reselladoOK: cruda.resellado_ok != 0,
                     aliasRxRW: cruda.alias_rx_rw != 0,
                     memoriaDisponible: cruda.memoria_disponible,
                     huellaFisica: cruda.huella_fisica,
                     texto: texto)
    }

    static func parar() -> Resultado {
        llamar { error, capacidad in
            pn_motor_parar(error, capacidad)
        }
    }

    // Sin aplicarEnv/construir/lanzar (r26/r27/r102): solo
    // guardaban el env en una lista que nadie consulta,
    // devolviendo «sin arranque» ya falso; el env real viaja
    // en el envTxt de ArranqueJuego.preparar
    // (VentanaJuego.swift) y lo aplica ArranqueHost con
    // setenv. Se retiraron también los símbolos C y sus
    // raíces/exportados en el generador y la trie del
    // workflow.

    // MARK: En vivo (juego en marcha) y contadores reales
    //
    // Símbolos del motor ya enlazados, declarados con @_silgen_name
    // porque no están en la cabecera puente: dm_gfx_ctl_env es la
    // tabla de control en vivo de front_adaptador.m (la misma que
    // lee vka_env_str/nxhost_env_str, tanda 39: guarda el valor,
    // hace setenv y sube vka_env_gen para que los lectores con
    // caché relean); dm_setting_live es lo que el front iOS aplica
    // al instante (DM_OPMODE, DM_VIEWPORT_*, DM_SHOW_FPS,
    // DM_RUMBLE…); nxhost_fps_* y dm_motion_sens son los ajustes
    // que el panel en el juego del original cambia en vivo
    // (hle_fpslock.c, hle_hid.c). Lo que el motor solo lee al
    // arrancar (la mayoría de DM_*) no se vuelve vivo por pasar
    // por aquí: queda en el entorno y manda en el próximo arranque.

    /// Aplica una clave en vivo: tabla de control + setenv, el
    /// ajuste instantáneo del front si lo tiene, y el setter
    /// específico de fps/movimiento si la clave es una de esas.
    /// Devuelve true si algo lo aplica al instante (front o
    /// setter); false = queda fijado en el entorno, sin lector
    /// en vivo conocido.
    @discardableResult
    static func aplicarEnVivo(clave: String, valor: String) -> Bool {
        // r135 (01-2): una clave/valor que la tabla de control
        // rechaza (clave no [A-Za-z_][A-Za-z0-9_]* o >=64, valor
        // >=256 o con NUL, que withCString truncaria) se
        // descartaba en dm_gfx_ctl_env y el false se leia como
        // «queda en el entorno para el proximo arranque»: no
        // quedaba en ningun sitio. Rechazar antes de tocar nada.
        // r144 (01-7): utf8.count/allSatisfy/contains
        // recorrian enteras una clave/valor artesanal
        // enorme antes de la cota; el prefijo acota el
        // escaneo y el rechazo es el mismo.
        let claveOK = clave.utf8.prefix(64).count < 64
            && clave.first.map {
                $0.isASCII && ($0.isLetter || $0 == "_")
            } == true
            && clave.allSatisfy {
                $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_")
            }
        guard claveOK, valor.utf8.prefix(256).count < 256,
              !valor.contains("\0") else { return false }
        // r104 (01-5): validar antes de tocar entorno/setter; un
        // valor corrupto no queda en la tabla para el próximo arranque.
        // r199 (01-3): fps_env_int (hle_fpslock.c) recorta
        // espacio/tab/CR/LF y lee con strtol (« 60 », «+1»,
        // «01», «2»): en vivo se rechazaban y el valor que
        // al arrancar vale no se aplicaba al instante.
        let valorFps = valor.trimmingCharacters(
            in: CharacterSet(charactersIn: " \t\r\n"))
        // r203 (01-2): fps_env_int tambien exige menos de
        // 16 caracteres tras el recorte y |v| <= 1000000;
        // «00000000000000060» o HOLD60=2000000 se aplicaban
        // en vivo y al arrancar el lector los rechazaba.
        let fpsEntero = valorFps.utf8.count < 16
            ? Int32(valorFps) : nil
        switch clave {
        case "DM_FPS_LIMIT":
            guard let v = fpsEntero,
                  [0, 15, 20, 30, 40, 45, 60, 90, 120].contains(v)
            else { return false }
        case "DM_FPS_HOLD60":
            // r105 (01-3): «-1» encendia en vivo (v != 0) y
            // al arrancar HOLD60 lo lee apagado (ev > 0): el
            // entorno divergia del setter. Positivo vale en
            // los dos sitios; negativo, en ninguno.
            guard let v = fpsEntero, v >= 0, v <= 1_000_000
            else { return false }
        case "DM_FPS_DECOUPLE":
            // Al arrancar es ev != 0 (hle_fpslock.c): «-1» y
            // «2» encienden igual que en el setter.
            guard let v = fpsEntero,
                  v >= -1_000_000, v <= 1_000_000
            else { return false }
        case "DM_MOTION_SENS":
            // r198 (01-4): el lector del motor (hle_hid.c)
            // recorta espacios alrededor (strtod + recorte
            // final); Float() no, y un « 0,75 » guardado se
            // rechazaba en vivo aunque al arrancar valia.
            let recortado = valor.trimmingCharacters(
                in: CharacterSet(charactersIn: " \t\r\n"))
            let conPunto = recortado.contains(".") ? recortado
                : recortado.replacingOccurrences(of: ",", with: ".")
            // r193 (01-9): Float() acepta hex («0x1p-1» = 0.5) y
            // el lector del motor al arrancar es decimal, como
            // picture_number ya rechaza el hex (r125).
            let sinSigno = conPunto.hasPrefix("+")
                || conPunto.hasPrefix("-")
                ? String(conPunto.dropFirst()) : conPunto
            // r203 (01-3): el lector rechaza el valor entero
            // de 32+ bytes (strlen antes de recortar); con
            // espacios de relleno se aplicaba en vivo y al
            // arrancar la sensibilidad quedaba la anterior.
            guard valor.utf8.count < 32,
                  conPunto.utf8.count <= 31,
                  !sinSigno.hasPrefix("0x"),
                  !sinSigno.hasPrefix("0X"),
                  let f = Float(conPunto), f.isFinite, f > 0
            else { return false }
        default:
            break
        }
        clave.withCString { c in
            valor.withCString { v in dm_gfx_ctl_env(c, v) }
        }
        var alInstante = clave.withCString { c in
            valor.withCString { v in dm_setting_live(c, v) }
        }
        switch clave {
        // r103 (01-10): valor corrupto no se convierte en 0 ni se
        // dice «al instante»; rangos como el lector al arrancar
        // (hle_fpslock.c fps_limit_ok).
        case "DM_FPS_LIMIT":
            if let v = Int32(valorFps),
               [0, 15, 20, 30, 40, 45, 60, 90, 120].contains(v) {
                nxhost_fps_limit_set(v); alInstante = true
            }
        case "DM_FPS_HOLD60":
            if let v = Int32(valorFps) {
                nxhost_fps_hold60_set(v > 0 ? 1 : 0)
                alInstante = true
            }
        case "DM_FPS_DECOUPLE":
            if let v = Int32(valorFps) {
                nxhost_fps_decouple_set(v != 0 ? 1 : 0)
                alInstante = true
            }
        case "DM_MOTION_SENS":
            // Coma decimal aceptada, como el lector del
            // motor al arrancar (r21): un valor guardado
            // «0,75» de una versión anterior llegaba aquí
            // y Float() lo rechazaba, sin aplicar nada en
            // vivo aunque se dijera al instante (r50).
            let recortado = valor.trimmingCharacters(
                in: CharacterSet(charactersIn: " \t\r\n"))
            let conPunto = recortado.contains(".") ? recortado
                : recortado.replacingOccurrences(of: ",", with: ".")
            if let f = Float(conPunto), f.isFinite, f > 0 {
                dm_motion_sens(f); alInstante = true
            }
        default:
            break
        }
        return alInstante
    }

    /// Fotogramas presentados de verdad (nvn_mtl.m
    /// mtl_present_count: los que llegaron a pantalla, no los
    /// que el display link fusionó). 0 antes del primer present.
    static var fotogramasPresentados: UInt64 { mtl_present_count() }

    /// Fotogramas del guest (hle_os.c dm_guest_frame: +1 por
    /// present del host). Sirve de respaldo si el present de
    /// Metal aún no contó ninguno.
    static var fotogramasGuest: UInt64 { dm_guest_frame() }

    /// Intervalos entre fotogramas presentados del anillo del
    /// host (peanuts_frametime.c pn_ft_read, el mismo que lee el
    /// overlay del original por Bridge.frameTimes), en ms, del
    /// más viejo al más nuevo. El present de Metal lo alimenta
    /// con peanuts_tick por fotograma del juego mostrado
    /// (nvn_mtl.m; pn_ft_note va dentro del tick), así que tras
    /// los primeros presents trae el frametime real y manda
    /// sobre el muestreo del overlay.
    static func tiemposFotograma(maximo: Int = 512) -> [Float] {
        // Un máximo negativo o mayor que Int32 atrapaba
        // al reservar/convertir (r55).
        let maximo = min(max(maximo, 0), 65_536)
        guard maximo > 0 else { return [] }
        // r133 (05-10): sin inicializar; solo se usa el prefijo
        // que pn_ft_read dice haber escrito (antes se ponían a
        // cero hasta 65.536 Float en cada lectura de la píldora).
        var n: Int32 = 0
        let bufer = [Float](unsafeUninitializedCapacity: maximo) {
            puntero, inicializados in
            n = pn_ft_read(puntero.baseAddress, Int32(maximo))
            inicializados = n > 0 ? min(Int(n), maximo) : 0
        }
        guard n > 0 else { return [] }
        // Un intervalo NaN/infinito/negativo del anillo llegaba
        // a la píldora y Int(inf.rounded()) crasheaba al pintar
        // el 1 % más bajo: solo intervalos reales de fotograma.
        return bufer.filter { $0.isFinite && $0 > 0 && $0 < 1000 }
    }


    /// Pausa real del panel, la secuencia suspend_apply del
    /// original (input_android.c nxhost_lifecycle 4/5) con las
    /// piezas que iOS ya enlaza: foco fuera→fondo, audio y
    /// gráficos suspendidos, reloj guest congelado (motivo 5,
    /// propio del panel: 1 es segundo plano y el front lo
    /// descongela al volver, 2 teclado, 3/4 gráficos), hilos
    /// guest parados en su próximo SVC, watchdog en espera y
    /// aviso al runtime companion. Reanudar es la inversa.
    /// No es un «volver a la biblioteca»: el proceso sigue con
    /// este juego, como en Android.
    /// r246 (01-1/01-2): reaplicar la pausa al volver de fondo
    /// (VentanaJuego, en inactive y otra vez en active) sumaba
    /// un dm_gfx_suspend por reaplicación —es un contador con
    /// varios dueños, no un booleano— y el único reanudar no
    /// reabría la puerta gráfica nunca: el juego quedaba
    /// congelado con la interfaz ya reanudada. El panel tiene
    /// su propio suspend y solo lo suma/resta una vez. El
    /// audio igual por motivo propio (2: 0 es fondo/
    /// interrupción del front y 1 ExecuteProgram/salida):
    /// con el motivo 0, volver de fondo deshacía el silencio
    /// de la pausa y reanudar el panel deshacía el de una
    /// interrupción. El resto de interruptores sí son por
    /// nivel y reaplicarlos repone lo que el foco deshizo.
    nonisolated(unsafe) private static var gfxPausado = false
    private static let cerrojoPausa = NSLock()

    static func pausar() {
        // r258 (01-1): el foco 3 al volver a activa reactiva
        // película y mando (front_ios.m) y reaplicar la pausa
        // no los volvía a inactivar: el decodificador podía
        // pedir hardware y el poll/sensores seguir con el
        // juego pausado. Como el resign del front, antes del
        // foco; reaplicar es por nivel (la generación de
        // DmGamepad ordena inactive/active seguidos).
        dm_movie_active(0); dm_gamepad_inactive()
        dm_focus_set(2); dm_focus_set(3)
        dm_audio_suspend_for(2, 1)
        guest_clock_freeze_for(5, 1)
        cerrojoPausa.lock()
        let yaSuspendido = gfxPausado
        gfxPausado = true
        cerrojoPausa.unlock()
        if !yaSuspendido { dm_gfx_suspend(1) }
        dm_guest_suspend(1)
        crash_watch_hold(1)
        peanuts_lifecycle(1)
        "pausa desde el panel en el juego".withCString {
            pn_arranque_nota($0)
        }
    }

    static func reanudar() {
        peanuts_lifecycle(0)
        crash_watch_hold(0)
        dm_guest_suspend(0)
        cerrojoPausa.lock()
        let estabaSuspendido = gfxPausado
        gfxPausado = false
        cerrojoPausa.unlock()
        if estabaSuspendido { dm_gfx_suspend(0) }
        guest_clock_freeze_for(5, 0)
        dm_audio_suspend_for(2, 0)
        // r258 (01-1): inversa de pausar, en el orden del
        // foco 3 del front (mando, foco, película). Solo se
        // reanuda desde el panel en primer plano.
        dm_gamepad_active()
        dm_focus_set(2); dm_focus_set(1)
        dm_movie_active(1)
        "reanudar desde el panel en el juego".withCString {
            pn_arranque_nota($0)
        }
    }

    /// Huella física del proceso (para la píldora del overlay),
    /// cacheada 5 s y leída directa (task_info): antes pedía
    /// la sonda completa y cada lectura dejaba una línea en
    /// el registro del puente, que al llenarse se borraba
    /// entero y se llevaba el historial de «Compartir
    /// registro» cada pocos minutos con la RAM visible.
    // r102 (01-7): reloj monotónico (systemUptime), no de
    // pared: un salto de hora hacia atrás dejaba la huella
    // congelada (intervalo negativo siempre < 5).
    // r205 (05-9): solo bajo cerrojoHuella.
    nonisolated(unsafe) private static var huellaCache: (TimeInterval, UInt64)?
    private static let cerrojoHuella = NSLock()
    static func huellaFisica() -> UInt64 {
        // Sin cerrojo, dos hilos leían/escribían la
        // tupla a la vez (r55).
        cerrojoHuella.lock()
        defer { cerrojoHuella.unlock() }
        let ahora = ProcessInfo.processInfo.systemUptime
        if let (cuando, valor) = huellaCache,
           ahora - cuando < 5 {
            return valor
        }
        let valor = pn_motor_huella_fisica()
        huellaCache = (ahora, valor)
        return valor
    }

    /// iOS avisa de memoria baja: soltar presión del
    /// asignador para que el pico transitorio (carga de
    /// módulos, cachés) no quede en la huella física.
    static func soltarPresionMemoria() {
        pn_motor_soltar_presion_memoria()
    }

    static func registro() -> String {
        let necesarios = pn_motor_registro(nil, 0)
        guard necesarios > 0 else { return "" }
        // Tope de reserva: un tamaño absurdo del puente
        // intentaba reservar gigabytes desde un menú.
        let tope = 4 << 20
        // r134 (05-10): sin poner a cero hasta 4 MiB; el puente
        // copia min(longitud, capacidad-1) y termina en NUL
        // (PeanutsMotor.c), y solo ese prefijo se inicializa.
        let capacidad = min(necesarios, tope) + 1
        // r204 (05-10): capacidad - 1 se recalculaba
        // en los inicializados y en el juicio de
        // truncado del registro; una vez.
        let capacidadSinNul = capacidad - 1
        var longitud = 0
        let buffer = [CChar](unsafeUninitializedCapacity: capacidad) {
            puntero, inicializados in
            // r205 (05-10): con longitud <= 0 se
            // declaraba 1 inicializado sin escribirlo;
            // el primer byte nace a cero, como en llamar.
            puntero[0] = 0
            longitud = pn_motor_registro(puntero.baseAddress,
                                         capacidad)
            // r143 (01-5): una longitud negativa (size_t enorme
            // del puente reinterpretado) daba inicializados <= 0
            // y atrapaba unsafeUninitializedCapacity.
            inicializados = min(max(longitud, 0),
                                capacidadSinNul) + 1 // r204 (05-10)
        }
        let texto = redactar(textoDeBufferC(buffer))
        // r137 (01-2): el registro crece entre pedir el tamaño
        // y copiarlo (juego en marcha): la copia salia truncada
        // sin la nota, porque necesarios no pasaba del tope.
        return necesarios > tope || longitud > capacidadSinNul // r204 (05-10)
            ? texto + "\n[registro truncado a 4 MB]"
            : texto
    }

    /// El registro solo se lee para compartirlo (sus cuatro
    /// llamadores son hojas de compartir) y el motor escribe
    /// rutas absolutas y líneas de entorno: sin esto, compartir
    /// el registro mandaba la ruta del contenedor con su UUID,
    /// la carpeta de iCloud elegida y el DM_UID/DM_USER del
    /// jugador a quien lo recibiera, sin que la hoja lo dijera
    /// ni hubiera forma de verlo antes. Se oculta eso y se
    /// conserva el resto, que es lo que sirve para diagnosticar.
    private static func redactar(_ texto: String) -> String {
        var salida = texto
        let casa = NSHomeDirectory()
        if !casa.isEmpty, salida.contains(casa) {
            salida = salida.replacingOccurrences(
                of: "/private" + casa, with: "~")
            salida = salida.replacingOccurrences(of: casa, with: "~")
        }
        // r248 (05-2/06-3): una carpeta elegida fuera de
        // casa (juegos/companion, nube de partidas) llega
        // como File Provider Storage, Mobile Documents o
        // CloudStorage/LiveFiles con nombres con espacios:
        // los patrones cortaban en el primer espacio o a
        // los dos componentes y la cola —el nombre de la
        // carpeta del jugador— salía en claro, contra la
        // hoja («las rutas de tu iPhone van ocultas»).
        // Hasta el fin de línea, como DM_USERS: una ruta
        // con espacios no deja su cola fuera. Un volumen
        // externo elegido igual (/Volumes/<nombre>/…).
        if salida.contains("File Provider Storage/") {
            salida = salida.replacingOccurrences(
                of: "(?:/private)?/var/mobile/Containers/"
                    + "[^ \\t\\r\\n]*/File Provider Storage/"
                    + "[^\\n]*",
                with: "«archivos»", options: .regularExpression)
        }
        // r254 (05-3): en LiveContainer lo elegido puede
        // vivir en el contenedor compartido
        // (Containers/Shared/AppGroup/<uuid>/…): el
        // patrón genérico de abajo consumía
        // Shared/AppGroup/<uuid> y dejaba la cola con
        // el nombre de la carpeta del jugador en el
        // registro compartido. Hasta fin de línea,
        // como File Provider.
        if salida.contains("Containers/Shared/") {
            salida = salida.replacingOccurrences(
                of: "(?:/private)?/var/mobile/Containers/"
                    + "Shared/[^\\n]*",
                with: "«contenedor»",
                options: .regularExpression)
        }
        if salida.contains("/var/mobile/Containers/") {
            salida = salida.replacingOccurrences(
                of: "(?:/private)?/var/mobile/Containers/"
                    // Blanco ASCII, no \\s de ICU: un NBSP
                    // en el tramo paraba la redacción y la
                    // cola de la ruta salía en claro (r53).
                    + "[^/ \\t\\r\\n]+/[^/ \\t\\r\\n]+"
                    + "/[^/ \\t\\r\\n]+",
                with: "«contenedor»", options: .regularExpression)
        }
        if salida.contains("Mobile Documents/") {
            salida = salida.replacingOccurrences(
                of: "(?:/private)?/var/mobile/Library/"
                    + "Mobile Documents/[^\\n]*",
                with: "«iCloud»", options: .regularExpression)
        }
        if salida.contains("Library/CloudStorage/")
            || salida.contains("Library/LiveFiles/") {
            salida = salida.replacingOccurrences(
                of: "(?:/private)?/var/mobile/Library/"
                    + "(?:CloudStorage|LiveFiles)/[^\\n]*",
                with: "«archivos»", options: .regularExpression)
        }
        if salida.contains("/Volumes/") {
            salida = salida.replacingOccurrences(
                of: "/Volumes/[^\\n]*",
                with: "«volumen»", options: .regularExpression)
        }
        // DM_USERS lleva TODOS los usuarios
        // («<uid>:<nombre>,…», lineasEntornoUsuario) y la
        // carpeta de partida lleva el uid en la ruta
        // (saves/<id>_user_<uid>): redactar solo
        // DM_UID/DM_USER dejaba los ID y nombres de todos
        // en el registro compartido, contra lo que dice
        // la hoja («tu ID de jugador va oculto»). Hasta
        // el fin de línea: un nombre con espacios no
        // deja el apellido fuera.
        // También entre comillas o con «:» («"DM_UID":
        // "…"», «DM_UID = …»): solo CLAVE= dejaba el
        // valor en claro en un volcado JSON o con
        // espacios (r73).
        for clave in ["DM_USERS", "DM_USER", "DM_UID",
                      "PN_NEXTENDO_TOKEN", "PN_NEXTENDO_PIN",
                      "PN_NEXTENDO_PID",
                      "PN_NEXTENDO_SERVER",
                      "PN_NEXTENDO_COUNTRY",
                      "PN_NEXTENDO_NAT", "DM_COOP_ROOM",
                      "DM_COOP_JOIN", "DM_COOP_RELAY",
                      // r200 (01-1): la MAC Bluetooth del
                      // anfitrion (DM_SW2_HOST, pad_switch2)
                      // y los peers LAN explicitos con sus
                      // IP (DM_LAN_PEERS, lan_discovery)
                      // salian en claro en el volcado de
                      // entorno y en la linea [sw2] de
                      // valor invalido.
                      "DM_SW2_HOST", "DM_LAN_PEERS",
                      // r248 (05-1): rutas y nombres de
                      // mods/trucos y la huella de mods
                      // salían en el volcado de entorno
                      // compartido (overlay con el nombre
                      // de cada mod, DM_CHEATS_ON con los
                      // nombres de trucos, DM_MOD_LIBS con
                      // rutas de librerías).
                      "DM_CHEATS", "DM_CHEATS_ON",
                      "DM_MOD_LIBS", "DM_ROMFS_OVERLAY",
                      "DM_SDCARD_OVERLAY", "DM_COOP_MODS",
                      // r250 (05-2): la tercera clave que
                      // emitir() escribe con rutas
                      // escenificadas y nombre de mod
                      // (DM_EXEFS_PATCHES, PartidasMods)
                      // quedó fuera de la lista r248:
                      // salía en claro en el volcado de
                      // entorno compartido, gemela de
                      // los dos overlay.
                      "DM_EXEFS_PATCHES",
                      // r248 (06-2): la carpeta de nube
                      // elegida y las rutas de datos del
                      // jugador (base Mii, fotos de
                      // usuario) igual.
                      "DM_SAVE_SYNC", "DM_MII_DB",
                      "DM_USER_IMAGES",
                      // r254 (05-1/05-4/06-1): claves de
                      // ruta que faltaban en la lista:
                      // sdcard de mods y álbum (la
                      // segunda solo por entorno extra),
                      // fuentes compartidas, RomFS/DLC/
                      // claves del launcher y la partida
                      // y raíz/temp/perfil protegidas.
                      // Fijadas a mano apuntan a la
                      // carpeta elegida por el jugador y
                      // salían en el volcado compartido;
                      // las del launcher, con la cola
                      // del contenedor. DM_ROMFS_
                      // PROGRAM_<n> va por patrón abajo.
                      "DM_SDCARD", "DM_ALBUM_DIR",
                      "DM_FONT_DIR", "DM_ROMFS",
                      "DM_AOC_DIR", "DM_NX_KEYS",
                      "DM_SAVE", "DM_ROOT", "DM_TEMP",
                      "DM_PROFILE_PATH",
                      "DM_PROFILE_SEED",
                      "DM_PROFILE_PAIRS",
                      "DM_PROFILE_PROGRAMS",
                      "DM_PROFILE_MANIFEST",
                      "DM_MSL_DIR", "DM_NVN_SHMAP",
                      "PN_SPV_DIR", "DM_GUEST_VULKAN",
                      // r255 (05-1/06-1): gemelas que
                      // r254 no cubrió: las fuentes del
                      // firmware y DM_PROGRAMS las pone
                      // el launcher con ruta (la línea
                      // del jugador gana en las fuentes,
                      // como DM_FONT_DIR), DM_MII_MODEL
                      // es la carpeta de datos Mii
                      // gemela de DM_MII_DB, y
                      // DM_LAUNCH_PARAM/DM_AUDIO_DUMP/
                      // DM_OPUS_DUMP/DM_GLSLC_CAPTURE
                      // llevan el archivo/carpeta que
                      // el jugador fijó. Salían con la
                      // cola de su carpeta en el
                      // registro compartido.
                      "DM_SHARED_FONT",
                      "DM_SHARED_FONT_EXT",
                      "DM_PROGRAMS", "DM_MII_MODEL",
                      "DM_LAUNCH_PARAM",
                      "DM_AUDIO_DUMP", "DM_OPUS_DUMP",
                      "DM_GLSLC_CAPTURE",
                      // r261 (05-2): más claves cuyo
                      // valor es la ruta que fijó el
                      // jugador, gemelas de los dump/
                      // capture de r255: registro fs,
                      // grabación de entrada, volcado
                      // de sonda, captura de shaders/
                      // frame y temporal del importador.
                      "DM_FSLOG", "DM_REC",
                      "DM_PROBE_DUMP", "DM_GL_CAPTURE",
                      "DM_GL_CAPTURE_COMPILER",
                      "DM_GL_CAPTURE_PYTHON",
                      "DM_NVN_CAPTURE",
                      "NXIMPORT_TMPDIR",
                      // r261 (05-3): valores libres/
                      // anidados: DM_GAME_ENV lleva
                      // pares CLAVE=valor dentro (un
                      // DM_UID anidado salía en el
                      // env.txt compartido, cuyo filtro
                      // solo mira la clave superior) y
                      // los argumentos/texto de prompt
                      // son texto del jugador. La hoja
                      // promete sin ID ni nombre.
                      "DM_GAME_ENV",
                      "DM_GAME_ARGS_ADD",
                      "DM_CTRL_PROMPT_TEXT",
                      // r264 (05-1/05-2/05-3): mas
                      // claves de ruta/spec/guion que
                      // faltaban en las dos listas,
                      // gemelas de las capture/dump de
                      // r261: captura Vulkan, TSV de
                      // fotogramas y volcado de
                      // vertices (ruta), spec de dumps
                      // NSP y sustituciones RomFS
                      // (pares de rutas) y los guiones
                      // de entrada/control (DM_KEYS
                      // puede ser @<archivo> y DM_CTL
                      // es la ruta del control). Fijadas
                      // por el jugador salian en el
                      // volcado y en el env.txt
                      // compartidos.
                      "DM_VK_CAPTURE", "DM_NVN_TSV",
                      "DM_NVN_VSDUMP", "DM_NSP_ROMFS",
                      "DM_ROMFS_SUBST", "DM_KEYS",
                      "DM_CTL",
                      // r265 (05-1): el cruce de r264
                      // dejo fuera tres de texto/ruta/
                      // nombre y una spec con archivo:
                      // DM_KBD es el texto que el
                      // teclado devuelve al juego
                      // (hle_swkbd.c), DM_EXEC_OUT la
                      // ruta que el launcher pone para
                      // el traspaso entre programas
                      // (front_ios.m), DM_AUDIO_DEVICE
                      // un trozo del nombre del
                      // dispositivo de salida, que su
                      // linea ecoa entre comillas
                      // (hle_audio.c), y
                      // PNRT_FAKE_TEXTURE una spec
                      // <w>x<h>:<archivo>. Salian en
                      // el volcado y el env.txt
                      // compartidos, gemelas de
                      // DM_KEYS/DM_CTRL_PROMPT_TEXT.
                      "DM_KBD", "DM_EXEC_OUT",
                      "DM_AUDIO_DEVICE",
                      "PNRT_FAKE_TEXTURE",
                      // r269 (05-1): tres claves cuyo
                      // valor es la ruta del TSV/tabla
                      // que el jugador fijo
                      // (memstat.m, hle_svc.c), gemelas
                      // de los dump de r261: salian en
                      // el volcado y el env.txt
                      // compartidos. Sus lineas de
                      // error se tapan abajo.
                      "DM_MEMSTAT", "DM_THRCPU",
                      "DM_REGIONS",
                      // r270 (05-1): HOME/TMPDIR ya
                      // no salian en el env.txt
                      // compartido (r254) pero si en
                      // el volcado del registro si el
                      // jugador los fijo a su
                      // carpeta; y las rutas de
                      // construccion DM_NVN_SHDUMP_DIR/
                      // DM_TABLES_STORE y las
                      // librerias DM_CRA_LIB/
                      // DM_ZBIC_LIB, gemelas de los
                      // dump de r261, salian en
                      // ambos compartidos.
                      "HOME", "TMPDIR",
                      "DM_NVN_SHDUMP_DIR",
                      "DM_TABLES_STORE",
                      "DM_CRA_LIB", "DM_ZBIC_LIB",
                      // r274 (10-1): texto libre
                      // que filtra heaps por nombre
                      // (probe.c), gemelo de DM_KBD.
                      // r296 (02-1): guion/spec/mapa/
                      // fecha que el jugador fija y
                      // ninguna lista tapaba, gemelas
                      // de DM_KEYS (r264): guion oe,
                      // planes aspect/fpslocker y
                      // parches de opcion (spec con
                      // build y offsets), mapas de
                      // mando y la hora/fecha elegida
                      // salian en el volcado de
                      // entorno compartido.
                      "DM_OE_SCRIPT", "DM_ASPECT_PLAN",
                      "DM_FPSLOCKER_PLAN",
                      "DM_OPTION_PATCHES", "DM_PAD_MAP",
                      "DM_SW2_MAP", "DM_TIME",
                      "DM_FIXED_TIME",
                      "DM_PROBE_HEAPNAME"]
        // Sin distinguir caja (r74): «"dm_uid": "…"» o
        // dm_coop_join=… salían en claro; la puerta
        // contains también va sin caja o ni se intentaba.
        where salida.range(of: clave,
                           options: .caseInsensitive) != nil {
            salida = salida.replacingOccurrences(
                of: "\"?" + clave + "\"?[ \\t]*[:=][^\\n]*",
                with: clave + "=«oculto»",
                options: [.regularExpression,
                          .caseInsensitive])
        }
        if salida.contains("_user_") {
            salida = salida.replacingOccurrences(
                of: "_user_[0-9a-fA-F]{32}",
                with: "_user_«oculto»",
                options: .regularExpression)
        }
        // r248 (05-1): el overlay de DLC lleva índice
        // (DM_AOC_OVERLAY_<n>, hle_fs.c) y la lista de
        // claves exactas no lo casaba: sus rutas de mod
        // salían en claro en el volcado compartido.
        if salida.range(of: "DM_AOC_OVERLAY_",
                        options: .caseInsensitive) != nil {
            salida = salida.replacingOccurrences(
                of: "\"?DM_AOC_OVERLAY_[0-9]+\"?[ \\t]*[:=]"
                    + "[^\\n]*",
                with: "DM_AOC_OVERLAY=«oculto»",
                options: [.regularExpression,
                          .caseInsensitive])
        }
        // r254 (05-4): el RomFS de programa con índice
        // (DM_ROMFS_PROGRAM_<n>, ArranqueHost/hle_fs)
        // lleva la ruta/spec del juego y la lista de
        // claves exactas no lo casaba, gemelo del
        // overlay de DLC de arriba.
        if salida.range(of: "DM_ROMFS_PROGRAM_",
                        options: .caseInsensitive) != nil {
            salida = salida.replacingOccurrences(
                of: "\\"?DM_ROMFS_PROGRAM_[0-9]+\\"?"
                    + "[ \\t]*[:=][^\\n]*",
                with: "DM_ROMFS_PROGRAM=«oculto»",
                options: [.regularExpression,
                          .caseInsensitive])
        }
        // r261 (05-1): tapar la clave del overlay no
        // tapaba sus líneas: «add-on content <n> reads
        // <ruta> first» (hle_fs.c) ecoa el overlay AOC
        // entero y las rutas escenificadas que otras
        // líneas ecoan (copia SD del archivo de un mod,
        // escritura a montaje de solo lectura) llevan
        // el nombre del mod tras mods-stage/<title>/,
        // que la cola tras «~» dejaba en claro, contra
        // r248. El title ID, que diagnostica, se queda.
        if salida.contains("add-on content ") {
            salida = salida.replacingOccurrences(
                of: "(add-on content [0-9]+ reads )"
                    + "[^\\n]*( first)",
                with: "$1«oculto»$2",
                options: .regularExpression)
        }
        if salida.contains("mods-stage/") {
            salida = salida.replacingOccurrences(
                of: "(mods-stage/[^/ \\t]+/)[^/\\n]+(/)",
                with: "$1«oculto»$2",
                options: .regularExpression)
        }
        // r261 (06-1): las descripciones de Foundation
        // de la nube (bookmark que no resuelve, lectura/
        // escritura iCloud, exclusión de copia) nombran
        // el archivo/carpeta elegida entre comillas y
        // log_safe solo quita controles: el nombre
        // salía en el registro compartido aunque la
        // ruta de al lado ya fuera tapada. Se tapa la
        // descripción; la línea y su fallo se quedan.
        if salida.contains("cloud-save folder bookmark")
            || salida.contains("could not bookmark ")
            || salida.contains("save sync: ")
            || salida.contains("save backup: ") {
            salida = salida.replacingOccurrences(
                of: "(cloud-save folder bookmark does "
                    + "not resolve \\()[^\\n]*(\\))",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(could not bookmark )[^\\n]*",
                with: "$1«oculto»",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(save sync: iCloud did not take "
                    + "the download request \\()"
                    + "[^\\n]*(\\))",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(save sync: (?:reading|writing) )"
                    + "[^\\n]*"
                    + "( (?:from|to) the cloud failed: )"
                    + "[^\\n]*",
                with: "$1«oculto»$2«oculto»",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(save backup: [^\\n]* could not "
                    + "be excluded from device backup: )"
                    + "[^\\n]*",
                with: "$1«oculto»",
                options: .regularExpression)
        }
        // r261 (06-2): DM_MII_DB se tapa como clave,
        // pero sus dos líneas de error ecoan la ruta
        // (hle_mii.c, recortada a 256): fijada a mano
        // a una carpeta del contenedor, la cola tras
        // «~» dejaba el nombre de la carpeta.
        if salida.contains("DM_MII_DB ") {
            salida = salida.replacingOccurrences(
                of: "(cannot open DM_MII_DB )[^\\n]*",
                with: "$1«oculto»",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(DM_MII_DB )[^\\n]*"
                    + "( is not a Mii file)",
                with: "$1«oculto»$2",
                options: .regularExpression)
        }
        // r264 (05-3): las lineas de DM_KEYS sin
        // «:» tras la clave ecoan el token del guion
        // tal cual (hle_hid.c); las de «DM_KEYS: ...»
        // y «DM_CTL: reading ... from <ruta>» ya
        // caen en la lista de claves de arriba.
        if salida.contains("DM_KEYS ") {
            salida = salida.replacingOccurrences(
                of: "(DM_KEYS (?:unknown key name|step "
                    + "lacks 'seconds:'|step time is "
                    + "not a finite, non-negative "
                    + "number): )[^\\n]*",
                with: "$1«oculto»",
                options: .regularExpression)
        }
        // r269 (05-1): DM_MEMSTAT/DM_THRCPU se
        // tapan como clave arriba, pero sus
        // lineas ecoan la ruta del TSV (y el
        // valor invalido de WALK/DUMP, que
        // puede ser texto pegado): fijada a
        // una carpeta del contenedor, la cola
        // tras «~» salia en lo compartido.
        if salida.contains("memstat: ") {
            salida = salida.replacingOccurrences(
                of: "(memstat: cannot open )[^\\n]*"
                    + "( \\(thrcpu\\))",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(memstat: cannot open )"
                    + "(?!«oculto»)[^\\n]*",
                with: "$1«oculto»",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(memstat: wrote regions to )"
                    + "[^\\n]*( at [0-9.]+ s)",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(memstat: cannot write"
                    + " regions to )[^\\n]*",
                with: "$1«oculto»",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(DM_MEMSTAT_(?:WALK|DUMP)=)"
                    + "[^\\n]*( no es un numero)",
                with: "$1«oculto»$2",
                options: .regularExpression)
        }
        // r269 (06-1): DM_MII_MODEL se tapa
        // como clave (r255), pero las lineas
        // del stand-in MiiModel ecoan su ruta
        // (hle_mii.c): fijada a mano a una
        // carpeta del contenedor, la cola
        // tras «~» salia en lo compartido,
        // gemelo de DM_MII_DB en r261.
        if salida.contains("MiiModel ") {
            salida = salida.replacingOccurrences(
                of: "(mii: cannot write the"
                    + " MiiModel stand-in )[^\\n]*",
                with: "$1«oculto»",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(mii: MiiModel stand-in"
                    + " directory )[^\\n]*"
                    + "( is not a directory)",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(mii: MiiModel system data"
                    + " is the host's stand-in "
                    + "\\(no textures, every shape"
                    + " one degenerate triangle:"
                    + " Mii heads draw nothing\\)"
                    + " in )[^\\n]*",
                with: "$1«oculto»",
                options: .regularExpression)
        }
        // r264 (05-4/06-3): las lineas fs mount y de
        // transaccion ecoan el dir entero (hle_fs.c):
        // fuera de casa ya caen en los patrones de
        // carpeta elegida, pero un DM_ROMFS/DM_SAVE
        // fijado a mano a una carpeta del contenedor
        // dejaba su cola tras «~» (nombre de carpeta
        // o del dump) en lo compartido, como
        // DM_MII_DB en r261. Se tapa la ruta y se
        // quedan montaje, banderas y errno.
        if salida.contains("fs mount ")
            || salida.contains("save transaction: ")
            || salida.contains("save commit")
            || salida.contains("another user")
            || salida.contains("the game files ") {
            salida = salida.replacingOccurrences(
                of: "(fs mount [^:\\n]*: → )[^\\n]*?"
                    + "((?: \\(?:read-only|transactional "
                    + "save: work directory, swapped "
                    + "in atomically on Commit|overlay "
                    + "first|an unmounted entry taken "
                    + "again\\))*(?=\\n|$))",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(already mounted at )[^\\n]*"
                    + "( \\(returning 0x7802\\))",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(the name still holds the save )"
                    + "[^\\n]*(, not )[^\\n]*"
                    + "( \\(no Unmount before it\\))",
                with: "$1«oculto»$2«oculto»$3",
                options: .regularExpression)
            // r265 (05-2): el patron de r264 solo
            // casaba una de las tres formas de
            // «bad» de hle_fs.c: «are missing»
            // sigue con «: neither a folder nor
            // a RomFS image» antes del answered
            // y la spec mala dice «cannot be
            // used as a NUP package or as
            // dumps (...)»; ambas dejaban la
            // cola tras «~» en claro, y la
            // misma linea por die() («the game
            // files <dir> (<montaje>:) <bad>»)
            // tampoco caia. Voraz hasta la
            // ultima forma: un nombre de
            // carpeta con la frase dentro no
            // deja su cola fuera.
            salida = salida.replacingOccurrences(
                of: "(fs mount [^:\\n]*: the files )"
                    + "[^\\n]*( (?:are missing: "
                    + "neither a folder nor a RomFS "
                    + "image|are not a complete "
                    + "RomFS image|cannot be used "
                    + "as a NUP package or as dumps "
                    + "\\(the log line above says "
                    + "why\\)): answered \"target "
                    + "not found\")",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(the game files )[^\\n]*"
                    + "( \\([^()\\n]*:\\) (?:are "
                    + "missing: neither a folder "
                    + "nor a RomFS image|are not a "
                    + "complete RomFS image|cannot "
                    + "be used as a NUP package or "
                    + "as dumps \\(the log line "
                    + "above says why\\))[^\\n]*)",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(save transaction: [^\\n]*? \\()"
                    + "[^\\n]*(, errno=[0-9]+\\) -- "
                    + "mounting the committed "
                    + "directory )[^\\n]*( read-only "
                    + "instead: [^\\n]*)",
                with: "$1«oculto»$2«oculto»$3",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(fs save data of another user"
                    + "(?: made)?: )[^\\n]*(?:( \\(save "
                    + "sync, DM_SAVE_SYNC, covers the "
                    + "first user's save only\\))"
                    + "|(?=\\n|$))",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(save commit: an earlier "
                    + "commit's journal \\()[^\\n]*"
                    + "(\\.pend1 / \\.pend2\\) [^\\n]*)",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(save commit: cannot clear "
                    + "the )[^\\n]*( left over "
                    + "errno=[0-9]+ [^\\n]*)",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(0-byte files in the work "
                    + "directory: )[^\\n]*(\\); the "
                    + "committed version is "
                    + "unchanged[^\\n]*)",
                with: "$1«oculto»$2",
                options: .regularExpression)
            // r265 (06-3): dos lineas de commit
            // que r264 no tapo, gemelas del
            // diario y el sobrante .new: el
            // clonefile fallido ecoa el .new
            // entero y el commit que entra
            // ecoa trabajo y destino en cada
            // guardado; con DM_SAVE dentro del
            // contenedor su cola tras «~»
            // salia en lo compartido.
            salida = salida.replacingOccurrences(
                of: "(save commit: clonefile )"
                    + "[^\\n]*( failed errno=[0-9]+ "
                    + "\\(committed version "
                    + "unchanged\\))",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(save commit #[0-9]+: )"
                    + "[^\\n]*( swapped atomically "
                    + "into )[^\\n]*( \\([0-9]+ save "
                    + "writes so far\\)[^\\n]*)",
                with: "$1«oculto»$2«oculto»$3",
                options: .regularExpression)
        }
        // r264 (06-1/06-2): la carpeta de nube
        // elegida dentro del contenedor (visible en
        // Archivos, fuera de la carpeta propia) y
        // las rutas de save_sync.c dejaban su cola
        // tras «~» en lo compartido: los patrones
        // r248 cubren iCloud/Archivos/volumen hasta
        // fin de linea, no el nombre de la carpeta
        // dentro de casa. Se tapa la ruta en las
        // lineas de eleccion (CloudSaves.m) y en
        // toda linea «save sync:» con ruta,
        // conservando modelo, fecha y errno.
        if salida.contains("cloud-save")
            || salida.contains("cloud saves through") {
            // r265 (06-4): voraz hasta el ultimo
            // «)» de la linea: una carpeta con
            // «)» en el nombre («a)b») paraba
            // el patron perezoso de r264 y su
            // cola salia en claro.
            salida = salida.replacingOccurrences(
                of: "((?:could not open access to "
                    + "the picked cloud-save folder|"
                    + "the picked cloud-save folder "
                    + "is not a folder any more|the "
                    + "picked cloud-save folder is "
                    + "Peanuts' own folder or inside "
                    + "it) \\()[^\\n]*(\\))",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(cloud-save (?:pick is not a "
                    + "folder|pick is Peanuts' own "
                    + "folder or inside it, not a "
                    + "cloud folder|folder set to):? )"
                    + "[^\\n]*",
                with: "$1«oculto»",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(cloud saves through )[^\\n]*",
                with: "$1«oculto»",
                options: .regularExpression)
        }
        if salida.contains("save sync: ") {
            // r265 (06-4): el perezoso de r264
            // paraba en el primer « is »/«;»/«)»
            // dentro del propio nombre de
            // carpeta («this is mine») y la
            // cola de la ruta salia en claro.
            // Cada forma conocida de
            // save_sync.c va voraz hasta su
            // frase exacta de cierre (modelo,
            // fecha y errno se quedan); el
            // generico perezoso queda de
            // reserva para formas no vistas.
            // «kept in»/«on:»/«sent: ... to»
            // cierran la linea: hasta el fin.
            salida = salida.replacingOccurrences(
                of: "(save sync: [^\\n]*?)(?:~|/)"
                    + "[^\\n]*( \\(errno=[0-9]+\\)"
                    + "[^\\n]*)",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(save sync: [^\\n]*?)(?:~|/)"
                    + "[^\\n]*( cannot be read"
                    + "(?:: not (?:replaced|sent)"
                    + "| now; sending later))",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(save sync: [^\\n]*?)(?:~|/)"
                    + "[^\\n]*( is damaged; this "
                    + "device's replaces it and the "
                    + "damaged bundle is kept in )"
                    + "(?:~|/)[^\\n]*",
                with: "$1«oculto»$2«oculto»",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(save sync: [^\\n]*?)(?:~|/)"
                    + "[^\\n]*( is [^'\\n]*'s, not "
                    + "[^'\\n]*'s: not (?:sent|used))",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(save sync: [^\\n]*?)(?:~|/)"
                    + "[^\\n]*( is not a folder: "
                    + "not sent| is too long: not "
                    + "sent| is damaged and could "
                    + "not be kept before replacing "
                    + "it; not sent| is damaged: "
                    + "playing on with this "
                    + "device's, which replaces it)",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(save sync: (?:on: |sent: "
                    + "[^\\n]*, to ))(?:~|/)[^\\n]*",
                with: "$1«oculto»",
                options: .regularExpression)
            // Y la segunda ruta de la misma linea
            // («... is damaged; ... kept in <ruta>»,
            // save_sync.c), que el patron de arriba
            // ya no alcanza tras tapar la primera.
            salida = salida.replacingOccurrences(
                of: "(kept in )(?:~|/)[^\\n]*",
                with: "$1«oculto»",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(save sync: [^\\n]*?)(?:~|/)"
                    + "[^\\n]*?(?=(?:;| is | cannot "
                    + "| could | failed| after |\\)"
                    + "|\\n|$))",
                with: "$1«oculto»",
                options: .regularExpression)
        }
        // r254 (05-2): el nombre de cada truco salía en
        // las líneas del motor («cheat "<nombre>": …»,
        // «cheats: "<nombre>" waits…», «no cheat
        // "<nombre>"») aunque r248 tapó DM_CHEATS_ON
        // por llevar esos mismos nombres. Solo en el
        // registro compartido; el local no cambia.
        if salida.contains("cheat") {
            salida = salida.replacingOccurrences(
                of: "(cheats?:? )\"[^\"\\n]*\"",
                with: "$1«oculto»",
                options: .regularExpression)
            // Y con la ruta delante («cheats: <ruta>:
            // "<nombre>" line N…», hle_cheats.c).
            salida = salida.replacingOccurrences(
                of: "(cheats:[^\\n]*?)\"[^\"\\n]*\""
                    + "( line [0-9]+)",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(no cheat )\"[^\"\\n]*\"",
                with: "$1«oculto»",
                options: .regularExpression)
            // r269 (05-2): tapar el nombre no
            // tapaba la ruta: las lineas de
            // hle_cheats.c ecoan la carpeta/
            // archivo de trucos entero y, con
            // DM_CHEATS fijado a mano a una
            // carpeta del contenedor, su cola
            // tras «~» (nombre de la carpeta)
            // salia en lo compartido, como
            // DM_MII_DB en r261. Voraz hasta la
            // frase exacta de cierre de cada
            // forma; build y conteos se quedan.
            salida = salida.replacingOccurrences(
                of: "(cheats: cannot rename )[^\\n]*"
                    + "( over )[^\\n]*"
                    + "(?= \\(errno [0-9]+\\))",
                with: "$1«oculto»$2«oculto»",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(cheats: reading )[^\\n]*"
                    + "( failed \\(errno [0-9]+\\))",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(cheats: cannot (?:write|read"
                    + "|remove|fsync(?: the folder"
                    + " of)?) )[^\\n]*"
                    + "(?= \\(errno [0-9]+\\))",
                with: "$1«oculto»",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(cheats: no )[^\\n]*"
                    + "(?= \\(the modules)",
                with: "$1«oculto»",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(cheats: no memory for the"
                    + " changed runs of )[^\\n]*"
                    + "(?=: code writes)",
                with: "$1«oculto»",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(cheats: )[^\\n]*"
                    + "(?=(?: is not readable whole"
                    + "| is over [0-9]+ bytes"
                    + "| has a bad or repeated"
                    + " BUILD_ID| has a run line"
                    + "| has trailing junk"
                    + "| has too many changed runs"
                    + "| could not be read whole"
                    + "| is for build "
                    + "| is not a readable meta"
                    + " file whole"
                    + "| is larger than [0-9]+"
                    + " bytes| line [0-9]+ is not"
                    + " code words))",
                with: "$1«oculto»",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(cheats: )[^\\n]*"
                    + "(: «oculto» line [0-9]+)",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(cheats: more than [0-9]+"
                    + " cheats in )[^\\n]*"
                    + "(, the rest is skipped)",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(cheats: the main NSO has no"
                    + " build ID, so no file can be"
                    + " picked from )[^\\n]*",
                with: "$1«oculto»",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(cheats: )[^\\n]*"
                    + "(: (?:no file for build "
                    + "|[0-9]+ \\.txt of other builds"
                    + " in the folder:|build "
                    + "[^ \\n]+: [0-9]+ cheats \\())",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(cheats: no file for build "
                    + "[^, \\n]+, loading )[^\\n]*"
                    + "( of another build on"
                    + " DM_CHEATS_ANY_BUILD)",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(no cheat «oculto» in )"
                    + "(?:~|/)[^\\n]*"
                    + "( to turn (?:on|off))",
                with: "$1«oculto»$2",
                options: .regularExpression)
        }
        // r248 (06-1): la línea de colocación amiibo
        // («amiibo: <id>-<uid> placed…», peanuts_amiibo.c)
        // lleva el UID único de la figura (14 hex); el
        // patrón «uid» de abajo exige 32 hex tras la
        // palabra y no lo tapaba. El ID de producto,
        // que es lo que diagnostica, se queda.
        // r250 (06-1): el UID también va en la ruta
        // de su carpeta (amiibo/own/<id>-<uid>/…,
        // AmiiboBase.carpetaPropia) y los errores de
        // escritura del motor la registran entera
        // («cannot write …/own/<id>-<uid>/area-….bin»,
        // «cannot open …/own/<id>-<uid> to fsync»,
        // peanuts_amiibo.c put): el patrón r248 solo
        // casaba la línea «amiibo: <id>-<uid> placed»
        // y ahí el UID salía en claro. La clave
        // <16 hex>-<14 hex> es la del amiibo en
        // ambas superficies; se tapa tras el guion
        // y el ID de producto se queda.
        if salida.contains("amiibo: ")
            || salida.contains("/own/") {
            salida = salida.replacingOccurrences(
                of: "((?:amiibo: |/own/)[0-9a-fA-F]{16}-)"
                    + "[0-9a-fA-F]{14}",
                with: "$1«oculto»",
                options: .regularExpression)
        }
        // r248 (06-2): la foto de usuario se nombra con
        // el UID («<32 hex>.jpg», hle_account.c) y sus
        // líneas de error lo llevaban en claro; ni
        // _user_ ni «uid» casaban ahí.
        if salida.contains(".jpg") {
            salida = salida.replacingOccurrences(
                of: "[0-9a-fA-F]{32}\\.jpg",
                with: "«oculto».jpg",
                options: .regularExpression)
        }
        // El motor no solo escribe el entorno: coop_ldn.c
        // registra en claro el código de sala vigente
        // («internet play: room code XXXX-XXXX-XXXX-XXXX» y
        // «this session's room code is …»), el Uid
        // («DM_COOP join <ip>, …, Uid <32 hex>»), la IP de
        // unión y la del relay. Redactar solo las líneas
        // CLAVE= dejaba el código vivo —quien recibiera el
        // registro podía entrar en la sala—, el ID que la
        // hoja promete oculto y ambas IP (r51).
        // Sin distinguir caja y con IPv6: «Room Code
        // abcd-…», «uid: <32 hex>» o una unión a
        // fe80::… salían en claro (r73).
        if salida.range(of: "room code",
                        options: .caseInsensitive) != nil {
            salida = salida.replacingOccurrences(
                // r196 (01-10): «room code: XXXX...» y
                // «room code is: XXXX...» salian en claro: el
                // patron solo aceptaba un espacio tras code/is.
                of: "room code( is)?[ \\t]*:?[ \\t]*"
                    + "[0-9A-HJKMNP-TV-Z]{4}"
                    + "(-[0-9A-HJKMNP-TV-Z]{4}){3}",
                with: "room code «oculto»",
                options: [.regularExpression,
                          .caseInsensitive])
        }
        if salida.range(of: "uid",
                        options: .caseInsensitive) != nil {
            salida = salida.replacingOccurrences(
                of: "uid[ \\t]*[:=]?[ \\t]*[0-9a-fA-F]{32}",
                with: "Uid «oculto»",
                options: [.regularExpression,
                          .caseInsensitive])
        }
        let direccion = "(?:\\[[0-9a-fA-F:]+\\]"
            + "|[0-9]{1,3}(?:\\.[0-9]{1,3}){3}"
            + "|[0-9a-fA-F]{0,4}(?::[0-9a-fA-F]{0,4}){2,7})"
        if salida.contains("DM_COOP join ") {
            salida = salida.replacingOccurrences(
                of: "DM_COOP join " + direccion,
                with: "DM_COOP join «oculto»",
                options: .regularExpression)
        }
        // r201 (01-9): con espacios alrededor del = («DM_COOP=
        // join:<IP>», que el motor rechaza ecoando el valor en
        // su error) el patron exacto no casaba y la IP salia
        // en claro en el registro compartido.
        if salida.contains("DM_COOP") {
            salida = salida.replacingOccurrences(
                of: "DM_COOP[ \\t]*=[ \\t]*join:[^ \\t\\r\\n]*",
                with: "DM_COOP=join:«oculto»",
                options: .regularExpression)
        }
        if salida.contains("through the relay ") {
            salida = salida.replacingOccurrences(
                of: "through the relay " + direccion
                    + "(:[0-9]+)?",
                with: "through the relay «oculto»",
                options: .regularExpression)
        }
        // r135 (01-3): las lineas «mp:» de coop_mpnet.c llevan
        // la IP:puerto del par/relay/host (joining, hosting
        // through the relay, host <ip>:<puerto> (...), link
        // from, station link up from...), que los patrones
        // DM_COOP de arriba no cubren: salian en claro en el
        // registro compartido. En una linea mp: toda IPv4
        // (con puerto si lo lleva) se oculta; el resto de la
        // linea, que es lo que diagnostica, queda.
        // r136 (01-1): las lineas «disc:» de coop_disc.c llevan
        // la misma IP:puerto (found/at/gone/ignored) y la de
        // advertising las direcciones propias: fuera del bloque
        // mp: salian en claro. Mismo tratamiento por linea.
        // r197 (01-1): «sock:» (coop_vnet.c Bind/Connect/SendTo/
        // received/delivered) y «ldn: Reject <ip>» (coop_ldn.c)
        // llevan la misma IP:puerto y quedaban fuera de mp/disc:
        // salian en claro en el registro compartido.
        // r198 (01-1): «lan:» (lan_discovery.m: explicit
        // peers, http peer/removed, on-link con la IP propia)
        // lleva la misma IP y quedaba fuera de mp/disc/sock/ldn:
        // salia en claro en el registro compartido.
        // r197 (01-2): el nombre del jugador que entra
        // («mp: node N joins ("<nombre>", ...)» y el join
        // rechazado, coop_mpnet.c) tampoco se ocultaba, contra
        // la promesa de la hoja de compartir; el nombre puede
        // llevar comillas (cldn_name solo sanea controles), asi
        // que se ancla en «", LocalCommunicationVersion».
        if salida.contains("mp: node ")
            || salida.contains("mp: join from link ") {
            salida = salida.replacingOccurrences(
                of: "(mp: (?:node [0-9]+ joins|join from link [0-9]+)"
                    + " \\(\")[^\"]*(?:\"[^\"]*)*"
                    + "(\", LocalCommunicationVersion)",
                with: "$1«oculto»$2",
                options: .regularExpression)
        }
        // r199 (01-2): el nombre del anfitrion en las lineas
        // «disc:» (coop_disc.c: found/at/gone/ignored/
        // advertising) salia en claro; solo se ocultaba su
        // IP y el nombre de quien entra por mp: (r197). El
        // nombre puede llevar espacios (cdisc_name_ok solo
        // sanea controles): se ancla en el resto de la linea.
        if salida.contains("disc: ") {
            salida = salida.replacingOccurrences(
                of: "disc: advertising \"[^\n]*\" \(",
                with: "disc: advertising \"«oculto»\" (",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "disc: an instance ignored \([^\n,]*,",
                with: "disc: an instance ignored («oculto»,",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "disc: found [^\n]* at (?=[0-9])",
                with: "disc: found «oculto» at ",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "disc: [^\n]* at (?=[0-9][^\n]* not kept)",
                with: "disc: «oculto» at ",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "disc: [^\n]* is gone",
                with: "disc: «oculto» is gone",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "disc: [^\n]* has no valid TXT record",
                with: "disc: «oculto» has no valid TXT record",
                options: .regularExpression)
        }
        // r201 (01-8): el nombre del anfitrion en «mp: host
        // <nombre> does not answer at...» (coop_mpnet.c, sin
        // peer_tag), en el parentesis de peer_tag («<ip>:<puerto>
        // (<nombre>)», que tras ocultar la IP queda «oculto»
        // (<nombre>)) y en «lan: found <nombre> on <iface> but
        // HTTP validation failed» (lan_discovery.m) salia en
        // claro; solo se ocultaba el de disc: (r199) y el de
        // quien entra (r197).
        if salida.contains("mp: host ") {
            salida = salida.replacingOccurrences(
                of: "mp: host [^\\n]* does not answer at ",
                with: "mp: host «oculto» does not answer at ",
                options: .regularExpression)
        }
        // r202 (01-2): «online: Nintendo's online hosts
        // resolve to <servidor>, the NAT check's second
        // host to <nat>» (pn_net.c) ecoa PN_NEXTENDO_SERVER/
        // NAT, que el volcado de entorno ya oculta; el
        // filtro por linea solo tapa IP y un servidor con
        // nombre salia en claro.
        if salida.contains("online hosts resolve to ") {
            salida = salida.replacingOccurrences(
                of: "(online hosts resolve to )[^, \t\r\n]+"
                    + "(, the NAT check's second host to )"
                    + "[^ \t\r\n]+",
                with: "$1«oculto»$2«oculto»",
                options: .regularExpression)
        }
        // r202 (01-3): «lan: http peer <ip> instance=<id>»
        // (lan_discovery.m) dejaba el id de instancia del
        // par (nxnative-<hex>) en claro; solo se tapaba su IP.
        if salida.contains("lan: http peer ") {
            salida = salida.replacingOccurrences(
                of: "(lan: http peer [^\n]*instance=)"
                    + "[^ \t\r\n]+",
                with: "$1«oculto»",
                options: .regularExpression)
        }
        // r203 (01-6): las lineas «online: ssl» de pn_ssl.c
        // llevan el host entre parentesis o tras «to»/«ssl
        // <id> <que> <host>»; si es el servidor Nextendo
        // propio (PN_NEXTENDO_SERVER, oculto en el volcado)
        // salia en claro, el filtro por linea solo tapa IP.
        if salida.contains("online: ssl ") {
            salida = salida.replacingOccurrences(
                of: "(online: ssl [0-9]+ \\()[^)\\n]*(\\))",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(online: ssl [0-9]+ to )[^ :\\t\\r\\n]+",
                with: "$1«oculto»",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(online: ssl [0-9]+ (?:request to|answer from) )"
                    + "[^ :\\t\\r\\n]+",
                with: "$1«oculto»",
                options: .regularExpression)
            // El asunto del certificado lleva el CN del
            // mismo servidor en la linea «to».
            salida = salida.replacingOccurrences(
                of: "(; server certificate )[^\\n]*(, verified by )",
                with: "$1«oculto»$2",
                options: .regularExpression)
        }
        // r203 (01-7): «lan: <token> is not an address...»
        // (lan_discovery.m) ecoa el token invalido de
        // DM_LAN_PEERS, que el volcado oculta entero; si no
        // es una IP (un nombre pegado) salia en claro.
        if salida.contains(" is not an address on this ") {
            salida = salida.replacingOccurrences(
                of: "lan: [^ \\t\\r\\n]+( is not an address on this )",
                with: "lan: «oculto»$1",
                options: .regularExpression)
        }
        if salida.contains("lan: found ") {
            salida = salida.replacingOccurrences(
                of: "(lan: found )[^\\n]*( on [^ \\t\\r\\n]+"
                    + " but HTTP validation failed)",
                with: "$1«oculto»$2",
                options: .regularExpression)
        }
        // r199 (01-1): las lineas «online:» de pn_net.c
        // (bind/connect con IP:puerto, la direccion propia,
        // resolve -> IP) llevan la misma IP que mp/disc/
        // sock/ldn/lan y quedaban fuera del filtro por linea.
        if salida.contains("mp: ") || salida.contains("disc: ")
            || salida.contains("online: ")
            || salida.contains("sock: ")
            || salida.contains("ldn: ")
            || salida.contains("lan: ") {
            salida = salida
                .components(separatedBy: "\n")
                .map { linea in
                    linea.contains("mp: ")
                        || linea.contains("disc: ")
                        || linea.contains("online: ")
                        || linea.contains("sock: ")
                        || linea.contains("ldn: ")
                        || linea.contains("lan: ")
                        ? linea.replacingOccurrences(
                            // r195 (01-7): solo IPv4; una IPv6
                            // (con o sin corchetes) del par
                            // salía en claro en el registro.
                            of: direccion + "(:[0-9]+)?",
                            with: "«oculto»",
                            options: .regularExpression)
                            // r201 (01-8): el parentesis de
                            // peer_tag tras la IP ya oculta.
                            .replacingOccurrences(
                                of: "«oculto» \\([^)]*\\)",
                                with: "«oculto» («oculto»)",
                                options: .regularExpression)
                        : linea
                }
                .joined(separator: "\n")
        }

        // r274 (01-2): las lineas web: ecoan la URL
        // entera de la pagina (web_apple.m), con su
        // query, que puede llevar token (pn_ssl.c ya
        // la quita por eso), y el texto de paneles/
        // consola de la pagina. Solo en lo compartido.
        if salida.contains("web: ") {
            salida = salida.replacingOccurrences(
                of: "(web: the page asked for )[^ \t\r\n]+"
                    + "(, which is not the document host"
                    + "|, which its document does not have)",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(web: )[^ \t\r\n]+"
                    + "( found in the document's folder as )"
                    + "[^\n]*",
                with: "$1«oculto»$2«oculto»",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(web: reading )[^ \t\r\n]+"
                    + "( failed \()[^\n]*(\))",
                with: "$1«oculto»$2«oculto»$3",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(web: )[^ \t\r\n]+"
                    + "( shrank while serving it)",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(web: the page went to )[^ \t\r\n]+"
                    + "(: refused \\(not the document host\\)"
                    + "|: refused \\(offline pages stay in"
                    + " their document\\))",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(web: (?:alert|confirm|prompt) panel"
                    + " with no presenter[^:\n]*: )[^\n]*",
                with: "$1«oculto»",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(web: page )[^\n]*",
                with: "$1«oculto»",
                options: .regularExpression)
        }
        // r274 (01-3): la captura a Archivos ecoa la
        // ruta entera (front_ios.m); con DM_ALBUM_DIR
        // fijado a mano su cola tras «~» es la carpeta
        // del jugador, como DM_MII_DB en r261.
        if salida.contains("screenshot saved to Files") {
            salida = salida.replacingOccurrences(
                of: "(front end: screenshot saved to"
                    + " Files \\([^)\n]*\\): )[^\n]*",
                with: "$1«oculto»",
                options: .regularExpression)
        }
        // r274 (04-1): fs dumps/NUP/RomFS image ecoan
        // la spec entera (hle_fs.c img_open); fijada a
        // mano (DM_ROMFS) su cola tras «~» lleva el
        // nombre que el jugador puso a su dump, que la
        // cabecera ya no comparte (r264 06-5).
        if salida.contains("fs dumps ")
            || salida.contains("fs NUP ")
            || salida.contains("fs RomFS image ") {
            salida = salida.replacingOccurrences(
                of: "(fs dumps )[^\n]*"
                    + "(: [0-9]+ entries, read where"
                    + " they are \\([^\n]*\\))",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(fs (?:dumps|NUP) )[^\n]*"
                    + "(: [^\n]* \\(errno=[0-9]+\\))",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(fs NUP )[^\n]*"
                    + "(: upstream's reader of plaintext"
                    + " NSPs did not take it \\([^\n]*\\);"
                    + " read as the add-on's own dump"
                    + " instead)",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(fs NUP )[^\n]*"
                    + "(: [0-9]+ entries, [0-9]+"
                    + " compressed files \\([^\n]*\\))",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(fs RomFS image )[^\n]*"
                    + "(: [0-9]+ entries"
                    + "| is not a complete image"
                    + " \\([^\n]*\\)"
                    + "|: damaged files [0-9]+:[^\n]*)",
                with: "$1«oculto»$2",
                options: .regularExpression)
        }
        // r274 (04-2): las lineas shared font ecoan la
        // ruta de la fuente (hle_sdk16.c); DM_SHARED_
        // FONT fijado a mano dejaba su cola tras «~»,
        // gemelo de DM_MII_DB en r261.
        if salida.contains("shared font") {
            salida = salida.replacingOccurrences(
                of: "(shared font \\([^)\n]*\\): )[^\n]*"
                    + "( not used: [^\n]*"
                    + "| \\([0-9]+ bytes,[^\n]*\\))",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(shared font read short: )[^\n]*"
                    + "( \\([0-9]+ / [0-9]+ bytes\\))",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(shared font type [0-9]+"
                    + " \\([^)\n]*\\): )[^\n]*"
                    + "(, [0-9]+ bytes[^\n]*)",
                with: "$1«oculto»$2",
                options: .regularExpression)
        }
        // r274 (04-3): el parte de audio input ecoa
        // nombre y UID del dispositivo de entrada
        // cada 2 s (audio_input.c); DM_AUDIO_DEVICE
        // ya se tapa como clave (r265) y el nombre
        // real, que puede llevar el del jugador, no.
        if salida.contains("audio input: device=") {
            salida = salida.replacingOccurrences(
                of: "(audio input: device=\")[^\n]*"
                    + "(\" uid=\")[^\n]*"
                    + "(\" rate=)",
                with: "$1«oculto»$2«oculto»$3",
                options: .regularExpression)
        }
        // r274 (04-4): DM_AUDIO_DUMP cannot open ecoa
        // la ruta sin «:» tras la clave (hle_audio.c)
        // y el patron de claves no lo casaba.
        if salida.contains("DM_AUDIO_DUMP cannot open ") {
            salida = salida.replacingOccurrences(
                of: "(DM_AUDIO_DUMP cannot open )[^\n]*",
                with: "$1«oculto»",
                options: .regularExpression)
        }
        // r274 (05-1): companion ecoa la carpeta de
        // partida del usuario inicial (peanuts.c);
        // el _user_<uid> ya se tapa, pero un DM_SAVE
        // fijado a mano dejaba su cola tras «~».
        if salida.contains("companion: the save folder") {
            salida = salida.replacingOccurrences(
                of: "(companion: the save folder is the"
                    + " starting user's, )[^\n]*",
                with: "$1«oculto»",
                options: .regularExpression)
        }
        // r274 (05-2): mk8 cups ecoa la ruta del
        // overlay/records (mk8_cups.c); fuera de
        // mods-stage su cola es la carpeta del mod
        // o de la partida fijada a mano.
        if salida.contains("mk8 cups: ") {
            salida = salida.replacingOccurrences(
                of: "(mk8 cups: )[^\n]*"
                    + "( (?:line [0-9]+|no extra cups)"
                    + "[^\n]*| is not a records file:"
                    + " left out| is cut short at entry"
                    + " [0-9]+: left out)",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(mk8 cups: [0-9]+ extra cups"
                    + " \\([^\n]*\\) from )[^\n]*"
                    + "(; Booster Course Pass [^\n]*)",
                with: "$1«oculto»$2",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(mk8 cups: [0-9]+ extra track"
                    + " records from )[^\n]*",
                with: "$1«oculto»",
                options: .regularExpression)
            salida = salida.replacingOccurrences(
                of: "(mk8 cups: could not write )[^\n]*"
                    + "( \\(errno [0-9]+\\):[^\n]*"
                    + "| \\([^\n]*\\): the extra tracks'"
                    + " records of this run are not"
                    + " saved)",
                with: "$1«oculto»$2",
                options: .regularExpression)
        }
        // r274 (06-1): fs unmount ecoa el dir del
        // montaje (hle_fs.c); fs mount ya se tapa
        // (r264) y esta gemela dejaba la cola tras
        // «~» de un DM_SAVE/DM_ROMFS fijado a mano.
        if salida.contains("fs unmount ") {
            salida = salida.replacingOccurrences(
                of: "(fs unmount [^ \t\n]+ \\((?:save )?)"
                    + "[^\n]*(\\)(?=\n|$))",
                with: "$1«oculto»$2",
                options: .regularExpression)
        }
        return salida
    }

    private static func llamar(
        _ funcion: (UnsafeMutablePointer<CChar>?, Int) -> pn_motor_resultado_t
    ) -> Resultado {
        // r135 (05-9): sin poner a cero los 512; solo el
        // primer byte nace a cero (mensaje vacio si el motor
        // no escribe) y se inicializa hasta su NUL.
        var codigo = PN_MOTOR_OK
        let buffer = [CChar](unsafeUninitializedCapacity: 512) {
            puntero, inicializados in
            puntero[0] = 0
            codigo = funcion(puntero.baseAddress, puntero.count)
            var n = 0
            while n < puntero.count && puntero[n] != 0 { n += 1 }
            inicializados = min(n + 1, puntero.count)
        }
        let mensaje = textoDeBufferC(buffer)
        // Mensaje vacío al fallar = alerta vacía sin qué
        // hacer (p. ej. «Parar el juego»): motivo mínimo.
        return Resultado(
            codigo: codigo.rawValue,
            mensaje: mensaje.isEmpty
                && codigo.rawValue != PN_MOTOR_OK.rawValue
                ? "El motor no devolvió el motivo "
                  + "(código \(codigo.rawValue))."
                : mensaje)
    }
}

// Declaraciones C del motor enlazado (ver aplicarEnVivo). Van fuera
// del enum porque @_silgen_name declara funciones globales.
@_silgen_name("dm_gfx_ctl_env")
private func dm_gfx_ctl_env(_ clave: UnsafePointer<CChar>?,
                            _ valor: UnsafePointer<CChar>?)   // r264 (01-3): la definicion acepta NULL en ambos
@_silgen_name("dm_setting_live")
private func dm_setting_live(_ clave: UnsafePointer<CChar>?,   // r264 (01-3): idem la clave; el valor ya era opcional
                             _ valor: UnsafePointer<CChar>?) -> Bool
@_silgen_name("nxhost_fps_limit_set")
private func nxhost_fps_limit_set(_ fps: Int32)
@_silgen_name("nxhost_fps_hold60_set")
private func nxhost_fps_hold60_set(_ encendido: Int32)
@_silgen_name("nxhost_fps_decouple_set")
private func nxhost_fps_decouple_set(_ encendido: Int32)
@_silgen_name("dm_motion_sens")
private func dm_motion_sens(_ factor: Float)
@_silgen_name("mtl_present_count")
private func mtl_present_count() -> UInt64
@_silgen_name("dm_guest_frame")
private func dm_guest_frame() -> UInt64
@_silgen_name("pn_ft_read")
private func pn_ft_read(_ salidaMs: UnsafeMutablePointer<Float>?,
                        _ maximo: Int32) -> Int32

@_silgen_name("dm_focus_set")
private func dm_focus_set(_ estado: Int32)
@_silgen_name("dm_audio_suspend_for")
private func dm_audio_suspend_for(_ motivo: Int32,
                                  _ encendido: Int32)
@_silgen_name("guest_clock_freeze_for")
private func guest_clock_freeze_for(_ motivo: Int32, _ encendido: Int32)
@_silgen_name("dm_gfx_suspend")
private func dm_gfx_suspend(_ encendido: Int32)
@_silgen_name("dm_guest_suspend")
private func dm_guest_suspend(_ encendido: Int32)
@_silgen_name("crash_watch_hold")
private func crash_watch_hold(_ encendido: Int32)
@_silgen_name("peanuts_lifecycle")
private func peanuts_lifecycle(_ suspendido: Int32)
@_silgen_name("dm_movie_active")
private func dm_movie_active(_ activo: Int32)
@_silgen_name("dm_gamepad_active")
private func dm_gamepad_active()
@_silgen_name("dm_gamepad_inactive")
private func dm_gamepad_inactive()

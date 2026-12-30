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
        dm_focus_set(2); dm_focus_set(1)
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
                    + "Mobile Documents/[^ \\t\\r\\n]+",
                with: "«iCloud»", options: .regularExpression)
        }
        if salida.contains("Library/CloudStorage/")
            || salida.contains("Library/LiveFiles/") {
            salida = salida.replacingOccurrences(
                of: "(?:/private)?/var/mobile/Library/"
                    + "(?:CloudStorage|LiveFiles)/[^/ \t\r\n]+"
                    + "(?:/[^/ \t\r\n]+)?",
                with: "«archivos»", options: .regularExpression)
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
                      "DM_SW2_HOST", "DM_LAN_PEERS"]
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
private func dm_gfx_ctl_env(_ clave: UnsafePointer<CChar>,
                            _ valor: UnsafePointer<CChar>)
@_silgen_name("dm_setting_live")
private func dm_setting_live(_ clave: UnsafePointer<CChar>,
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

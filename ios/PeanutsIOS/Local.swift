import Foundation // r132 (06-4): FileManager abajo, no vía SwiftUI
import SwiftUI

// Peanuts Local, traducción de `local/*` del original 0.2.3: juego
// local inalámbrico en la misma Wi-Fi, crear/unirse a sala, salas
// cercanas por Bonjour con el registro del original, código de
// sala, IDs de jugador y pestaña Jugadores con expulsar
// (anfitrión). Sin interruptores inventados: el original no tiene
// reloj del anfitrión ni paquetes grandes que ajustar aquí. La
// compatibilidad se compara con el build real del pack
// (pack.tsv); sin pack construido se dice, no se finge. La red es
// real: el anuncio y la búsqueda van por DNS-SD y el transporte
// del juego por el módulo coop del motor;
// la sala del juego se abre desde su propio juego local, como en
// una consola. Peanuts Online está apagado también en
// Android: Nextendo cerró sus servidores.
// Anuncio Bonjour de la sala anfitriona, único para
// la sala preparada (LocalView) y la sala ready que
// se abre dentro del juego (EnJuegoRealView, r79):
// mismo TXT, build, huella y nombre; cuenta/puerto
// los dice la sala del motor si ya existe. false si
// el TXT no codifica (title ID no hex16 o sin
// nombre): quien llama decide el aviso/limpieza.
enum AnuncioSalaLocal {
    @MainActor
    static func anunciar(tienda: Tienda,
                         juego: JuegoBiblioteca,
                         sala: LocalRed.SalaMotor?) -> Bool {
        let build = LocalRed.buildDelPack(
            juegoID: juego.id)?.lowercased()
        let huella = LocalRed.huellaActual(
            juegoID: juego.id,
            mods: tienda.superficie.mods,
            trucos: tienda.superficie.trucos,
            trucosActivados: tienda.ajustesDeJuego(
                id: juego.id)?.wrappedValue
                .trucosActivados ?? false,
            build: build)
        guard let txt = LocalRed.codificarTXT(
            titleID: juego.id, build: build,
            versionVisible: juego.versionDetectada,
            mods: huella,
            apodo: tienda.superficie.usuarioActivo(
                paraJuego: juego.id)?.nombre
                ?? "Jugador 1",
            cuenta: sala?.cuenta ?? 0,
            maximo: sala?.maximo ?? 0,
            puerto: sala?.puerto ?? 0) else {
            return false
        }
        RedLocalBonjour.compartida.anunciar(
            txt: txt,
            puerto: sala?.puerto
                ?? LocalRed.puertoPorDefecto)
        return true
    }
}

/// Pantalla Peanuts Local de un juego.
struct LocalView: View {
    @EnvironmentObject var tienda: Tienda
    private var tema: TemaPeanuts {
        TemaPeanuts.efectivo(tienda.ajustes)
    }
    @Environment(\.scenePhase) private var faseEscena
    @Environment(\.dynamicTypeSize)
    private var tamanoTexto // r264-07.4
    var juegoID: String? = nil
    @ObservedObject private var red = RedLocalBonjour.compartida
    @State private var aviso: String?
    @State private var nombreBorrador = ""
    @State private var salaMotor: LocalRed.SalaMotor?
    /// Foco VoiceOver de Local (r268-07.2): crear,
    /// cerrar y salir sustituyen el botón tocado por
    /// otro (o lo quitan) y buscar lo apaga con el
    /// «Buscando…» arriba; sin traspaso el foco caía
    /// al principio en cada cambio de estado.
    @AccessibilityFocusState
    private var focoVozLocal: String?

    private var juego: JuegoBiblioteca? {
        guard let juegoID else { return nil }
        return tienda.biblioteca.first { $0.id == juegoID }
    }

    /// DM_COOP manual no-«auto» en el arranque de
    /// este juego: cancela el ready (r79), también
    /// en esta pantalla si se abre desde el menú.
    private var coopCancela: Bool {
        juegoID != nil
            && ArranqueJuego.juegoEnMarchaID == juegoID
            && ArranqueJuego.coopManualCancelaLocal
    }

    /// Puerta exacta (r79): imports nn::ldn y fila
    /// local_play != "0" (LocalRed.ofreceLocal);
    /// aunque una hoja o enlace viejo abra esta
    /// pantalla, sin oferta no se crea ni se une a
    /// sala alguna.
    private var ofrecido: Bool {
        guard let juego, let juegoID, !coopCancela
        else { return false }
        return LocalRed.ofreceLocal(
            juegoID: juegoID,
            localPlay: juego.catalogo.localPlay)
    }

    private var nombreJugador: String {
        tienda.superficie.usuarioActivo(paraJuego: juegoID)?.nombre
            ?? "Jugador 1"
    }

    /// Renombrar al usuario activo (el «Cambiar» de Tu nombre
    /// del original): borrador confirmado al salir o con
    /// Intro, limpio (32 bytes), ni vacío ni duplicado, como
    /// en Usuarios. Antes escribía cada tecla tal cual en su
    /// ficha: vacío, duplicado o larguísimo quedaba guardado.
    /// Al salir, el aviso va al global de la app: el de esta
    /// pantalla se iba con ella y el nombre rechazado
    /// (vacío o duplicado) volvía en silencio al anterior.
    /// true si el nombre en pantalla es ya el guardado;
    /// false si el borrador se rechazó (vacío o duplicado)
    /// y el aviso ya lo dice.
    @discardableResult
    private func confirmarNombreJugador(
        alSalir: Bool = false,
        juegoDestino: String?? = nil) -> Bool {
        let destino = juegoDestino ?? juegoID
        guard let activo = tienda.superficie
            .usuarioActivo(paraJuego: destino),
              let i = tienda.superficie.usuarios
                .firstIndex(where: { $0.id == activo.id })
        else { return true }
        let limpio = Usuario.nombreLimpio(nombreBorrador)
        guard limpio != activo.nombre else {
            nombreBorrador = activo.nombre
            return true
        }
        guard !limpio.isEmpty else {
            let texto = "El nombre no puede quedar vacío: se queda "
                + "«\(activo.nombre)»."
            if alSalir { tienda.aviso = texto } else { aviso = texto }
            nombreBorrador = activo.nombre
            return false
        }
        guard !tienda.superficie.nombreUsuarioEnUso(
            limpio, excepto: activo.id) else {
            let texto = "Ya hay un usuario llamado «\(limpio)»: se "
                + "queda «\(activo.nombre)»."
            if alSalir { tienda.aviso = texto } else { aviso = texto }
            nombreBorrador = activo.nombre
            return false
        }
        tienda.superficie.usuarios[i].nombre = limpio
        nombreBorrador = limpio
        // También con la sala ya abierta en el motor: al
        // arrancar armado, salaPreparada se limpia y el
        // anuncio vivo se quedaba con el nombre viejo.
        if destino == juegoID,
           (tienda.superficie.local.salaPreparada
                || red.anunciando), salaEsDeEsteJuego {
            anunciar()
        }
        return true
    }

    /// La sala preparada es global, pero su anuncio es de
    /// un juego: solo se reanuncia desde la página de ese
    /// juego (armado vigente para él) o con la sala del
    /// motor ya abierta en este proceso (el armado ya se
    /// consumió al arrancar). Sin esto, abrir Local de
    /// otro juego —o reabrir la app con el armado caducado—
    /// reanunciaba la sala con el title ID de esa página
    /// y nadie armaba el arranque que la abre.
    /// Otro juego en marcha en este proceso: su sala del
    /// motor no es la de esta página. Sin esto, abrir
    /// Local de B con A de anfitrión reanunciaba B con la
    /// cuenta/puerto de A, le pasaba los anfitriones de B
    /// al nodo de A y expulsaba jugadores de A desde B.
    private var otroJuegoEnMarcha: Bool {
        guard let enMarcha = ArranqueJuego.juegoEnMarchaID
        else { return false }
        return enMarcha != juegoID
    }

    private var salaEsDeEsteJuego: Bool {
        guard let juegoID, !otroJuegoEnMarcha else { return false }
        return LocalRed.anfitrionArmado(titleID: juegoID)
            || LocalRed.salaDelMotor()?.rol == "host"
    }

    /// Sala preparada DE ESTE juego (r80): el estado
    /// es global y esta página pintaba como propia
    /// la sala armada de otro juego («arma solo el
    /// próximo arranque de este juego», sin botón
    /// Crear). Armado vigente de este título, o
    /// ninguno vigente (propia caducada).
    private var salaPreparadaDeEsteJuego: Bool {
        guard let juegoID else { return false }
        return tienda.superficie.local.salaPreparada
            && (LocalRed.anfitrionArmado(titleID: juegoID)
                || !LocalRed.hayAnfitrionArmado())
    }

    /// Unión armada DE ESTE juego (r80): la ajena
    /// vigente se pintaba como de esta página y
    /// «Salir» limpiaba el estado global ajeno.
    private var unionDeEsteJuego: Bool {
        guard let juegoID,
              tienda.superficie.local.rol == "unirse",
              !tienda.superficie.local.endpointUnion.isEmpty
        else { return false }
        return LocalRed.unionArmada(titleID: juegoID)?.texto
            == tienda.superficie.local.endpointUnion
    }

    /// El anuncio compartido es la sala anfitriona
    /// en marcha que el vigilante anunció (r79/r80):
    /// cerrar/salir/unirse desde aquí no lo para,
    /// porque el vigilante trata cada episodio una
    /// vez y no lo resucitaría; lo para él al
    /// cerrarse la sala del juego.
    private var anuncioEsSalaEnMarcha: Bool {
        guard let enMarcha = ArranqueJuego.juegoEnMarchaID,
              !ArranqueJuego.coopManualCancelaLocal,
              let sala = LocalRed.salaDelMotor(),
              sala.rol == "host",
              sala.fase != "closed", sala.fase != "left"
        else { return false }
        if ArranqueJuego.coopManual?
            .hasPrefix("auto") == true { return true }
        guard let juego = tienda.biblioteca.first(
            where: { $0.id == enMarcha }) else {
            return false
        }
        return LocalRed.ofreceLocal(
            juegoID: enMarcha,
            localPlay: juego.catalogo.localPlay)
    }

    private func pararAnuncioSiNoEsSalaEnMarcha() {
        if !anuncioEsSalaEnMarcha { red.pararAnuncio() }
    }

    private func notaSala(_ texto: String) -> some View {
        Text(texto).font(.caption).foregroundStyle(tema.texto2) // r264-07.1
    }

    private func huella(build: String?) -> String {
        guard let juegoID else { return LocalRed.sinMods }
        return LocalRed.huellaActual(
            juegoID: juegoID,
            mods: tienda.superficie.mods,
            trucos: tienda.superficie.trucos,
            trucosActivados: tienda.ajustesDeJuego(id: juegoID)?
                .wrappedValue.trucosActivados ?? false,
            build: build)
    }

    private var huella: String { huella(build: buildReal) }

    /// Build principal real del pack construido (pack.tsv, fila
    /// build main=<id>); nil si el juego aún no está construido.
    private var buildReal: String? {
        // El mismo build cacheado que la huella (primera
        // fila build/mod_build de pack.tsv, como
        // RoomCompat.mainBuild): leer pack.tsv entero en
        // cada render congelaba la pantalla con un
        // pack.tsv grande en Documents.
        guard let juegoID else { return nil }
        return LocalRed.buildDelPack(juegoID: juegoID)?.lowercased()
    }

    /// Construido de verdad: pack con su main.patched.bin y build.
    private func construidoReal(build: String?) -> Bool {
        guard let juegoID, build != nil,
              let pack = RutasJuego.pack(titleID: juegoID) else {
            return false
        }
        return FileManager.default.fileExists(
            atPath: pack.appendingPathComponent("main.patched.bin").path)
    }

    private var codigoPropio: String? {
        guard let ip = LocalRed.ipLocal() else { return nil }
        // Con la sala ya abierta manda su puerto real,
        // como PlayersTab.roomCode del original: el
        // módulo coop escucha en 47600 o en uno que el
        // sistema elige si ese está ocupado, y el TXT
        // ya anuncia el real; el código con el de por
        // defecto mandaba a quien lo tecleaba a un
        // puerto donde no escucha nadie (o escucha
        // otro) (r100). Sin sala abierta es el código
        // anticipado de PlayTogether, con 47600; sala
        // abierta sin puerto válido no enseña código,
        // como allí (port < 1, sin tarjeta).
        if let salaMotor, !otroJuegoEnMarcha,
           salaMotor.rol == "host",
           salaMotor.fase == "open"
               || salaMotor.fase == "joined" {
            guard (1...65535).contains(salaMotor.puerto)
            else { return nil }
            return LocalRed.codigoSala(ip: ip,
                                       puerto: salaMotor.puerto)
        }
        return LocalRed.codigoSala(ip: ip,
                                   puerto: LocalRed.puertoPorDefecto)
    }

    var body: some View {
        // Una vez por render, no por fila: la huella enumera
        // el romfs escenificado y el build lee pack.tsv
        // (antes se leía cuatro veces por render: huella,
        // build, construido y otra vez dentro del Form).
        // ofrecido y juego una vez (r93): la puerta
        // se preguntaba siete veces por render y
        // cada vez escaneaba la biblioteca, hacía
        // stat del main del pack y tomaba el cerrojo
        // de la caché de ofreceLocal.
        let juegoActual = juego
        // Sin reescanear la biblioteca (r94):
        // ofrecido volvía a buscar el juego que
        // juegoActual ya trae.
        let ofrecidoActual = juegoActual != nil
            && juegoID != nil && !coopCancela
            && LocalRed.ofreceLocal(
                juegoID: juegoID ?? "",
                localPlay: juegoActual?.catalogo
                    .localPlay ?? "0")
        let nombreActual = nombreJugador
        let buildActual = ofrecidoActual ? buildReal : nil
        let huellaActual = ofrecidoActual
            ? huella(build: buildActual) : LocalRed.sinMods
        let construidoActual = ofrecidoActual
            && construidoReal(build: buildActual)
        let codigoActual = ofrecidoActual ? codigoPropio : nil
        let preparadaEste = ofrecidoActual
            && salaPreparadaDeEsteJuego
        let unionEste = ofrecidoActual && unionDeEsteJuego
        let estadoLocal = juegoActual.map {
            LocalRed.estadoLocal(
                localPlay: $0.catalogo.localPlay)
        }
        // Invariantes de compatibilidad una vez
        // por render (r94), no por sala.
        let contextoCompatibilidad = juegoID.map {
            LocalRed.ContextoCompatibilidad(
                titleID: $0, build: buildActual,
                mods: huellaActual)
        }
        return Form {
            if ofrecidoActual {
            Section("Peanuts Local") {
                if let juego = juegoActual {
                    LabeledContent("Juego", value: juego.catalogo.nombre)
                    // Chip del original (Tested / Not
                    // tested yet) y las palabras del
                    // juego en los pasos (r78).
                    LabeledContent(
                        "Estado",
                        value: estadoLocal?.probado == true
                            ? "Probado" : "Aún sin probar")
                    if let palabras = estadoLocal?.palabras {
                        Text("En \(palabras[0]), abre \(palabras[1]) "
                             + "para crear o buscar una sala; tu "
                             + "nombre se ve en «\(palabras[2])».")
                            .font(.caption)
                            .foregroundStyle(tema.texto2) // r264-07.1
                    }
                }
                // Tu nombre es el de la sala («Sala de …»): es
                // el nombre del usuario activo, como el apodo
                // del original (LocalStart.nickname). Cambiarlo
                // aquí renombra ese usuario.
                // En columna en tamaños
                // accesibles (r264-07.4): la
                // etiqueta y el campo de 180
                // se aplastaban; y la etiqueta
                // era una parada duplicada del
                // campo, que ya se llama igual.
                let disposicionNombre =
                    tamanoTexto.isAccessibilitySize
                    ? AnyLayout(VStackLayout(
                        alignment: .leading,
                        spacing: 8))
                    : AnyLayout(HStackLayout())
                disposicionNombre {
                    Text("Tu nombre")
                        .accessibilityHidden(true)
                    if !tamanoTexto.isAccessibilitySize {
                        Spacer()
                    }
                    TextField("Tu nombre", text: $nombreBorrador)
                        .autocorrectionDisabled()
                        // Renombrar usuario: CAP_WORDS, como
                        // el nameDialog del original (r58).
                        .textInputAutocapitalization(.words)
                        .multilineTextAlignment(
                            tamanoTexto.isAccessibilitySize
                            ? .leading : .trailing)
                        .frame(maxWidth:
                            tamanoTexto.isAccessibilitySize
                            ? .infinity : 180)
                        .onSubmit { confirmarNombreJugador() }
                        .onChange(of: nombreBorrador) { _, nuevo in
                            // Tope por prefijo (r246-07.2),
                            // como los demás campos: contar
                            // entero un pegado de megas
                            // antes de acotarlo a 256.
                            if nuevo.utf8.prefix(257).count > 256 {
                                nombreBorrador = textoAcotado(
                                    nuevo, maximo: 256)
                            }
                        }
                }
                LabeledContent("Sala", value: "Sala de \(nombreActual)")
                if let codigoActual {
                    LabeledContent("Tu código de sala", value: codigoActual)
                        .textSelection(.enabled)
                }
                if juegoID != nil {
                    if let buildActual {
                        LabeledContent("Build de tu copia",
                                       value: buildActual)
                            .textSelection(.enabled)
                    } else {
                        Text("Este juego aún no está construido: la sala "
                             + "se anuncia sin build y la compatibilidad "
                             + "con las salas cercanas dirá «Construye el "
                             + "juego primero», porque sin pack no hay "
                             + "versión de código que comparar.")
                            .font(.caption).foregroundStyle(tema.texto2) // r264-07.1
                    }
                }
                Text("Misma Wi-Fi, sin cuenta y sin salir de tu red local. "
                     + "Cada uno juega en su dispositivo con su copia; "
                     + "solo viaja el tráfico local del juego.")
                    .font(.caption).foregroundStyle(tema.texto2) // r264-07.1
            }
            Section("Crear una sala") {
                // Sin nombre de sala ni máximo que ajustar: el
                // original no los tiene. La sala lleva tu
                // nombre, caben hasta 8 y el máximo real lo
                // dice la sala del juego al abrirla.
                LabeledContent("Jugadores", value: "Hasta 8")
                notaSala("Los demás necesitan la misma versión del juego y los mismos mods.")
                if preparadaEste {
                    Label(red.anunciando
                          ? "Sala anunciada en tu Wi-Fi"
                          : "Anunciando la sala…",
                          systemImage: "wifi")
                    Text("Abre el juego y crea la sala en su juego local "
                         + "inalámbrico; los demás la verán en su lista. "
                         + "La sala arma solo el próximo arranque de "
                         + "este juego y caduca a los 2 minutos. "
                         + "Mantén la pantalla encendida: si tu juego se "
                         + "para, la sala se cierra para todos.")
                        .font(.caption).foregroundStyle(tema.texto2) // r264-07.1
                    Button("Cerrar la sala", role: .destructive) {
                        tienda.superficie.local.salaPreparada = false
                        if let juegoID {
                            LocalRed
                                .limpiarAnfitrionArmado(
                                    titleID: juegoID)
                        }
                        pararAnuncioSiNoEsSalaEnMarcha()
                        // Vuelve «Crear sala» (r268-07.2).
                        focoVozLocal = "crear-sala"
                    }
                    .accessibilityFocused(
                        $focoVozLocal,
                        equals: "cerrar-sala")
                } else {
                    Button("Crear sala") { crearSala() }
                        .accessibilityFocused(
                            $focoVozLocal,
                            equals: "crear-sala") // r268-07.2
                }
            }
            Section("Salas cercanas") {
                if red.salas.isEmpty {
                    Text(red.buscando
                         ? "Buscando salas en esta Wi-Fi…"
                         : "Sin salas en esta Wi-Fi todavía. Comprueba que "
                           + "todos estáis en la misma Wi-Fi; algunas redes "
                           + "de invitados separan los dispositivos.")
                        .foregroundStyle(tema.texto2) // r264-07.1
                        // Destino del foco buscando
                        // (r268-07.2): el botón se apaga
                        // y este texto dice que busca.
                        .accessibilityFocused(
                            $focoVozLocal,
                            equals: "buscando-salas")
                }
                // Hoja del tema una vez
                // (r159-07.10): cada fila de
                // sala releía el tema entero
                // para pintar su compatibilidad.
                let hojaTema = tema.hoja
                ForEach(red.salas) { sala in
                    filaSala(sala, huella: huellaActual,
                             build: buildActual,
                             construido: construidoActual,
                             contexto: contextoCompatibilidad,
                             hojaTema: hojaTema)
                }
                Button(red.buscando ? "Buscando…" : "Buscar salas en esta Wi-Fi") {
                    red.buscar()
                }
                .disabled(red.buscando)
                .accessibilityFocused(
                    $focoVozLocal,
                    equals: "buscar-salas") // r268-07.2
                if let error = red.error {
                    Text(error).font(.caption).foregroundStyle(TemaPeanuts.aviso)
                }
            }
            Section("Unirse con código o dirección") {
                TextField("Código de sala o dirección",
                          text: $tienda.superficie.local.codigoUnion)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.characters)
                    // Monoespaciada e Intro = unirse, como el
                    // campo del original (Typeface.MONOSPACE
                    // e IME_ACTION_GO): aquí Intro no hacía
                    // nada y había que buscar el botón (r59).
                    .font(.body.monospaced())
                    .submitLabel(.go)
                    .onSubmit { unirseConCodigo() }
                    .onChange(of: tienda.superficie.local.codigoUnion) {
                        _, nuevo in
                        // Tope por prefijo (r246-07.2),
                        // como el nombre de arriba.
                        if nuevo.utf8.prefix(65).count > 64 {
                            tienda.superficie.local.codigoUnion =
                                textoAcotado(nuevo, maximo: 64)
                        }
                    }
                Button("Unirse") { unirseConCodigo() }
                    .accessibilityFocused(
                        $focoVozLocal,
                        equals: "unirse-sala") // r268-07.2
                if unionEste {
                    LabeledContent("Unión armada a",
                                   value: tienda.superficie.local.endpointUnion)
                        .textSelection(.enabled)
                    Text("Abre el juego y entra en su juego local: la sala "
                         + "aparece en su lista en cuanto el anfitrión la "
                         + "cree dentro del juego. La unión arma solo el "
                         + "próximo arranque de este juego y caduca a "
                         + "los 2 minutos; al arrancar se consume y el "
                         + "siguiente arranque ya es normal.")
                        .font(.caption).foregroundStyle(tema.texto2) // r264-07.1
                    Button("Salir de la sala", role: .destructive) {
                        salirDeLaSala()
                        // Este botón desaparece
                        // (r268-07.2): el foco va a
                        // «Unirse», que queda arriba. Si
                        // salir se rechazó con aviso, el
                        // botón sigue y el foco vuelve
                        // igual a «Unirse» tras el aviso.
                        focoVozLocal = "unirse-sala"
                    }
                }
            }
            Section("Jugadores") {
                if let salaMotor, !salaMotor.nodos.isEmpty {
                    ForEach(salaMotor.nodos) { nodo in
                        HStack {
                            Label(nodo.nombre.isEmpty
                                  ? "Jugador \(nodo.indice)" : nodo.nombre,
                                  systemImage: nodo.indice == 0
                                      ? "crown" : "person")
                            // Anfitrión solo por la
                            // corona (r264-07.3):
                            // VoiceOver no lo decía,
                            // y «Este dispositivo»
                            // era otra parada suelta.
                            .accessibilityValue(
                                [nodo.indice == 0
                                    ? "Anfitrión" : nil,
                                 nodo.indice
                                    == salaMotor.propio
                                    ? "Este dispositivo"
                                    : nil]
                                    .compactMap { $0 }
                                    .joined(
                                        separator: ". "))
                            Spacer()
                            if nodo.indice == salaMotor.propio {
                                Text("Este dispositivo").font(.caption)
                                    .foregroundStyle(tema.texto2) // r264-07.1
                                    .accessibilityHidden(true) // r264-07.3: va en el valor
                            } else if salaMotor.rol == "host" {
                                Button("Expulsar", role: .destructive) {
                                    expulsar(nodo)
                                }
                                // Con el jugador
                                // (r264-07.3): en el
                                // rotor todos los
                                // «Expulsar» eran
                                // iguales.
                                .accessibilityLabel(
                                    "Expulsar a "
                                    + (nodo.nombre.isEmpty
                                        ? "Jugador \(nodo.indice)"
                                        : nodo.nombre))
                                .font(.caption)
                                // Objetivo 44 pt (r91): en
                                // el HStack de la fila.
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                        }
                    }
                    Text("\(salaMotor.cuenta) de \(salaMotor.maximo) en la "
                         + "sala. Expulsar es del anfitrión; quien sale "
                         + "puede volver a unirse.")
                        .font(.caption).foregroundStyle(tema.texto2) // r264-07.1
                } else if preparadaEste {
                    Label("\(nombreActual) (anfitrión)",
                          systemImage: "crown")
                    Text("Todavía solo estás tú. Los jugadores aparecen "
                         + "cuando entren en la sala del juego.")
                        .font(.caption).foregroundStyle(tema.texto2) // r264-07.1
                } else {
                    Text("Sin sala.").foregroundStyle(tema.texto2) // r264-07.1
                }
                Button("Actualizar jugadores") {
                    salaMotor = otroJuegoEnMarcha
                        ? nil : LocalRed.salaDelMotor()
                }
                .accessibilityFocused(
                    $focoVozLocal,
                    equals: "actualizar-jugadores") // r268-07.2
            }
            Section("Peanuts Online") {
                LabeledContent("Estado", value: "Apagado")
                Text("Apagado también en Android: Nextendo cerró sus "
                     + "servidores. Local no depende de eso.")
                    .font(.caption).foregroundStyle(tema.texto2) // r264-07.1
            }
            } else {
                Section("Peanuts Local") {
                    Text(coopCancela
                         ? "Peanuts Local está cancelado en este "
                           + "arranque por tu línea DM_COOP manual: "
                           + "quita esa línea o ponla en «auto» y "
                           + "vuelve a abrir el juego."
                         : "Este juego no ofrece Peanuts Local: su "
                           + "perfil no trae juego local inalámbrico "
                           + "para crear o unirse a una sala.")
                        .foregroundStyle(tema.texto2) // r264-07.1
                }
            }
        }.temaFormulario()
        // Desplazar pliega el teclado (r91): este Form
        // tiene campos y no lo hacía.
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Peanuts Local")
        .onAppear {
            nombreBorrador = nombreJugador
            // Sin oferta no se busca ni se reanuncia
            // nada al abrir la pantalla (r78).
            guard ofrecido else { return }
            asegurarIDJugador()
            comprobarUnionArmada()
            salaMotor = otroJuegoEnMarcha ? nil : LocalRed.salaDelMotor()
            red.buscar()
            // El anuncio vive en la red compartida y sigue
            // al salir de esta pantalla; pero si la app se
            // reabrió con salaPreparada guardada, o el
            // anuncio falló, aquí se reanuncia: sin esto,
            // «Anunciando la sala…» era para siempre y nadie
            // veía la sala.
            if tienda.superficie.local.salaPreparada,
               !red.anunciando, salaEsDeEsteJuego {
                anunciar()
            } else if !red.anunciando, !otroJuegoEnMarcha,
                      LocalRed.salaDelMotor()?.rol == "host" {
                // Sala abierta en el motor y anuncio caído
                // (salaPreparada ya se limpió al arrancar):
                // se reanuncia la de verdad, con su cuenta
                // y puerto, en vez de dejarla invisible.
                anunciar()
            } else if tienda.superficie.local.salaPreparada,
                      !salaEsDeEsteJuego,
                      !LocalRed.hayAnfitrionArmado() {
                // Sala preparada guardada sin armado vigente
                // de ningún juego ni sala del motor abierta
                // (app reabierta o armado caducado): no se
                // reanuncia una sala que ningún arranque va
                // a abrir; se limpia y se crea de nuevo.
                tienda.superficie.local.salaPreparada = false
                pararAnuncioSiNoEsSalaEnMarcha()
            }
        }
        .onDisappear {
            confirmarNombreJugador(alSalir: true)
            red.pararBusqueda()
        }
        .onChange(of: faseEscena) { _, nueva in
            // Al segundo plano el borrador se confirma y el
            // estado se escribe ya: si el sistema mata la
            // app ahí (onDisappear no llega), el nombre
            // editado se perdía en silencio. El guardado
            // inmediato va después de confirmar, porque el
            // de la raíz puede correr antes que este.
            if nueva == .background {
                confirmarNombreJugador(alSalir: true)
                tienda.guardarEstadoAhora()
            }
        }
        .onChange(of: juegoID) { antes, _ in
            // Confirmar antes de resembrar (r67).
            confirmarNombreJugador(alSalir: true,
                                   juegoDestino: .some(antes))
            // Vista reusada con otro juego: el borrador
            // era del usuario activo anterior y al salir
            // renombraba al de este; la sala del motor
            // y el aviso también eran de la otra
            // página (r66).
            nombreBorrador = nombreJugador
            salaMotor = otroJuegoEnMarcha
                ? nil : LocalRed.salaDelMotor()
            aviso = nil
        }
        // El error de búsqueda en línea, anunciado:
        // sin esto, con VoiceOver «Buscar salas»
        // terminaba en silencio si fallaba (r88).
        .onChange(of: red.error) { _, nuevo in
            if let nuevo {
                AccessibilityNotification
                    .Announcement(nuevo).post()
            }
        }
        // Ida y vuelta del foco al buscar
        // (r268-07.2), como kits en Ajustes
        // (r240-08.1): solo si seguía en el botón
        // apagado o en el «Buscando…».
        .onChange(of: red.buscando) { _, buscando in
            // El texto «Buscando…» solo existe sin
            // salas; con salas el foco se queda en
            // el botón apagado, que ya lo dice.
            if buscando, red.salas.isEmpty,
               focoVozLocal == "buscar-salas" {
                focoVozLocal = "buscando-salas"
            } else if !buscando,
                      focoVozLocal == "buscando-salas" {
                focoVozLocal = "buscar-salas"
            }
        }
        .onChange(of: red.salas) { _, salas in
            // Aparecen salas y el texto «Buscando…»
            // enfocado desaparece (r268-07.2).
            if !salas.isEmpty,
               focoVozLocal == "buscando-salas" {
                focoVozLocal = "buscar-salas"
            }
            // Las salas encontradas van al nodo coop del motor para
            // que el juego las vea al buscar; sin nodo aún, se
            // reenvían al volver a esta pantalla.
            pasarAnfitrionesActuales(salas)
        }
        .alert("Peanuts Local", isPresented: Binding(
                    get: { aviso != nil }, set: { if !$0 { aviso = nil } })) {
            Button("Vale", role: .cancel) {}
        } message: { Text(aviso ?? "") }
    }

    /// DM_UID de este dispositivo: 32 hex propios, nunca el fijo del
    /// primer usuario (dos dispositivos serían un jugador).
    private func asegurarIDJugador() {
        if !LocalRed.idJugadorValido(tienda.superficie.local.idJugador) {
            tienda.superficie.local.idJugador = LocalRed.idJugadorNuevo()
        }
    }

    private func crearSala() {
        guard ofrecido else {
            aviso = "Este juego no ofrece Peanuts Local."
            return
        }
        guard juegoID != nil else {
            aviso = "Abre Peanuts Local desde un juego: la sala es de "
                + "ese juego, con su versión y sus mods."
            return
        }
        // El nombre de la sala es el del campo: sin
        // confirmar el borrador, crear la sala anunciaba
        // el nombre de antes mientras el campo enseñaba
        // el nuevo (y un borrador rechazado se perdía
        // bajo el aviso de sala creada).
        guard !otroJuegoEnMarcha else {
            aviso = "Hay otro juego en marcha en este proceso: "
                + "su sala es la que se anuncia. Cierra ese "
                + "juego o crea la sala desde su página."
            return
        }
        guard confirmarNombreJugador() else { return }
        asegurarIDJugador()
        if let juegoID { LocalRed.limpiarUnionArmada(titleID: juegoID) }
        tienda.superficie.local.rol = "anfitrion"
        tienda.superficie.local.endpointUnion = ""
        tienda.superficie.local.salaPreparada = true
        if let juegoID {
            // Una sola sala: el armado de otro juego no
            // sigue vivo para abrir su sala al arrancar
            // mientras el anuncio ya es de este.
            LocalRed.limpiarAnfitrionArmado()
            LocalRed.armarAnfitrion(titleID: juegoID)
        }
        anunciar()
        // «Crear sala» se cambia por «Cerrar la sala»
        // (r268-07.2), solo si el foco seguía ahí.
        if focoVozLocal == "crear-sala" {
            focoVozLocal = "cerrar-sala"
        }
    }

    /// Anuncio Bonjour con el TXT del original; cuenta y puerto los
    /// dice la sala del motor cuando el juego la abre.
    private func anunciar() {
        guard ofrecido, let juegoID, !otroJuegoEnMarcha else { return }
        // Solo la sala anfitriona dice cuenta/puerto: con
        // este juego en marcha como estación, anunciar con
        // su cuenta/puerto enseñaba una sala abierta que
        // no era la de este anfitrión.
        let sala = LocalRed.salaDelMotor()
            .flatMap { $0.rol == "host" ? $0 : nil }
        guard let juego,
              AnuncioSalaLocal.anunciar(
                tienda: tienda, juego: juego, sala: sala)
        else {
            aviso = "La sala no se pudo anunciar: falta el nombre del "
                + "jugador o el juego no es válido."
            tienda.superficie.local.salaPreparada = false
            LocalRed.limpiarAnfitrionArmado(titleID: juegoID)
            // Sin TXT válido no queda anuncio anterior
            // vivo, salvo la sala en marcha (r80).
            pararAnuncioSiNoEsSalaEnMarcha()
            return
        }
    }

    private func filaSala(
        _ sala: LocalRed.SalaAnunciada,
        huella: String, build: String?,
        construido: Bool,
        contexto: LocalRed.ContextoCompatibilidad?,
        hojaTema: Color
    ) -> some View {
        let compatibilidad = contexto.map {
            LocalRed.compatibilidad(
                sala: sala, contexto: $0,
                construido: construido)
        }
        return Button {
            unirse(a: sala, huella: huella, build: build,
                   construido: construido)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(sala.nombre.hasPrefix("Sala de ")
                         ? sala.nombre : "Sala de \(sala.nombre)")
                        .foregroundStyle(tema.texto) // r264-07.1
                    Text(detalleSala(sala)).font(.caption)
                        .foregroundStyle(tema.texto2) // r264-07.1
                }
                Spacer()
                if let compatibilidad {
                    Text(sala.abierta ? compatibilidad.texto
                         : "Sala aún no abierta")
                        .font(.caption)
                        .foregroundStyle(compatibilidad == .bien
                                         ? hojaTema : tema.texto2) // r264-07.1
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func detalleSala(_ sala: LocalRed.SalaAnunciada) -> String {
        var partes: [String] = []
        if let version = sala.versionVisible {
            partes.append("versión \(version)")
        }
        if sala.abierta {
            partes.append("\(sala.cuenta)/\(sala.maximo) jugadores")
        }
        if !sala.direccion.isEmpty { partes.append(sala.direccion) }
        return partes.joined(separator: " · ")
    }

    private func unirse(a sala: LocalRed.SalaAnunciada,
                        huella: String, build: String?,
                        construido: Bool) {
        guard ofrecido else {
            aviso = "Este juego no ofrece Peanuts Local."
            return
        }
        guard let juegoID else {
            aviso = "Abre Peanuts Local desde un juego: la unión es "
                + "para ese juego, con su versión y sus mods."
            return
        }
        // Incompatible no se arma: el motivo es el de la fila
        // (otro juego, otra versión, otros mods, llena, sin
        // construir o protocolo más nuevo).
        let compatibilidad = LocalRed.compatibilidad(
            sala: sala, titleID: juegoID, build: build,
            mods: huella, construido: construido)
        guard compatibilidad == .bien else {
            aviso = "No te puedes unir a la sala de \(sala.nombre): "
                + "\(compatibilidad.texto). No se ha armado ninguna "
                + "unión."
            return
        }
        // Como crearSala: armar la unión para el próximo
        // arranque y parar el anuncio con otro juego en
        // marcha mataba el anuncio de su sala y dejaba el
        // estado global (rol/endpoint) de este juego.
        guard !otroJuegoEnMarcha else {
            aviso = "Hay otro juego en marcha en este proceso: "
                + "no se ha armado ninguna unión. Únete desde "
                + "la página de ese juego o ciérralo primero."
            return
        }
        guard !sala.direccion.isEmpty,
              let endpoint = LocalRed.endpointDeDireccion(
                  "\(sala.direccion):\(sala.puerto)"),
              LocalRed.esLAN(endpoint.ip) else {
            aviso = "Esa sala aún no se ha resuelto en esta Wi-Fi "
                + "o anuncia una dirección fuera de tu red "
                + "local. Espera un momento o usa su código."
            return
        }
        guard confirmarNombreJugador() else { return }
        armarUnion(endpoint)
        aviso = sala.abierta
            ? "Unión armada a la sala de \(sala.nombre) para el "
              + "próximo arranque de este juego (caduca a los "
              + "2 minutos). Abre el juego y entra en su juego local."
            : "La sala de \(sala.nombre) aún no está abierta en el "
              + "juego; la unión queda armada 2 minutos para el "
              + "próximo arranque y aparecerá en cuanto la cree."
    }

    private func unirseConCodigo() {
        guard ofrecido else {
            aviso = "Este juego no ofrece Peanuts Local."
            return
        }
        guard juegoID != nil else {
            aviso = "Abre Peanuts Local desde un juego: la unión es "
                + "para ese juego, con su versión y sus mods."
            return
        }
        guard !otroJuegoEnMarcha else {
            aviso = "Hay otro juego en marcha en este proceso: "
                + "no se ha armado ninguna unión. Únete desde "
                + "la página de ese juego o ciérralo primero."
            return
        }
        guard let endpoint = LocalRed.endpoint(
            deCodigoOTexto: tienda.superficie.local.codigoUnion) else {
            aviso = "Eso no es un código de sala ni una dirección. El "
                + "código te lo dice el anfitrión en su pantalla."
            return
        }
        guard confirmarNombreJugador() else { return }
        armarUnion(endpoint)
        aviso = "Unión armada a \(endpoint.texto) para el próximo "
            + "arranque de este juego (caduca a los 2 minutos; con "
            + "código no se puede comprobar la versión ni los mods "
            + "del anfitrión antes de arrancar). Si no responde, "
            + "comprueba que estáis en la misma Wi-Fi o usa el punto "
            + "de acceso de un teléfono."
    }

    /// Sale de la sala unida: limpia el endpoint y el rol guardados
    /// (AjustesLocal los persiste; sin esto la unión duraba para
    /// siempre y cada arranque entraba armado como estación). El
    /// código escrito se conserva por si quieres volver a unirte.
    private func salirDeLaSala() {
        // El endpoint es global: salir desde la página de
        // otro juego (o la pestaña) con uno en marcha
        // limpiaba su unión/anuncio, no el de esta página
        // (comprobarUnionArmada sí preservaba el ajeno).
        guard !otroJuegoEnMarcha else {
            aviso = "Hay otro juego en marcha en este proceso: "
                + "sal de su sala desde su página."
            return
        }
        if let juegoID {
            LocalRed.limpiarUnionArmada(titleID: juegoID)
            LocalRed.limpiarAnfitrionArmado(
                titleID: juegoID)
        }
        tienda.superficie.local.endpointUnion = ""
        tienda.superficie.local.rol = "anfitrion"
        if salaPreparadaDeEsteJuego {
            tienda.superficie.local.salaPreparada = false
        }
        // La red es compartida: sin esto, un anuncio vivo
        // seguía anunciando una sala ya cerrada al salir
        // de la pantalla (antes moría con la vista).
        pararAnuncioSiNoEsSalaEnMarcha()
        aviso = "Has salido de la sala y la unión armada se ha "
            + "limpiado. El próximo arranque ya no entrará unido a ella."
    }

    /// Si lo guardado ya no es una unión armada vigente de este
    /// juego (caducó o era de otro título), se limpia aquí en
    /// vez de enseñar un «Unido a» que ya no arma nada.
    private func comprobarUnionArmada() {
        guard tienda.superficie.local.rol == "unirse",
              !tienda.superficie.local.endpointUnion.isEmpty
        else { return }
        let vigente = juegoID.flatMap {
            LocalRed.unionArmada(titleID: $0)
        }
        // Unión vigente de otro juego: abrir esta página no
        // la destruye ni avisa de caducidad ajena; el estado
        // global sigue siendo el de aquella hasta que caduque
        // o se arme otra cosa.
        if vigente?.texto != tienda.superficie.local.endpointUnion,
           !LocalRed.hayUnionArmada(
               endpointTexto: tienda.superficie.local.endpointUnion) {
            if let juegoID {
                LocalRed.limpiarUnionArmada(titleID: juegoID)
            }
            tienda.superficie.local.endpointUnion = ""
            tienda.superficie.local.rol = "anfitrion"
            aviso = "La unión armada caducó (vale 2 minutos y solo "
                + "para su juego) y se ha limpiado: el próximo "
                + "arranque será normal. Únete otra vez si la sala "
                + "sigue ahí."
        }
    }

    /// Expulsar con resultado: el código del motor manda y se
    /// dice si salió o no, no se finge.
    private func expulsar(_ nodo: LocalRed.Nodo) {
        guard !otroJuegoEnMarcha else {
            aviso = "Esa sala es de otro juego en marcha: "
                + "expulsa desde su página."
            return
        }
        // La lista de jugadores no se refresca sola
        // (r97): salaMotor se lee al abrir, al cambiar
        // de juego y con «Actualizar jugadores», así
        // que la fila puede ser de quien ya salió y
        // su índice, de quien entró después en ese
        // hueco; expulsar por índice a secas echaba
        // a otro jugador y el aviso nombraba al de
        // la fila. Se revalida contra la sala fresca
        // del motor —mismo índice, dirección y
        // nombre, sigue siendo anfitrión y no es
        // este dispositivo— y si cambió, se enseña
        // la lista nueva sin expulsar a nadie.
        let fresca = LocalRed.salaDelMotor()
        if let fresca,
           fresca.rol != "host"
            || fresca.propio == nodo.indice
            || !fresca.nodos.contains(nodo) {
            salaMotor = fresca
            // La fila tocada ya no es la de antes
            // (r268-07.2).
            focoVozLocal = "actualizar-jugadores"
            aviso = "La lista de jugadores cambió y ya "
                + "no se ha expulsado a nadie: comprueba "
                + "quién está en la sala y vuelve a "
                + "intentarlo."
            return
        }
        let codigo = LocalRed.expulsar(nodo: nodo.indice)
        salaMotor = LocalRed.salaDelMotor()
        // La fila expulsada desaparece al refrescar
        // (r268-07.2); el aviso dice el resultado.
        focoVozLocal = "actualizar-jugadores"
        let nombre = nodo.nombre.isEmpty
            ? "Jugador \(nodo.indice)" : nodo.nombre
        switch codigo {
        case 0:
            aviso = "\(nombre) expulsado de la sala. Puede volver "
                + "a unirse."
        case -1:
            aviso = "No se pudo expulsar a \(nombre): el módulo "
                + "local del motor no está en este arranque."
        default:
            aviso = "No se pudo expulsar a \(nombre): el motor "
                + "devolvió el error \(codigo)."
        }
    }

    /// Arma el arranque como estación (2 minutos, solo este
    /// título) y pasa el anfitrión al motor.
    private func armarUnion(_ endpoint: LocalRed.Endpoint) {
        asegurarIDJugador()
        if let juegoID {
            LocalRed.armarUnion(titleID: juegoID, endpoint: endpoint)
        }
        tienda.superficie.local.rol = "unirse"
        tienda.superficie.local.endpointUnion = endpoint.texto
        tienda.superficie.local.salaPreparada = false
        LocalRed.limpiarAnfitrionArmado()
        pararAnuncioSiNoEsSalaEnMarcha()
        pasarAnfitrionesActuales(red.salas)
    }

    /// Lo que va al nodo coop, como LocalGame.spec del
    /// original: primero la sala tecleada/armada (aunque aún
    /// no esté abierta: es la elegida) y después solo las
    /// salas ABIERTAS de ESTE juego. Antes iba la lista
    /// entera de Bonjour: salas de otros juegos y salas aún
    /// sin abrir ocupaban los 16 huecos del nodo y cada
    /// marcado rechazado retenía la búsqueda unos segundos;
    /// y un cambio de la lista pisaba la unión armada por
    /// código, que desaparecía del nodo sin decir nada.
    private func pasarAnfitrionesActuales(
        _ salas: [LocalRed.SalaAnunciada]) {
        guard ofrecido, !otroJuegoEnMarcha else { return }
        var lista: [LocalRed.SalaAnunciada] = []
        var tecleada: LocalRed.Endpoint?
        if let juegoID,
           tienda.superficie.local.rol == "unirse",
           let armada = LocalRed.unionArmada(titleID: juegoID),
           armada.texto == tienda.superficie.local.endpointUnion {
            tecleada = armada
            var sala = LocalRed.SalaAnunciada(
                version: 1, titleID: juegoID, build: buildReal,
                mods: huella, nombre: nombreJugador, cuenta: 0,
                maximo: 0, puerto: armada.puerto,
                versionVisible: nil)
            sala.direccion = armada.direccion
            lista.append(sala)
        }
        if let juegoID {
            // Hex16 o nada (r91): la sala de red
            // trae hex16 o nil y un juegoID guardado
            // de megas se copiaba en cada render.
            let tituloJuego: String? =
                juegoID.utf8.count == 16
                ? mayusculasASCII(juegoID) : nil
            lista += salas.filter { sala in
                // Plegado ASCII, como compatibilidad (r54):
                // con uppercased() un juegoID guardado con
                // ligadura («0100…\u{FB00}») fabricaba el
                // title ID de otro juego y sus salas
                // abiertas pasaban al nodo coop de este
                // (r84, el gemelo que quedaba).
                sala.titleID == tituloJuego
                    && sala.abierta
                    && !(sala.direccion == tecleada?.direccion
                         && sala.puerto == tecleada?.puerto)
            }
        }
        _ = LocalRed.pasarAnfitriones(lista)
    }
}

import Foundation // r133 (06-4): Calendar/Date/DateFormatter/URL abajo, no vía SwiftUI/UIKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// Opciones fijas de los selectores, una
// vez (r154-07.9): cada render de
// Gráficos/Opciones reconstruía las
// listas con map/allCases (modo consola,
// nitidez, CRT, reescalador, idioma de
// 18 filas, forma y posición) aunque
// nunca cambian. Devolver el array
// estático comparte almacenamiento.
private let opcionesModoConsolaPagina:
    [(valor: AjustesJuego.ModoConsola, texto: String)] =
    AjustesJuego.ModoConsola.allCases.map {
        (valor: $0, texto: $0.rawValue)
    }
private let opcionesNitidezPagina:
    [(valor: Double, texto: String)] =
    Nitidez.pasos.map { (valor: $0.valor, texto: $0.nombre) }
private let opcionesCRTPagina:
    [(valor: Int, texto: String)] =
    FiltroCRT.modos.enumerated().map {
        (valor: $0.offset, texto: $0.element)
    }
private let opcionesReescaladorPagina:
    [(valor: Reescalador, texto: String)] =
    Reescalador.allCases.map { (valor: $0, texto: $0.rawValue) }
private let opcionesIdiomaPagina:
    [(valor: String, texto: String)] =
    IdiomasConsola.lista.map { (valor: $0.0, texto: $0.1) }
private let opcionesFormaPagina:
    [(valor: String, texto: String)] =
    [(valor: "Ajustar", texto: "Ajustar"),
     (valor: "Estirar", texto: "Estirar")]
private let opcionesPosicionPagina:
    [(valor: String, texto: String)] =
    [(valor: "Centro", texto: "Centro"),
     (valor: "Arriba", texto: "Arriba"),
     (valor: "Abajo", texto: "Abajo")]

/// Página de un juego, traducción de GamePage/GameAreas del original 0.2.3:
/// carátula, nombre y estado, botón Jugar amarillo y rejilla de las 12 áreas
/// en el orden del original. Sin perfil: solo Partidas y Almacenamiento con
/// aviso, como el original. Sin motor aún, Jugar/Construir avisan con verdad
/// (y «Construir igualmente» cuando la versión no es la probada).
struct JuegoView: View {
    @EnvironmentObject var tienda: Tienda
    @Environment(\.dynamicTypeSize) private var tamanoTexto
    let juegoID: String
    @State private var aviso: String?
    @State private var confirmarConstruirIgualmente = false
    @State private var confirmarQuitar = false
    /// Foco tras quitar (r254-07.4): la
    /// página entera se cambia por el
    /// texto de «ya no está» y el foco
    /// caía al principio.
    @AccessibilityFocusState
    private var focoVozPagina: String?
    @State private var jugando = false

    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) }
    private var juego: JuegoBiblioteca? {
        // Índice cacheado (r183-07.1):
        // first escaneaba la biblioteca
        // (hasta 10 000) en cada render
        // de la página; el índice de la
        // tienda ya está validado.
        // Mismo juego y mismo nil.
        tienda.juego(id: juegoID)
    }

    var body: some View {
        // Ligado una vez (r155-07.5): la
        // propiedad buscaba en la biblioteca
        // (10 000) en el cuerpo, en el
        // mensaje de «Construir igualmente»
        // y en el de «Quitar», por render.
        // El botón de construir sigue
        // leyendo el fresco al tocarlo.
        let juegoActual = juego
        // Tema una vez (r159-07.3): cuerpo,
        // cabecera, botón y cada tarjeta de
        // área (12, cinco accesos cada una)
        // lo releían por render.
        let tema = self.tema
        return Group {
            if let juego = juegoActual {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        cabecera(juego, tema: tema)
                        botonJugar(juego, tema: tema)
                        // Huérfano: quitar también desde su
                        // página (r92). En Biblioteca solo
                        // salía en el menú contextual, que
                        // comparte la pulsación larga con
                        // abrir esta página: si la pulsación
                        // abre la página, el menú —y quitar—
                        // no se alcanzaba en 4 de las 5
                        // vistas.
                        // Sin huérfanos no hay hash
                        // (r160-07.10), como en
                        // Biblioteca.
                        if !tienda.idsHuerfanos.isEmpty,
                           tienda.idsHuerfanos
                            .contains(juego.id) {
                            Button("Quitar de la biblioteca",
                                   role: .destructive) {
                                confirmarQuitar = true
                            }
                            .frame(minHeight: 44,
                                   alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        if juego.tienePerfil {
                            rejillaAreas(juego, tema: tema)
                        } else {
                            Text("Este juego no está en esta versión de Peanuts Native: "
                                 + "no tiene perfil, así que no se puede construir todavía.")
                                .foregroundStyle(tema.texto2)
                            rejillaSinPerfil(juego, tema: tema)
                        }
                    }
                    .padding(16)
                }
                .background(tema.fondo)
                .navigationTitle(juego.catalogo.nombre)
                .navigationBarTitleDisplayMode(.inline)
            } else {
                Text("Este juego ya no está en la biblioteca.")
                    .foregroundStyle(tema.texto2)
                    .accessibilityFocused(
                        $focoVozPagina,
                        equals: "ya-no-esta")
                    .padding()
                    .background(tema.fondo)
            }
        }
        .alert("Peanuts Native", isPresented: Binding(
                    get: { aviso != nil },
                    set: { if !$0 { aviso = nil } })) {
            Button("Vale", role: .cancel) {}
        } message: {
            Text(aviso ?? "")
        }
        .fullScreenCover(isPresented: $jugando) {
            VentanaJuegoView()
        }
        .onChange(of: jugando) { _, ahora in
            // Al cerrar la ventana, la sesión se guarda entera;
            // si el proceso muere con el juego, queda lo
            // guardado cada 15 s (TiempoJugado).
            if !ahora { TiempoJugado.compartido.detener() }
        }
        .alert("Construir igualmente", isPresented: $confirmarConstruirIgualmente) {
            Button("Cancelar", role: .cancel) {}
            Button("Construir igualmente") {
                if let juego { avisoConstruccion(juego) }
            }
        } message: {
            Text(mensajeVersionNoProbada(juegoActual))
        }
        .alert("Quitar de la biblioteca",
               isPresented: $confirmarQuitar) {
            Button("Cancelar", role: .cancel) {}
            Button("Quitar", role: .destructive) {
                tienda.quitarDeBiblioteca(id: juegoID)
                focoVozPagina = "ya-no-esta" // r254-07.4
            }
        } message: {
            Text("«\(juegoActual?.catalogo.nombre ?? "")» ya no se "
                 + "encontró en tu carpeta. Se quita de la "
                 + "biblioteca con sus ajustes y su "
                 + "escenificado de mods/trucos; no se borra "
                 + "ningún archivo tuyo ni su partida "
                 + "guardada: sus copias en importadas y su "
                 + "kit .pnk registrado quedan en el iPhone, "
                 + "y al quitarlo se te dirá exactamente "
                 + "qué queda.")
        }
    }

    private func mensajeVersionNoProbada(
        _ juego: JuegoBiblioteca?) -> String {
        guard let juego else { return "" }
        let probada = juego.catalogo
            .textoVersionesPantalla.map {
                "la probada es " + $0
            } ?? "no hay una versión probada registrada"
        return "Tu copia es la versión \(juego.versionDetectada ?? "desconocida") y "
            + "\(probada). Puede que no arranque o que dibuje mal."
    }

    // MARK: Cabecera y Jugar

    private func cabecera(_ juego: JuegoBiblioteca,
                          tema: TemaPeanuts) -> some View {
        // Dynamic Type enorme: carátula y textos en
        // columna; en fila el nombre quedaba en una
        // franja de pocos caracteres por línea.
        let disposicion = tamanoTexto.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading,
                                     spacing: 16))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 16))
        return disposicion {
            // Suelta era paradas de
            // iniciales/icono/marca
            // (r258-07.4), como en Fila;
            // «Nuevo» va en la etiqueta
            // del estado.
            CaratulaJuego(juego: juego)
                .frame(width: 120, height: 120)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(juego.catalogo.nombre)
                    .font(.title3.bold())
                    .foregroundStyle(tema.texto)
                    // Encabezado del rotor
                    // (r255-07.3), como los
                    // estantes de r254-07.1.
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 6) {
                    Image(systemName: juego.estaListo
                          ? "checkmark.circle.fill" : "hammer.circle")
                        .foregroundStyle(juego.estaListo ? tema.hoja : tema.peligro)
                        // Decorativo (r258-07.4),
                        // como en la tarjeta: el
                        // estado va en palabras.
                        .accessibilityHidden(true)
                    Text(juego.textoEstado)
                        .accessibilityLabel(
                            (CaratulaJuego
                                .esNuevo(juego)
                             ? "Nuevo, " : "")
                            + juego.textoEstado)
                        .font(.subheadline.bold())
                        .foregroundStyle(juego.estaListo ? tema.hoja : tema.texto)
                }
                Text(juego.textoVersion)
                    .font(.subheadline)
                    .foregroundStyle(tema.texto2)
                if juego.tiempoJugadoSegundos > 0 {
                    // PlayTime.line: total y última vez.
                    Text("Jugado: \(textoTiempo(juego.tiempoJugadoSegundos))"
                         + textoUltimaVez(juego))
                        .font(.caption)
                        .foregroundStyle(tema.texto2)
                }
                Text(juego.catalogo.titleID)
                    .font(.caption.monospaced())
                    .foregroundStyle(tema.texto2)
                    .textSelection(.enabled)
            }
        }
    }

    private func botonJugar(_ juego: JuegoBiblioteca,
                            tema: TemaPeanuts) -> some View {
        // Enorme: Jugar y «Construir de nuevo» en columna,
        // sin aplastarse el uno al otro.
        let disposicion = tamanoTexto.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 12))
            : AnyLayout(HStackLayout(spacing: 12))
        return disposicion {
            if !juego.tienePerfil && !juego.estaListo {
                // Sin perfil no hay Construir que ofrecer, como
                // el original: solo Partidas y Almacenamiento.
                // Un listo sin perfil (kit instalado) sí se
                // juega, como ya hacía la biblioteca (r29).
                Label("Sin perfil todavía", systemImage: "hammer")
                    .font(.headline)
                    .foregroundStyle(tema.texto2)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(tema.tinte, in: Capsule())
            } else {
            Button {
                accionPrincipal(juego)
            } label: {
                Label(juego.estaListo ? "Jugar" : "Construir",
                      systemImage: juego.estaListo ? "play.fill" : "hammer.fill")
                    .font(.headline)
                    .foregroundStyle(tema.sobrePrimario)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(tema.primario, in: Capsule())
            }
            if juego.estaListo && juego.tienePerfil {
                Button("Construir de nuevo") {
                    construirDeNuevo(juego)
                }
                    .font(.subheadline.bold())
                    .foregroundStyle(tema.acento)
                    // Objetivo 44 pt (r91): texto
                    // plano de ~20 junto a Jugar.
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            }
        }
    }

    /// Toque principal, como el original: jugar si está listo, construir si
    /// falta. Jugar prepara el arranque real del host (ArranqueHost) y
    /// presenta la ventana del juego; si algo falta, el aviso dice qué.
    private func accionPrincipal(_ juego: JuegoBiblioteca) {
        // Doble toque mientras la ventana se presenta: el
        // segundo resincronizaba mods/trucos y dejaba un
        // aviso falso («ya está preparado») bajo la ventana.
        guard !jugando else { return }
        if juego.estaListo {
            // Mods, trucos y companion se sincronizan antes de
            // leer el entorno: overlay DM_ROMFS_OVERLAY, DM_CHEATS
            // y PN_COMPANION=off salen de lo activado ahora, no de
            // la última visita a cada pantalla.
            // Si sincronizar falla, no se arranca con el
            // overlay/trucos viejos fingiendo los de pantalla.
            let sincronizado = [
                ModsYTrucosAplicados.sincronizarMods(
                    tienda: tienda, juegoID: juego.id),
                ModsYTrucosAplicados.sincronizarTrucos(
                    tienda: tienda, juegoID: juego.id),
                CompanionRuntime.sincronizarLineaArranque(
                    tienda: tienda, juegoID: juego.id),
            ]
            if let motivo = ModsYTrucosAplicados
                .motivoNoAplicado(sincronizado) {
                aviso = motivo
                return
            }
            // Índice, no escaneo
            // (r183-07.1, arriba).
            let juegoFresco = tienda.juego(
                id: juego.id) ?? juego
            let env: String = CatalogoInterruptores.fusionando(
                entornoExtra: juegoFresco.ajustes.entornoExtra,
                sobre: CatalogoInterruptores.envTxt(
                    global: tienda.ajustes.interruptoresGlobales,
                    juego: juegoFresco.ajustes.interruptores),
                amiibo: juegoFresco.ajustes.amiiboEfectivo(
                    global: tienda.ajustes.amiiboGlobal),
                titleID: juegoFresco.catalogo.titleID)
            // Hora concreta, CRT y DRS por rango antes de las
            // líneas del jugador, que ganan (settingsEnv).
            // Directo (r156-07.10): concatenar
            // [env], filtrar y unir copiaba
            // las líneas tres veces al jugar.
            var envParidad = ""
            for linea in LineasArranqueParidad.lineas(
                juego: juegoFresco.ajustes,
                global: tienda.ajustes)
            where !linea.isEmpty {
                if !envParidad.isEmpty {
                    envParidad += "\n"
                }
                envParidad += linea
            }
            if !env.isEmpty {
                if !envParidad.isEmpty {
                    envParidad += "\n"
                }
                envParidad += env
            }
            // Ready (r79): idJugador asegurado y
            // localPlay (ausente = "") dentro de
            // ArranqueJuego.lineasLocal; el consumo
            // solo si el armado casa con este juego.
            let localArranque = ArranqueJuego.lineasLocal(
                tienda: tienda, juego: juegoFresco)
            let resultado = ArranqueJuego.preparar(
                juego: juegoFresco,
                carpetaJuegos: tienda.urlCarpetaJuegosParaJugar(),
                envTxt: envParidad,
                ajustesGlobales: tienda.ajustes,
                lineasLocal: localArranque.lineas,
                consumirLocal: localArranque.consumir)
            if resultado.correcto {
                // El tiempo jugado empieza a contar con el
                // juego en pantalla (TiempoJugado, PlayTime).
                TiempoJugado.compartido.empezar(juegoID: juegoFresco.id)
                jugando = true
            } else {
                aviso = resultado.mensaje
            }
        } else if !tienda.clavesImportadas || !tienda.firmwareImportado {
            aviso = "Antes de construir hacen falta tus claves (prod.keys) y tu "
                + "firmware. Añádelos en Importar."
        } else if juego.estado == .versionNoProbada {
            confirmarConstruirIgualmente = true
        } else {
            avisoConstruccion(juego)
        }
    }

    /// Construir de nuevo pasa por las mismas puertas
    /// que Construir: claves/firmware y la confirmación
    /// de versión no probada. Un listo con la copia en
    /// otra versión reconstruía sin avisar (r29).
    private func construirDeNuevo(_ juego: JuegoBiblioteca) {
        if !tienda.clavesImportadas || !tienda.firmwareImportado {
            aviso = "Antes de construir hacen falta tus claves (prod.keys) y tu "
                + "firmware. Añádelos en Importar."
        } else if let version = juego.versionDetectada,
                  juego.tienePerfil,
                  !juego.catalogo.versionConPerfil(version) {
            confirmarConstruirIgualmente = true
        } else {
            avisoConstruccion(juego)
        }
    }

    private func avisoConstruccion(_ juego: JuegoBiblioteca) {
        if let motivo = ConstructorJuego.compartido.construir(
            juego: juego, tienda: tienda) {
            aviso = motivo
        } else {
            aviso = "Construcción en cola en este iPhone. Los pasos están "
                + "en el área Construir de esta página."
        }
    }

    // MARK: Rejilla de áreas

    private struct Area: Identifiable {
        let titulo: String
        let icono: String
        let subtitulo: String
        var id: String { titulo }
    }

    private func areas(_ juego: JuegoBiblioteca) -> [Area] {
        [
            Area(titulo: "Gráficos", icono: "display",
                 subtitulo: subtituloGraficos(juego)),
            Area(titulo: "Mods y trucos", icono: "puzzlepiece.extension",
                 subtitulo: subtituloMods(juego)),
            Area(titulo: "Partidas", icono: "externaldrive",
                 subtitulo: "Copia, restaurar, importar"),
            Area(titulo: "Opciones del juego", icono: "slider.horizontal.3",
                 subtitulo: juego.ajustes.idiomaJuego.map(IdiomasConsola.nombre)
                    ?? "Idioma de la consola"),
            Area(titulo: "Controles", icono: "gamecontroller",
                 // Sin copiar la disposición
                 // (r184-07.9): disposicion
                 // devolvía el struct entero
                 // (con sus elementos) en cada
                 // render solo para leer
                 // mostrarMando; propia si la
                 // hay y si no la global, como
                 // disposicion(paraJuego:).
                 subtitulo: !juego.ajustes.controlesTactiles
                    ? "Solo mando"
                    : (tienda.superficie
                        .disposicionesPorJuego[juego.id]?
                        .mostrarMando
                       ?? tienda.superficie
                        .disposicionGlobal.mostrarMando)
                        == "Nunca"
                        ? "Táctiles nunca se muestran"
                        : "Táctiles activados"),
            Area(titulo: "amiibo", icono: "figure.stand",
                 subtitulo: nombreAmiiboAsignado(
                    tienda: tienda, juegoID: juego.id)
                    ?? "Sin amiibo virtual"),
            Area(titulo: "Pantalla compañera", icono: "rectangle.on.rectangle",
                 // Efectivo, no solo el de este juego
                 // (r95): con «Panel en el juego» global
                 // apagado el subtítulo prometía panel.
                 subtitulo: !juego.ajustes.panelCompanion
                    ? "Oculto"
                    : tienda.ajustes.panelEnJuego
                        ? "Panel en el juego"
                        : "Apagado en Ajustes"),
            Area(titulo: "Construir", icono: "hammer",
                 subtitulo: juego.textoEstado),
            Area(titulo: "Archivos", icono: "folder",
                 subtitulo: textoCantidad(juego.archivos.count,
                                             "archivo", "archivos")),
            Area(titulo: "Ayuda", icono: "questionmark.circle",
                 subtitulo: "Tiempo, registros, informar"),
            Area(titulo: "Peanuts Online", icono: "globe",
                 subtitulo: "Apagado también en Android: Nextendo cerró sus servidores"),
            Area(titulo: "Avanzado", icono: "wrench.and.screwdriver",
                 subtitulo: subtituloAvanzado(juego)),
        ]
    }

    private func subtituloMods(_ juego: JuegoBiblioteca) -> String {
        // Contados una vez por
        // superficie (r183-07.9): el
        // reduce recorría todos los mods
        // en cada render de la rejilla
        // solo para este conteo. Mismo
        // número y mismo subtítulo.
        let cuenta = tienda.cuentaMods(
            juegoID: juego.id)
        return cuenta == 0 ? "Ningún mod añadido"
            : textoCantidad(cuenta, "añadido", "añadidos")
    }

    private func subtituloGraficos(_ juego: JuegoBiblioteca) -> String {
        // Sin elección en ningún sitio manda el perfil, no
        // Sobremesa: se dice tal cual.
        let modo = juego.catalogo.modoConsolaEfectivo(
            eleccion: juego.ajustes.modoConsola,
            global: tienda.ajustes
                .modoConsolaGlobalEleccion).rawValue
        let escala = juego.ajustes.escalaResolucion ?? tienda.ajustes.escalaResolucionGlobal
        return "\(modo) · \(EscalaResolucion.texto(escala))"
    }

    private func subtituloAvanzado(_ juego: JuegoBiblioteca) -> String {
        // Directo (r156-07.9): array +
        // joined por render de la rejilla.
        let ram = juego.ajustes.ahorroRAM
        let nucleos = juego.ajustes.nucleosRapidosEleccion
            ?? tienda.ajustes.nucleosRapidosGlobal
        if ram, nucleos {
            return "Ahorro de RAM · Núcleos rápidos"
        }
        if ram { return "Ahorro de RAM" }
        if nucleos { return "Núcleos rápidos" }
        return "Valores del perfil"
    }

    // Columnas una vez (r185-07.8): el
    // array de GridItem se reconstruía
    // en cada render de las dos
    // rejillas; solo hay dos formas
    // (Dynamic Type accesible o no),
    // como en Biblioteca (r159).
    // Mismas columnas.
    private static let columnasAreas: [GridItem] = [
        GridItem(.adaptive(minimum: 150), spacing: 12)]
    private static let columnasAreasGrandes: [GridItem] = [
        GridItem(.adaptive(minimum: 260), spacing: 12)]

    private func rejillaAreas(_ juego: JuegoBiblioteca,
                              tema: TemaPeanuts) -> some View {
        // Dynamic Type accesible (r92): a 150 pt la
        // tarjeta partía el título en sílabas y el
        // subtítulo se cortaba a las 2 líneas; una
        // columna ancha y subtítulo entero.
        LazyVGrid(columns: tamanoTexto.isAccessibilitySize
            ? Self.columnasAreasGrandes
            : Self.columnasAreas, spacing: 12) {
            ForEach(areas(juego)) { area in
                NavigationLink {
                    destino(area.titulo, juego: juego)
                } label: {
                    tarjetaArea(area, tema: tema)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func rejillaSinPerfil(_ juego: JuegoBiblioteca,
                                  tema: TemaPeanuts) -> some View {
        // Dynamic Type accesible (r92): a 150 pt la
        // tarjeta partía el título en sílabas y el
        // subtítulo se cortaba a las 2 líneas; una
        // columna ancha y subtítulo entero.
        LazyVGrid(columns: tamanoTexto.isAccessibilitySize
            ? Self.columnasAreasGrandes
            : Self.columnasAreas, spacing: 12) {
            // Identidad por juego, como destino (r67).
            NavigationLink { AreaPartidas(juegoID: juego.id).id(juego.id) } label: {
                tarjetaArea(Area(titulo: "Partidas", icono: "externaldrive",
                                 subtitulo: "Copia, restaurar, importar"),
                            tema: tema)
            }
            .buttonStyle(.plain)
            NavigationLink { AreaArchivos(juegoID: juego.id).id(juego.id) } label: {
                tarjetaArea(Area(titulo: "Almacenamiento", icono: "internaldrive",
                                 subtitulo: textoCantidad(juego.archivos.count,
                                             "archivo", "archivos")),
                            tema: tema)
            }
            .buttonStyle(.plain)
        }
    }

    private func tarjetaArea(_ area: Area,
                             tema: TemaPeanuts) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: area.icono)
                // Decorativo (r258-07.4):
                // la tarjeta ya se oye por
                // su título y subtítulo.
                .accessibilityHidden(true)
                .font(.title3)
                .foregroundStyle(tema.acento)
            Text(area.titulo)
                .font(.subheadline.bold())
                .foregroundStyle(tema.texto)
                .multilineTextAlignment(.leading)
            Text(area.subtitulo)
                .font(.caption)
                .foregroundStyle(tema.texto2)
                .lineLimit(tamanoTexto.isAccessibilitySize
                           ? nil : 2)
                .multilineTextAlignment(.leading)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 104, alignment: .topLeading)
        .background(tema.tarjeta, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(tema.bordeTarjeta))
    }

    @ViewBuilder
    private func destino(_ titulo: String, juego: JuegoBiblioteca) -> some View {
        // Identidad por juego: reusada con otro, el
        // estado del área (catálogo companion y su
        // registro, juego pendiente de construir,
        // claves manuales, aviso de Archivos) era del
        // anterior y actuaba sobre este (r66).
        Group {
        switch titulo {
        case "Gráficos": AreaGraficos(juegoID: juego.id)
        case "Mods y trucos": AreaMods(juegoID: juego.id)
        case "Partidas": AreaPartidas(juegoID: juego.id)
        case "Opciones del juego": AreaOpciones(juegoID: juego.id)
        case "Controles": AreaControles(juegoID: juego.id)
        case "amiibo": AreaAmiibo(juegoID: juego.id)
        case "Pantalla compañera": AreaCompanion(juegoID: juego.id)
        case "Construir": AreaConstruir(juegoID: juego.id)
        case "Archivos": AreaArchivos(juegoID: juego.id)
        case "Ayuda": AreaAyuda(juegoID: juego.id)
        case "Peanuts Online": AreaOnline(juegoID: juego.id)
        default: AreaAvanzado(juegoID: juego.id)
        }
        }.id(juego.id)
    }
}

/// «Menos de un minuto», «42 min», «3 h 5 min», «120 h»
/// (PlayLedger.text, en español; TiempoJugado.texto).
func textoTiempo(_ segundos: Int) -> String {
    TiempoJugado.texto(segundos: segundos)
}

/// Nombre del amiibo asignado a un juego, atado a la
/// asignación por id (r223-07.2): `amiiboVirtual` es
/// solo el nombre guardado al asignar y un estado
/// restaurado podía traer el de otro amiibo —o uno
/// ya borrado, cuya asignación el decode filtra—
/// y la página lo enseñaba como asignado. Manda
/// `amiiboPorJuego` contra la colección.
@MainActor
private func nombreAmiiboAsignado(
    tienda: Tienda, juegoID: String) -> String? {
    guard let id = tienda.superficie
        .amiiboPorJuego[juegoID] else { return nil }
    return tienda.superficie.amiibos
        .first { $0.id == id }?.nombre
}

// Formateadores de fecha compartidos
// (r150-07.5): textoUltimaVez y Ayuda creaban
// un DateFormatter por tarjeta/render, de lo
// más caro de Foundation. Con cerrojo y la
// zona releída en cada uso, como
// fechaLegible de Ajustes (r137-07.3): la
// zona cacheada al nacer enseñaba la hora de
// antes al viajar con la app abierta.
private let cerrojoFormatoPagina = NSLock()
private let formatoFechaPagina: DateFormatter = {
    let formato = DateFormatter()
    formato.calendar = Calendar(identifier: .gregorian)
    formato.locale = Locale(identifier: "es_ES")
    formato.dateStyle = .medium
    formato.timeStyle = .none
    return formato
}()
private let formatoFechaHoraPagina: DateFormatter = {
    let formato = DateFormatter()
    formato.calendar = Calendar(identifier: .gregorian)
    formato.locale = Locale(identifier: "es_ES")
    formato.dateStyle = .medium
    formato.timeStyle = .short
    return formato
}()

private func fechaPagina(_ fecha: Date,
                         conHora: Bool) -> String {
    cerrojoFormatoPagina.lock()
    defer { cerrojoFormatoPagina.unlock() }
    let formato = conHora
        ? formatoFechaHoraPagina : formatoFechaPagina
    formato.timeZone = TimeZone.autoupdatingCurrent
    return formato.string(from: fecha)
}

/// « · última vez hoy/ayer/hace N días/20 nov 2026»
/// (HomeViews.played), o nada si nunca se jugó: la
/// fecha siempre, también hoy, no es lo que dice el
/// original (r68).
// Inicio de hoy cacheado y
// validado (r182-07.10): Calendar,
// Date() y dos startOfDay por
// llamada, idénticos para todas
// las tarjetas del mismo render.
// Vale mientras ahora siga dentro
// del día guardado y no cambien
// calendario/zona; misma cuenta
// de días y mismo texto.
private let cerrojoInicioHoy = NSLock()
nonisolated(unsafe) private var
    inicioHoyCacheado: (calendario: Calendar.Identifier,
                       zona: String,
                       inicio: Date,
                       fin: Date)?

private func inicioDeHoy(
    calendario: Calendar, ahora: Date) -> Date {
    cerrojoInicioHoy.lock()
    defer { cerrojoInicioHoy.unlock() }
    if let guardado = inicioHoyCacheado,
       guardado.calendario == calendario.identifier,
       guardado.zona
           == calendario.timeZone.identifier,
       ahora >= guardado.inicio,
       ahora < guardado.fin {
        return guardado.inicio
    }
    let inicio = calendario.startOfDay(for: ahora)
    let fin = calendario.date(
        byAdding: .day, value: 1, to: inicio)
        ?? inicio.addingTimeInterval(24 * 60 * 60)
    inicioHoyCacheado = (calendario.identifier,
                         calendario.timeZone.identifier,
                         inicio, fin)
    return inicio
}

func textoUltimaVez(_ juego: JuegoBiblioteca) -> String {
    guard let ultimo = juego.ultimoJugado else { return "" }
    let calendario = Calendar.current
    let dias = calendario.dateComponents(
        [.day],
        from: calendario.startOfDay(for: ultimo),
        to: inicioDeHoy(calendario: calendario,
                        ahora: Date())).day ?? 0
    // Futuro (reloj movido atrás con la app abierta;
    // al decodificar fechaAcotada lo recorta): «hoy»
    // mentía (r206-07.5); se enseña su fecha.
    if dias < 0 {
        return " · última vez \(fechaPagina(ultimo, conHora: false))"
    }
    if dias == 0 { return " · última vez hoy" }
    if dias == 1 { return " · última vez ayer" }
    if dias < 7 {
        return " · última vez hace \(dias) días"
    }
    return " · última vez \(fechaPagina(ultimo, conHora: false))"
}

// MARK: - Selector con «Predeterminado (…)» primero, como el original

/// Diálogo de opción única con radio: la primera opción es siempre
/// «Predeterminado (valor global)», igual que en Android.
// Rasgos de la fila elegida una vez
// (r166-07.10): el literal se construía en
// cada fila de cada selector y render. Fuera
// del struct genérico, que no admite
// estáticos almacenados.
private let rasgosFilaElegida: AccessibilityTraits =
    [.isButton, .isSelected]

struct SelectorPredeterminado<T: Hashable>: View {
    @EnvironmentObject var tienda: Tienda
    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) }
    let titulo: String
    let textoPredeterminado: String
    let opciones: [(valor: T, texto: String)]
    @Binding var seleccion: T?   // nil = predeterminado

    var body: some View {
        // Tema una vez (r159-07.3), no por
        // fila elegida de cada selector.
        let tema = self.tema
        return Section(titulo) {
            fila(texto: "Predeterminado (\(textoPredeterminado))",
                 elegida: seleccion == nil,
                 tema: tema) { seleccion = nil }
            // Por índices (r153-07.9):
            // Array(enumerated()) materializaba
            // las opciones en cada render de cada
            // selector de Gráficos/Opciones. El
            // id sigue siendo la posición.
            ForEach(opciones.indices, id: \.self) { indice in
                fila(texto: opciones[indice].texto,
                     elegida: seleccion
                         == opciones[indice].valor,
                     tema: tema) {
                    seleccion = opciones[indice].valor
                }
            }
            // Elección guardada que ya no se ofrece (un
            // límite de fps de antes de r23 fuera de los
            // modos del perfil, una forma o escena que el
            // pack ya no trae): sin esta fila ninguna
            // opción salía elegida y el valor invisible
            // seguía mandando al arrancar. Tócala para
            // volver a Predeterminado; la emisión ya la
            // trata como Predeterminado donde el perfil
            // manda (fps/aspecto).
            // Por índices (r200-07.8): contains copiaba
            // cada tupla opción (valor y texto) por
            // render para comparar solo el valor.
            if let guardada = seleccion,
               !opciones.indices.contains(where: {
                   opciones[$0].valor == guardada
               }) {
                fila(texto: "Guardado: \(textoGuardado(guardada)) "
                        + "(ya no se ofrece; toca para usar "
                        + "Predeterminado)",
                     elegida: true,
                     tema: tema) { seleccion = nil }
            }
        }
    }

    /// El guardado en español, no crudo: «screen»,
    /// «segment», un código de idioma, true/false o un
    /// Double con punto salían tal cual en la fila
    /// (r65).
    private func textoGuardado(_ valor: T) -> String {
        if let texto = valor as? String {
            switch texto {
            case "screen": return "Forma de la pantalla"
            case "segment": return "Por segmento"
            case "submission": return "Por envío"
            default:
                // Código de idioma conocido, en español;
                // cualquier otro valor guardado ya no
                // ofrecido no se enseña crudo (inglés o
                // clave interna) en la fila.
                // Sin escanear dos veces
                // (r189-07.9): contains recorría
                // los 18 códigos y nombre los
                // rebuscaba en su diccionario por
                // render del selector. nombre
                // devuelve el código tal cual si
                // no lo conoce y ningún nombre de
                // la lista es su código, así que
                // distinto es conocido. Mismo
                // texto.
                let nombreIdioma =
                    IdiomasConsola.nombre(texto)
                return nombreIdioma != texto
                    ? nombreIdioma
                    : "un valor guardado que ya no se ofrece"
            }
        }
        if let booleano = valor as? Bool {
            return booleano ? "Activada" : "Desactivada"
        }
        if let numero = valor as? Double {
            return formatoJava(numero, 2)
        }
        return "\(valor)"
    }

    private func fila(texto: String, elegida: Bool,
                      tema: TemaPeanuts,
                      accion: @escaping () -> Void) -> some View {
        Button(action: accion) {
            HStack {
                Text(texto).foregroundStyle(tema.texto) // r265-07.1
                Spacer()
                Image(systemName: elegida ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(elegida ? tema.acento : tema.texto2) // r265-07.1
                    // Decorativo (r258-07.4):
                    // la elegida ya lleva el
                    // rasgo de seleccionada.
                    .accessibilityHidden(true)
            }
        }
        // La elegida iba solo por el círculo relleno:
        // VoiceOver no decía cuál manda (clase r43, r44).
        .accessibilityAddTraits(
            elegida
                ? rasgosFilaElegida
                : .isButton)
    }
}

/// Base común de las áreas: acceso al juego y a sus ajustes persistidos.
struct AreaBase<Contenido: View>: View {
    @EnvironmentObject var tienda: Tienda
    let juegoID: String
    let titulo: String
    @ViewBuilder var contenido: (JuegoBiblioteca, Binding<AjustesJuego>) -> Contenido

    var body: some View {
        Group {
            // Sin reescanear la biblioteca por
            // render (r181-07.1): índice
            // cacheado y validado en la tienda.
            if let juego = tienda.juego(id: juegoID),
               let ajustes = tienda.ajustesDeJuego(id: juegoID) {
                Form { contenido(juego, ajustes) }.temaFormulario()
                    .scrollDismissesKeyboard(.interactively)
            } else {
                Text("Este juego ya no está en la biblioteca.").padding()
            }
        }
        .navigationTitle(titulo)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Áreas

struct AreaGraficos: View {
    @EnvironmentObject var tienda: Tienda
    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) } // r265-07.1
    let juegoID: String
    /// Claves manuales de los env.txt del jugador,
    /// leídas al aparecer (no en cada render: son hasta
    /// 2 MiB de archivos).
    @State private var clavesArchivo: Set<String> = []

    /// Claves manuales que pisan Gráficos,
    /// una vez (r161-07.10).
    private static let clavesManuales: Set<String> = [
        "DM_FPS_LIMIT", "DM_VK_PICTURE_ASPECT",
        "DM_ASPECT_PLAN"]

    var body: some View {
        AreaBase(juegoID: juegoID, titulo: "Gráficos") { juego, ajustes in
            // Overlays del pack (scene_res/variant/ui_shape):
            // la escena solo sale si el pack trae filas, como
            // en el original solo sale con filas de su perfil.
            let overlaysPack = RutasJuego.overlaysPack(
                titleID: juego.catalogo.titleID)
            // Línea manual que pisa lo amable al arrancar
            // (interruptores fijados, entorno extra o los
            // env.txt de Documents, leídos al aparecer):
            // la nota lo dice en vez de prometer el
            // límite/forma de esta página. DM_FPS_LIMIT
            // global no cuenta: su ámbito es solo por juego
            // y el env global lo filtra.
            // Claves del entorno extra en una
            // pasada (r151-07.2): manual() partía
            // y copiaba cada línea (String +
            // recortarJava) por clave, tres veces
            // por render, sobre un entorno de
            // hasta 1 MiB; sin ninguna de las tres
            // claves eran ~3 MiB de copias por
            // render. Trozos sin copiar, solo las
            // tres claves buscadas y parada al
            // tenerlas. «CLAVE =valor» también
            // cuenta: es la línea que
            // lineasManuales deja pasar (r35).
            // Con NUL la línea se tira al fusionar
            // y no cuenta. Solo \n y trim() de
            // Java, como lineasManuales (r69).
            let clavesBuscadas = Self.clavesManuales
            // En clausura inmediata: un for
            // suelto no compila en ViewBuilder.
            let clavesEntorno: Set<String> = {
            var encontradas: Set<String> = []
            // Sin ninguna clave en el texto no
            // se parte (r161-07.10): split
            // materializaba los trozos de un
            // entorno de hasta 1 MiB en cada
            // render aunque no hubiera ninguna
            // de las tres; buscarlas es una
            // pasada sin copiar y si alguna
            // aparece manda el escaneo de
            // siempre, línea a línea.
            let entorno = ajustes.wrappedValue
                .entornoExtra
            // Una búsqueda, no tres (r180-07.2):
            // las tres claves empiezan «DM_» y
            // range(of:) recorría el entorno de
            // hasta 1 MiB por clave y render
            // cuando ninguna estaba. Sin «DM_»
            // no hay ninguna; con un «DM_» ajeno
            // el escaneo de siempre da vacío.
            guard entorno.range(of: "DM_") != nil
            else { return encontradas }
            // Sin split (r204-07.3): split
            // materializaba el array de
            // trozos de todas las líneas
            // del entorno (hasta 1 MiB)
            // en cada render antes de
            // mirar la primera, aunque
            // las tres claves salieran en
            // ella. Se recorre por índices
            // saltando las vacías, como
            // split(separator:) sin
            // omittingEmptySubsequences
            // en false. Mismas líneas y
            // misma parada.
            var inicioLinea = entorno.startIndex
            while inicioLinea < entorno.endIndex {
                if encontradas.count
                    == clavesBuscadas.count { break }
                // Por grafema, como split:
                // un CRLF es un solo
                // Character y no parte.
                var finLinea = inicioLinea
                while finLinea < entorno.endIndex,
                      entorno[finLinea] != "\n" {
                    finLinea = entorno.index(
                        after: finLinea)
                }
                let linea = entorno[
                    inicioLinea..<finLinea]
                inicioLinea = finLinea
                    < entorno.endIndex
                    ? entorno.index(after: finLinea)
                    : entorno.endIndex
                if linea.isEmpty { continue }
                let limpia = ModKits
                    .recortarJavaTrozo(linea)
                guard !limpia.hasPrefix("#"),
                      !limpia.utf8.contains(0),
                      let corte = limpia
                        .firstIndex(of: "=")
                else { continue }
                let claveLinea = ModKits
                    .recortarJavaTrozo(limpia[..<corte])
                // La buscada más larga tiene 20
                // bytes: una clave de megas no se
                // copia a String para no casar.
                // Tope por prefijo (r178-07.2):
                // utf8.count recorría entera una
                // clave de hasta 1 MiB por línea y
                // render para rechazarla por pasar
                // de 20, y la guarda del entorno
                // contaba entero un pegado de megas
                // antes de acotarlo a 1 MiB.
                guard claveLinea.utf8.prefix(21).count <= 20
                else { continue }
                // Sin copiar la clave por línea
                // (r180-07.3): cada línea con «=»
                // de un entorno de 1 MiB copiaba
                // su clave a String para mirar si
                // era una de tres; el trozo se
                // compara en el sitio y entra la
                // constante buscada, la misma.
                // Por índices (r203-07.8): el
                // for copiaba cada clave buscada
                // por línea del entorno (hasta
                // 1 MiB) y render para compararla.
                for indiceClave in clavesBuscadas.indices
                where claveLinea
                        == clavesBuscadas[indiceClave] {
                    encontradas.insert(
                        clavesBuscadas[indiceClave])
                    break
                }
            }
            return encontradas
            }()
            func manual(_ clave: String,
                        globalVale: Bool) -> Bool {
                // Un interruptor fijado con valor fuera de
                // formato (DM_FPS_LIMIT=1 de la versión
                // anterior, o vacío) se descarta al emitir
                // el env: anunciarlo como manual que manda
                // era falso y la página dejaba de prometer
                // su propio límite sin motivo. El mismo
                // juicio para la forma (r261-07.4):
                // un valor de catálogo/motor fuera
                // de formato o con NUL tampoco
                // sale (r253-07.1) y la nota decía
                // que una línea manual pisaba la
                // forma de esta página.
                func fijado(_ valores: [String: String]) -> Bool {
                    guard let valor = valores[clave]
                    else { return false }
                    return CatalogoInterruptores
                        .valorQueSale(clave: clave,
                                      valor: valor) != nil
                }
                if fijado(ajustes.wrappedValue.interruptores) {
                    return true
                }
                if globalVale,
                   fijado(tienda.ajustes
                       .interruptoresGlobales) {
                    return true
                }
                if clavesArchivo.contains(clave) {
                    return true
                }
                return clavesEntorno.contains(clave)
            }
            let manualFps = manual("DM_FPS_LIMIT",
                                   globalVale: false)
            let manualAspecto = manual("DM_VK_PICTURE_ASPECT",
                                       globalVale: true)
                || manual("DM_ASPECT_PLAN", globalVale: true)
            // Aspectos una vez por render
            // (r151-07.7): ofrecidos/queActuan se
            // recalculaban tres veces (selector,
            // nota y contains de «screen»).
            // QueActuan una vez y ofrecidos
            // desde él (r191-07.5): pedir
            // los dos escaneaba variantes
            // y etiquetas dos veces.
            let aspectosQueActuan =
                juego.catalogo.aspectosQueActuan
            let aspectosOfrecidos = juego.catalogo
                .aspectosOfrecidosDesde(
                    aspectosQueActuan)
            // Opciones y nota una vez
            // (r160-07.9): el map de opciones, el
            // contains de «screen», la suma de
            // arrays y el joined se rehacían en
            // cada render de Gráficos.
            // «screen» en la misma pasada
            // (r188-07.9): el contains lo
            // rebuscaba y la suma de arrays
            // copiaba los que actúan por render
            // de Gráficos solo para el joined.
            // Mismo texto y mismo orden.
            var hayScreen = false
            let opcionesAspecto = aspectosOfrecidos
                .map { aspecto in
                    if aspecto == "screen" {
                        hayScreen = true
                    }
                    return (valor: aspecto,
                     texto: aspecto == "screen"
                        ? "Forma de la pantalla (rellena la "
                            + "ventana; al arrancar"
                            + (juego.catalogo.planSinProbar
                                ? "; sin probar en este juego"
                                : "")
                            + ")"
                        : aspecto)
                }
            var textoAspectosQueActuan =
                aspectosQueActuan
                    .joined(separator: ", ")
            if hayScreen {
                if !aspectosQueActuan.isEmpty {
                    textoAspectosQueActuan += ", "
                }
                textoAspectosQueActuan +=
                    "Forma de la pantalla"
            }
            Section("Controlador") {
                LabeledContent("Controlador gráfico", value: "Metal")
                Text("En Android se elige un driver Turnip; en iPhone los gráficos "
                     + "van directos a Metal, sin driver que elegir.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
            if juego.catalogo.modoConsolaFijo {
                // ScreenMode.fixed: fila sin elección.
                LabeledContent(
                    "Modo consola",
                    value: "Portátil: este juego lo necesita "
                        + "(táctil o puntero)")
            } else {
                SelectorPredeterminado(
                    titulo: "Modo consola",
                    textoPredeterminado: tienda.ajustes
                        .modoConsolaGlobalEleccion?.rawValue
                        ?? "El de cada juego ("
                        + juego.catalogo.modoConsolaDefecto
                            .rawValue + ")",
                    opciones: opcionesModoConsolaPagina,
                    seleccion: ajustes.modoConsola)
            }
            if !juego.catalogo.modoConsolaNota.isEmpty {
                Section {
                    Text(juego.catalogo.modoConsolaNota)
                        .font(.caption)
                        .foregroundStyle(tema.texto2) // r265-07.1
                }
            }
            // Filas de Picture del original ausentes en
            // iOS (Resolution, Window, Motion clarity):
            // se declaran en vez de omitirlas. Sus
            // valores/herencia exactos no están en este
            // árbol y no se inventan; la escala, el
            // reescalador y la nitidez de abajo sí son
            // las filas del original que ya están.
            Section("Imagen del original") {
                LabeledContent("Resolución",
                               value: "Aún no en iOS")
                LabeledContent("Ventana",
                               value: "Aún no en iOS")
                LabeledContent("Claridad de movimiento",
                               value: "Aún no en iOS")
                Text("Estas filas del original todavía no están en iOS; no se fingen valores. La nitidez de abajo es la del reescalador FSR 1 del original, sin efecto en el present Metal todavía.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
            Section("Imagen") {
                // Pasos exactos del original, sin la posición
                // 1,75 que el deslizador ofrecía y luego saltaba.
                // «Predeterminado» como primera opción, como
                // en el menú en juego (r99): antes el get
                // enseñaba el valor global como elegido de
                // este juego y tocar esa misma fila no fijaba
                // nada (ya salía elegida), así que la elección
                // expresa se perdía al cambiar el global.
                Picker("Escala de resolución", selection: Binding<Double>(
                    get: { ajustes.wrappedValue.escalaResolucion
                        ?? -1 },
                    set: { ajustes.wrappedValue.escalaResolucion =
                        $0 < 0 ? nil : $0 })) {
                    Text("Predeterminado ("
                         + EscalaResolucion.texto(
                             tienda.ajustes
                                 .escalaResolucionGlobal)
                         + ")").tag(-1.0)
                    ForEach(EscalaResolucion.pasos, id: \.self) { paso in
                        Text(paso == 1.0 ? "1x (el del juego)"
                             : EscalaResolucion.texto(paso)).tag(paso)
                    }
                }
                Text("Bajar de 1x manda en el arranque (DM_RENDER_SCALE); "
                     + "subir de 1x no tiene lector en iOS y se guarda "
                     + "sin efecto en iOS, como en Ajustes › Gráficos.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
            // Nitidez tri-estado (GameUpscaler.sharp): sin
            // elección manda la global; la fila enseñaba
            // siempre «Predeterminada» aunque la global
            // dijera otra cosa.
            SelectorPredeterminado(
                titulo: "Nitidez",
                textoPredeterminado: Nitidez.pasos.first {
                    $0.valor == tienda.ajustes.nitidezGlobal
                }?.nombre ?? "Predeterminada",
                opciones: opcionesNitidezPagina,
                seleccion: ajustes.nitidezEleccion)
            Section {
                Text("Sin efecto en iOS todavía: en el original la "
                     + "nitidez solo sale con FSR 1 y es de su "
                     + "reescalador Vulkan; el present Metal aún "
                     + "no la lee.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
            // Los 6 modos del original (CrtFilter.MODES), con
            // «Predeterminado» primero: sin elección manda el
            // global. Viaja como DM_VK_CRT; el present Metal
            // aún no lo lee y no cambia la imagen.
            SelectorPredeterminado(
                titulo: "Filtro CRT",
                textoPredeterminado: FiltroCRT.texto(
                    tienda.ajustes.filtroCRTModo),
                opciones: opcionesCRTPagina,
                seleccion: ajustes.filtroCRTModo)
            Section {
                Text("Sin efecto en iOS todavía: el modo es como "
                     + "en Android, pero la imagen Metal aún no lo "
                     + "lee y no cambia la imagen.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
            SelectorPredeterminado(
                titulo: "Reescalador",
                textoPredeterminado: tienda.ajustes.reescaladorGlobal.rawValue,
                opciones: opcionesReescaladorPagina,
                seleccion: ajustes.reescalador)
            Section {
                Text("Donde el original usa SGSR 1 o FSR 1, en iPhone reescala "
                     + "MetalFX, el único con lector propio. Nativo deja "
                     + "el reescalador del juego; Bilineal y Vecino más "
                     + "cercano hoy hacen lo mismo que Nativo: su "
                     + "reescalado interno no tiene lector en iOS, sin "
                     + "efecto en iOS. La calidad por defecto es la "
                     + "original, sin recortes.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
            // Display por juego, como el original: forma,
            // tamaño y posición de este juego, o el
            // Predeterminado de Ajustes › Pantallas.
            SelectorPredeterminado(
                titulo: "Forma de la imagen",
                textoPredeterminado: tienda.ajustes.formaPantalla,
                // Rellenar guardada se conserva como en el
                // menú y en Ajustes; aquí caía en «ya no
                // se ofrece» y tocarla la borraba (r65).
                opciones: ajustes.wrappedValue
                        .formaPantallaEleccion == "Rellenar"
                    ? opcionesFormaPagina
                        + [(valor: "Rellenar",
                            texto: "Rellenar (guardado, sin efecto en iOS)")]
                    : opcionesFormaPagina,
                seleccion: ajustes.formaPantallaEleccion)
            Section("Tamaño y posición de la imagen") {
                // % una vez (r190-07.2), como en
                // Ajustes (r186-07.10): normalizado
                // y la interpolación se montaban
                // dos veces por render (VoiceOver
                // y texto). Mismo %.
                let porcentajeTamano =
                    "\(Int(TamanoImagen.normalizado(ajustes.wrappedValue.tamanoPantallaEleccion ?? tienda.ajustes.tamanoPantalla) * 100)) %"
                HStack {
                    Text("Tamaño")
                        .accessibilityHidden(true) // r262-07.5
                    Slider(value: Binding<Double>(
                        get: { TamanoImagen.normalizado(
                            ajustes.wrappedValue
                                .tamanoPantallaEleccion
                                ?? tienda.ajustes.tamanoPantalla) },
                        set: { ajustes.wrappedValue
                            .tamanoPantallaEleccion =
                            TamanoImagen.normalizado($0) }),
                           in: TamanoImagen.minimo...TamanoImagen.maximo,
                           step: TamanoImagen.paso)
                        .accessibilityLabel("Tamaño de la imagen")
                        .accessibilityValue(porcentajeTamano)
                    Text(porcentajeTamano)
                        .monospacedDigit()
                        .accessibilityHidden(true) // r262-07.5
                }
                if ajustes.wrappedValue.tamanoPantallaEleccion != nil {
                    Button("Predeterminado (\(Int(TamanoImagen.normalizado(tienda.ajustes.tamanoPantalla) * 100)) %)") {
                        ajustes.wrappedValue
                            .tamanoPantallaEleccion = nil
                    }
                }
                Text("Tamaño (50–100 % de 5 en 5) y posición mandan "
                     + "en este juego al arrancar y en vivo desde el "
                     + "menú; por debajo del 60 % el front lo deja "
                     + "en 60 %. La forma no tiene lector en iOS: "
                     + "Estirar se guarda sin cambiar la imagen; "
                     + "rellenar de verdad es «Forma de la "
                     + "pantalla» en Relación de aspecto, en "
                     + "juegos con plan o cámara.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
            SelectorPredeterminado(
                titulo: "Posición de la imagen",
                textoPredeterminado: tienda.ajustes.posicionPantalla,
                opciones: opcionesPosicionPagina,
                seleccion: ajustes.posicionPantallaEleccion)
            SelectorPredeterminado(
                titulo: "Relación de aspecto",
                textoPredeterminado: "La del juego",
                opciones: opcionesAspecto,
                seleccion: ajustes.relacionAspecto)
            Section {
                Text(aspectosQueActuan.isEmpty
                     ? "Este juego no trae plan de aspecto, "
                        + "cámara ni variante en su perfil: la "
                        + "forma se guarda y no cambia la "
                        + "imagen, como en el original, donde "
                        + "la fila solo sale en esos juegos."
                     : "Actúa en este juego ("
                        + textoAspectosQueActuan
                        + "): su perfil trae "
                        + (juego.catalogo.planAspecto.isEmpty
                           ? "cámara o variante de aspecto."
                           : "plan de aspecto y viaja como "
                                + "DM_ASPECT_PLAN al arrancar."))
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
                if manualAspecto {
                    Text("Tienes una línea manual de aspecto "
                         + "o de plan (DM_VK_PICTURE_ASPECT/"
                         + "DM_ASPECT_PLAN en Avanzado, en el "
                         + "entorno extra o en tu env.txt): "
                         + "manda ella al "
                         + "arrancar, por encima de esta forma.")
                        .font(.caption)
                        .foregroundStyle(tema.texto2) // r265-07.1
                }
            }
            if !overlaysPack.escenas.isEmpty
                || !juego.catalogo.escenas.isEmpty {
                SelectorPredeterminado(
                    titulo: "Escena 3D",
                    textoPredeterminado: "La paleta del juego",
                    // Dedup con conjunto en una
                    // pasada (r152-07.8): dos map,
                    // la concatenación y un
                    // contains lineal por opción
                    // (cuadrático) en cada render.
                    // La primera de cada nombre
                    // manda, como el reduce.
                    opciones: {
                        var vistas: Set<String> = []
                        var lista: [(valor: String,
                                     texto: String)] = []
                        // Por índices (r199-07.4):
                        // los for copiaban cada
                        // Escena/tupla por render
                        // de Gráficos para leer su
                        // nombre; la copia solo al
                        // entrar en la lista.
                        lista.reserveCapacity(
                            juego.catalogo.escenas.count
                                + overlaysPack
                                    .escenas.count)
                        for indiceEscena
                            in juego.catalogo
                                .escenas.indices
                        where vistas.insert(
                            juego.catalogo
                                .escenas[indiceEscena]
                                .nombre).inserted {
                            lista.append(
                                (valor: juego.catalogo
                                    .escenas[indiceEscena]
                                    .nombre,
                                 texto: juego.catalogo
                                    .escenas[indiceEscena]
                                    .etiqueta))
                        }
                        for indiceEscena
                            in overlaysPack
                                .escenas.indices
                        where vistas.insert(
                            overlaysPack
                                .escenas[indiceEscena]
                                .nombre).inserted {
                            lista.append(
                                (valor: overlaysPack
                                    .escenas[indiceEscena]
                                    .nombre,
                                 texto: overlaysPack
                                    .escenas[indiceEscena]
                                    .nombre))
                        }
                        return lista
                    }(),
                    seleccion: ajustes.escenaResolucion)
                Section {
                    Text(overlaysPack.escenas.isEmpty
                         ? "El perfil de este juego trae "
                            + "escenas 3D, pero este pack no "
                            + "trae sus overlays: construye de "
                            + "nuevo para usarlas; hasta "
                            + "entonces manda la paleta del "
                            + "juego."
                         : "La escena se dibuja a otra escala "
                            + "con el overlay que la "
                            + "construcción dejó en el pack; "
                            + "manda desde el próximo arranque, "
                            + "tras los mods y antes de la UI. "
                            + "Una línea DM_ROMFS_OVERLAY "
                            + "manual gana entera.")
                        .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
                }
            }
            if !overlaysPack.variantes.isEmpty
                || !juego.catalogo.variantes.isEmpty
                || overlaysPack.uiForma != nil
                || juego.catalogo.uiOtraForma {
                Section {
                    if !juego.catalogo.variantes.isEmpty {
                        Text("El perfil trae la variante "
                             // Unido en el sitio
                             // (r199-07.5): map+joined
                             // copiaba cada Variante
                             // y montaba una cadena
                             // por variante y render.
                             + {
                                 var unidas = ""
                                 for indiceVariante
                                     in juego.catalogo
                                         .variantes.indices {
                                     if indiceVariante > 0 {
                                         unidas += ", "
                                     }
                                     unidas += "«"
                                         + juego.catalogo
                                             .variantes[
                                                 indiceVariante]
                                             .nombre
                                         + "» ("
                                         + juego.catalogo
                                             .variantes[
                                                 indiceVariante]
                                             .etiqueta
                                         + ")"
                                 }
                                 return unidas
                             }()
                             + ": arranca su código y su RomFS "
                             + "con el límite o la forma de su "
                             + "etiqueta"
                             + (manualFps
                                ? ", y sigue a tu DM_FPS_LIMIT "
                                    + "manual"
                                : juego.catalogo.limiteFpsEfectivo(
                                    eleccion: nil,
                                    global: tienda.ajustes
                                        .limiteFpsGlobal) != nil
                                ? ", y su límite por defecto ya "
                                    + "la dispara sin que elijas "
                                    + "nada"
                                : "")
                             + ", desde el próximo arranque, "
                             + "como en el original; con otro "
                             + "valor, el juego tal cual."
                             + (overlaysPack.variantes.isEmpty
                                ? " Este pack no la trae: "
                                    + "construye de nuevo para "
                                    + "usarla."
                                : ""))
                            .font(.caption)
                            .foregroundStyle(tema.texto2) // r265-07.1
                    } else if !overlaysPack.variantes.isEmpty {
                        Text("Este pack trae la variante "
                             // Unido en el sitio
                             // (r199-07.5), como arriba.
                             + {
                                 var unidas = ""
                                 for indiceVariante
                                     in overlaysPack
                                         .variantes.indices {
                                     if indiceVariante > 0 {
                                         unidas += ", "
                                     }
                                     unidas += "«"
                                         + overlaysPack
                                             .variantes[
                                                 indiceVariante]
                                             .nombre
                                         + "»"
                                 }
                                 return unidas
                             }()
                             + ": con el límite de fps o la "
                             + "relación de aspecto de su nombre "
                             + "arranca su código y su RomFS "
                             + "desde el próximo arranque, como "
                             + "en el original; con otro valor, "
                             + "el juego tal cual.")
                            .font(.caption)
                            .foregroundStyle(tema.texto2) // r265-07.1
                    }
                    if overlaysPack.uiForma != nil {
                        Text("El pack trae la UI reanclada a "
                             + "otra forma: con una relación de "
                             + "aspecto distinta de 16:9 entra "
                             + "en el overlay de RomFS al "
                             + "arrancar.")
                            .font(.caption)
                            .foregroundStyle(tema.texto2) // r265-07.1
                    } else if juego.catalogo.uiOtraForma {
                        Text("El perfil de este juego trae la "
                             + "UI reanclada a otra forma, pero "
                             + "este pack no trae su overlay: "
                             + "construye de nuevo para usarla "
                             + "con una relación de aspecto "
                             + "distinta de 16:9.")
                            .font(.caption)
                            .foregroundStyle(tema.texto2) // r265-07.1
                    }
                }
            }
            SelectorPredeterminado(
                titulo: "Límite de fps",
                textoPredeterminado: juego.catalogo
                    .limiteFpsDefectoPerfil.map {
                        $0 == 0 ? "el del juego"
                            : "\($0) (perfil del juego)"
                    }
                    ?? juego.catalogo.limiteFpsEfectivo(
                        eleccion: nil,
                        global: tienda.ajustes
                            .limiteFpsGlobal).map {
                        $0 == 0 ? "El del juego" : "\($0)"
                    }
                    ?? (juego.catalogo.fpsObjetivoPerfil > 0
                        ? "el del juego "
                            + "(\(juego.catalogo.fpsObjetivoPerfil) fps de su perfil)"
                        : "60"),
                // Hz una vez (r152-07.7):
                // connectedScenes se recorría y
                // filtraba por cada límite
                // ofrecido en cada render.
                opciones: {
                    // r235 (01-1): la misma vía que el menú
                    // en el juego, con el tope de Low Power
                    // Mode; esta copia cruda decía 120 con
                    // la pantalla capada a 60.
                    let hz = hzPantallaTelefono()
                    return [(valor: 0,
                             texto: "El del juego")]
                        + juego.catalogo
                            .limitesFpsOfrecidos.map {
                                (valor: $0,
                                 texto: JuegoCatalogo
                                     .etiquetaLimite(
                                         $0, hz: hz))
                            }
                }(),
                seleccion: ajustes.limiteFps)
            if juego.catalogo.esLimitadoPerfil
                || juego.catalogo.fpsObjetivoPerfil > 0
                || manualFps {
                Section {
                    if manualFps {
                        Text("Tienes un DM_FPS_LIMIT manual "
                             + "(Avanzado, entorno extra o tu "
                             + "env.txt): "
                             + "manda él al arrancar, por "
                             + "encima de este límite, y la "
                             + "variante de fps sigue a ese "
                             + "valor manual.")
                            .font(.caption)
                            .foregroundStyle(tema.texto2) // r265-07.1
                    }
                    if juego.catalogo.esLimitadoPerfil
                        || juego.catalogo.fpsObjetivoPerfil > 0 {
                        Text(juego.catalogo.esLimitadoPerfil
                             ? "El perfil de este juego pone su "
                                + "límite por defecto y manda "
                                + "sobre el global, como en el "
                                + "original; «El del juego» es el "
                                + "modo del juego: sin límite ni "
                                + "objetivo, fotogramas como los "
                                + "pide el juego."
                             : "Sin elección manda el objetivo "
                                + "de \(juego.catalogo.fpsObjetivoPerfil) fps "
                                + "de su perfil (profile.bin).")
                            .font(.caption)
                            .foregroundStyle(tema.texto2) // r265-07.1
                    }
                }
            }
            Section("Velocidad") {
                Toggle("Mantener 60 fps", isOn: ajustes.mantener60)
                Toggle("Velocidad completa del juego", isOn: ajustes.velocidadCompleta)
                // Por rango, como el original (Prefs.DRS): el
                // tamaño de render más bajo, hasta el 100 %.
                // «Predeterminado» primero, como en el menú
                // en juego (r99): sin él el global salía como
                // elegido propio y tocar su fila no fijaba
                // la elección de este juego.
                Picker("Resolución dinámica", selection: Binding<Int>(
                    get: { ajustes.wrappedValue.resolucionDinamicaIndice
                        ?? -1 },
                    set: { ajustes.wrappedValue.resolucionDinamicaIndice =
                        $0 < 0 ? nil : $0 })) {
                    Text("Predeterminado ("
                         + ResolucionDinamica.texto(
                             tienda.ajustes
                                 .resolucionDinamicaIndiceGlobal)
                         + ")").tag(-1)
                    ForEach(ResolucionDinamica.minimos.indices,
                            id: \.self) { indice in
                        Text(ResolucionDinamica.texto(indice)).tag(indice)
                    }
                }
            }
            // Generación tri-estado: sin elección manda la
            // global; el interruptor enseñaba apagado aunque
            // la global estuviera encendida y no dejaba
            // volver a Predeterminado.
            SelectorPredeterminado(
                titulo: "Generación de fotogramas",
                textoPredeterminado: tienda.ajustes
                    .generacionFotogramasGlobal
                    ? "activada en todos los juegos"
                    : "apagada en todos los juegos",
                opciones: [(valor: true,
                            texto: "Activada en este juego"),
                           (valor: false,
                            texto: "Apagada en este juego")],
                seleccion: ajustes.generacionFotogramasEleccion)
            Section {
                Text("Sin Lossless.dll en iOS: la generación viaja como "
                     + "DM_FRAMEGEN al arranque, el método sobre Metal. "
                     + "Mantener 60 solo actúa en juegos de pasos "
                     + "enteros por fotograma y con límite de 60 o sin "
                     + "límite, velocidad completa en los de velocidad "
                     + "desacoplada y la resolución dinámica en los "
                     + "con filas de su perfil, como en el original, "
                     + "donde esas filas solo salen en esos juegos; "
                     + "en el resto se guardan sin cambiar nada.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
        }
        .onAppear {
            // Índice, no escaneo
            // (r184-07.6): first recorría
            // los hasta 10 000 juegos al
            // abrir Gráficos. Mismo titleID.
            let titleID = tienda.juego(
                id: juegoID)?.catalogo.titleID
                ?? juegoID
            clavesArchivo = CatalogoInterruptores
                .clavesManualesEnArchivos(titleID: titleID)
        }
    }
}

struct AreaMods: View {
    let juegoID: String
    var body: some View { ModsJuegoView(juegoID: juegoID) }
}

struct AreaPartidas: View {
    let juegoID: String
    var body: some View { PartidasJuegoView(juegoID: juegoID) }
}

struct AreaOpciones: View {
    @EnvironmentObject var tienda: Tienda
    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) } // r265-07.1
    let juegoID: String

    var body: some View {
        AreaBase(juegoID: juegoID, titulo: "Opciones del juego") { juego, ajustes in
            SelectorPredeterminado(
                titulo: "Idioma del juego",
                // El de la consola, con el resuelto si es el
                // del teléfono (GameLanguage.label, r62).
                textoPredeterminado: tienda.ajustes.idiomaConsola
                    == "Idioma del teléfono"
                    ? CatalogoInterruptores.etiquetaTelefono
                    : IdiomasConsola.nombre(
                        tienda.ajustes.idiomaConsola),
                opciones: opcionesIdiomaPagina,
                seleccion: ajustes.idiomaJuego)
            Section {
                Toggle("Trucos", isOn: ajustes.trucosActivados)
                // «Show in the game» (CheatsPage): las
                // pestañas Trucos y Mods del menú rápido,
                // para este juego; apagado las esconde y
                // los trucos encendidos siguen corriendo.
                Toggle("Mostrar en el juego",
                       isOn: ajustes.mostrarTrucosModsEnJuego)
                Text("Las pestañas Trucos y Mods del menú rápido, para este juego. Apagado las esconde; los trucos que encendiste siguen corriendo. El interruptor global está en Ajustes › App › Panel en el juego.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
                // Link Play solo sale en los juegos
                // compatibles, como en el original: la
                // misma puerta que Peanuts Local
                // (imports nn::ldn y local_play != "0",
                // LocalRed.ofreceLocal, con caché).
                if LocalRed.ofreceLocal(
                    juegoID: juegoID,
                    localPlay: juego.catalogo.localPlay) {
                    Toggle("Juego enlazado",
                           isOn: ajustes.linkPlay)
                }
            }
            // Tri-estado del original: la elección de este juego
            // manda; sin elección, el interruptor global.
            SelectorPredeterminado(
                titulo: "amiibo",
                textoPredeterminado: tienda.ajustes.amiiboGlobal
                    ? "activado en todos los juegos"
                    : "apagado en todos los juegos",
                opciones: [(valor: true, texto: "Activado en este juego"),
                           (valor: false, texto: "Apagado en este juego")],
                seleccion: ajustes.amiiboEleccion)
            Section {
                // La hora del día es global y concreta en el
                // original (TimeOfDay): no hay hora por juego
                // ni presets de mañana/noche.
                LabeledContent(
                    "Hora del día",
                    value: HoraConsola.etiqueta(
                        tienda.ajustes.horaDelDiaGlobal))
                Text("Se elige en Ajustes › Consola › Reloj: una fecha "
                     + "y hora concretas o el reloj del teléfono, para "
                     + "todos los juegos, como en el original.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
            Section {
                Text("Los interruptores propios del perfil de este juego "
                     + "todavía no están en iOS: en el original salen aquí "
                     + "solo en los juegos cuyo perfil los trae (edición "
                     + "Switch 2, vegetación completa, capas ocultas "
                     + "apagadas, archivos de trucos y los propios del "
                     + "perfil), y el catálogo iOS aún no los trae ni el "
                     + "motor los lee desde esta página. No se fingen. "
                     + "El idioma y amiibo mandan al arrancar; "
                     + "los trucos se sincronizan "
                     + "con su archivo. Juego enlazado solo sale en los "
                     + "juegos compatibles, como en el original; de "
                     + "momento solo ofrece la pestaña Jugadores del "
                     + "menú rápido y el motor aún no lo lee. La hora del "
                     + "día es la global de Ajustes › Consola; una hora "
                     + "propia por juego para los de ciclo día/noche "
                     + "todavía no está.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
        }
    }
}

struct AreaControles: View {
    @EnvironmentObject var tienda: Tienda
    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) } // r265-07.1
    let juegoID: String

    var body: some View {
        AreaBase(juegoID: juegoID, titulo: "Controles") { _, ajustes in
            Section {
                Toggle("Vibración", isOn: ajustes.vibracion)
                Toggle("Mando en pantalla", isOn: ajustes.controlesTactiles)
                if ajustes.wrappedValue.controlesTactiles {
                    // La de este juego sustituye a la de la
                    // disposición; sin elección manda esa
                    // (r63, antes multiplicaba).
                    let deDisposicion = tienda.superficie
                        .disposicion(paraJuego: juegoID)
                        .opacidadGlobal
                    // % una vez (r190-07.3): la
                    // interpolación se montaba dos
                    // veces por render (VoiceOver
                    // y texto). Mismo %.
                    let porcentajeOpacidad =
                        "\(Int(((ajustes.wrappedValue.opacidadControles ?? deDisposicion) * 100).rounded())) %"
                    HStack {
                        Text("Opacidad")
                            .accessibilityHidden(true) // r262-07.5
                        Slider(value: Binding<Double>(
                            get: { ajustes.wrappedValue
                                .opacidadControles
                                ?? deDisposicion },
                            set: { nuevo in
                                ajustes.wrappedValue
                                    .opacidadControles = nuevo
                                ajustes.wrappedValue
                                    .opacidadControlesFijada =
                                    true
                            }),
                               in: 0.1...1.0, step: 0.05)
                            .accessibilityLabel("Opacidad de los controles")
                            .accessibilityValue(
                                porcentajeOpacidad)
                        Text(porcentajeOpacidad)
                            .monospacedDigit()
                            .accessibilityHidden(true) // r262-07.5
                    }
                    if ajustes.wrappedValue
                        .opacidadControles != nil {
                        Button("Predeterminado (\(Int((deDisposicion * 100).rounded())) %)") {
                            ajustes.wrappedValue
                                .opacidadControles = nil
                            ajustes.wrappedValue
                                .opacidadControlesFijada = true
                        }
                    }
                }
                // Pasos del original (Prefs.MOTION_PCT); las
                // etiquetas Xbox ya no son una fila del original
                // (quedan como interruptor avanzado DM_XBOX_LABELS).
                Picker("Sensibilidad de movimiento",
                       selection: ajustes.sensibilidadMovimiento) {
                    ForEach(SensibilidadMovimiento.pasos, id: \.self) {
                        Text(SensibilidadMovimiento.texto($0)).tag($0)
                    }
                }
            }
            Section("Mando en pantalla") {
                NavigationLink("Editar disposición táctil") {
                    EditorTactilView(juegoID: juegoID)
                }
                Text("Cada botón por separado: arrastrar, tamaño, opacidad, "
                     + "color y ocultar, como el editor del original. La "
                     + "disposición guardada se dibuja y se toca sobre el "
                     + "juego real; vibración y movimiento van en vivo y "
                     + "la opacidad de este juego sustituye a la de la disposición.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
            Section("Disposición del mando en pantalla") {
                // Controller layout del original
                // (Estándar / La tuya / la del kit): el
                // selector todavía no está en iOS. La
                // disposición que se edita arriba es la
                // tuya (la de este juego o la global);
                // no se finge la estándar ni la del kit.
                LabeledContent("Disposición",
                               value: "La tuya")
                Text("En el original se elige entre Estándar, La tuya y la del kit. En iOS todavía no está ese selector: manda la disposición que editas en «Editar disposición táctil» (la de este juego o la global heredada).")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
            Section("Asignación de botones") {
                // Button mapping del original, botón a
                // botón: viaja como DM_PAD_MAP al
                // arrancar (input_map.h lo lee en
                // DmGamepad). Predeterminado = el botón
                // de siempre; Sin asignar = «none».
                // Por índices (r154-07.8), como
                // los pickers de Ajustes.
                ForEach(AsignacionBotones.fuentes.indices,
                        id: \.self) { indiceFuente in
                    let fuente = AsignacionBotones
                        .fuentes[indiceFuente]
                    Picker(fuente.1,
                           selection: Binding<String>(
                        get: {
                            ajustes.wrappedValue
                                .asignacionBotones[fuente.0]
                                ?? ""
                        },
                        set: { nuevo in
                            var mapa = ajustes.wrappedValue
                                .asignacionBotones
                            if nuevo.isEmpty
                                || nuevo == fuente.0 {
                                mapa[fuente.0] = nil
                            } else {
                                mapa[fuente.0] = nuevo
                            }
                            ajustes.wrappedValue
                                .asignacionBotones =
                                AsignacionBotones.valida(mapa)
                        })) {
                        Text("Predeterminado").tag("")
                        Text("Sin asignar").tag("none")
                        ForEach(AsignacionBotones
                                    .destinos.indices,
                                id: \.self) { indiceDestino in
                            Text(AsignacionBotones
                                    .destinos[indiceDestino].1)
                                .tag(AsignacionBotones
                                    .destinos[indiceDestino].0)
                        }
                    }
                }
                if !ajustes.wrappedValue
                    .asignacionBotones.isEmpty {
                    Button("Restablecer asignación") {
                        ajustes.wrappedValue
                            .asignacionBotones = [:]
                    }
                }
                Text("Reasigna los botones del mando físico para este juego, incluidos los traseros GL y GR de Switch 2. Se aplica al momento y queda guardada para el próximo arranque; una línea tuya en Avanzado o en tu env.txt gana sobre esta asignación.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
        }
    }
}

struct AreaAmiibo: View {
    @EnvironmentObject var tienda: Tienda
    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) } // r265-07.1
    let juegoID: String

    var body: some View {
        AreaBase(juegoID: juegoID, titulo: "amiibo") { _, ajustes in
            SelectorPredeterminado(
                titulo: "amiibo en este juego",
                textoPredeterminado: tienda.ajustes.amiiboGlobal
                    ? "activado en todos los juegos"
                    : "apagado en todos los juegos",
                opciones: [(valor: true, texto: "Activado en este juego"),
                           (valor: false, texto: "Apagado en este juego")],
                seleccion: ajustes.amiiboEleccion)
            Section {
                Toggle("amiibo (global)", isOn: $tienda.ajustes.amiiboGlobal)
                LabeledContent("amiibo virtual",
                               value: nombreAmiiboAsignado(
                                   tienda: tienda,
                                   juegoID: juegoID)
                                   ?? "Ninguno")
                NavigationLink("Colección y asignar a este juego") {
                    AmiiboColeccionView(juegoID: juegoID)
                }
            }
            Section {
                Text("En iPhone el amiibo es virtual, por software: no hay NFC "
                     + "de consola que fingir, igual que el modelo del original. "
                     + "Cuando el juego lo busca, la tarjeta del menú rápido "
                     + "lo coloca.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
        }
    }
}

struct AreaCompanion: View {
    let juegoID: String
    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) } // r265-07.1
    @Environment(\.dynamicTypeSize)
    private var tamanoTexto // r258-08.4/08.5
    @EnvironmentObject private var tienda: Tienda
    @Environment(\.scenePhase) private var faseEscena
    @State private var instalando = false
    @State private var aviso: String?
    @State private var catalogo: [CompanionRuntime.EntradaCatalogo]?
    @State private var trabajando = false
    @State private var instalado: CompanionRuntime.InstaladoEnDisco?
    @State private var estadoLinea: String?
    @State private var confirmarQuitarCompanion = false
    @State private var pendienteDescarga:
        CompanionRuntime.EntradaCatalogo?
    /// Foco VoiceOver del trabajo companion
    /// (r268-08.2): buscar/instalar/descargar
    /// apaga o sustituye el botón tocado y el
    /// progreso nacía arriba sin foco; va al
    /// progreso y vuelve al botón de origen (o a
    /// «Volver a buscar» si «Buscar» ya no está).
    /// Quitar companion borra su botón: va a
    /// «Instalar companion desde archivo».
    @AccessibilityFocusState
    private var focoVozCompanion: String?
    @State private var focoTrasTrabajo: String?
    /// Trabajo companion en curso por juego, fuera del
    /// estado de la vista: salir con el gesto atrás o
    /// cambiar de pestaña destruía `trabajando` (solo
    /// se escondía el botón) y al volver se podía
    /// lanzar otra instalación/descarga encima de la
    /// que seguía. Solo hilo principal (acciones,
    /// Task de la vista y MainActor.run).
    nonisolated(unsafe) private static var enCurso:
        Set<String> = []

    private func empezarTrabajo() -> Bool {
        guard !Self.enCurso.contains(juegoID) else {
            trabajando = true
            aviso = "Ya hay un trabajo con el companion "
                + "de este juego en marcha; espera a que "
                + "termine."
            return false
        }
        Self.enCurso.insert(juegoID)
        trabajando = true
        // Foco al progreso (r268-08.2), solo si
        // seguía en un botón de esta pantalla; el
        // destino de vuelta se guarda ahora.
        if let foco = focoVozCompanion {
            focoTrasTrabajo = foco
                == "buscar-companions"
                ? "volver-buscar-companions" : foco
            focoVozCompanion = "trabajando-companion"
        }
        return true
    }

    private func terminarTrabajo() {
        Self.enCurso.remove(juegoID)
        trabajando = false
    }

    var body: some View {
        AreaBase(juegoID: juegoID, titulo: "Pantalla compañera") { _, ajustes in
            Section {
                if trabajando {
                    // Sin esto, descargar/instalar (hasta
                    // 256 MB) solo apagaba los botones y
                    // escondía el atrás: la página parecía
                    // congelada y nada decía que seguía
                    // trabajando ni que había que esperar
                    // (r88; el resto de trabajos largos sí
                    // enseñan progreso o cambian su botón).
                    // En columna en tamaños
                    // accesibles (r258-08.4).
                    let disposicionTrabajando =
                        tamanoTexto
                            .isAccessibilitySize
                        ? AnyLayout(VStackLayout(
                            alignment: .leading,
                            spacing: 8))
                        : AnyLayout(HStackLayout(
                            spacing: 8))
                    disposicionTrabajando {
                        ProgressView()
                        Text("Trabajando con el companion… "
                             + "espera a que termine.")
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(
                        "Trabajando con el companion")
                    .accessibilityFocused(
                        $focoVozCompanion,
                        equals: "trabajando-companion") // r268-08.2
                }
                // Desde el disco, no desde el registro guardado:
                // si se borró a mano o se instaló fuera, manda
                // lo que hay en packs/peanuts.
                LabeledContent("Companion instalado",
                               value: instalado?.texto
                                   ?? "Ninguno en disco")
                if instalado == nil,
                   let registro = ajustes.wrappedValue.companionPaquete {
                    Text("El registro guardado decía «\(registro)», "
                         + "pero en disco no está: no se cargará nada.")
                        .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
                }
                Button("Instalar companion desde archivo (.dsmod.zip)") {
                    instalando = true
                }
                .disabled(trabajando)
                // Apagado con su motivo
                // (r258-08.1), como
                // r254-08.5: trabajando solo
                // se oía el título en gris.
                .accessibilityLabel(
                    "Instalar companion desde "
                    + "archivo (.dsmod.zip)"
                    + (trabajando
                       ? ": espera a que termine "
                           + "el trabajo con el "
                           + "companion" : ""))
                .accessibilityFocused(
                    $focoVozCompanion,
                    equals: "instalar-companion") // r268-08.2
                if instalado != nil
                    || ajustes.wrappedValue.companionPaquete != nil {
                    // Borra el paquete de disco: un toque
                    // accidental junto a «Instalar» lo
                    // quitaba sin preguntar y había que
                    // volver a instalarlo desde archivo o
                    // catálogo. Como los destructivos del
                    // original, primero se confirma.
                    Button("Quitar companion", role: .destructive) {
                        confirmarQuitarCompanion = true
                    }
                    .disabled(trabajando)
                    .accessibilityLabel(
                        "Quitar companion"
                        + (trabajando
                           ? ": espera a que "
                               + "termine el trabajo "
                               + "con el companion"
                           : "")) // r258-08.1
                    .accessibilityFocused(
                        $focoVozCompanion,
                        equals: "quitar-companion") // r268-08.2
                    .confirmationDialog(
                        "¿Quitar el companion?",
                        isPresented: $confirmarQuitarCompanion,
                        titleVisibility: .visible) {
                        Button("Seguir sin quitar", role: .cancel) {}
                        Button("Quitar companion",
                               role: .destructive) {
                            quitarCompanion(ajustes)
                        }
                    } message: {
                        Text("Se borra su paquete de packs/peanuts y su registro; el panel mostrará las estadísticas, como sin companion. Tu archivo original, fuera de Peanuts, no se toca.")
                    }
                }
                Toggle("Mostrar el companion", isOn: ajustes.panelCompanion)
                    .onChange(of: ajustes.wrappedValue.panelCompanion) {
                        _, _ in
                        estadoLinea = CompanionRuntime
                            .sincronizarLineaArranque(
                                tienda: tienda, juegoID: juegoID)
                    }
                if let estadoLinea {
                    Text(estadoLinea)
                        .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
                }
                Text("Qué muestra el panel lo decide el paquete del "
                     + "companion, como en el original; no hay un "
                     + "selector de mapa/equipo que la app pueda "
                     + "imponerle.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
            Section("Catálogo de companions") {
                if let catalogo {
                    if catalogo.isEmpty {
                        Text("No hay companion publicado para este juego.")
                            .foregroundStyle(tema.texto2) // r265-07.1
                    }
                    // Rebuscar sin salir y volver: con
                    // el catálogo ya bajado (también
                    // vacío) no había forma de pedirlo
                    // otra vez en esta página (r42).
                    Button("Volver a buscar companions") {
                        buscarCatalogo()
                    }
                    .disabled(trabajando)
                    .accessibilityLabel(
                        "Volver a buscar "
                        + "companions"
                        + (trabajando
                           ? ": espera a que "
                               + "termine el trabajo "
                               + "con el companion"
                           : "")) // r258-08.1
                    .accessibilityFocused(
                        $focoVozCompanion,
                        equals: "volver-buscar-companions") // r268-08.2
                    ForEach(catalogo) { entrada in
                        // Detalle una vez
                        // (r258-08.1): fila y
                        // etiqueta VoiceOver lo
                        // montaban dos veces.
                        let detalleCompanion =
                            textoFilaCompanion(entrada)
                        // Tocar la fila no descarga: primero el
                        // sí con tamaño y fuente, como el kit
                        // del feed. Antes un toque (o uno
                        // accidental) bajaba hasta 256 MB, con
                        // datos móviles también, e instalaba
                        // sustituyendo al companion que hubiera,
                        // sin enseñar ni el tamaño que el
                        // catálogo ya traía.
                        Button {
                            // Sin huella publicada no se
                            // instala (Installer.verify):
                            // decirlo aquí, no tras bajar
                            // hasta 256 MB para rechazarlo
                            // con un «descárgalo otra vez»
                            // que daría el mismo resultado.
                            // Y la dirección, como la exige
                            // la descarga (HTTPS en GitHub):
                            // el diálogo afirma «se descarga
                            // por HTTPS desde GitHub» y con
                            // otra dirección el rechazo
                            // llegaba tras el sí (r50, gemelo
                            // del kit del feed en Ajustes).
                            // Host sin caja (r205-07.1):
                            // «GitHub.com» es el mismo
                            // host y la puerta de
                            // descarga ya lo normaliza;
                            // el diálogo lo rechazaba.
                            let direccionValida =
                                URL(string: entrada.url).map {
                                    $0.scheme?.lowercased()
                                        == "https"
                                        && $0.host?.lowercased()
                                            == "github.com"
                                } ?? false
                            // La huella puede venir en el
                            // activo hermano «<zip>.sha256»
                            // (r71): exigir el digest aquí
                            // dejaba muerta esa entrada
                            // aunque descargar() la verifica
                            // igual (r73).
                            let huellaValida =
                                // Por bytes y prefijo
                                // (r179-07.4): count
                                // segmentaba por grafemas
                                // una huella de megas del
                                // catálogo al tocar la
                                // fila, y allSatisfy
                                // juzgaba Character a
                                // Character. Misma huella
                                // válida o no.
                                (entrada.sha256.map {
                                    $0.utf8.prefix(65).count
                                        == 64
                                        && $0.utf8.allSatisfy({
                                            (48...57)
                                                .contains($0)
                                                || (65...70)
                                                    .contains($0)
                                                || (97...102)
                                                    .contains($0)
                                        })
                                } ?? false)
                                || (entrada.sha256URL.flatMap {
                                    URL(string: $0) }.map {
                                    $0.scheme?.lowercased()
                                        == "https"
                                        && $0.host?.lowercased()
                                            == "github.com"
                                } ?? false)
                            if huellaValida, direccionValida {
                                pendienteDescarga = entrada
                            } else if !direccionValida {
                                aviso = "El catálogo no da una "
                                    + "dirección HTTPS de GitHub "
                                    + "para «\(entrada.paquete)», "
                                    + "así que no se descarga. "
                                    + "Instálalo desde archivo si "
                                    + "lo tienes."
                            } else {
                                aviso = "El catálogo no publica "
                                    + "la huella SHA-256 de "
                                    + "«\(entrada.paquete)», así que "
                                    + "no se descarga ni se instala "
                                    + "sin verificar. Instálalo "
                                    + "desde archivo si lo tienes."
                            }
                        } label: {
                            // En columna en
                            // tamaños accesibles
                            // (r258-08.5): paquete
                            // y detalle se
                            // repartían el ancho
                            // con el icono, como
                            // la fila del feed de
                            // r248-08.1.
                            let disposicionFila =
                                tamanoTexto
                                    .isAccessibilitySize
                                ? AnyLayout(
                                    VStackLayout(
                                        alignment:
                                            .leading,
                                        spacing: 4))
                                : AnyLayout(
                                    HStackLayout())
                            disposicionFila {
                                VStack(alignment: .leading) {
                                    Text(entrada.paquete)
                                    Text(detalleCompanion)
                                        .font(.caption)
                                        .foregroundStyle(tema.texto2) // r265-07.1
                                }
                                if !tamanoTexto
                                    .isAccessibilitySize {
                                    Spacer()
                                }
                                Image(systemName: "arrow.down.circle")
                                    .accessibilityHidden(true)
                            }
                        }
                        .disabled(trabajando)
                        // Con paquete y motivo
                        // (r258-08.1): apagada
                        // solo se oía en gris y
                        // encendida no decía que
                        // primero pide el sí.
                        .accessibilityLabel(
                            entrada.paquete + ". "
                            + detalleCompanion
                            + (trabajando
                               ? ". Espera a que "
                                   + "termine el "
                                   + "trabajo con el "
                                   + "companion"
                               : ""))
                        .accessibilityHint(
                            trabajando
                            ? "Espera a que termine "
                                + "el trabajo con el "
                                + "companion."
                            : "Abre el diálogo de "
                                + "permiso; todavía "
                                + "no descarga nada.")
                        .accessibilityFocused(
                            $focoVozCompanion,
                            equals: "entrada-companion-"
                                + entrada.paquete) // r268-08.2
                    }
                } else {
                    Button("Buscar companions para este juego") {
                        buscarCatalogo()
                    }
                    .disabled(trabajando)
                    .accessibilityLabel(
                        "Buscar companions para "
                        + "este juego"
                        + (trabajando
                           ? ": espera a que "
                               + "termine el trabajo "
                               + "con el companion"
                           : "")) // r258-08.1
                    .accessibilityFocused(
                        $focoVozCompanion,
                        equals: "buscar-companions") // r268-08.2
                    Text("Solo se consulta el catálogo cuando lo pides; "
                         + "nada se descarga sin tocar una entrada.")
                        .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
                }
            }
            Section("En el juego") {
                NavigationLink("Vista previa: menús, panel y superposición") {
                    VistaPreviaEnJuegoView(juegoID: juegoID)
                }
            }
            Section {
                Text("En Android va en la segunda pantalla; en tu iPhone va en "
                     + "un panel dentro del juego, leído en vivo como el original. "
                     + "Sin companion, el panel muestra las estadísticas. "
                     + "Instalar desde archivo no necesita internet: el paquete "
                     + "se comprueba entero (juego, versión, huella de su "
                     + "módulo) y queda activo junto al pack, donde el "
                     + "runtime lo busca al arrancar. Un companion que "
                     + "necesita su módulo Android no carga en iOS y el "
                     + "panel lo dice tal cual.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
        }
        .fileImporter(isPresented: $instalando, allowedContentTypes: [.item, .zip],
                      allowsMultipleSelection: false) { resultado in
            switch resultado {
            case .success(let urls):
                if let url = urls.first {
                    instalarArchivo(url)
                } else {
                    aviso = "El selector no devolvió ningún archivo. "
                        + "Inténtalo de nuevo."
                }
            case .failure(let error):
                aviso = mensajeErrorSelector(error,
                                             que: "el companion")
            }
        }
        .alert("Pantalla compañera", isPresented: Binding(
                    get: { aviso != nil }, set: { if !$0 { aviso = nil } })) {
            Button("Vale", role: .cancel) {}
        } message: { Text(aviso ?? "") }
        .confirmationDialog(
            "¿Descargar e instalar este companion?",
            isPresented: Binding(
                get: { pendienteDescarga != nil },
                set: { if !$0 { pendienteDescarga = nil } }),
            titleVisibility: .visible) {
            Button("Descargar e instalar") {
                if let entrada = pendienteDescarga {
                    pendienteDescarga = nil
                    // Origen del foco (r268-08.2):
                    // con el diálogo abierto el foco
                    // ya no está en la entrada.
                    focoVozCompanion =
                        "entrada-companion-"
                        + entrada.paquete
                    descargar(entrada)
                }
            }
            Button("Cancelar", role: .cancel) {
                pendienteDescarga = nil
            }
        } message: {
            Text(textoPermisoCompanion(pendienteDescarga))
        }
        .onAppear {
            trabajando = Self.enCurso.contains(juegoID)
            refrescar()
        }
        // r229-07.2: recreada la vista con el trabajo
        // en curso, trabajando nacía true pero el
        // terminarTrabajo de la vista que lo lanzó
        // apagaba su estado, no este: quedaba
        // «trabajando» (botones y atrás apagados)
        // hasta salir y volver. Se sondea el conjunto.
        .task(id: trabajando) {
            guard trabajando else { return }
            while Self.enCurso.contains(juegoID) {
                // r266 (01-4): tolerancia como el sondeo
                // del constructor; solo se mira si el
                // trabajo sigue en el conjunto.
                try? await Task.sleep(
                    for: .milliseconds(500),
                    tolerance: .milliseconds(100))
                if Task.isCancelled { return }
            }
            trabajando = false
            refrescar()
        }
        // Vuelta del foco al terminar
        // (r268-08.2), también cuando el fin lo
        // detecta el sondeo de arriba y no
        // terminarTrabajo de esta instancia. El
        // aviso de fin se enseña igual; al
        // cerrarlo el foco queda en el destino.
        // «Volver a buscar» solo existe con
        // catálogo: si buscar falló sin catálogo,
        // se vuelve a «Buscar».
        .onChange(of: trabajando) { _, ahora in
            if !ahora,
               focoVozCompanion
                   == "trabajando-companion" {
                focoVozCompanion =
                    focoTrasTrabajo
                        == "volver-buscar-companions"
                        && catalogo == nil
                    ? "buscar-companions"
                    : focoTrasTrabajo
                        ?? "instalar-companion"
                focoTrasTrabajo = nil
            }
        }
        // Instalado en otra ventana/app con esta
        // página abierta: al volver a activa se
        // relee el disco, no solo en onAppear (r42).
        .onChange(of: faseEscena) { _, nueva in
            if nueva == .active { refrescar() }
        }
        // Sin atrás mientras instala/descarga: salir
        // destruía el estado, el aviso de fin se perdía
        // y al volver se podía lanzar otra instalación
        // encima de la que seguía en marcha (r35).
        .navigationBarBackButtonHidden(trabajando)
    }

    private func refrescar() {
        instalado = CompanionRuntime.instaladoEnDisco(titleID: juegoID)
        estadoLinea = CompanionRuntime.sincronizarLineaArranque(
            tienda: tienda, juegoID: juegoID)
    }

    /// Quitar veraz: el registro solo se limpia si en disco ya
    /// no queda companion (quitado ahora o ausente de antes); si
    /// la carpeta sigue ahí, se dice y el registro se queda.
    private func quitarCompanion(_ ajustes: Binding<AjustesJuego>) {
        // Su botón desaparece al quitar
        // (r268-08.2); si falla y sigue, el foco
        // vuelve igual a «Instalar» tras el aviso.
        focoVozCompanion = "instalar-companion"
        let resultado = CompanionRuntime.quitar(titleID: juegoID)
        let quitadas = resultado.quitadas
        instalado = CompanionRuntime.instaladoEnDisco(titleID: juegoID)
        if quitadas < 0 || instalado != nil {
            aviso = "No se pudo quitar el companion: su carpeta "
                + "sigue en packs/peanuts. El registro no se ha "
                + "limpiado."
            return
        }
        ajustes.wrappedValue.companionPaquete = nil
        ajustes.wrappedValue.companionBookmark = nil
        // r252 (05-2): el disco ya se quitó; sin volcar,
        // morir en la pausa de guardado resucitaba el
        // registro de un companion que ya no está.
        tienda.guardarEstadoAhora()
        // Un activo enlace retirado se dice como tal
        // (r107, 05-4): no era una carpeta quitada.
        aviso = quitadas > 0
            ? "Companion quitado de disco. El panel mostrará las "
              + "estadísticas, como sin companion."
              + (resultado.enlaces > 0
                 ? " También se retiró un enlace con su nombre."
                 : "")
            : resultado.enlaces > 0
            ? "En disco solo había un enlace con el nombre del "
              + "companion y se ha retirado; el registro guardado "
              + "se ha limpiado."
            : "En disco no había companion que quitar; el registro "
              + "guardado se ha limpiado."
    }

    /// Archivo elegido: leer + decidir + instalar de verdad
    /// (CompanionRuntime). Si se rechaza, el motivo exacto y no
    /// se registra nada como instalado.
    private func instalarArchivo(_ url: URL) {
        guard empezarTrabajo() else { return }
        let marca = tienda.bookmark(de: url)
        Task.detached(priority: .userInitiated) {
            let accediendo = url.startAccessingSecurityScopedResource()
            defer {
                if accediendo { url.stopAccessingSecurityScopedResource() }
            }
            do {
                // Mismo tope que la descarga del catálogo
                // (256 MiB): elegir un archivo de gigas por
                // error no debe tumbar la app por memoria.
                guard let datos = url.datosSiNoPasaDe(256 << 20)
                else {
                    throw CompanionRuntime.Rechazo.danado(
                        "pasa de 256 MB: no es un companion")
                }
                let info = try CompanionRuntime.instalar(
                    datos: datos, nombreArchivo: url.lastPathComponent,
                    para: juegoID)
                await MainActor.run {
                    registrar(info, marca: marca)
                    aviso = "Companion instalado: \(info.paqueteArchivo ?? info.nombre) "
                        + "\(info.version). Entrará al arrancar el juego."
                    terminarTrabajo()
                }
            } catch let rechazo as CompanionRuntime.Rechazo {
                await MainActor.run {
                    aviso = rechazo.texto
                    // r252 (05-2): si la vuelta atrás del
                    // intercambio también falló, el anterior
                    // quedó en .old y la fila seguía
                    // enseñándolo como activo; refrescar
                    // repara el .old y dice lo que hay.
                    refrescar()
                    terminarTrabajo()
                }
            } catch {
                await MainActor.run {
                    aviso = mensajeErrorArchivo(
                        error, accion: "leer ese archivo",
                        consejo: "Comprueba que sigue donde estaba "
                            + "y vuelve a elegirlo.")
                    refrescar() // r252 (05-2)
                    terminarTrabajo()
                }
            }
        }
    }

    private func textoFilaCompanion(
        _ entrada: CompanionRuntime.EntradaCatalogo) -> String {
        entrada.tamano > 0
            ? "Versión \(entrada.version) · "
                + textoTamanoArchivo(Int64(entrada.tamano))
            : "Versión \(entrada.version)"
    }

    private func textoPermisoCompanion(
        _ entrada: CompanionRuntime.EntradaCatalogo?) -> String {
        guard let entrada else { return "" }
        var texto = "«\(entrada.paquete)», versión "
            + "\(entrada.version)"
        texto += entrada.tamano > 0
            ? " (" + textoTamanoArchivo(
                Int64(entrada.tamano)) + ")"
            : " (el catálogo no publica su tamaño; tope 256 MB)"
        texto += ". Se descarga por HTTPS desde GitHub "
            + "(eden-duo-companions) y se comprueba su huella "
            + "SHA-256 antes de instalarlo. Sustituye al "
            + "companion instalado de este juego, si lo hay."
        return texto
    }

    private func buscarCatalogo() {
        guard empezarTrabajo() else { return }
        // r247 (05-1): Task a secas reanudaba fuera del
        // principal tras el await (gemelo de r205, 05-4) y
        // terminarTrabajo mutaba enCurso/trabajando desde
        // otro hilo, contra el «solo hilo principal» de
        // enCurso: un doble tap podía competir con ese
        // borrado y lanzar otro trabajo companion encima.
        Task { @MainActor in
            do {
                catalogo = try await CompanionRuntime.catalogo(
                    titleID: juegoID)
            } catch let rechazo as CompanionRuntime.Rechazo {
                aviso = rechazo.texto
            } catch {
                aviso = "El catálogo no respondió. Comprueba tu "
                    + "conexión y vuelve a pedirlo."
            }
            terminarTrabajo()
        }
    }

    private func descargar(_ entrada: CompanionRuntime.EntradaCatalogo) {
        guard empezarTrabajo() else { return }
        // r247 (05-1): idem buscarCatalogo; además
        // registrar toca Tienda (@MainActor) tras el await.
        Task { @MainActor in
            do {
                let info = try await CompanionRuntime.descargar(entrada)
                registrar(info, marca: nil)
                aviso = "Companion descargado e instalado: "
                    + "\(entrada.paquete) \(info.version). Entrará al "
                    + "arrancar el juego."
            } catch let rechazo as CompanionRuntime.Rechazo {
                aviso = rechazo.texto
                refrescar() // r252 (05-2): como al instalar de archivo
            } catch {
                aviso = "La descarga no llegó entera; no se ha "
                    + "instalado nada. Comprueba tu conexión y "
                    + "vuelve a tocar la entrada para reintentarlo."
                refrescar() // r252 (05-2)
            }
            terminarTrabajo()
        }
    }

    private func registrar(_ info: CompanionRuntime.Info, marca: Data?) {
        guard let ajustes = tienda.ajustesDeJuego(id: juegoID)
        else { return }
        ajustes.wrappedValue.companionPaquete =
            "\(info.paqueteArchivo ?? info.nombre) \(info.version)"
        ajustes.wrappedValue.companionBookmark = marca
        // r252 (05-2): ya está activo en disco; sin
        // volcar, morir en la pausa dejaba el registro
        // del anterior sobre el companion nuevo.
        tienda.guardarEstadoAhora()
        instalado = CompanionRuntime.instaladoEnDisco(titleID: juegoID)
    }
}

struct AreaConstruir: View {
    @Environment(\.dynamicTypeSize)
    private var tamanoTexto // r258-08.4
    @EnvironmentObject var tienda: Tienda
    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) } // r265-07.1
    @ObservedObject private var constructor = ConstructorJuego.compartido
    let juegoID: String
    @State private var aviso: String?
    @State private var confirmarIgualmente = false
    @State private var juegoPendiente: JuegoBiblioteca?
    @State private var eligiendoKit = false
    @State private var importandoKit = false

    var body: some View {
        AreaBase(juegoID: juegoID, titulo: "Construir") { juego, _ in
            Section("Archivos encontrados") {
                // Una pasada (r184-07.8):
                // archivoBase se buscaba dos
                // veces y archivosDLC se
                // filtraba dos (isEmpty y
                // ForEach) sobre hasta 4 096
                // archivos en cada render.
                // Primeros de cada tipo y DLC
                // en orden, como las
                // propiedades de siempre.
                // Por índices (r199-07.3): el
                // for copiaba cada ArchivoJuego
                // (hasta 4 096, cuatro cadenas)
                // por render para leer su tipo;
                // la copia solo en la tarjeta.
                let archivos = {
                    var base: Int?
                    var actualizacion: Int?
                    var construido: Int?
                    var dlcs: [Int] = []
                    for indiceArchivo
                        in juego.archivos.indices {
                        switch juego.archivos[
                            indiceArchivo].tipo {
                        case .base, .carpeta:
                            if base == nil {
                                base = indiceArchivo
                            }
                        case .actualizacion:
                            if actualizacion == nil {
                                actualizacion =
                                    indiceArchivo
                            }
                        case .construido:
                            if construido == nil {
                                construido =
                                    indiceArchivo
                            }
                        case .dlc:
                            dlcs.append(indiceArchivo)
                        default:
                            break
                        }
                    }
                    return (base, actualizacion,
                            construido, dlcs)
                }()
                // Solo .nup: es el construido, no un «Base: No
                // encontrado» cuando sí se puede construir.
                if archivos.0 == nil,
                   let construido = archivos.2 {
                    tarjetaArchivo(
                        "Construido (.nup)",
                        juego.archivos[construido])
                } else {
                    tarjetaArchivo(
                        "Base",
                        archivos.0.map {
                            juego.archivos[$0]
                        })
                }
                tarjetaArchivo(
                    "Actualización",
                    archivos.1.map {
                        juego.archivos[$0]
                    })
                if archivos.3.isEmpty {
                    LabeledContent("DLC", value: "Ninguno")
                } else {
                    ForEach(archivos.3, id: \.self) {
                        indiceDlc in
                        tarjetaArchivo(
                            "DLC",
                            juego.archivos[indiceDlc])
                    }
                }
            }
            Section {
                LabeledContent("Estado", value: juego.textoEstado)
                LabeledContent("Versión con perfil",
                               value: juego.textoVersionPerfil)
                if let detectada = juego.versionDetectada {
                    LabeledContent("Versión de tu copia", value: detectada)
                }
                Button(juego.estaListo ? "Construir de nuevo" : "Construir") {
                    construir(juego)
                }
                Text("Se construye en el propio iPhone, sin subir nada: tus claves "
                     + "y tu juego nunca salen del dispositivo. En Android tarda "
                     + "de 5 a 40 minutos según el juego.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
            Section("Construcción en este iPhone") {
                if importandoKit {
                    // En columna en tamaños
                    // accesibles (r258-08.4),
                    // como en Importar.
                    let disposicionImportando =
                        tamanoTexto
                            .isAccessibilitySize
                        ? AnyLayout(VStackLayout(
                            alignment: .leading,
                            spacing: 8))
                        : AnyLayout(HStackLayout(
                            spacing: 8))
                    disposicionImportando {
                        ProgressView()
                        Text("Importando el kit… "
                             + "espera a que termine.")
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Importando el kit")
                }
                // «Usar un archivo de kit…» (r26): sin asignar
                // el botón de la tarjeta no aparecía nunca y el
                // kit local solo entraba si ya estaba registrado
                // al encolar. El selector importa y registra el
                // .pnk con la misma vía que Importar; el trabajo
                // que espera permiso no lo recoge a mitad (su
                // ruta local se fijó al encolar, ConstructorJuego
                // excluido), así que el aviso dice reencolar.
                // Solo la tarjeta de ESTE juego (r98): el
                // constructor es compartido y en la página de
                // otro juego enseñaba sus etapas con «Listo
                // para jugar» y sus botones de permitir kit y
                // cancelar actuando sobre aquel trabajo.
                if constructor.titleIDActual.isEmpty
                    || constructor.titleIDActual
                        == juego.catalogo.titleID {
                    VistaConstructorJuego(
                        constructor: constructor,
                        usarArchivoDeKit: { eligiendoKit = true })
                } else {
                    Text("El trabajo de construcción que se "
                         + "sigue ahora es de «"
                         + (constructor.nombreJuego.isEmpty
                            ? "otro juego"
                            : constructor.nombreJuego)
                         + "», no de este juego: su progreso, "
                         + "su permiso de kit y cancelar están "
                         + "en Biblioteca y en la página de ese "
                         + "juego. Desde aquí no se toca ese "
                         + "trabajo.")
                        .font(.caption)
                        .foregroundStyle(tema.texto2) // r265-07.1
                    if constructor.enCola > 0 {
                        Text("En cola: \(numeroEspanol(constructor.enCola))") // r279 (07-1): la cola llega a 1.000 y salia cruda, como en Constructor antes de r260
                            .font(.caption)
                            .foregroundStyle(tema.texto2) // r265-07.1
                    }
                }
            }
        }
        // r229-08.1: gemelo de ImportarView: al
        // recrearse la vista, importandoKit nacía
        // false con la importación global en curso.
        .onAppear {
            importandoKit =
                ImportarView.hayImportacionKitEnCurso
        }
        .task(id: importandoKit) {
            guard importandoKit else { return }
            while ImportarView.hayImportacionKitEnCurso {
                try? await Task.sleep(
                    for: .milliseconds(500),
                    tolerance: .milliseconds(100)) // r266 (01-4)
                if Task.isCancelled { return }
            }
            importandoKit = false
        }
        .navigationBarBackButtonHidden(importandoKit)
        .alert("Construir", isPresented: Binding(
                    get: { aviso != nil }, set: { if !$0 { aviso = nil } })) {
            Button("Vale", role: .cancel) {}
        } message: { Text(aviso ?? "") }
        .alert("Construir igualmente", isPresented: $confirmarIgualmente) {
            Button("Cancelar", role: .cancel) {}
            Button("Construir igualmente") { avisoMotor(juegoPendiente) }
        } message: {
            Text("La versión de tu copia no es la probada. "
                 + "Puede que no arranque o que dibuje mal.")
        }
        .fileImporter(isPresented: $eligiendoKit,
                      allowedContentTypes: [.item],
                      allowsMultipleSelection: false) { resultado in
            switch resultado {
            case .success(let urls):
                guard let url = urls.first else {
                    aviso = "El selector no devolvió ningún archivo. "
                        + "Inténtalo de nuevo."
                    return
                }
                importandoKit = true
                // Anuncio al empezar aquí
                // (r254-08.4, corregido
                // r255-08.4): iba en onChange
                // y también sonaba al entrar
                // en la página con una
                // importación ya en curso
                // (onAppear la sincroniza),
                // como si acabara de empezar.
                AccessibilityNotification
                    .Announcement(
                        "Importando el kit: espera "
                        + "a que termine.")
                    .post()
                ImportarView.importarKitEnSegundoPlano(
                    url, tienda: tienda,
                    titleEsperado: juego.catalogo.titleID
                ) { mensaje, registrado in
                    importandoKit = false
                    // Las instrucciones de reencolar solo si
                    // el kit quedó registrado: tras un fallo
                    // mandaban a encolar sin kit (r29).
                    aviso = mensaje
                        + (registrado
                           ? " Si es el kit de este juego y la tarjeta "
                               + "espera permiso, toca «No descargar nada» y "
                               + "luego Construir: se encolará con ese kit "
                               + "local sin descargar nada."
                           : "")
                }
            case .failure(let error):
                aviso = mensajeErrorSelector(error, que: "el kit")
            }
        }
    }

    @ViewBuilder
    private func tarjetaArchivo(_ titulo: String, _ archivo: ArchivoJuego?) -> some View {
        if let archivo {
            VStack(alignment: .leading, spacing: 2) {
                Text(titulo).font(.subheadline.bold())
                Text(textoSeguroAcotado(archivo.nombre, maximo: 512)).font(.caption)
                Text(archivo.rutaRelativa)
                    .font(.caption2).foregroundStyle(tema.texto2) // r265-07.1
            }
            // Una parada (r262-08.4): título,
            // nombre y ruta eran tres sueltas
            // por archivo, contra el
            // «No encontrado» de al lado, que
            // ya es una (LabeledContent).
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                titulo + ": "
                + textoSeguroAcotado(
                    archivo.nombre, maximo: 512)
                + ". " + archivo.rutaRelativa)
        } else {
            LabeledContent(titulo, value: "No encontrado")
        }
    }

    private func construir(_ juego: JuegoBiblioteca) {
        if !tienda.clavesImportadas || !tienda.firmwareImportado {
            aviso = "Antes de construir hacen falta tus claves (prod.keys) y tu "
                + "firmware. Añádelos en Importar."
        } else if juego.estado == .versionNoProbada
                    || (juego.tienePerfil
                        && juego.versionDetectada.map {
                            !juego.catalogo
                                .versionConPerfil($0)
                        } == true) {
            // También listo: reconstruir la copia de otra
            // versión pide el «Construir igualmente».
            juegoPendiente = juego
            confirmarIgualmente = true
        } else {
            avisoMotor(juego)
        }
    }

    private func avisoMotor(_ juego: JuegoBiblioteca?) {
        guard let juego else {
            aviso = "Elige un juego de tu biblioteca para construirlo."
            return
        }
        if let motivo = constructor.construir(juego: juego, tienda: tienda) {
            aviso = motivo
        } else {
            aviso = "Construcción en cola en este iPhone. Los pasos y el "
                + "permiso del kit, si hace falta, están en «Construcción "
                + "en este iPhone», aquí abajo."
        }
    }
}

struct AreaArchivos: View {
    @EnvironmentObject var tienda: Tienda
    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) } // r265-07.1
    let juegoID: String
    @State private var aviso: String?
    @State private var eligiendoCaratula = false
    @State private var confirmarQuitarCaratula = false
    /// Foco al quitar la carátula
    /// (r270-07.3): su botón desaparece y
    /// el foco quedaba sin destino, gemelo
    /// de «Quitar companion» (r268-08.2).
    @AccessibilityFocusState
    private var focoVozArchivos: String?
    /// nil = revisando; la revisión recorre el pack y no
    /// va en cada render.
    @State private var packExportable: Bool?

    var body: some View {
        AreaBase(juegoID: juegoID, titulo: "Archivos") { juego, _ in
            Section("En tu carpeta de juegos") {
                if juego.archivos.isEmpty {
                    Text("Sin archivos encontrados.").foregroundStyle(tema.texto2) // r265-07.1
                } else {
                    ForEach(juego.archivos) { archivo in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(textoSeguroAcotado(archivo.nombre, maximo: 512))
                            Text("\(archivo.tipo.rawValue) · \(archivo.formato) · "
                                 + archivo.rutaRelativa)
                                .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
                        }
                        // Una parada (r262-08.4),
                        // como la tarjeta de
                        // Construir: nombre y
                        // detalle eran dos sueltas
                        // por archivo (hasta 4.096).
                        .accessibilityElement(
                            children: .ignore)
                        .accessibilityLabel(
                            textoSeguroAcotado(
                                archivo.nombre,
                                maximo: 512)
                            + ". \(archivo.tipo.rawValue) "
                            + "· \(archivo.formato) · "
                            + archivo.rutaRelativa)
                    }
                }
                Button("Volver a escanear la carpeta") { tienda.escanear() }
                    .disabled(tienda.escaneando)
                    // Motivo en la etiqueta
                    // (r240-08.5), como en Ajustes:
                    // escaneando, solo se oía el
                    // título en gris.
                    .accessibilityLabel(
                        tienda.escaneando
                            ? "Volver a escanear la "
                                + "carpeta: ya se está "
                                + "escaneando"
                            : "Volver a escanear la "
                                + "carpeta")
                SenalEscaneo()
            }
            Section("Carátula") {
                Button("Elegir carátula propia") { eligiendoCaratula = true }
                    .accessibilityFocused(
                        $focoVozArchivos,
                        equals: "elegir-caratula")
                if tienda.tieneCaratulaPropia(id: juegoID) {
                    Button("Quitar la carátula propia",
                           role: .destructive) {
                        confirmarQuitarCaratula = true
                    }
                }
                Text("Si tu carpeta trae una imagen (cover.jpg, icon.png o una con "
                     + "el nombre del juego), la biblioteca la usa sola.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
            Section("Pack") {
                LabeledContent("Dónde vive",
                               value: "Archivos › Peanuts › packs › "
                                   + juego.catalogo.titleID)
                if let pack = RutasJuego.pack(titleID: juego.catalogo.titleID),
                   FileManager.default.fileExists(atPath: pack.path) {
                    if ConstructorJuego.compartido
                        .motivoSiYaEnCola(
                            titleID: juego.catalogo.titleID,
                            nombre: juego.catalogo.nombre) != nil {
                        Text("Este juego se está construyendo: "
                             + "exporta el pack cuando termine, "
                             + "para no compartirlo a medias.")
                            .font(.caption)
                            .foregroundStyle(tema.texto2) // r265-07.1
                    } else if packExportable == true {
                        ShareLink(item: pack) {
                            Label("Exportar pack (compartir su carpeta)",
                                  systemImage: "square.and.arrow.up")
                        }
                        Text("Va la carpeta entera del pack: el juego "
                             + "construido, que puede pesar mucho. No "
                             + "incluye tus partidas ni tus claves, que "
                             + "viven fuera del pack.")
                            .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
                    } else if packExportable == false {
                        // Un enlace dentro del pack podía
                        // llevar lo compartido a tus partidas
                        // o claves: no se ofrece compartirlo
                        // con esa promesa (r29).
                        Text("Este pack no se puede exportar desde "
                             + "aquí: no es una carpeta de verdad o "
                             + "trae enlaces a otras carpetas. "
                             + "Revísalo en Archivos › Peanuts › "
                             + "packs o construye de nuevo.")
                            .font(.caption)
                            .foregroundStyle(tema.texto2) // r265-07.1
                    } else {
                        Text("Revisando el pack…")
                            .font(.caption)
                            .foregroundStyle(tema.texto2) // r265-07.1
                    }
                } else {
                    Text("Todavía no hay pack de este juego: se crea al "
                         + "construirlo y aparecerá en esa carpeta.")
                        .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
                }
                Button("Importar pack…") {
                    aviso = "Trae la carpeta del pack a Archivos › Peanuts "
                        + "› packs › \(juego.catalogo.titleID) y la app la "
                        + "usará al jugar. Importar un .zip desde aquí, con "
                        + "la comprobación de título y versión del original, "
                        + "aún no está: sin esa comprobación no se pisa un "
                        + "pack que ya tengas."
                }
                LabeledContent("Partidas",
                               value: "Archivos › Peanuts › saves › "
                                   + juego.catalogo.titleID)
            }
        }
        // Con el estado en la clave: si el pack aparece al
        // terminar de construir estando en esta pantalla,
        // la revisión de antes (sin pack: no exportable)
        // quedaba y se decía que trae enlaces hasta salir
        // y volver (r33).
        // Estado del juego ligado
        // (r160-07.10): la clave de la tarea
        // escaneaba la biblioteca (10 000) en
        // cada render de Almacenamiento y la
        // tarea lo rebuscaba al arrancar.
        .task(id: juegoID + "|"
              + juego.estado.rawValue) {
            packExportable = nil
            guard let pack = RutasJuego.pack(
                      titleID: juego.catalogo.titleID)
            else { return }
            let exportable = await Task.detached(
                priority: .utility) {
                RutasJuego.packExportable(pack)
            }.value
            // La detached no se cancela con la .task: si el
            // estado cambió mientras revisaba un pack
            // grande, su resultado rancio pisaba el de la
            // revisión nueva (r34).
            if !Task.isCancelled {
                packExportable = exportable
            }
        }
        .alert("Archivos", isPresented: Binding(
                    get: { aviso != nil }, set: { if !$0 { aviso = nil } })) {
            Button("Vale", role: .cancel) {}
        } message: { Text(aviso ?? "") }
        .confirmationDialog(
            "¿Quitar la carátula propia?",
            isPresented: $confirmarQuitarCaratula,
            titleVisibility: .visible) {
            Button("Seguir con ella", role: .cancel) {}
            Button("Quitar carátula", role: .destructive) {
                if tienda.borrarCaratulaPropia(id: juegoID) {
                    // La de la carpeta vuelve al
                    // reescanear, sin salir de aquí.
                    tienda.escanear()
                    focoVozArchivos = "elegir-caratula"
                    AccessibilityNotification
                        .Announcement(
                            "Carátula propia quitada.")
                        .post()
                } else {
                    aviso = "La carátula propia no se pudo "
                        + "quitar del iPhone y sigue puesta."
                }
            }
        } message: {
            Text("Se borra la imagen que elegiste a mano "
                 + "para este juego. Si tu carpeta trae "
                 + "una, vuelve a usarse esa.")
        }
        .fileImporter(isPresented: $eligiendoCaratula,
                      allowedContentTypes: [.image],
                      allowsMultipleSelection: false) { resultado in
            switch resultado {
            case .failure(let error):
                aviso = mensajeErrorSelector(error, que: "la carátula")
                return
            case .success(let urls):
                guard let url = urls.first else {
                    aviso = "El selector no devolvió ninguna imagen. "
                        + "Inténtalo de nuevo."
                    return
                }
                elegirCaratula(url)
            }
        }
    }

    private func elegirCaratula(_ url: URL) {
        let accediendo = url.startAccessingSecurityScopedResource()
        defer { if accediendo { url.stopAccessingSecurityScopedResource() } }
        if let datos = url.datosSiNoPasaDe(5 * 1024 * 1024),
           AmiiboBase.esFotoSegura(datos) {
            if !tienda.guardarCaratulaPropia(id: juegoID, datos: datos) {
                aviso = "La carátula no se pudo guardar en el "
                    + "iPhone y no se ha cambiado: comprueba que "
                    + "queda espacio libre."
            }
        } else {
            aviso = "Esa imagen no se pudo leer, pesa más de "
                + "5 MB o tiene unas dimensiones imposibles."
        }
    }
}

struct AreaAyuda: View {
    @EnvironmentObject var tienda: Tienda
    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) } // r265-07.1
    let juegoID: String
    @State private var exportandoRegistro = false
    /// Texto del registro montado al tocar
    /// Compartir/Enviar (r181-07.6): el
    /// ShareLink lo recibía ya montado en
    /// cada render del área (map por
    /// archivo, joined y el registro del
    /// motor entero interpolado) aunque
    /// nadie compartiera. Mismo texto,
    /// byte a byte, montado al tocar.
    @State private var textoRegistroListo = ""

    var body: some View {
        AreaBase(juegoID: juegoID, titulo: "Ayuda") { juego, ajustes in
            Section {
                LabeledContent("Jugado", value: textoTiempo(juego.tiempoJugadoSegundos))
                if juego.ultimaSesionSegundos > 0 {
                    LabeledContent("Última sesión",
                                   value: textoTiempo(juego.ultimaSesionSegundos))
                }
                if let ultimo = juego.ultimoJugado {
                    // En español como el resto de fechas de
                    // pantalla: formatted(date:time:) sigue
                    // el idioma del teléfono.
                    LabeledContent("Última vez",
                                   value: fechaPagina(
                                       ultimo, conHora: true))
                }
                LabeledContent("ID del juego", value: juego.catalogo.titleID)
                    .textSelection(.enabled)
                LabeledContent("Estado", value: juego.textoEstado)
                LabeledContent("Versión con perfil",
                               value: juego.textoVersionPerfil)
                if let detectada = juego.versionDetectada {
                    LabeledContent("Versión de tu copia", value: detectada)
                }
            }
            Section("Informar de cómo funciona") {
                Picker("Tu informe", selection: Binding(
                    get: { ajustes.wrappedValue.informeFuncionamiento ?? "Sin informar" },
                    set: { ajustes.wrappedValue.informeFuncionamiento =
                        $0 == "Sin informar" ? nil : $0 })) {
                    ForEach(["Sin informar", "Perfecto", "Bien", "Con fallos",
                             "No arranca"], id: \.self) { Text($0).tag($0) }
                }
                Text("Se guarda en tu iPhone. Nada se envía sin tu permiso.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
            Section("Registros") {
                // Bajo demanda, como en Ajustes: el registro
                // (hasta 4 MB) no se copia en cada render.
                Button {
                    textoRegistroListo = textoRegistro(juego)
                    exportandoRegistro = true
                } label: {
                    Label("Compartir registro",
                          systemImage: "square.and.arrow.up")
                }
                .sheet(isPresented: $exportandoRegistro) {
                    NavigationStack {
                        Form {
                            ShareLink(item: textoRegistroListo) {
                                Label("Compartir registro",
                                      systemImage:
                                        "square.and.arrow.up")
                            }
                            Text("Incluye el registro del motor. Las rutas de tu "
                             + "iPhone y tu ID de jugador van ocultos; "
                             + "compártelo solo con quien quieras que "
                             + "lo vea.")
                            .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
                        }.temaFormulario()
                        .navigationTitle("Compartir registro")
                        .toolbar {
                            ToolbarItem(
                                placement: .confirmationAction) {
                                Button("Cerrar") {
                                    exportandoRegistro = false
                                }
                            }
                        }
                    }
                    .presentationDetents([.medium])
                }
                // Send log del original, adaptación
                // iOS: la misma hoja de compartir.
                Button {
                    textoRegistroListo = textoRegistro(juego)
                    exportandoRegistro = true
                } label: {
                    Label("Enviar registro",
                          systemImage: "paperplane")
                }
                Button("Volver a escanear") { tienda.escanear() }
                    .disabled(tienda.escaneando)
                    .accessibilityLabel(
                        tienda.escaneando
                            ? "Volver a escanear: ya "
                                + "se está escaneando"
                            : "Volver a escanear")
                SenalEscaneo()
            }
        }
    }

    private func textoRegistro(_ juego: JuegoBiblioteca) -> String {
        let registroMotor = PuenteMotor.registro()
        // Unido en el sitio por índices (r200-07.3):
        // map+joined copiaba cada ArchivoJuego (hasta
        // 4 096) y montaba una cadena por archivo.
        // r264 (06-5): solo la extension de cada
        // archivo, no su nombre: la hoja promete
        // rutas e ID ocultos y el nombre que el
        // jugador puso a su dump (con lo que lleve
        // dentro) salia entero en la cabecera del
        // registro compartido. La extension y la
        // cuenta es lo que diagnostica el formato;
        // la version ya va en su linea.
        var nombresArchivos = ""
        for indiceArchivo in juego.archivos.indices {
            if indiceArchivo > 0 {
                nombresArchivos += ", "
            }
            let extensionArchivo = (juego.archivos[
                indiceArchivo].nombre as NSString)
                .pathExtension.lowercased()
            // Extension corta y alfanumerica o
            // nada: tras el ultimo punto de un
            // nombre libre puede ir texto del
            // jugador, no un formato.
            nombresArchivos += !extensionArchivo.isEmpty
                && extensionArchivo.count <= 8
                && extensionArchivo.unicodeScalars
                    .allSatisfy({
                        CharacterSet.alphanumerics
                            .contains($0)
                    })
                ? "." + extensionArchivo : "archivo"
        }
        return """
        Peanuts Native iOS 0.2.3-1
        Juego: \(juego.catalogo.nombre) (\(juego.catalogo.titleID))
        Estado: \(juego.textoEstado)
        Versión con perfil: \(juego.textoVersionPerfil)
        Versión detectada: \(juego.versionDetectada ?? "sin detectar")
        Archivos: \(nombresArchivos)

        Registro del motor:
        \(registroMotor.isEmpty ? "Sin registro del motor." : registroMotor)
        """
    }
}

struct AreaOnline: View {
    @EnvironmentObject var tienda: Tienda // r265-07.1
    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) } // r265-07.1
    let juegoID: String

    var body: some View {
        AreaBase(juegoID: juegoID, titulo: "Peanuts Online") { juego, _ in
            // Puerta exacta (r79): imports nn::ldn
            // del main y fila local_play != "0"
            // (LocalRed.ofreceLocal); sin oferta no
            // hay Peanuts Local, como la baldosa del
            // original no sale.
            if LocalRed.ofreceLocal(
                juegoID: juegoID,
                localPlay: juego.catalogo.localPlay) {
                Section("Peanuts Local") {
                    LabeledContent(
                        "Estado",
                        value: LocalRed.localProbado(
                            localPlay: juego.catalogo.localPlay)
                            ? "Probado" : "Aún sin probar")
                    NavigationLink("Crear o unirse a una sala (misma Wi-Fi)") {
                        LocalView(juegoID: juegoID)
                    }
                    if let palabras = LocalRed.palabrasLocal(
                        localPlay: juego.catalogo.localPlay) {
                        Text("En \(palabras[0]), abre \(palabras[1]) "
                             + "para crear o buscar una sala; tu "
                             + "nombre se ve en «\(palabras[2])».")
                            .font(.caption)
                            .foregroundStyle(tema.texto2) // r265-07.1
                    }
                    Text("Juego local inalámbrico desde el propio juego, como el "
                         + "original, en tu misma Wi-Fi.")
                        .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
                }
            }
            Section("Peanuts Online") {
                LabeledContent("Estado", value: "Apagado")
                Text("Apagado también en Android: Nextendo cerró sus servidores y el proveedor viene desactivado desde 0.2.0; el código se queda. Esta tarjeta no promete juego en línea.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
        }
    }
}

struct AreaAvanzado: View {
    @EnvironmentObject var tienda: Tienda
    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) } // r265-07.1
    let juegoID: String

    var body: some View {
        AreaBase(juegoID: juegoID, titulo: "Avanzado") { _, ajustes in
            Section {
                Toggle("Ahorro de RAM", isOn: ajustes.ahorroRAM)
                // Sin lector en iOS (la nota de abajo lo
                // declara): junto al interruptor no se
                // promete el ahorro que hoy no hace.
                Text("En el original usa menos memoria a cambio "
                     + "de cargar más a menudo; en iOS se guarda "
                     + "y aún no tiene efecto.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
            // Núcleos tri-estado (Prefs.pinThreads): sin
            // elección manda la global; el interruptor
            // enseñaba apagado aunque la global estuviera
            // encendida.
            SelectorPredeterminado(
                titulo: "Usar núcleos rápidos",
                textoPredeterminado: tienda.ajustes
                    .nucleosRapidosGlobal
                    ? "activado en todos los juegos"
                    : "apagado en todos los juegos",
                opciones: [(valor: true,
                            texto: "Activado en este juego"),
                           (valor: false,
                            texto: "Apagado en este juego")],
                seleccion: ajustes.nucleosRapidosEleccion)
            Section("Gráficos") {
                Toggle("Dibujos instanciados", isOn: ajustes.dibujosInstanciados)
                Toggle("Pasadas de render clásicas", isOn: ajustes.pasadasClasicas)
                Toggle("Pipelines en segundo plano", isOn: ajustes.pipelinesFondo)
            }
            // Temporización tri-estado (Prefs.gpuTs): por
            // segmento, por envío o el defecto del perfil.
            SelectorPredeterminado(
                titulo: "Temporización de GPU",
                textoPredeterminado: "el defecto del juego",
                opciones: [(valor: "segment",
                            texto: "Por segmento"),
                           (valor: "submission",
                            texto: "Por envío")],
                seleccion: ajustes.temporizacionGPUEleccion)
            Section {
                Toggle("Pausa al volver", isOn: ajustes.pausaAlVolver)
            }
            Section("Interruptores avanzados") {
                NavigationLink {
                    InterruptoresView(
                        titulo: "Avanzado",
                        valores: ajustes.interruptores,
                        mostrarDesarrollador:
                            tienda.ajustes.mostrarOpcionesDesarrollador)
                } label: {
                    Text("Catálogo DM_ ("
                         + textoCantidad(
                             ajustes.interruptores
                                 .wrappedValue.count,
                             "fijado", "fijados") + ")")
                }
            }
            Section {
                Text("Sin efecto en iOS todavía: ahorro de RAM, núcleos "
                     + "rápidos, dibujos instanciados, pasadas clásicas y "
                     + "pipelines en segundo plano se "
                     + "guardan por juego y nada los lee aún; pausa al "
                     + "volver pausa al regresar de segundo plano, y la "
                     + "temporización de GPU sí viaja al arranque "
                     + "(DM_NVN_GPU_TS, por segmento o por envío; sin "
                     + "elección manda el perfil). Los DM_ del catálogo "
                     + "viajan en el env.txt del arranque.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
            Section("Entorno extra") {
                TextField("DM_…=valor, uno por línea", text: ajustes.entornoExtra,
                          axis: .vertical)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .font(.caption.monospaced())
                    .onChange(of: ajustes.wrappedValue.entornoExtra) {
                        _, nuevo in
                        if nuevo.utf8.prefix((1 << 20) + 1).count
                            > 1 << 20 {
                            ajustes.wrappedValue.entornoExtra =
                                textoAcotado(nuevo, maximo: 1 << 20)
                        }
                    }
                Text("Lo que escribas aquí gana sobre el catálogo, como "
                     + "en el original. Una línea CLAVE=valor por línea: "
                     + "las líneas sin «=» y las claves que pone la app "
                     + "(rutas, claves, partida…) no se aplican.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.1
            }
        }
    }
}

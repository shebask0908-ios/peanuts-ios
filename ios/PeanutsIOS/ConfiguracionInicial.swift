import CoreGraphics // r134 (06-1): CGFloat abajo, no via SwiftUI
import Foundation // r134 (06-1): FileManager abajo
import SwiftUI
import UniformTypeIdentifiers

/// Asistente de configuración inicial del original (Peanuts Native
/// 0.2.3-1, `ui/SetupPage` + `setup/SetupSteps`): bienvenida y 5 pasos
/// —acceso a archivos, claves, carpeta de juegos, firmware y buscar
/// kits nuevos— y el final, en el orden del original. Una pregunta
/// por pantalla, el cacahuete se va abriendo al avanzar, pasos
/// numerados, pastilla verde al completar cada paso y botón amarillo
/// «Continuar» abajo a la derecha. «Más tarde» solo en claves y
/// firmware, como el original; harán falta antes de la primera
/// construcción. Sin carpeta de juegos no se puede terminar.
///
/// Adaptación forzada por iOS: no existe «acceso a todos los archivos»;
/// cada elección entra por el selector de documentos y queda guardada como
/// bookmark con alcance de seguridad (ver `Tienda`).
struct ConfiguracionInicialView: View {
    @EnvironmentObject var tienda: Tienda
    @Environment(\.dynamicTypeSize) private var tamanoTexto
    @State private var selector: Selector?
    @State private var destino: Selector?   // copia para el cierre del selector
    @State private var bienvenidaVista = false
    /// Foco VoiceOver del título de paso
    /// (r251-07.5): al cambiar de paso el
    /// foco quedaba en el botón de abajo,
    /// que ya era de otro paso (o ya no
    /// estaba: «Atrás» en el 1, «Más
    /// tarde» al salir del 2/4), y un
    /// doble toque accionaba el botón
    /// nuevo sin haberlo oído. Vuelve
    /// arriba, como el desplazamiento.
    @AccessibilityFocusState
    private var focoVozPaso: Bool
    /// Paso 5: encendido hasta que el jugador lo apaga, como el
    /// original; se guarda con «Continuar», nada se descarga antes.
    @State private var buscarKits = !FeedKits.respondido || FeedKits.permitido
    /// Si el jugador tocó el interruptor en este
    /// asistente: sin tocar, el espejo puede quedar
    /// rancio si el permiso cambia en otra ventana
    /// y Continuar guardaba el valor viejo (r42).
    @State private var buscarKitsTocado = false
    /// Lo que el interruptor enseña y Continuar guarda:
    /// tocado, lo del jugador; sin tocar, lo vigente
    /// ahora (sin responder aún, el sí por defecto del
    /// original). Antes el interruptor y el texto bajo
    /// él enseñaban el espejo de cuando nació la vista
    /// si el permiso cambiaba en otra ventana con el
    /// paso 5 ya visible, aunque Continuar ya guardaba
    /// lo vigente (residual r43, r44).
    private var buscarKitsEfectivo: Bool {
        buscarKitsTocado
            ? buscarKits
            : !FeedKits.respondido || FeedKits.permitido
    }

    enum Selector: String, Identifiable {
        case claves, firmware, carpetaJuegos
        var id: String { rawValue }

        var tipos: [UTType] {
            switch self {
            case .claves: return [.item]                 // prod.keys, sin extensión conocida
            case .firmware: return [.folder, .zip]       // carpeta o .zip, como el original
            case .carpetaJuegos: return [.folder]
            }
        }
    }

    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) }
    private var paso: Int { min(max(tienda.configuracion.pasoActual, 1), 5) }

    /// La bienvenida del original, antes del paso 1, cuando aún no se
    /// ha hecho nada.
    private var enBienvenida: Bool {
        !bienvenidaVista && paso == 1 && !tienda.configuracion.accesoConfirmado
    }

    var body: some View {
        // Tema una vez (r159-07.4): cabecera,
        // cacahuete, indicadores (por paso),
        // tarjetas y botones lo releían en
        // cada acceso y render.
        let tema = self.tema
        return ZStack {
            tema.fondo.ignoresSafeArea()
            // Al cambiar de paso se vuelve arriba (r93):
            // «Continuar» vive abajo y el paso nuevo
            // nacía con el desplazamiento del anterior,
            // su título y su texto fuera de pantalla;
            // con VoiceOver el foco quedaba en un botón
            // que ya era de otro paso.
            ScrollViewReader { lector in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    cabecera(tema: tema)
                    if enBienvenida {
                        tarjetaBienvenida(tema: tema)
                    } else {
                        indicadoresPasos(tema: tema)
                        tarjetaPaso(tema: tema)
                        botones(tema: tema)
                    }
                }
                .padding(20)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
                .id("arriba")
            }
            .onChange(of: paso) { _, nuevo in
                lector.scrollTo("arriba", anchor: .top)
                focoVozPaso = true // r251-07.5
                AccessibilityNotification
                    .Announcement("Paso \(nuevo) de 5: "
                                  + tituloPaso).post()
            }
            .onChange(of: enBienvenida) { _, ahora in
                lector.scrollTo("arriba", anchor: .top)
                // «Configurar» desaparece al tocarlo
                // (r240-07.2): sin anuncio, VoiceOver
                // perdía el foco sin decir a qué paso
                // se había llegado, como sí hace el
                // cambio de paso de arriba.
                if !ahora {
                    focoVozPaso = true // r251-07.5
                    AccessibilityNotification
                        .Announcement(
                            "Paso \(paso) de 5: "
                                + tituloPaso).post()
                }
            }
            }
        }
        .fileImporter(isPresented: Binding(
                        get: { selector != nil },
                        set: { if !$0 { selector = nil } }),
                      allowedContentTypes: selector?.tipos ?? [.item],
                      allowsMultipleSelection: false) { resultado in
            defer { selector = nil; destino = nil }
            // Ningún fallo del selector queda silencioso: cancelar
            // no avisa, todo lo demás dice qué pasó y qué hacer. El
            // aviso lo presenta la raíz de la app (tienda.aviso).
            switch resultado {
            case .success(let urls):
                guard let url = urls.first else {
                    tienda.aviso = "El selector no devolvió ningún "
                        + "archivo. Inténtalo de nuevo."
                    return
                }
                switch destino {
                case .claves: tienda.registrarClaves(url)
                case .firmware: tienda.registrarFirmware(url)
                case .carpetaJuegos: tienda.registrarCarpetaJuegos(url)
                case nil:
                    tienda.aviso = "No se supo qué ibas a elegir. "
                        + "Pulsa de nuevo el botón de este paso."
                }
            case .failure(let error):
                let que: String
                switch destino {
                case .claves: que = "tu prod.keys"
                case .firmware: que = "tu firmware"
                case .carpetaJuegos: que = "la carpeta de juegos"
                case nil: que = "el archivo"
                }
                tienda.aviso = mensajeErrorSelector(error, que: que)
            }
        }
    }

    // MARK: Cabecera

    private func cabecera(tema: TemaPeanuts) -> some View {
        HStack(spacing: 16) {
            // El cacahuete del original, que se va
            // abriendo («cracking») al avanzar de paso:
            // dos mitades que se separan y giran un poco
            // más en cada paso (adaptación visual iOS
            // del mismo recurso).
            cacahuete(tema: tema)
                .frame(width: 84, height: 84)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Peanuts Native")
                    .font(.title2.bold())
                    .foregroundStyle(tema.texto)
                    // Encabezado del rotor
                    // (r264-07.2), como los
                    // estantes de r254-07.1.
                    .accessibilityAddTraits(.isHeader)
                Text("peanuts-native-0.2.3-1")
                    .font(.caption)
                    .foregroundStyle(tema.texto2)
                Text(enBienvenida ? "Bienvenido" : "Paso \(paso) de 5")
                    .font(.subheadline.bold())
                    .foregroundStyle(tema.acento)
                    .accessibilityFocused($focoVozPaso)
            }
        }
    }

    /// Dos mitades de cacahuete que se abren con el
    /// paso: cerradas en la bienvenida y del todo
    /// abiertas en el último paso.
    private func cacahuete(tema: TemaPeanuts) -> some View {
        let apertura = enBienvenida
            ? 0.0 : Double(paso - 1) / 4.0
        return ZStack {
            Circle().fill(tema.primario)
            HStack(spacing: CGFloat(2 + apertura * 14)) {
                Capsule()
                    .fill(tema.tarjeta)
                    .frame(width: 22, height: 44)
                    .rotationEffect(
                        .degrees(-8 - apertura * 22))
                Capsule()
                    .fill(tema.tarjeta)
                    .frame(width: 22, height: 44)
                    .rotationEffect(
                        .degrees(8 + apertura * 22))
            }
            .animation(.easeInOut(duration: 0.35),
                       value: apertura)
        }
    }

    private func indicadoresPasos(tema: TemaPeanuts) -> some View {
        // Hechos una vez (r190-07.4): el 5 lee
        // UserDefaults en cada juicio; la lista
        // sirve a los indicadores y a su única
        // parada VoiceOver (r262-07.3).
        let hechos = (1...5).map {
            tienda.configuracion.pasoHecho($0)
        }
        return HStack(spacing: 8) {
            ForEach(1...5, id: \.self) { numero in
                let hecho = hechos[numero - 1]
                let actual = numero == paso
                HStack(spacing: 6) {
                    ZStack {
                        Circle()
                            .fill(hecho
                                  ? tema.hoja
                                  : (actual ? tema.primario : tema.tinte))
                        if hecho {
                            Image(systemName: "checkmark")
                                .font(.caption.bold())
                                .foregroundStyle(tema.tarjeta)
                        } else {
                            Text("\(numero)")
                                .font(.caption.bold())
                                .foregroundStyle(actual ? tema.sobrePrimario : tema.texto2)
                        }
                    }
                    .frame(width: 26, height: 26)
                    if numero < 5 {
                        Rectangle()
                            .fill(tema.bordeTarjeta)
                            .frame(height: 2)
                    }
                }
            }
        }
        // Una parada (r262-07.3): eran cinco
        // sueltas («Paso 1, hecho», «Paso 2»…)
        // antes del título del paso, que la
        // cabecera ya anuncia; el resumen dice
        // lo mismo de una vez.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "Pasos: " + (1...5).map { numero in
                "paso \(numero) "
                    + (hechos[numero - 1]
                       ? "hecho" : numero == paso
                           ? "actual" : "pendiente")
            }.joined(separator: ", "))
    }

    private func tarjetaBienvenida(tema: TemaPeanuts) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Tus propios juegos de Switch, construidos para este dispositivo. Cinco pasos cortos: acceso a archivos, tus claves, tus juegos, tu firmware y sus actualizaciones.")
                .foregroundStyle(tema.texto2)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                botonCerrarReabierta(tema: tema)
                Spacer()
                botonAmarillo("Configurar", tema: tema) { bienvenidaVista = true }
            }
            Text("Las claves, el firmware y las carpetas se quedan en este dispositivo.")
                .font(.caption)
                .foregroundStyle(tema.texto2)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tema.tarjeta, in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(tema.bordeTarjeta))
    }

    // MARK: Tarjeta del paso

    private func tarjetaPaso(tema: TemaPeanuts) -> some View {
        // Efectivo una vez (r193-07.10):
        // el get del interruptor, el
        // texto bajo él y la pastilla
        // releían respondido/permitido
        // de UserDefaults en cada
        // render del paso 5. Se liga
        // aquí y la pastilla lo recibe;
        // Continuar sigue leyendo lo
        // vigente al tocar, como antes.
        let efectivoKits = paso == 5
            ? buscarKitsEfectivo : false
        return VStack(alignment: .leading, spacing: 12) {
            Label(tituloPaso, systemImage: iconoPaso)
                .font(.title3.bold())
                .foregroundStyle(tema.texto)
                .accessibilityAddTraits(.isHeader) // r264-07.2
            Text(textoPaso)
                .foregroundStyle(tema.texto2)
                .fixedSize(horizontal: false, vertical: true)
            if paso == 5 && !tienda.configuracion.carpetaElegida {
                // Sin carpeta no se puede terminar: se dice aquí,
                // no se salta al paso 3 sin explicación al tocar
                // Continuar.
                Text("Falta tu carpeta de juegos: sin ella no se puede "
                     + "terminar. Vuelve al paso 3 y elígela.")
                    .font(.subheadline.bold())
                    .foregroundStyle(tema.peligro)
            }
            if paso == 5 {
                Toggle(isOn: Binding(
                    get: { efectivoKits },
                    set: { buscarKits = $0
                           buscarKitsTocado = true })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Buscar kits nuevos").bold()
                            .foregroundStyle(tema.texto)
                        Text("Una vez al día en una red sin coste ni datos reducidos, desde peanuts-kits en GitHub")
                            .font(.caption)
                            .foregroundStyle(tema.texto2)
                    }
                }
                .tint(tema.acento)
                .onAppear {
                    if !buscarKitsTocado {
                        buscarKits = !FeedKits.respondido
                            || FeedKits.permitido
                    }
                }
                // Sin prometer firma (r246-08.1): el
                // feed puede traer un kit sin firmar
                // (tier 2) y entonces pide otro sí, como
                // ya dice la nota de Ajustes › App.
                Text(efectivoKits
                     ? "Cada kit se comprueba antes de usarlo; si no viene firmado, te pedirá otro sí antes de instalarlo."
                     : "No se descarga nada. Puedes encenderlo luego en Ajustes, en App.")
                    .font(.caption)
                    .foregroundStyle(tema.texto2)
            }
            if let pastilla = pastillaPaso(
                efectivoKits: efectivoKits) {
                Label(pastilla, systemImage: "checkmark.circle.fill")
                    .font(.subheadline.bold())
                    .foregroundStyle(tema.hoja)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(tema.tinte, in: Capsule())
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tema.tarjeta, in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(tema.bordeTarjeta))
    }

    private var tituloPaso: String {
        switch paso {
        case 1: return "Permitir el acceso a archivos"
        case 2: return "Añade tus claves"
        case 3: return "¿Dónde están tus juegos?"
        case 4: return "Añade tu firmware"
        default: return "¿Mantener tus juegos al día?"
        }
    }

    private var iconoPaso: String {
        switch paso {
        case 1: return "folder"
        case 2: return "key.fill"
        case 3: return "folder.fill"
        case 4: return "cpu"
        default: return "arrow.triangle.2.circlepath"
        }
    }

    private var textoPaso: String {
        switch paso {
        case 1:
            return "La app lee tus juegos y tu firmware donde los guardes. "
                 + "En iOS no hay acceso a todos los archivos: cada vez que elijas "
                 + "un archivo o una carpeta, iOS te lo pedirá en su selector y la "
                 + "app recordará esa elección."
        case 2:
            return "El prod.keys de tu propia consola. La app abre con él tus archivos "
                 + "NSP y XCI; nunca sale de este dispositivo."
        case 3:
            return "La carpeta con archivos NSP, NSZ, XCI, XCZ, .nup o carpetas volcadas. "
                 + "Esta traducción guarda una carpeta de juegos (el original "
                 + "admite varias); mete ahí también actualizaciones y DLC. "
                 + "Si el selector no te muestra tu carpeta, usa la de la "
                 + "app en Archivos y copia ahí tus juegos."
        case 4:
            return "Los juegos toman de él sus fuentes y los Miis sus piezas. "
                 + "La misma versión que tus claves. Puede ser una carpeta o un .zip."
        default:
            return "Los juegos nuevos y las correcciones llegan como kits de construcción "
                 + "pequeños, sin actualizar la app. La app pregunta antes de cambiar un juego."
        }
    }

    private func pastillaPaso(
        efectivoKits: Bool) -> String? {
        let c = tienda.configuracion
        switch paso {
        case 1: return c.accesoConfirmado ? "Acceso a archivos permitido" : nil
        case 2: return c.nombreClaves.map { "Claves añadidas: \($0)" }
        case 3: return c.nombreCarpetaJuegos.map { "Carpeta elegida: \($0)" }
        case 4: return c.nombreFirmware.map { "Firmware añadido: \($0)" }
        default:
            // La pastilla es lo guardado, no el interruptor
            // sin guardar: si el jugador lo cambió y aún no
            // tocó Continuar, decir «Buscará/No buscará»
            // según el valor viejo mentía (r34).
            // Leídos una vez (r190-07.4):
            // respondido/permitido son
            // UserDefaults y se leían hasta
            // cinco veces por render entre
            // la guarda, el efectivo y la
            // rama. Con respondido, el
            // efectivo sin tocar es el
            // permitido. Misma pastilla.
            guard FeedKits.respondido else { return nil }
            let permitido = FeedKits.permitido
            // El efectivo ligado en la
            // tarjeta (r193-07.10): con
            // respondido, sin tocar es el
            // permitido y tocado es lo del
            // jugador, como se recalculaba.
            let efectivo = efectivoKits
            return efectivo == permitido
                ? (permitido
                   ? "Buscará kits nuevos"
                   : "No buscará kits nuevos")
                : nil
        }
    }

    // MARK: Botones

    private func botones(tema: TemaPeanuts) -> some View {
        VStack(spacing: 12) {
            HStack {
                botonCerrarReabierta(tema: tema)
                if paso > 1 {
                    Button("Atrás") { tienda.retrocederPaso(desde: paso) }
                        .foregroundStyle(tema.acento)
                        // Objetivo 44 pt (r90): texto plano
                        // fuera de Form, ~22 pt de alto.
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                Spacer()
                if (paso == 2 || paso == 4) && !tienda.configuracion.pasoHecho(paso) {
                    Button("Más tarde") { tienda.avanzarPaso(desde: paso) }
                        .foregroundStyle(tema.acento)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
            }
            // Dynamic Type enorme: «Elegir otro…» y
            // «Continuar» en columna a la derecha; en fila
            // se aplastaban y Continuar se cortaba justo
            // en el primer arranque.
            if tamanoTexto.isAccessibilitySize {
                VStack(alignment: .trailing, spacing: 10) {
                    botonPrincipal(tema: tema)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                HStack {
                    Spacer()
                    botonPrincipal(tema: tema)
                }
            }
        }
    }

    @ViewBuilder
    private func botonPrincipal(tema: TemaPeanuts) -> some View {
        switch paso {
        case 1:
            botonAmarillo("Continuar", tema: tema) { tienda.confirmarAccesoArchivos() }
        case 2:
            botonAmarillo(tienda.configuracion.clavesImportadas
                          ? "Elegir otro prod.keys" : "Elegir prod.keys",
                          icono: "key.fill", tema: tema) { abrir(.claves) }
            if tienda.configuracion.clavesImportadas {
                botonAmarillo("Continuar", tema: tema) { tienda.avanzarPaso(desde: paso) }
            }
        case 3:
            botonAmarillo(tienda.configuracion.carpetaElegida
                          ? "Usar otra carpeta" : "Añadir una carpeta",
                          icono: "folder", tema: tema) { abrir(.carpetaJuegos) }
            // Salida alternativa del original si el
            // selector no muestra nada: la carpeta de
            // la app en Archivos (Documents/Peanuts/
            // juegos), visible para copiar ahí los
            // juegos y volver a escanear.
            Button("Usar la carpeta de la app en Archivos") {
                usarCarpetaDeLaApp()
            }
            .foregroundStyle(tema.acento)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            if tienda.configuracion.carpetaElegida {
                botonAmarillo("Continuar", tema: tema) { tienda.avanzarPaso(desde: paso) }
            }
        case 4:
            botonAmarillo(tienda.configuracion.firmwareImportado
                          ? "Elegir otro" : "Elegir firmware", tema: tema) { abrir(.firmware) }
            if tienda.configuracion.firmwareImportado {
                botonAmarillo("Continuar", tema: tema) { tienda.avanzarPaso(desde: paso) }
            }
        default:
            botonAmarillo("Continuar", tema: tema) {
                // La respuesta se guarda solo si el setup
                // termina: sin carpeta, Continuar vuelve al
                // paso 3 y guardar el sí aquí encendía la
                // búsqueda diaria (y su descarga) con el
                // asistente aún sin terminar, contra el
                // «se guarda con Continuar» de este paso.
                // Completar primero (r217-07.3): guardar
                // el permiso antes dejaba un intermedio
                // con la búsqueda encendida y el
                // asistente sin terminar si la app moría
                // entre los dos guardados.
                tienda.completarConfiguracion()
                if tienda.configuracion.completada {
                    // Sin tocar el interruptor manda
                    // lo guardado ahora, no el espejo
                    // de cuando nació la vista.
                    FeedKits.permitir(buscarKitsEfectivo)
                }
            }
        }
    }

    /// Salida del asistente reabierto a mano (r94):
    /// reabrirlo desde Importar/Ajustes ponía
    /// completada=false y paso 1, y no había forma de
    /// volver atrás sin recorrer los 5 pasos —si la
    /// app moría en medio, el próximo arranque
    /// volvía al asistente como si nunca se hubiera
    /// terminado—. Lo ya elegido en esta reapertura
    /// queda registrado al elegirlo, así que cerrar
    /// solo devuelve a la app; el paso 5 sin tocar
    /// Continuar no guarda su interruptor, como
    /// antes. En el primer arranque no sale: ahí
    /// terminar sí exige la carpeta.
    @ViewBuilder private func botonCerrarReabierta(
        tema: TemaPeanuts) -> some View {
        if tienda.configuracion.reabiertaManual {
            Button("Cerrar") {
                tienda.configuracion.completada = true
                tienda.configuracion.reabiertaManual = false
            }
            .foregroundStyle(tema.acento)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .accessibilityLabel(
                "Cerrar la configuración inicial")
        }
    }

    /// Carpeta de juegos dentro de la carpeta visible
    /// de la app (Archivos › Peanuts › juegos): se
    /// crea si falta y se registra como la elegida,
    /// igual que una del selector.
    private func usarCarpetaDeLaApp() {
        guard let visible = RutasJuego.visible else {
            tienda.aviso = "iOS no dio la carpeta de "
                + "documentos de la app. Elige tu carpeta "
                + "de juegos con el selector."
            return
        }
        let carpeta = visible.appendingPathComponent(
            "juegos", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: carpeta,
                withIntermediateDirectories: true)
        } catch {
            tienda.aviso = "No se pudo crear la carpeta "
                + "de la app en Archivos. Elige tu carpeta "
                + "de juegos con el selector."
            return
        }
        tienda.registrarCarpetaJuegos(carpeta)
    }

    private func abrir(_ nuevo: Selector) {
        destino = nuevo
        selector = nuevo
    }

    private func botonAmarillo(_ titulo: String, icono: String? = nil,
                               tema: TemaPeanuts,
                               accion: @escaping () -> Void) -> some View {
        Button(action: accion) {
            HStack(spacing: 6) {
                if let icono { Image(systemName: icono) }
                Text(titulo).bold()
            }
            .foregroundStyle(tema.sobrePrimario)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(tema.primario, in: Capsule())
        }
    }
}

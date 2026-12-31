import CoreGraphics // r133 (05-8): CGSize/CGPoint/CGFloat abajo, no vía SwiftUI
import Dispatch // r133 (05-8): DispatchQueue/DispatchTime abajo
import Foundation // r133 (05-8): Date/URL abajo
import SwiftUI
import UIKit // r133 (05-8): UIImpactFeedbackGenerator abajo
import UniformTypeIdentifiers

/// Editor del mando táctil, traducción de `touch/*` del original 0.2.3:
/// cada botón/stick/cruceta por separado (arrastrar, 0,5×–4×, ocultar,
/// resetear), editor sobre rejilla con fondo, modo probar, botones
/// mostrados, Home/Capture opcionales, botones combinados, sticks que
/// nacen bajo el pulgar o giran la cámara, invertir stick derecho,
/// sensibilidad, opacidad/color por botón, cruceta en cruz o separada,
/// háptica con fuerza, ocultar tras no tocar, botón mostrar/ocultar,
/// ajustar a pantalla, espaciado/desplazamiento, rejilla y snap.
/// Layout por juego o global con herencia, compartir `.pnc`, skins.
struct EditorTactilView: View {
    // Opciones fijas una vez (r159-07.8):
    // los literales se reconstruían en
    // cada render del editor (arrastrar
    // un botón repinta todo).
    private static let coloresElemento = [
        "Blanco", "Amarillo", "Verde", "Azul", "Rosa"]
    private static let modosMostrar = [
        "Automático", "Siempre", "Nunca"]
    private static let aspectos = ["Plano", "Negrita"]
    private static let fondosEditor = [
        "Oscuro", "Último juego", "Foto propia"]
    private static let tamanosRejilla = [8, 12, 16, 24, 32]
    private static let combinados = [
        "ZL+ZR", "L+R", "−++", "A+B", "X+Y"]
    @EnvironmentObject var tienda: Tienda
    /// nil = disposición global; con id = la de ese juego.
    let juegoID: String?
    @State private var seleccionado: String?
    /// Foco VoiceOver tras ocultar (r240-07.7):
    /// «Ocultar» quita el elemento del lienzo y
    /// su editor entero; el foco caía al
    /// principio. Va a «Deshacer», que es la
    /// salida inmediata de lo que se ocultó.
    @AccessibilityFocusState
    private var focoDeshacer: Bool
    @State private var probando = false
    @State private var aviso: String?
    @State private var notaExportacion: String?
    @State private var selector: SelectorEditor?
    @State private var confirmarRestablecer = false
    /// Deshacer del editor (EditorModel.undo del
    /// original): foto de la disposición por cambio,
    /// arrastre/deslizador continuo = una foto (r63).
    @State private var pilaDeshacer: [DisposicionTactil] = []
    @State private var ultimaFotoDeshacer: Double? // r267 (01-2)
    @State private var deshaciendo = false
    /// Juego de la última foto: el cambio de juego
    /// también cambia la disposición y su onChange
    /// repoblaba la pila recién limpia con la del
    /// juego anterior (r66).
    @State private var fotoJuegoID: String??
    @State private var confirmarUsarGlobal = false
    @State private var urlExportacion: URL?
    @State private var exportandoDisposicion = false
    enum SelectorEditor { case pnc, fondo }

    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) }
    /// Opacidad propia de este juego: sustituye a la de
    /// la disposición también en el lienzo, como en el
    /// juego; antes el editor enseñaba la de la
    /// disposición y al jugar se veía otra (r64).
    private var opacidadJuego: Double? {
        juegoID.flatMap { id in
            tienda.biblioteca.first { $0.id == id }?
                .ajustes.opacidadControles
        }
    }
    private var esGlobal: Bool { juegoID == nil }
    private var usaGlobal: Bool {
        guard let juegoID else { return false }
        return tienda.superficie.disposicionesPorJuego[juegoID] == nil
    }

    private var disposicion: Binding<DisposicionTactil> {
        Binding(
            get: { tienda.superficie.disposicion(paraJuego: juegoID) },
            set: { nueva in
                if let juegoID {
                    tienda.superficie.disposicionesPorJuego[juegoID] = nueva
                } else {
                    tienda.superficie.disposicionGlobal = nueva
                }
            })
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !esGlobal {
                    // Encenderlo borra la disposición propia
                    // de este juego; el original confirma ese
                    // reset (TouchControls/TouchPage) y aquí
                    // un toque la perdía sin preguntar.
                    Toggle("Usar la disposición global", isOn: Binding(
                        get: { usaGlobal },
                        set: { usar in
                            guard let juegoID else { return }
                            if usar {
                                confirmarUsarGlobal = true
                            } else {
                                tienda.superficie.disposicionesPorJuego[juegoID] =
                                    tienda.superficie.disposicionGlobal
                            }
                        }))
                    .confirmationDialog(
                        "¿Usar la disposición global?",
                        isPresented: $confirmarUsarGlobal,
                        titleVisibility: .visible) {
                        Button("Seguir con la de este juego",
                               role: .cancel) {}
                        Button("Usar la global",
                               role: .destructive) {
                            fotoDeshacer()
                            if let juegoID {
                                tienda.superficie
                                    .disposicionesPorJuego[juegoID] = nil
                                seleccionado = nil
                            }
                        }
                    } message: {
                        Text("Este juego vuelve a la disposición para todos los juegos y la suya propia se borra.")
                    }
                    Text(usaGlobal
                         ? "Este juego hereda el mando global, como en el original. Si editas algo aquí, se crea su copia propia y deja de heredar."
                         : "Este juego tiene su propia disposición.")
                        .font(.caption).foregroundStyle(tema.texto2) // r265-07.3
                }
                lienzo
                HStack {
                    Text(disposicion.wrappedValue.textoMostrados)
                        .font(.caption).foregroundStyle(tema.texto2) // r265-07.3
                    Spacer()
                    // Objetivo 44 pt (r91): este HStack
                    // vive en el ScrollView del editor,
                    // no en un Form; r90 los dio por
                    // cubiertos por la fila y no lo están.
                    Button(probando ? "Dejar de probar" : "Probar") {
                        probando.toggle()
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    Button("Deshacer") { deshacer() }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        .disabled(pilaDeshacer.isEmpty)
                        // Apagado con su
                        // motivo (r265-07.5):
                        // sin nada que
                        // deshacer solo se
                        // oía en gris.
                        .accessibilityLabel(
                            pilaDeshacer.isEmpty
                            ? "Deshacer: no hay "
                                + "nada que deshacer"
                            : "Deshacer")
                        .accessibilityFocused(
                            $focoDeshacer)
                    Button("Ajustar a pantalla") { ajustarAPantalla() }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                Text("Esta disposición se aplica en el juego real: "
                     + "botones, sticks, cruceta, combinados, tamaño, "
                     + "opacidad y color inyectan en el motor donde "
                     + "los dejes, y los toques fuera de los controles "
                     + "van a la pantalla táctil del juego. Con un mando "
                     + "físico conectado se esconde entero y vuelve al "
                     + "desconectarlo, salvo con Mostrar en Siempre. "
                     + "Inicio abre el menú de sesión y "
                     + "Captura hace la captura: son de la app y no "
                     + "llegan al juego, como en el original. El "
                     + "turbo, la macro y el interruptor de un .pnc "
                     + "se ejecutan en el juego; deslizar el dedo "
                     + "entre botones de la cara cambia de botón sin "
                     + "levantar, y un toque corto sobre un stick "
                     + "flotante va a la pantalla táctil del juego. "
                     + "Aún no llega: el aspecto con imágenes (solo "
                     + "Plano/Negrita).")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.3
                if let seleccionado,
                   disposicion.wrappedValue.elementos
                       .contains(where: { $0.id == seleccionado }) {
                    editorElemento(id: seleccionado)
                } else if !probando {
                    Text("Toca un botón para moverlo y cambiarlo. Arrástralo sobre la rejilla.")
                        .font(.caption).foregroundStyle(tema.texto2) // r265-07.3
                }
                ajustesGenerales
            }
            .padding(16)
        }
        .onChange(of: juegoID) { _, _ in
            // La pila es de esta disposición: al pasar a
            // otro juego (o a la global) deshacer traía
            // la disposición anterior a este juego (r64).
            pilaDeshacer = []
            ultimaFotoDeshacer = nil
            deshaciendo = false
            seleccionado = nil
            // Y el resto del estado era de la otra
            // disposición: probar seguía encendido, la
            // exportación compartía el .pnc anterior y
            // el aviso hablaba de otro juego (r65).
            probando = false
            aviso = nil
            notaExportacion = nil
            selector = nil
            urlExportacion = nil
            exportandoDisposicion = false
            confirmarRestablecer = false
            confirmarUsarGlobal = false
        }
        .onChange(of: disposicion.wrappedValue) { antes, despues in
            let mismoJuego = fotoJuegoID == nil
                || fotoJuegoID == .some(juegoID)
            fotoJuegoID = .some(juegoID)
            if !mismoJuego {
                pilaDeshacer = []; ultimaFotoDeshacer = nil
                deshaciendo = false
            } else if deshaciendo {
                deshaciendo = false
            } else if antes != despues,
                      ultimaFotoDeshacer.map({
                          ProcessInfo.processInfo
                              .systemUptime - $0 > 1
                      }) ?? true { // r267 (01-2)
                pilaDeshacer.append(antes)
                if pilaDeshacer.count > 50 {
                    pilaDeshacer.removeFirst()
                }
                ultimaFotoDeshacer = ProcessInfo.processInfo.systemUptime // r267 (01-2)
            }
        }
        .background(tema.fondo)
        .navigationTitle(esGlobal ? "Mando en pantalla" : "Editar mando táctil")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Mando táctil", isPresented: Binding(
                    get: { aviso != nil }, set: { if !$0 { aviso = nil } })) {
            Button("Vale", role: .cancel) {}
        } message: { Text(aviso ?? "") }
        .fileImporter(isPresented: Binding(
                        get: { selector != nil },
                        set: { if !$0 { selector = nil } }),
                      allowedContentTypes: selector == .fondo ? [.image] : [.item],
                      allowsMultipleSelection: false) { resultado in
            let destino = selector
            selector = nil
            // Sin destino (cambio de juego con el
            // selector abierto) no se importa nada a
            // este juego (r66).
            guard let destino else { return }
            if destino == .fondo {
                let urls: [URL]
                switch resultado {
                case .success(let elegidas): urls = elegidas
                case .failure(let error):
                    // Cancelar no avisa; un fallo real del selector, sí.
                    aviso = mensajeErrorSelector(error, que: "la foto de fondo")
                    return
                }
                guard let url = urls.first else {
                    aviso = "El selector no devolvió ninguna "
                        + "foto. Inténtalo de nuevo."
                    return
                }
                let accediendo = url.startAccessingSecurityScopedResource()
                defer { if accediendo { url.stopAccessingSecurityScopedResource() } }
                if let datos = url.datosSiNoPasaDe(5 * 1024 * 1024),
                   AmiiboBase.esFotoSegura(datos) {
                    if tienda.guardarFotoFondoEditor(datos: datos) {
                        disposicion.wrappedValue.fondoEditor =
                            "Foto propia"
                    } else {
                        aviso = "La foto no se pudo guardar en el "
                            + "iPhone y no se ha cambiado: comprueba "
                            + "que queda espacio libre."
                    }
                } else {
                    aviso = "Esa imagen no se pudo leer, pesa más "
                        + "de 5 MB o tiene unas dimensiones "
                        + "imposibles."
                }
            } else {
                importar(resultado)
            }
        }
    }

    // MARK: Lienzo del editor

    private var lienzo: some View {
        GeometryReader { geo in
            let fondoOjo: Color = Color.black.opacity(0.45)
            ZStack {
                // Fondo, píldoras y ojo del lienzo son
                // vista previa: VoiceOver los recorría
                // como elementos sueltos (el ojo sin
                // nombre en español) junto a los botones
                // de verdad, que sí se eligen (r96).
                fondoLienzo.accessibilityHidden(true)
                if disposicion.wrappedValue.rejilla { rejilla(geo.size) }
                // Por índices (r163-07.5): filter
                // copiaba cada elemento visible en
                // cada render del lienzo (cada
                // arrastre); mismo orden y dibujo.
                ForEach(disposicion.wrappedValue.elementos
                    .indices.filter {
                        disposicion.wrappedValue
                            .elementos[$0].visible
                    }, id: \.self) { indice in
                    botonTactil(
                        disposicion.wrappedValue
                            .elementos[indice],
                        en: geo.size)
                }
                // Los que caben, como en juego: con decenas
                // de combinados la fila del editor salía por
                // los dos lados y tapaba los botones de la
                // franja inferior del lienzo.
                let combinadosLienzo = GeometriaTactil
                    .combinadosQueCaben(
                        disposicion.wrappedValue,
                        ancho: geo.size.width)
                if !combinadosLienzo.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(combinadosLienzo, id: \.self) { texto in
                            let fondo: Color = Color.black.opacity(0.45)
                            let borde: Color = Color.white.opacity(0.8)
                            Text(textoSeguroAcotado(texto, maximo: 64))
                                .font(.caption.bold())
                                .lineLimit(1)
                                .foregroundStyle(Color.white)
                                .frame(width: GeometriaTactil
                                    .anchoPildora(texto))
                                .padding(.vertical, 6)
                                .background(fondo, in: Capsule())
                                .overlay(Capsule().stroke(borde))
                        }
                    }
                    .opacity(opacidadJuego
                             ?? disposicion.wrappedValue
                                 .opacidadGlobal)
                    .accessibilityHidden(true)
                    .position(GeometriaTactil.centroPildoras(
                        disposicion.wrappedValue, en: geo.size))
                }
                if disposicion.wrappedValue.botonMostrarOcultar {
                    Image(systemName: "eye")
                        .padding(8)
                        .background(fondoOjo, in: Circle())
                        .foregroundStyle(Color.white)
                        .accessibilityHidden(true)
                        .position(x: geo.size.width / 2, y: 22)
                }
            }
            .coordinateSpace(name: "lienzo")
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(tema.bordeTarjeta))
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
    }

    @ViewBuilder private var fondoLienzo: some View {
        switch disposicion.wrappedValue.fondoEditor {
        case "Foto propia":
            if let fotoFondo = tienda.fotoFondoEditor,
               let imagen = AmiiboBase.imagenAcotada(
                fotoFondo, maximoLado: 1024,
                dueno: "fondo-editor:unico") {
                Image(uiImage: imagen).resizable().scaledToFill()
            } else { Color.black }
        case "Último juego":
            if let juegoID, let datos = tienda.caratulas[juegoID],
               let imagen = AmiiboBase.imagenAcotada(
                datos, maximoLado: 1024,
                dueno: "caratula:" + juegoID) {
                Image(uiImage: imagen).resizable().scaledToFill()
                    .overlay(Color.black.opacity(0.35))
            } else {
                LinearGradient(colors: [.black, tema.tinte],
                               startPoint: .top, endPoint: .bottom)
            }
        default:
            LinearGradient(colors: [.black, tema.tinte],
                           startPoint: .top, endPoint: .bottom)
        }
    }

    private func rejilla(_ tamano: CGSize) -> some View {
        // Líneas cada tamaño de rejilla (GRID_SIZES),
        // como drawEditor; antes 12×8 fijas (r61).
        let paso = CGFloat(max(disposicion.wrappedValue
                                .tamanoRejilla, 1))
        return Path { camino in
            var x = paso
            while x < tamano.width {
                camino.move(to: CGPoint(x: x, y: 0))
                camino.addLine(to: CGPoint(x: x, y: tamano.height))
                x += paso
            }
            var y = paso
            while y < tamano.height {
                camino.move(to: CGPoint(x: 0, y: y))
                camino.addLine(to: CGPoint(x: tamano.width, y: y))
                y += paso
            }
        }
        .stroke(Color.white.opacity(0.14), lineWidth: 1)
    }

    private func botonTactil(_ elemento: ElementoTactil, en tamano: CGSize) -> some View {
        let base: CGFloat = elemento.id.hasPrefix("stick") || elemento.id == "cruceta" ? 62 : 46
        let lado = base * CGFloat(elemento.escala)
            * CGFloat(disposicion.wrappedValue.espaciado)
        let x = CGFloat(GeometriaTactil.desplazado(
            elemento.x, espaciado: disposicion.wrappedValue.espaciadoX,
            desplazamiento: disposicion.wrappedValue.desplazamientoX))
            * tamano.width
        let y = CGFloat(GeometriaTactil.desplazado(
            elemento.y, espaciado: disposicion.wrappedValue.espaciadoY,
            desplazamiento: disposicion.wrappedValue.desplazamientoY))
            * tamano.height
        // Tipos explícitos y cadena partida (CI #71): la expresión
        // entera atascaba el type-checker de Swift.
        let tamanoFuente: CGFloat = max(CGFloat(11), lado * CGFloat(0.34))
        let peso: Font.Weight = disposicion.wrappedValue.skin == "Negrita"
            ? .heavy : .semibold
        let fuente: Font = .system(size: tamanoFuente, weight: peso)
        let fondo: Color = Color.black.opacity(0.42)
        let elegido: Bool = seleccionado == elemento.id
        let borde: Color = elegido ? tema.primario : colorElemento(elemento)
        let grosor: CGFloat = elegido ? 3 : 1.5
        let opacidad: Double = elemento.opacidadPropia
            ?? opacidadJuego
            ?? disposicion.wrappedValue.opacidadGlobal
        let posX: CGFloat = min(max(x, lado / 2),
                                max(tamano.width - lado / 2, lado / 2))
        let posY: CGFloat = min(max(y, lado / 2),
                                max(tamano.height - lado / 2, lado / 2))
        let texto = Text(elemento.etiqueta)
            .font(fuente)
            .foregroundStyle(Color.white)
        let circulo = texto
            .frame(width: lado, height: lado)
            .background(fondo, in: Circle())
            .overlay(Circle().stroke(borde, lineWidth: grosor))
        return circulo
            .opacity(opacidad)
            .position(x: posX, y: posY)
            .onTapGesture {
                if probando { vibrarSiToca() } else { seleccionado = elemento.id }
            }
            .gesture(DragGesture(minimumDistance: 2,
                                 coordinateSpace: .named("lienzo"))
                .onChanged { valor in
                    if !probando { mover(elemento.id, a: valor.location, en: tamano) }
                })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                "Botón \(elemento.etiqueta) del mando en pantalla")
            .accessibilityAddTraits(
                elegido
                    ? AccessibilityTraits(
                        [.isButton, .isSelected])
                    : .isButton)
            .accessibilityHint(probando
                ? "Toca dos veces para probarlo"
                : "Toca dos veces para elegirlo y editarlo")
            // Accion de verdad (r275 10-1): la pista
            // prometia el doble toque pero elegir solo
            // vivia en onTapGesture/arrastre, sin accion
            // por defecto para VoiceOver (clase r248-07.2
            // en las tarjetas); sin ella el editor no se
            // podia abrir por boton con VoiceOver.
            .accessibilityAction(.default) {
                if probando { vibrarSiToca() }
                else { seleccionado = elemento.id }
            }
    }

    private func colorElemento(_ elemento: ElementoTactil) -> Color {
        switch elemento.color {
        case "Amarillo": return tema.primario
        case "Verde": return tema.hoja
        case "Azul": return .blue
        case "Rosa": return .pink
        default: return .white.opacity(0.8)
        }
    }

    private func mover(_ id: String, a punto: CGPoint, en tamano: CGSize) {
        guard tamano.width > 0, tamano.height > 0,
              let i = disposicion.wrappedValue.elementos.firstIndex(where: { $0.id == id })
        else { return }
        // El snap cae sobre el centro mostrado, en
        // múltiplos del tamaño de rejilla (EditorModel
        // .moveTo); antes 24×16 fracciones fijas y sobre
        // el guardado, así que con desplazamiento el
        // botón no caía en la línea dibujada (r61). Al
        // guardar se deshace espaciado/desplazamiento.
        var mx = Double(punto.x / tamano.width)
        var my = Double(punto.y / tamano.height)
        if disposicion.wrappedValue.snap {
            let g = Double(max(disposicion.wrappedValue
                                .tamanoRejilla, 1))
            mx = (mx * Double(tamano.width) / g).rounded()
                * g / Double(tamano.width)
            my = (my * Double(tamano.height) / g).rounded()
                * g / Double(tamano.height)
        }
        let previo = disposicion.wrappedValue.elementos[i]
        let nx = GeometriaTactil.inverso(
            mx, espaciado: disposicion.wrappedValue.espaciadoX,
            desplazamiento: disposicion.wrappedValue.desplazamientoX,
            previo: previo.x)
        let ny = GeometriaTactil.inverso(
            my, espaciado: disposicion.wrappedValue.espaciadoY,
            desplazamiento: disposicion.wrappedValue.desplazamientoY,
            previo: previo.y)
        seleccionado = id
        disposicion.wrappedValue.elementos[i].x = min(max(nx, 0.02), 0.98)
        disposicion.wrappedValue.elementos[i].y = min(max(ny, 0.04), 0.96)
    }

    /// Foto expresa antes de una acción discreta
    /// (importar, restablecer, usar la global, quitar
    /// un combinado…): la ventana de 1 s que junta el
    /// arrastre/slider continuo se la tragaba si caía
    /// justo tras otro cambio, y deshacer saltaba al
    /// estado de antes de ese cambio, perdiendo el
    /// intermedio (EditorModel.begin del original:
    /// cada acción discreta, un paso).
    private func fotoDeshacer() {
        if pilaDeshacer.last != disposicion.wrappedValue {
            pilaDeshacer.append(disposicion.wrappedValue)
            if pilaDeshacer.count > 50 {
                pilaDeshacer.removeFirst()
            }
        }
        ultimaFotoDeshacer = ProcessInfo.processInfo.systemUptime // r267 (01-2)
    }

    private func deshacer() {
        // Una foto igual a lo actual (volver a mano al
        // valor de antes dentro de la ventana de foto)
        // no cambia nada: onChange no salta, la marca
        // quedaba puesta y el cambio siguiente se
        // quedaba sin foto que deshacer (r64).
        while let ultima = pilaDeshacer.last,
              ultima == disposicion.wrappedValue {
            pilaDeshacer.removeLast()
        }
        guard let foto = pilaDeshacer.popLast() else { return }
        deshaciendo = true
        ultimaFotoDeshacer = nil
        disposicion.wrappedValue = foto
        if let seleccionado,
           !foto.elementos.contains(where: {
               $0.id == seleccionado
           }) {
            self.seleccionado = nil
        }
    }

    private func vibrarSiToca() {
        guard disposicion.wrappedValue.vibracion,
              tienda.ajustes.vibracionApp else { return }
        TactoVibracion.tocar(disposicion.wrappedValue)
    }

    private func ajustarAPantalla() {
        fotoDeshacer()
        disposicion.wrappedValue.espaciado = 1.0
        disposicion.wrappedValue.espaciadoX = 0
        disposicion.wrappedValue.espaciadoY = 0
        disposicion.wrappedValue.desplazamientoX = 0
        disposicion.wrappedValue.desplazamientoY = 0
        // Los gemelos @portrait también: en vertical la
        // disposición seguía desplazada tras «ajustar»
        // (r64).
        disposicion.wrappedValue.espaciadoXVertical = 0
        disposicion.wrappedValue.espaciadoYVertical = 0
        disposicion.wrappedValue.desplazamientoXVertical = 0
        disposicion.wrappedValue.desplazamientoYVertical = 0
        aviso = "Disposición ajustada a la pantalla."
    }

    /// «+5 %» / «-5 %» / «0 %», como los pasos de
    /// spacing() del original.
    private func textoShift(_ fraccion: Double) -> String {
        let pct = Int((fraccion * 100).rounded())
        return (pct > 0 ? "+" : "") + "\(pct) %"
    }

    // MARK: Editor del elemento elegido

    // Por id, no por índice capturado: si la disposición
    // cambia por fuera (importar, usar la global, otro
    // frente) y elementos se acorta o se reordena con el
    // editor abierto, los bindings por índice crasheaban
    // o editaban otro botón (r34; nombrado en r33).
    private func indiceElemento(_ id: String) -> Int? {
        disposicion.wrappedValue.elementos
            .firstIndex(where: { $0.id == id })
    }

    @ViewBuilder
    private func editorElemento(id: String) -> some View {
        if let elemento = disposicion.wrappedValue.elementos
            .first(where: { $0.id == id }) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Botón \(elemento.etiqueta)").font(.headline)
                        .accessibilityAddTraits(.isHeader) // r264-07.2
                    Spacer()
                    Button("Restablecer") {
                        fotoDeshacer()
                        if let i = indiceElemento(id) {
                            if let original = DisposicionTactil
                                .elementosPorDefecto
                                .first(where: { $0.id == id }) {
                                disposicion.wrappedValue
                                    .elementos[i] = original
                            } else {
                                // Extra/combinado importado:
                                // EditorModel.reset le da el
                                // tamaño por defecto y lo
                                // muestra, en su sitio; antes
                                // el botón no hacía nada (r64).
                                disposicion.wrappedValue
                                    .elementos[i].escala = 1
                                disposicion.wrappedValue
                                    .elementos[i].visible = true
                            }
                        }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    Button("Ocultar") {
                        fotoDeshacer()
                        if let i = indiceElemento(id) {
                            disposicion.wrappedValue
                                .elementos[i].visible = false
                        }
                        seleccionado = nil
                        focoDeshacer = true
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                HStack {
                    Text("Tamaño")
                        .accessibilityHidden(true) // r262-07.4
                    // Gets desde el elemento ligado
                    // (r160-07.6): cada deslizador y
                    // el picker rebuscaban el id en
                    // elementos en cada render y
                    // arrastre; al cambiar un valor
                    // la disposición publica y se
                    // religa. El set sigue por id.
                    Slider(value: Binding(
                        get: { elemento.escala },
                        set: { nuevo in
                            if let i = indiceElemento(id) {
                                disposicion.wrappedValue
                                    .elementos[i].escala = nuevo
                            }
                        }),
                           in: 0.5...4.0, step: 0.1)
                        .accessibilityLabel("Tamaño del botón")
                        .accessibilityValue(
                            formatoJava(elemento.escala, 1) + "×")
                    Text(formatoJava(elemento.escala, 1) + "×")
                        .monospacedDigit()
                        .accessibilityHidden(true) // r262-07.4
                }
                HStack {
                    Text("Opacidad")
                        .accessibilityHidden(true) // r262-07.4
                    Slider(value: Binding(
                        get: { elemento.opacidadPropia
                            ?? 0 },
                        set: { nuevo in
                            if let i = indiceElemento(id) {
                                disposicion.wrappedValue
                                    .elementos[i].opacidadPropia =
                                    nuevo < 0.05 ? nil : nuevo
                                disposicion.wrappedValue
                                    .elementos[i].opacidad =
                                    nuevo < 0.05 ? 1 : nuevo
                            }
                        }),
                           // Como el original (OPACITY_NAMES):
                           // «Como los demás» y 10 a 100 % de
                           // 10 en 10; la propia sustituye a
                           // la global (r62).
                           in: 0...1.0, step: 0.1)
                        .accessibilityLabel("Opacidad del botón")
                        .accessibilityValue(
                            elemento.opacidadPropia.map {
                                "\(Int(($0 * 100).rounded())) %"
                            } ?? "Como los demás")
                    Text(elemento.opacidadPropia.map {
                        "\(Int(($0 * 100).rounded())) %"
                    } ?? "Como los demás")
                        .monospacedDigit()
                        .accessibilityHidden(true) // r262-07.4
                }
                // Mover solo se podía arrastrando sobre
                // el lienzo: con VoiceOver o motricidad
                // reducida el botón se elegía pero no
                // había forma de cambiarlo de sitio
                // (los sliders de desplazamiento son de
                // toda la disposición, no de este botón)
                // (r89). Mismos topes que al arrastrar.
                HStack {
                    Text("Posición horizontal")
                        .accessibilityHidden(true) // r262-07.4
                    Slider(value: Binding(
                        get: { elemento.x },
                        set: { nuevo in
                            if let i = indiceElemento(id) {
                                disposicion.wrappedValue
                                    .elementos[i].x =
                                    min(max(nuevo, 0.02), 0.98)
                            }
                        }),
                           in: 0.02...0.98, step: 0.01)
                        .accessibilityLabel(
                            "Posición horizontal del botón")
                        .accessibilityValue(
                            "\(Int((elemento.x * 100).rounded())) %")
                    Text("\(Int((elemento.x * 100).rounded())) %")
                        .monospacedDigit()
                        .accessibilityHidden(true) // r262-07.4
                }
                HStack {
                    Text("Posición vertical")
                        .accessibilityHidden(true) // r262-07.4
                    Slider(value: Binding(
                        get: { elemento.y },
                        set: { nuevo in
                            if let i = indiceElemento(id) {
                                disposicion.wrappedValue
                                    .elementos[i].y =
                                    min(max(nuevo, 0.04), 0.96)
                            }
                        }),
                           in: 0.04...0.96, step: 0.01)
                        .accessibilityLabel(
                            "Posición vertical del botón")
                        .accessibilityValue(
                            "\(Int((elemento.y * 100).rounded())) %")
                    Text("\(Int((elemento.y * 100).rounded())) %")
                        .monospacedDigit()
                        .accessibilityHidden(true) // r262-07.4
                }
                Picker("Color", selection: Binding(
                    get: { elemento.color },
                    set: { nuevo in
                        if let i = indiceElemento(id) {
                            disposicion.wrappedValue
                                .elementos[i].color = nuevo
                        }
                    })) {
                    ForEach(Self.coloresElemento, id: \.self) {
                        Text($0).tag($0)
                    }
                }
            }
            .padding(14)
            .background(tema.tarjeta,
                        in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private func filaShift(_ titulo: String,
                           _ valor: Binding<Double>,
                           _ rango: ClosedRange<Double>,
                           _ paso: Double,
                           _ escalaTexto: Double) -> some View {
        HStack {
            Text(titulo)
                .accessibilityHidden(true) // r262-07.4
            Slider(value: valor, in: rango, step: paso)
                .accessibilityLabel(titulo)
                .accessibilityValue(
                    textoShift(valor.wrappedValue * escalaTexto))
            Text(textoShift(valor.wrappedValue * escalaTexto))
                .monospacedDigit()
                .accessibilityHidden(true) // r262-07.4
        }
    }

    /// La tuya (PressFeel own del original): hasta 4
    /// pasos, tipo, fuerza 10–100 % de 10 en 10 y espera
    /// 0–300 ms de 20 en 20 tras el primero (r63).
    @ViewBuilder private var editorVibracionPropia: some View {
        let pasos = SensacionVibracion.pasosPropios(
            disposicion.wrappedValue.vibracionPropia)
        Text("La tuya: " + SensacionVibracion.describir(
            pasos.isEmpty
                ? SensacionVibracion.pasosPropios("click:100:0")
                : pasos))
            .font(.caption).foregroundStyle(tema.texto2) // r265-07.3
        ForEach(pasos.indices, id: \.self) { indice in
            let paso = pasos[indice]
            Picker("Paso \(indice + 1)",
                   selection: Binding<String>(
                    get: { paso.tipo },
                    set: { nuevo in
                        var lista = pasos
                        guard lista.indices.contains(indice)
                        else { return }
                        lista[indice].tipo = nuevo
                        disposicion.wrappedValue
                            .vibracionPropia =
                            SensacionVibracion.escribir(lista)
                    })) {
                ForEach(SensacionVibracion.tipos, id: \.0) {
                    Text($0.1).tag($0.0)
                }
            }
            Stepper("Fuerza del paso \(indice + 1): "
                        + "\(paso.fuerza) %",
                    value: Binding<Int>(
                        get: { paso.fuerza },
                        set: { nuevo in
                            var lista = pasos
                            guard lista.indices
                                .contains(indice) else { return }
                            // r238-07.6: el parseo acepta
                            // 1–9 (suena tal cual), pero
                            // el editor va de 10 en 10
                            // desde 10: subir desde 5
                            // proponía 15, saltándose el
                            // primer paso del editor. Al
                            // subir desde bajo el suelo
                            // se entra en 10; sin tocar
                            // el stepper, lo guardado y
                            // lo que suena no cambian.
                            // Fuera de rejilla (r239-07.4):
                            // una fuerza importada al 55 %
                            // subía a 65 y bajaba a 45, sin
                            // caer nunca en el 10 en 10 del
                            // editor. Al tocar, al paso
                            // vecino de la rejilla (55→60/
                            // 50); en rejilla, como siempre
                            // (y 1–9 entra en 10, r238).
                            lista[indice].fuerza =
                                nuevo > paso.fuerza
                                ? min(100,
                                      (paso.fuerza / 10 + 1)
                                          * 10)
                                : nuevo < paso.fuerza
                                    ? max(10,
                                          (paso.fuerza - 1)
                                              / 10 * 10)
                                    : nuevo
                            disposicion.wrappedValue
                                .vibracionPropia =
                                SensacionVibracion
                                    .escribir(lista)
                        }),
                    // Suelo en lo que suena si es
                    // 1–9 (r238-07.6): con 10 fijo el
                    // valor quedaba fuera del rango
                    // del control; así el «−» queda
                    // desactivado en el suelo y el
                    // «+» entra en 10 (arriba).
                    in: min(10, paso.fuerza)...100,
                    step: 10)
            if indice > 0 {
                Stepper("Espera antes del paso "
                            + "\(indice + 1): \(paso.espera) ms",
                        value: Binding<Int>(
                            get: { paso.espera },
                            set: { nuevo in
                                var lista = pasos
                                guard lista.indices
                                    .contains(indice)
                                else { return }
                                // Fuera de rejilla (r239-07.4),
                            // como la fuerza: una espera
                            // importada de 50 ms iba a 70/
                            // 30 sin caer en el 20 en 20
                            // del editor; al tocar, al
                            // paso vecino (50→60/40).
                            lista[indice].espera =
                                nuevo > paso.espera
                                ? min(300,
                                      (paso.espera / 20 + 1)
                                          * 20)
                                : nuevo < paso.espera
                                    ? max(0,
                                          (paso.espera - 1)
                                              / 20 * 20)
                                    : nuevo
                                disposicion.wrappedValue
                                    .vibracionPropia =
                                    SensacionVibracion
                                        .escribir(lista)
                            }),
                        in: 0...300, step: 20)
            }
            if pasos.count > 1 {
                Button("Quitar paso \(indice + 1)",
                       role: .destructive) {
                    var lista = pasos
                    guard lista.indices.contains(indice)
                    else { return }
                    fotoDeshacer()
                    lista.remove(at: indice)
                    if !lista.isEmpty {
                        lista[0].espera = 0
                    }
                    disposicion.wrappedValue.vibracionPropia =
                        SensacionVibracion.escribir(lista)
                    // La fila quitada desaparece y con
                    // un paso el boton tambien
                    // (r271-07.3, gemelo de r268-07.1/
                    // r270-07.3): el foco va a
                    // «Deshacer», como al quitar un
                    // combinado.
                    focoDeshacer = true
                }
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
        }
        if pasos.count < 4 {
            Button("Añadir paso") {
                var lista = pasos
                lista.append(.init(tipo: "tick",
                                   fuerza: 100, espera: 40))
                disposicion.wrappedValue.vibracionPropia =
                    SensacionVibracion.escribir(lista)
            }
            .frame(minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
    }

    // MARK: Ajustes generales del mando

    private var ajustesGenerales: some View {
        VStack(alignment: .leading, spacing: 18) {
            Section("Botones mostrados") {
                ForEach(disposicion.wrappedValue.elementos) { elemento in
                    Toggle(elemento.etiqueta == "−" ? "Botón −"
                           : elemento.etiqueta == "+" ? "Botón +"
                           : elemento.id == "stickL" ? "Stick izquierdo"
                           : elemento.id == "stickR" ? "Stick derecho"
                           : elemento.id == "cruceta" ? "Cruceta"
                           : elemento.id == "home" ? "Inicio"
                           : elemento.id == "capture" ? "Captura"
                           : "Botón \(elemento.etiqueta)",
                           isOn: Binding(
                            get: { disposicion.wrappedValue.elementos
                                .first { $0.id == elemento.id }?.visible ?? false },
                            set: { nuevo in
                                if let i = disposicion.wrappedValue.elementos
                                    .firstIndex(where: { $0.id == elemento.id }) {
                                    disposicion.wrappedValue.elementos[i].visible = nuevo
                                }
                            }))
                }
                Toggle("Cruceta separada", isOn: disposicion.crucetaSeparada)
                Toggle("Botón mostrar/ocultar", isOn: disposicion.botonMostrarOcultar)
            }
            Section("Sticks") {
                Toggle("Los sticks nacen bajo el pulgar",
                       isOn: disposicion.sticksNacenBajoPulgar)
                Toggle("El stick derecho gira la cámara al deslizar",
                       isOn: disposicion.stickDerechoCamara)
                Toggle("Invertir stick derecho arriba/abajo", isOn: disposicion.invertirStickDerecho)
                Toggle("Invertir stick derecho izquierda/derecha", isOn: disposicion.invertirStickDerechoX)
                Toggle("Toque junto a los botones va al juego", isOn: disposicion.toqueJuntoBotones)
                HStack {
                    Text("Sensibilidad de deslizar")
                        .accessibilityHidden(true) // r262-07.4
                    // ControllerSettings.SWIPE: 25 a 300 %
                    // de 5 en 5 (TouchPage.SLIDER_STEP;
                    // r60 lo dejó de uno en uno, r61).
                    Slider(value: disposicion.sensibilidadDeslizar,
                           in: 0.25...3.0, step: 0.05)
                        .accessibilityLabel("Sensibilidad de deslizar")
                        .accessibilityValue(
                            "\(Int((disposicion.wrappedValue.sensibilidadDeslizar * 100).rounded())) %")
                    Text("\(Int((disposicion.wrappedValue.sensibilidadDeslizar * 100).rounded())) %")
                        .monospacedDigit()
                        .accessibilityHidden(true) // r262-07.4
                }
            }
            Section("Aspecto y háptica") {
                // Mostrar (AutoHide.mode del original):
                // automático se esconde con mando físico,
                // siempre no, nunca no sale (r62).
                Picker("Mostrar", selection: disposicion.mostrarMando) {
                    ForEach(Self.modosMostrar,
                            id: \.self) { Text($0).tag($0) }
                }
                HStack {
                    Text("Opacidad general")
                        .accessibilityHidden(true) // r262-07.4
                    // ControllerSettings.OPACITY: 10 a
                    // 100 % de 5 en 5 (SLIDER_STEP, r61).
                    Slider(value: Binding(
                        get: { disposicion.wrappedValue
                            .opacidadGlobal },
                        set: { nuevo in
                            disposicion.wrappedValue
                                .opacidadGlobal = nuevo
                            disposicion.wrappedValue
                                .opacidadGlobalFijada = true
                        }),
                           in: 0.1...1.0, step: 0.05)
                        .accessibilityLabel("Opacidad general")
                        .accessibilityValue(
                            "\(Int((disposicion.wrappedValue.opacidadGlobal * 100).rounded())) %")
                    Text("\(Int((disposicion.wrappedValue.opacidadGlobal * 100).rounded())) %")
                        .monospacedDigit()
                        .accessibilityHidden(true) // r262-07.4
                }
                if let opacidadJuego {
                    Text("En este juego manda su opacidad del "
                         + "\(Int((opacidadJuego * 100).rounded())) % "
                         + "(Controles de su página o menú en el "
                         + "juego); esta es la de la disposición.")
                        .font(.caption).foregroundStyle(tema.texto2) // r265-07.3
                }
                HStack {
                    Text("Tamaño")
                        .accessibilityHidden(true) // r262-07.4
                    // ControllerSettings.SIZE: 60–250 %
                    // de 5 en 5; era «Espaciado» 70–140 %
                    // escalando el lado (r61).
                    Slider(value: disposicion.espaciado,
                           in: 0.6...2.5, step: 0.05)
                        .accessibilityLabel("Tamaño de los controles")
                        .accessibilityValue(
                            "\(Int((disposicion.wrappedValue.espaciado * 100).rounded())) %")
                    Text("\(Int((disposicion.wrappedValue.espaciado * 100).rounded())) %")
                        .monospacedDigit()
                        .accessibilityHidden(true) // r262-07.4
                }
                // Fit del original: encoge en ventana
                // corta; antes no existía (r63).
                Toggle("Ajustar a pantalla",
                       isOn: disposicion.ajustarPantalla)
                Picker("Aspecto", selection: disposicion.skin) {
                    ForEach(Self.aspectos, id: \.self) { Text($0).tag($0) }
                }
                Text("Aspecto con imágenes (zip o dentro de un .pnc, "
                     + "como en el original): aún no se instala ni se "
                     + "dibuja aquí; si importas un .pnc con imágenes, "
                     + "se te avisa y no se guardan. Plano/Negrita sí "
                     + "mandan ya.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.3
                Toggle("Vibración al pulsar", isOn: disposicion.vibracion)
                if disposicion.wrappedValue.vibracion {
                    // PressFeel del original: preset o la
                    // tuya de hasta 4 pasos (r63).
                    Picker("Vibración",
                           selection: disposicion
                               .sensacionVibracion) {
                        ForEach(SensacionVibracion.presets,
                                id: \.0) { preset in
                            Text(preset.1).tag(preset.0)
                        }
                    }
                    if disposicion.wrappedValue
                        .sensacionVibracion == "own" {
                        editorVibracionPropia
                    }
                    Button("Probar vibración") {
                        TactoVibracion.tocar(
                            disposicion.wrappedValue)
                    }
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                    HStack {
                        Text("Fuerza")
                            .accessibilityHidden(true) // r262-07.4
                        // PressFeel.STRENGTH: 10 a 100 %
                        // de 5 en 5 (SLIDER_STEP, r61).
                        Slider(value: disposicion.fuerzaVibracion,
                               in: 0.1...1.0, step: 0.05)
                            .accessibilityLabel("Fuerza de vibración")
                            .accessibilityValue(
                                "\(Int((disposicion.wrappedValue.fuerzaVibracion * 100).rounded())) %")
                        Text("\(Int((disposicion.wrappedValue.fuerzaVibracion * 100).rounded())) %")
                            .monospacedDigit()
                            .accessibilityHidden(true) // r262-07.4
                    }
                }
                // AutoHide.AFTER del original: 0, 5, 10, 30.
                // El 3 solo sale si ya estaba guardado de la
                // versión anterior, para no cambiarlo solo.
                Picker("Ocultar tras no tocar", selection: disposicion.ocultarTrasSegundos) {
                    Text("Nunca").tag(0)
                    if disposicion.wrappedValue.ocultarTrasSegundos == 3 {
                        Text("3 segundos (guardado)").tag(3)
                    }
                    Text("5 segundos").tag(5)
                    Text("10 segundos").tag(10)
                    Text("30 segundos").tag(30)
                }
            }
            Section("Editor") {
                Picker("Fondo", selection: disposicion.fondoEditor) {
                    ForEach(Self.fondosEditor, id: \.self) {
                        Text($0).tag($0)
                    }
                }
                Button("Elegir foto de fondo") { selector = .fondo }
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                Toggle("Rejilla", isOn: disposicion.rejilla)
                Toggle("Ajustar a la rejilla (snap)", isOn: disposicion.snap)
                Picker("Tamaño de la rejilla",
                       selection: disposicion.tamanoRejilla) {
                    ForEach(Self.tamanosRejilla, id: \.self) {
                        Text("\($0) dp").tag($0)
                    }
                }
                // Spacing and offset del original: ±20 %
                // de 1 en 1; el espaciado separa centros
                // desde el medio (shifted) y el
                // desplazamiento mueve todos (r61). Solo
                // apaisado: el juego iPhone va en apaisado.
                HStack {
                    Text("Espaciado horizontal")
                        .accessibilityHidden(true) // r262-07.4
                    Slider(value: disposicion.espaciadoX,
                           in: -0.2...0.2, step: 0.01)
                        .accessibilityLabel("Espaciado horizontal")
                        .accessibilityValue(
                            textoShift(disposicion.wrappedValue.espaciadoX))
                    Text(textoShift(disposicion.wrappedValue.espaciadoX))
                        .monospacedDigit()
                        .accessibilityHidden(true) // r262-07.4
                }
                HStack {
                    Text("Espaciado vertical")
                        .accessibilityHidden(true) // r262-07.4
                    Slider(value: disposicion.espaciadoY,
                           in: -0.2...0.2, step: 0.01)
                        .accessibilityLabel("Espaciado vertical")
                        .accessibilityValue(
                            textoShift(disposicion.wrappedValue.espaciadoY))
                    Text(textoShift(disposicion.wrappedValue.espaciadoY))
                        .monospacedDigit()
                        .accessibilityHidden(true) // r262-07.4
                }
                HStack {
                    Text("Desplazamiento horizontal")
                        .accessibilityHidden(true) // r262-07.4
                    Slider(value: disposicion.desplazamientoX,
                           in: -4...4, step: 0.2)
                        .accessibilityLabel("Desplazamiento horizontal")
                        .accessibilityValue(
                            textoShift(disposicion.wrappedValue.desplazamientoX * 0.05))
                    Text(textoShift(disposicion.wrappedValue.desplazamientoX * 0.05))
                        .monospacedDigit()
                        .accessibilityHidden(true) // r262-07.4
                }
                HStack {
                    Text("Desplazamiento vertical")
                        .accessibilityHidden(true) // r262-07.4
                    Slider(value: disposicion.desplazamientoY,
                           in: -4...4, step: 0.2)
                        .accessibilityLabel("Desplazamiento vertical")
                        .accessibilityValue(
                            textoShift(disposicion.wrappedValue.desplazamientoY * 0.05))
                    Text(textoShift(disposicion.wrappedValue.desplazamientoY * 0.05))
                        .monospacedDigit()
                        .accessibilityHidden(true) // r262-07.4
                }
                // Los mismos en vertical (@portrait del
                // original): mandan si la ventana va en
                // vertical y viajan en el .pnc (r63).
                Text("En vertical")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.3
                filaShift("Espaciado horizontal (vertical)",
                          disposicion.espaciadoXVertical,
                          -0.2...0.2, 0.01, 1)
                filaShift("Espaciado vertical (vertical)",
                          disposicion.espaciadoYVertical,
                          -0.2...0.2, 0.01, 1)
                filaShift("Desplazamiento horizontal (vertical)",
                          disposicion.desplazamientoXVertical,
                          -4...4, 0.2, 0.05)
                filaShift("Desplazamiento vertical (vertical)",
                          disposicion.desplazamientoYVertical,
                          -4...4, 0.2, 0.05)
                Text("El lienzo de arriba es apaisado: estos cuatro mandan al jugar en vertical y aquí no se ven mover.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.3
                // TouchControls confirma el reset de la
                // disposición; aquí un toque devolvía todo
                // (botones, combinados, fondo, ajustes) a
                // los valores por defecto sin preguntar.
                Button("Restablecer disposición", role: .destructive) {
                    confirmarRestablecer = true
                }
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
                .confirmationDialog(
                    "¿Restablecer la disposición?",
                    isPresented: $confirmarRestablecer,
                    titleVisibility: .visible) {
                    Button("Seguir sin restablecer",
                           role: .cancel) {}
                    Button("Restablecer", role: .destructive) {
                        // Solo el layout, como resetAll del
                        // original: antes caían también
                        // opacidad, vibración, skin, fondo,
                        // combinados y demás ajustes, que
                        // el diálogo ni prometía (r65).
                        fotoDeshacer()
                        disposicion.wrappedValue.elementos =
                            DisposicionTactil.elementosPorDefecto
                        seleccionado = nil
                    }
                } message: {
                    Text(esGlobal
                         ? "Cada control vuelve a su sitio y tamaño por defecto, para todos los juegos; los juegos con disposición propia la conservan. Tus ajustes, combinados, skin y fondo se quedan."
                         : "Cada control de este juego vuelve a su sitio y tamaño por defecto. Tus ajustes, combinados, skin y fondo se quedan.")
                }
            }
            Section("Botones combinados") {
                if disposicion.wrappedValue.botonesCombinados.isEmpty {
                    Text("Ninguno. Un botón combinado pulsa varios a la vez.")
                        .foregroundStyle(tema.texto2) // r265-07.3
                } else {
                    // Por posición, no por texto: una
                    // disposición importada con el mismo
                    // combinado dos veces rompía la identidad
                    // y el borrado debe seguir cayendo en la
                    // fila tocada (r33). Botón explícito, no
                    // .onDelete: esto vive en un ScrollView,
                    // no en un List, y el deslizamiento para
                    // borrar nunca existió — un combinado no
                    // se podía quitar sin restablecer todo
                    // (r34; nombrado en r33).
                    ForEach(disposicion.wrappedValue
                        .botonesCombinados.indices,
                            id: \.self) { posicion in
                        let combo = disposicion.wrappedValue
                            .botonesCombinados[posicion]
                        HStack {
                            Text(combo)
                            Spacer()
                            Button(role: .destructive) {
                                // Y que en esa posición siga
                                // el combinado tocado: si la
                                // lista cambió entre el render
                                // y el toque, caía otra fila
                                // (r35). Con duplicados sigue
                                // cayendo la tocada (r33).
                                if disposicion.wrappedValue
                                    .botonesCombinados.indices
                                    .contains(posicion),
                                   disposicion.wrappedValue
                                    .botonesCombinados[posicion]
                                    == combo {
                                    fotoDeshacer()
                                    disposicion.wrappedValue
                                        .botonesCombinados
                                        .remove(at: posicion)
                                    // La fila quitada
                                    // desaparece
                                    // (r268-07.1): el foco
                                    // va a «Deshacer»,
                                    // como al ocultar un
                                    // control.
                                    focoDeshacer = true
                                }
                            } label: {
                                // Objetivo 44 pt (r89): el
                                // icono solo medía ~20 y es
                                // el botón de quitar.
                                Image(systemName: "trash")
                                    .frame(minWidth: 44,
                                           minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel(
                                "Quitar botón combinado \(combo)")
                        }
                    }
                }
                Menu("Añadir botón combinado") {
                    ForEach(Self.combinados, id: \.self) { combo in
                        // Ya añadido (r94): tocarlo no
                        // hacía nada y el menú no decía
                        // cuáles estaban ya; marca y
                        // deshabilitado, como Ordenar/Vista.
                        let yaEsta = disposicion.wrappedValue
                            .botonesCombinados.contains(combo)
                        Button {
                            if !yaEsta {
                                disposicion.wrappedValue.botonesCombinados.append(combo)
                            }
                        } label: {
                            if yaEsta {
                                Label(combo,
                                      systemImage: "checkmark")
                            } else { Text(combo) }
                        }
                        .disabled(yaEsta)
                        // Ya anadido solo por el
                        // checkmark y el gris
                        // (r297 (06-1)): VoiceOver
                        // oia el combo atenuado sin
                        // decir que ya esta; rasgo
                        // de seleccionado como en
                        // Ordenar/Vista de Biblioteca.
                        .accessibilityAddTraits(
                            yaEsta
                                ? AccessibilityTraits(
                                    [.isButton,
                                     .isSelected])
                                : .isButton)
                    }
                }
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            Section("Compartir disposición (.pnc)") {
                // Bajo demanda: antes cada cambio de la
                // disposición (cada tick de arrastre/slider)
                // reempaquetaba el .pnc y reescribía el
                // temporal en el hilo principal.
                Button {
                    prepararExportacion()
                    exportandoDisposicion = true
                } label: {
                    Label("Compartir como .pnc",
                          systemImage: "square.and.arrow.up")
                }
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
                Button("Importar disposición (.pnc, RetroArch o ARMSX2)") { selector = .pnc }
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                Text("El .pnc es el del original: zip v2 con controls.json, "
                     + "el mismo que exporta e importa Peanuts Native en Android. "
                     + "También se lee el .pnc de texto de la versión 1, un "
                     + "capa de RetroArch (.cfg normalizado) y un perfil "
                     + "de ARMSX2 (.touch.json), convertidos a nuestra "
                     + "disposición como en el original.")
                    .font(.caption).foregroundStyle(tema.texto2) // r265-07.3
            }
            .sheet(isPresented: $exportandoDisposicion) {
                NavigationStack {
                    Form {
                        if let urlExportacion {
                            ShareLink(item: urlExportacion) {
                                Label("Compartir como .pnc",
                                      systemImage:
                                        "square.and.arrow.up")
                            }
                            if let notaExportacion {
                                Text(notaExportacion)
                                    .foregroundStyle(tema.texto2) // r265-07.3
                            }
                        } else {
                            Text("No se pudo preparar el .pnc: "
                                 + "comprueba que queda espacio "
                                 + "libre.")
                                .foregroundStyle(tema.texto2) // r265-07.3
                        }
                    }.temaFormulario()
                    .navigationTitle("Compartir disposición")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Cerrar") {
                                exportandoDisposicion = false
                            }
                        }
                    }
                }
                .presentationDetents([.medium])
            }
        }
        .padding(14)
        .background(tema.tarjeta, in: RoundedRectangle(cornerRadius: 16))
    }

    /// El .pnc v2 listo para compartir, en un archivo temporal con su
    /// nombre; se rehace cuando la disposición cambia.
    private func prepararExportacion() {
        let noCaben = FormatoPncV2.extrasQueNoCaben(
            disposicion.wrappedValue)
        notaExportacion = noCaben > 0
            ? "El .pnc del original admite 24 controles "
                + "por pantalla: "
                + textoCantidad(noCaben, "botón combinado",
                                "botones combinados")
                + (noCaben == 1
                   ? " no cabe y no viaja en "
                   : " no caben y no viajan en ")
                + "este archivo (en la app se quedan)."
            : nil
        let paquete = FormatoPncV2.paquete(de: disposicion.wrappedValue)
        guard let datos = try? FormatoPncV2.escribir(paquete) else {
            // Sin esto Compartir seguía ofreciendo la
            // disposición anterior como si fuera la de ahora.
            urlExportacion = nil
            return
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Mi disposición.pnc")
        guard (try? datos.write(to: url, options: .atomic)) != nil else {
            urlExportacion = nil
            return
        }
        urlExportacion = url
    }

    private func importar(_ resultado: Result<[URL], Error>) {
        let urls: [URL]
        switch resultado {
        case .success(let elegidas): urls = elegidas
        case .failure(let error):
            // Cancelar no avisa; un fallo real del selector, sí.
            aviso = mensajeErrorSelector(error, que: "la disposición")
            return
        }
        guard let url = urls.first else {
            aviso = "El selector no devolvió ningún archivo. "
                + "Inténtalo de nuevo."
            return
        }
        let accediendo = url.startAccessingSecurityScopedResource()
        defer { if accediendo { url.stopAccessingSecurityScopedResource() } }
        // Lectura por trozos con tope: sin tamaño en disco
        // el «?? 0» dejaba cargar entero un archivo enorme.
        guard let datos = url.datosSiNoPasaDe(64 << 20) else {
            aviso = "No se pudo leer ese archivo o pesa más de "
                + "64 MB: una disposición no pesa eso."
            return
        }
        if let convertido = ImportarMandos.convertir(datos) {
            fotoDeshacer()
            disposicion.wrappedValue = convertido.disposicion
            seleccionado = nil
            aviso = convertido.fuera.isEmpty
                ? "Disposición de \(convertido.origen) importada y convertida."
                : "Disposición de \(convertido.origen) importada y convertida. "
                    + "Queda fuera, porque no tiene botón de Switch o esta "
                    + "traducción aún no lo tiene: "
                    + convertido.fuera.prefix(20).map {
                        textoSeguroAcotado($0, maximo: 256)
                    }.joined(separator: "; ")
                    + (convertido.fuera.count > 20
                       ? "; y \(numeroEspanol(convertido.fuera.count - 20)) cosas más"
                       : "") + "."
            return
        }
        do {
            let paquete = try FormatoPncV2.leer(datos)
            let (nueva, quedaFuera) = FormatoPncV2.disposicion(de: paquete)
            fotoDeshacer()
            disposicion.wrappedValue = nueva
            seleccionado = nil
            aviso = quedaFuera.isEmpty
                ? "Disposición importada."
                : "Disposición importada. Queda fuera, porque esta "
                    + "traducción aún no lo tiene: "
                    + quedaFuera.prefix(20).map {
                        textoSeguroAcotado($0, maximo: 256)
                    }.joined(separator: "; ")
                    + (quedaFuera.count > 20
                       ? "; y \(numeroEspanol(quedaFuera.count - 20)) cosas más"
                       : "") + "."
            return
        } catch let error as FormatoPncV2.ErrorPnc {
            // Legado: el JSON propio que compartía esta traducción
            // antes del .pnc v2 se sigue leyendo.
            if !ValorJSON.anidamientoExcesivo(
                    String(decoding: datos, as: UTF8.self)),
               // BOM fuera (r250-07.1), como el
               // estado propio en r249-07.4: el
               // JSON legado editado en Windows
               // se rechazaba entero.
               let nueva = try? JSONDecoder().decode(
                    DisposicionTactil.self,
                    from: datosSinBOM(datos)) {
                fotoDeshacer()
                disposicion.wrappedValue = nueva
                seleccionado = nil
                aviso = "Disposición importada (formato propio anterior)."
                return
            }
            aviso = error.texto
        } catch {
            aviso = "Ese archivo no es una disposición del mando en pantalla."
        }
    }
}

/// Geometría y bits compartidos por la vista previa y el mando
/// real en el juego: la misma disposición guardada, en el mismo
/// sitio y con el mismo tamaño en las dos. El editor dibuja sobre
/// su lienzo 16:9 con la base sin factor de pantalla; en pantalla
/// completa el factor crece con el alto (nunca encoge bajo la
/// base del editor), como el `u` del front (DmGamepad.m).
/// Tocar la sensación elegida (PressFeel/PressHaptics
/// del original, con el motor de iOS): preset o pasos
/// propios, fuerza general escalando cada paso y su
/// espera antes de sonar (r63).
/// Asignación de botones en el juego (menú de sesión y
/// menú rápido): la misma asignación por juego de la
/// página del juego (`AsignacionBotones`, viaja como
/// DM_PAD_MAP al arrancar), aplicada en vivo con el
/// setter del front para no esperar al próximo arranque.
/// Una línea DM_PAD_MAP manual gana sobre ella al
/// arrancar, así que con esa línea no se aplica en vivo.
struct AsignacionBotonesJuegoView: View {
    @EnvironmentObject var tienda: Tienda // r265-07.3
    private var tema: TemaPeanuts { TemaPeanuts.efectivo(tienda.ajustes) } // r265-07.3
    @Binding var asignacion: [String: String]
    var lineaManual = false

    var body: some View {
        Section("Asignación de botones") {
            // Por índices (r159-07.8): las
            // tuplas de fuentes/destinos se
            // materializaban por render y
            // por selector.
            ForEach(AsignacionBotones.fuentes.indices,
                    id: \.self) { indiceFuente in
                let fuente = AsignacionBotones
                    .fuentes[indiceFuente]
                Picker(fuente.1, selection: Binding<String>(
                    get: { asignacion[fuente.0] ?? "" },
                    set: { nuevo in
                        var mapa = asignacion
                        if nuevo.isEmpty || nuevo == fuente.0 {
                            mapa[fuente.0] = nil
                        } else {
                            mapa[fuente.0] = nuevo
                        }
                        asignacion = AsignacionBotones.valida(mapa)
                        aplicarEnVivo()
                    })) {
                    Text("Predeterminado").tag("")
                    Text("Sin asignar").tag("none")
                    ForEach(AsignacionBotones.destinos.indices,
                            id: \.self) { indiceDestino in
                        let destino = AsignacionBotones
                            .destinos[indiceDestino]
                        Text(destino.1).tag(destino.0)
                    }
                }
            }
            if !asignacion.isEmpty {
                Button("Restablecer asignación") {
                    asignacion = [:]
                    aplicarEnVivo()
                }
            }
            Text(lineaManual
                 ? "Tienes una línea DM_PAD_MAP tuya en Avanzado o en tu env.txt y gana sobre esta asignación, también en vivo: quítala para que mande esta."
                 : "Reasigna los botones del mando físico para este juego, incluidos los traseros GL y GR de Switch 2. Se aplica al momento y queda guardada para el próximo arranque.")
                .font(.caption).foregroundStyle(tema.texto2) // r265-07.3
        }
    }

    private func aplicarEnVivo() {
        guard !lineaManual else { return }
        let cadena = AsignacionBotones.valor(asignacion) ?? ""
        cadena.withCString { dm_pad_map_set($0) }
    }
}

enum TactoVibracion {
    /// Generación de la última pulsación: una nueva
    /// tira los pasos de la anterior aún por sonar,
    /// como PressHaptics.play del original; sin esto
    /// pulsaciones rápidas solapaban pasos viejos
    /// con los nuevos (r65). Solo hilo principal.
    private static var generacion = 0
    /// Generadores reutilizados y preparados: uno nuevo
    /// por paso sin prepare() llegaba tarde o atenuado,
    /// justo en el doble clic (60 ms) y el pop. Solo
    /// hilo principal, como la generación.
    private static var generadores:
        [Int: UIImpactFeedbackGenerator] = [:]
    private static func generador(
        _ estilo: UIImpactFeedbackGenerator.FeedbackStyle
    ) -> UIImpactFeedbackGenerator {
        if let existente = generadores[estilo.rawValue] {
            existente.prepare()
            return existente
        }
        let nuevo = UIImpactFeedbackGenerator(style: estilo)
        nuevo.prepare()
        generadores[estilo.rawValue] = nuevo
        return nuevo
    }
    static func tocar(_ disposicion: DisposicionTactil) {
        generacion += 1
        let mia = generacion
        guard let pasos = SensacionVibracion.pasos(
            sensacion: disposicion.sensacionVibracion,
            propia: disposicion.vibracionPropia) else {
            let estilo: UIImpactFeedbackGenerator
                .FeedbackStyle =
                disposicion.fuerzaVibracion > 0.66 ? .heavy
                : disposicion.fuerzaVibracion > 0.33
                    ? .medium : .light
            generador(estilo).impactOccurred()
            return
        }
        var cuando = 0.0
        for (i, paso) in pasos.enumerated() {
            // Cada paso dura (PREDEFINED_MS del
            // original): la espera va tras el paso
            // anterior, no desde la pulsación; el doble
            // clic sonaba a 60 ms y el pop a la vez
            // consigo mismo (r64).
            cuando += (Double(paso.espera)
                       + (i > 0 ? 50 : 0)) / 1000
            let estilo: UIImpactFeedbackGenerator
                .FeedbackStyle =
                paso.tipo == "thud" || paso.tipo == "spin"
                    ? .heavy
                    : paso.tipo == "click"
                        || paso.tipo == "quick_fall"
                        ? .medium : .light
            let intensidad = CGFloat(min(1, max(0.01,
                Double(paso.fuerza) / 100
                    * disposicion.fuerzaVibracion)))
            // r267 (01-3): asyncAfter cuenta uptime:
            // suspendida la app entre pasos, el resto
            // sonaba al volver. Plazo continuo (cuenta
            // el sueño, no salta con la hora) con
            // margen: tarde = fuera.
            let plazo = ContinuousClock.now
                .advanced(by: .milliseconds(Int64(min(max(cuando, 0), 3600) * 1000)))
            _ = generador(estilo)   // preparado por adelantado
            DispatchQueue.main.asyncAfter(
                deadline: .now() + cuando) {
                guard mia == generacion,
                      ContinuousClock.now <= plazo
                          .advanced(by: .milliseconds(250))
                else { return }
                generador(estilo)
                    .impactOccurred(intensity: intensidad)
            }
        }
    }
}

enum GeometriaTactil {
    /// Factor de lado y ejes de centro de
    /// una disposicion y un tamano, una vez
    /// (r173-07.2): lado() y centro() los
    /// recalculaban por elemento vivo
    /// (hasta 239) en cada render de los
    /// controles reales, aunque solo
    /// dependen de la disposicion y el
    /// tamano. Mismos lados y centros.
    static func factorLado(
        _ disposicion: DisposicionTactil,
        en tamano: CGSize) -> CGFloat {
        let corta = min(tamano.width, tamano.height)
        return disposicion.ajustarPantalla
            && corta < 340
            ? max(corta, 1) / 340
            : min(max(corta / 360, 1), 1.4)
    }

    struct EjesCentro {
        let espaciadoX: Double
        let desplazamientoX: Double
        let espaciadoY: Double
        let desplazamientoY: Double
    }

    static func ejesCentro(
        _ disposicion: DisposicionTactil,
        en tamano: CGSize) -> EjesCentro {
        let vertical = tamano.height > tamano.width
        return EjesCentro(
            espaciadoX: vertical
                ? disposicion.espaciadoXVertical
                : disposicion.espaciadoX,
            desplazamientoX: vertical
                ? disposicion.desplazamientoXVertical
                : disposicion.desplazamientoX,
            espaciadoY: vertical
                ? disposicion.espaciadoYVertical
                : disposicion.espaciadoY,
            desplazamientoY: vertical
                ? disposicion.desplazamientoYVertical
                : disposicion.desplazamientoY)
    }

    static func lado(_ elemento: ElementoTactil,
                     disposicion: DisposicionTactil,
                     en tamano: CGSize,
                     factor factorConocido: CGFloat? = nil)
        -> CGFloat {
        let base: CGFloat = elemento.id.hasPrefix("stick")
            || elemento.id == "cruceta" ? 62 : 46
        // Fit del original (unitSize): ventana corta
        // (<340 pt) encoge todo con ella si ajustar está
        // encendido; apagado, la base de siempre (r63).
        // La dimensión corta manda: en vertical el alto
        // (874) inflaba el lado a 1,4× y los botones
        // crecían un 25 % al girar, contra el tamaño
        // físico del original (r64).
        let factor = factorConocido
            ?? factorLado(disposicion, en: tamano)
        return base * CGFloat(elemento.escala)
            * CGFloat(disposicion.espaciado) * factor
    }

    /// ControllerSettings.shifted: el centro se aleja
    /// del medio el espaciado (signo según el lado; en
    /// el medio no se mueve) y luego el desplazamiento
    /// (guardado en unidades de 5 %, r61).
    static func desplazado(_ v: Double, espaciado: Double,
                           desplazamiento: Double) -> Double {
        let signo: Double = v > 0.5 ? 1 : v < 0.5 ? -1 : 0
        return v + signo * espaciado + desplazamiento * 0.05
    }

    /// El guardado que se muestra en `mostrado`: con
    /// espaciado negativo hay dos candidatos y manda el
    /// cercano al previo (arrastre continuo).
    static func inverso(_ mostrado: Double, espaciado: Double,
                        desplazamiento: Double,
                        previo: Double) -> Double {
        let base = mostrado - desplazamiento * 0.05
        var candidatos: [Double] = []
        if base - espaciado > 0.5 { candidatos.append(base - espaciado) }
        if base + espaciado < 0.5 { candidatos.append(base + espaciado) }
        if abs(base - 0.5) < 1e-9 { candidatos.append(0.5) }
        // Hueco del espaciado positivo (r236-07.1):
        // mostrado entre el centro y centro+espaciado
        // (o el simétrico) no tiene guardado exacto y
        // el base de reserva se mostraba otro
        // espaciado más allá del dedo. En el hueco
        // manda el centro, sin pasarse del dedo.
        if espaciado > 0,
           (base > 0.5 && base - espaciado <= 0.5)
               || (base < 0.5 && base + espaciado >= 0.5) {
            candidatos.append(0.5)
        }
        return candidatos.min {
            abs($0 - previo) < abs($1 - previo)
        } ?? base
    }

    static func centro(_ elemento: ElementoTactil,
                       disposicion: DisposicionTactil,
                       en tamano: CGSize,
                       lado ladoConocido: CGFloat? = nil,
                       ejes ejesConocidos: EjesCentro? = nil)
        -> CGPoint {
        // Lado ya calculado (r172-07.10): el
        // dibujo y los controles reales lo
        // pedian para el marco/radio y centro
        // lo recalculaba (hasPrefix y factor)
        // por elemento vivo (hasta 239) en
        // cada render del lienzo, la previa y
        // el juego. Mismo centro.
        let lado = ladoConocido
            ?? lado(elemento, disposicion: disposicion,
                    en: tamano)
        // En vertical mandan spacing/offset @portrait
        // del original; en apaisado, los de siempre (r63).
        let ejes = ejesConocidos
            ?? ejesCentro(disposicion, en: tamano)
        let x = CGFloat(desplazado(
            elemento.x,
            espaciado: ejes.espaciadoX,
            desplazamiento: ejes.desplazamientoX))
            * tamano.width
        let y = CGFloat(desplazado(
            elemento.y,
            espaciado: ejes.espaciadoY,
            desplazamiento: ejes.desplazamientoY))
            * tamano.height
        return CGPoint(x: min(max(x, lado / 2), max(tamano.width - lado / 2, lado / 2)),
                       y: min(max(y, lado / 2), max(tamano.height - lado / 2, lado / 2)))
    }

    /// Centro de la fila de píldoras combinadas: su sitio
    /// (centro abajo) con spacing/offset de la orientación,
    /// como un control más; antes la fila ignoraba ambos
    /// y dibujo/toque no seguían al resto (r63).
    static func centroPildoras(
        _ disposicion: DisposicionTactil,
        en tamano: CGSize) -> CGPoint {
        let vertical = tamano.height > tamano.width
        let x = CGFloat(desplazado(
            0.5,
            espaciado: vertical
                ? disposicion.espaciadoXVertical
                : disposicion.espaciadoX,
            desplazamiento: vertical
                ? disposicion.desplazamientoXVertical
                : disposicion.desplazamientoX)) * tamano.width
        let baseY = tamano.height > 0
            ? Double((tamano.height - 24) / tamano.height) : 0.5
        let y = CGFloat(desplazado(
            baseY,
            espaciado: vertical
                ? disposicion.espaciadoYVertical
                : disposicion.espaciadoY,
            desplazamiento: vertical
                ? disposicion.desplazamientoYVertical
                : disposicion.desplazamientoY)) * tamano.height
        return CGPoint(
            x: min(max(x, 24), max(tamano.width - 24, 24)),
            y: min(max(y, 18), max(tamano.height - 18, 18)))
    }

    static func color(_ elemento: ElementoTactil) -> Color {
        switch elemento.color {
        case "Amarillo": return .yellow
        case "Verde": return .green
        case "Azul": return .blue
        case "Rosa": return .pink
        default: return .white.opacity(0.8)
        }
    }

    /// Bits nn::hid::NpadButton (dm_input.h) de un elemento o de
    /// un combinado («ZL+ZR», «−++», extra importado con esa
    /// etiqueta). Home/Capture no tienen bit: son del launcher,
    /// como en el original, y nunca llegan al juego.
    static func bits(id: String, etiqueta: String) -> UInt64 {
        switch id {
        case "A": return 1 << 0
        case "B": return 1 << 1
        case "X": return 1 << 2
        case "Y": return 1 << 3
        case "L3": return 1 << 4
        case "R3": return 1 << 5
        case "L": return 1 << 6
        case "R": return 1 << 7
        case "ZL": return 1 << 8
        case "ZR": return 1 << 9
        case "mas": return 1 << 10
        case "menos": return 1 << 11
        case "home", "capture", "stickL", "stickR", "cruceta": return 0
        default: return bitsCombinado(etiqueta)
        }
    }

    /// Bits de nombres de pulsación del `.pnc` («a», «zl»,
    /// «plus», «left»…): la reasignación de un botón y los
    /// pasos de macro pulsan por nombre, no por el id
    /// dibujado.
    static func bitsPulsaciones(_ nombres: [String]) -> UInt64 {
        var mascara: UInt64 = 0
        for nombre in nombres {
            switch nombre {
            case "a": mascara |= 1 << 0
            case "b": mascara |= 1 << 1
            case "x": mascara |= 1 << 2
            case "y": mascara |= 1 << 3
            case "l3": mascara |= 1 << 4
            case "r3": mascara |= 1 << 5
            case "l": mascara |= 1 << 6
            case "r": mascara |= 1 << 7
            case "zl": mascara |= 1 << 8
            case "zr": mascara |= 1 << 9
            case "plus": mascara |= 1 << 10
            case "minus": mascara |= 1 << 11
            case "left": mascara |= 1 << 12
            case "up": mascara |= 1 << 13
            case "right": mascara |= 1 << 14
            case "down": mascara |= 1 << 15
            default: break
            }
        }
        return mascara
    }

    /// Lo que un elemento pulsa de verdad: su reasignación
    /// del `.pnc` si la trae, si no su id/etiqueta.
    static func bits(_ elemento: ElementoTactil) -> UInt64 {
        if let pulsa = elemento.pulsa {
            return bitsPulsaciones(pulsa)
        }
        return bits(id: elemento.id, etiqueta: elemento.etiqueta)
    }

    /// Vivo en juego: pulsa algo o es de los que no
    /// pulsan por diseño (Inicio/Captura/sticks/cruceta).
    /// Un extra con etiqueta desconocida se dibujaba y
    /// robaba toques sin pulsar nada (r75). Una macro
    /// también lo mantiene vivo aunque su botón no pulse
    /// nada por sí mismo.
    // Sin bits por diseño, una vez
    // (r162-07.6): el array literal se
    // construía por elemento juzgado
    // (hasta 239) en cada render del
    // lienzo, la previa y el juego.
    private static let idsSinBits: Set<String> = [
        "home", "capture", "stickL", "stickR", "cruceta",
    ]

    static func vivo(_ elemento: ElementoTactil) -> Bool {
        idsSinBits.contains(elemento.id)
            || bits(elemento) != 0
            || !(elemento.macro ?? []).isEmpty
    }

    /// Recorte .whitespaces sobre un trozo, sin
    /// copiarlo (r165-07.8): trimmingCharacters
    /// copiaba el combinado y cada parte en cada
    /// bitsCombinado (lienzo, previa y juego por
    /// render). Mismos escalares recortados.
    private static func recorteBlancos(
        _ texto: Substring) -> Substring {
        let escalares = texto.unicodeScalars
        var inicio = escalares.startIndex
        while inicio < escalares.endIndex,
              CharacterSet.whitespaces
                  .contains(escalares[inicio]) {
            inicio = escalares.index(after: inicio)
        }
        var fin = escalares.endIndex
        while fin > inicio {
            let previo = escalares.index(before: fin)
            guard CharacterSet.whitespaces
                .contains(escalares[previo])
            else { break }
            fin = previo
        }
        return texto[inicio..<fin]
    }

    // Bits de combinado cacheados
    // (r173-07.3): vivo() los juzgaba por
    // elemento extra (hasta 239) en cada
    // render del lienzo, la previa y el
    // juego, y publicar() por combinado
    // pulsado en cada movimiento de dedo,
    // repartiendo y recortando la misma
    // etiqueta. Funcion pura; cache
    // acotada con cerrojo, solo etiquetas
    // cortas. Misma mascara.
    private static let cerrojoBitsCombinado = NSLock()
    nonisolated(unsafe) private static var
        cacheBitsCombinado: [String: UInt64] = [:]

    /// Presión de memoria (r249, 10-3): la caché de
    /// bits es pura y acotada (256 etiquetas cortas),
    /// pero era la única de controles que el aviso
    /// de iOS no soltaba; se rehace igual al publicar.
    static func soltarCachesPresion() {
        cerrojoBitsCombinado.lock()
        cacheBitsCombinado.removeAll()
        cerrojoBitsCombinado.unlock()
    }

    static func bitsCombinado(_ texto: String) -> UInt64 {
        // Tope por prefijo (r174-07.5): la
        // etiqueta se contaba entera por
        // elemento extra (hasta 239) en
        // cada render y por combinado en
        // cada movimiento de dedo solo
        // para mirar si cabía en la caché.
        guard texto.utf8.prefix(65).count <= 64 else {
            return bitsCombinadoSinCache(texto)
        }
        cerrojoBitsCombinado.lock()
        let guardado = cacheBitsCombinado[texto]
        cerrojoBitsCombinado.unlock()
        if let guardado { return guardado }
        let mascara = bitsCombinadoSinCache(texto)
        cerrojoBitsCombinado.lock()
        if cacheBitsCombinado.count < 256 {
            cacheBitsCombinado[texto] = mascara
        }
        cerrojoBitsCombinado.unlock()
        return mascara
    }

    private static func bitsCombinadoSinCache(
        _ texto: String) -> UInt64 {
        var mascara: UInt64 = 0
        // El «+» como botón solo se escribe «+» a secas o
        // pegado a otro separador («−++», «A++»): una parte
        // vacía suelta es una etiqueta vacía o un «A+»
        // truncado, y antes pulsaba + igualmente (un extra
        // importado sin pulsaciones pausaba el juego).
        let limpio = recorteBlancos(texto[...])
        // «+A» también es Plus+A: el «+» inicial pegado a
        // un nombre es el botón, no el separador (el
        // separador va entre nombres). Sin esto la
        // píldora importada pulsaba solo A. Sin contar
        // grafemas (r165-07.8): count recorría el
        // combinado entero para mirar si hay un segundo.
        if limpio == "+" || limpio.contains("++")
            || (limpio.hasPrefix("+")
                && !limpio.dropFirst().isEmpty) {
            mascara |= 1 << 10
        }
        for parte in texto.split(separator: "+",
                                 omittingEmptySubsequences: false) {
            // Sin uppercased si ya va en mayúsculas
            // ASCII (r165-07.8): recorte y mayúsculas
            // copiaban cada parte por render; en ASCII
            // sin a-z el uppercased es la propia parte
            // y fuera de ese caso manda el de siempre
            // (ſ, ß y los símbolos).
            let recortada = recorteBlancos(parte)
            let nombre: Substring =
                recortada.utf8.allSatisfy({
                    $0 < 128 && !($0 >= 97 && $0 <= 122)
                }) ? recortada
                : recortada.uppercased()[...]
            switch nombre {
            case "A": mascara |= 1 << 0
            case "B": mascara |= 1 << 1
            case "X": mascara |= 1 << 2
            case "Y": mascara |= 1 << 3
            case "L3": mascara |= 1 << 4
            case "R3": mascara |= 1 << 5
            case "L": mascara |= 1 << 6
            case "R": mascara |= 1 << 7
            case "ZL": mascara |= 1 << 8
            case "ZR": mascara |= 1 << 9
            case "PLUS": mascara |= 1 << 10
            case "−", "-", "MINUS": mascara |= 1 << 11
            case "LEFT", "←": mascara |= 1 << 12
            case "UP", "↑": mascara |= 1 << 13
            case "RIGHT", "→": mascara |= 1 << 14
            case "DOWN", "↓": mascara |= 1 << 15
            default: break
            }
        }
        return mascara
    }

    /// Combinados sin elemento propio (los añadidos en el editor):
    /// van en píldoras abajo en el centro, como en el lienzo. Los
    /// importados ya son elementos `extra` con su sitio y no se
    /// duplican.
    static func combinadosSinSitio(
        _ disposicion: DisposicionTactil) -> [String] {
        var salida: [String] = []
        recorrerCombinadosSinSitio(disposicion) {
            salida.append($0)
            return true
        }
        return salida
    }

    /// Los combinados sin sitio en orden,
    /// parando cuando el cuerpo dice que no
    /// (r172-07.7): combinadosQueCaben
    /// generaba y juzgaba con bitsCombinado
    /// todos los combinados (decenas en una
    /// disposicion importada) en cada render
    /// del lienzo, la previa y el juego,
    /// aunque la fila se llenara con los
    /// primeros. Mismo orden y mismos fuera;
    /// quien para no pide los siguientes.
    private static func recorrerCombinadosSinSitio(
        _ disposicion: DisposicionTactil,
        _ cuerpo: (String) -> Bool) {
        // Sin filter+map (r163-07.7): copiaban los
        // elementos extra y sus etiquetas en cada
        // llamada (lienzo, previa y juego por
        // render); el conjunto se llena en una
        // pasada y solo si hay combinados.
        var etiquetasExtra: Set<String> = []
        if !disposicion.botonesCombinados.isEmpty {
            for elemento in disposicion.elementos
            where elemento.id.hasPrefix("extra") {
                etiquetasExtra.insert(elemento.etiqueta)
            }
        }
        // Sin repetidos: una disposición importada con el
        // mismo combinado dos veces rompía la identidad
        // del ForEach (id: \.self) en lienzo, vista previa
        // y juego, y duplicaba su zona de toque (r33).
        // El decode ya deduplica; la importación en
        // memoria, no siempre.
        // Sin pulsación (« », «XYZ») no se dibuja ni
        // roba toques; sigue en el editor para quitarlo
        // (r75).
        // Filtro y dedup en una pasada (r165-07.9):
        // filter copiaba los que pasaban y
        // sinDuplicados los recorría otra vez,
        // juzgando bitsCombinado también en los
        // repetidos. Mismo orden y mismos fuera:
        // quien no pulsa no entra ni la primera vez
        // ni en sus repeticiones.
        var vistos: Set<String> = []
        vistos.reserveCapacity(
            disposicion.botonesCombinados.count)
        for texto in disposicion.botonesCombinados
        where !etiquetasExtra.contains(texto)
            && vistos.insert(texto).inserted
            && bitsCombinado(texto) != 0 {
            if !cuerpo(texto) { return }
        }
    }

    /// Ancho estimado de una píldora, el mismo al dibujar y
    /// al tocar: el texto se recorta a 16 caracteres en
    /// pantalla y la estimación sigue ese recorte.
    static func anchoPildora(_ texto: String) -> CGFloat {
        // Solo los 16 que mandan (r162-07.8):
        // count contaba los grafemas enteros
        // de cada combinado (hasta 64 bytes)
        // por píldora dibujada y tocada en
        // cada render. Mismo ancho.
        CGFloat(texto.prefix(16).count) * 8 + 26
    }

    /// Combinados que caben en la fila de abajo con ese
    /// ancho: con una disposición importada de decenas, la
    /// fila centrada salía por los dos lados, las píldoras
    /// visibles no coincidían con sus zonas de toque y la
    /// franja inferior robaba toques a la pantalla del
    /// juego. Los que no caben siguen en el editor, donde
    /// se pueden quitar; en juego entran los primeros que
    /// caben (al menos uno, centrado).
    static func combinadosQueCaben(
        _ disposicion: DisposicionTactil, ancho: CGFloat) -> [String] {
        var salida: [String] = []
        var ocupado: CGFloat = 0
        recorrerCombinadosSinSitio(disposicion) { texto in
            let suma = ocupado
                + (salida.isEmpty ? 0 : 6) + anchoPildora(texto)
            if suma > ancho - 8, !salida.isEmpty {
                return false
            }
            salida.append(texto)
            ocupado = suma
            return suma <= ancho - 8
        }
        return salida
    }
}

/// Puente con el front real (DmGamepad.m): la disposición manda
/// sobre el pad fijo del front y su entrada entra por su misma
/// fuente dm_input_set (ver dm_touch_ext_* en DmLayout.h).
enum PuenteTactil {
    /// La disposición guardada gobierna el mando en pantalla de
    /// este proceso (un juego por proceso): el pad fijo y el
    /// engranaje del front se esconden y los toques que ningún
    /// control toma van a la pantalla táctil del juego. Con
    /// «Mando en pantalla» apagado no se dibuja nada y todo toque
    /// es de la pantalla táctil, como el Off del original.
    static func gobernar() { dm_touch_ext_active(true) }
    static func soltar() { dm_touch_ext_set(0, 0, 0, 0, 0) }
}

/// Dibujo de un elemento, idéntico en vista previa y en juego.
struct ElementoTactilDibujo: View {
    let disposicion: DisposicionTactil
    let elemento: ElementoTactil
    let tamano: CGSize
    var opacidadJuego: Double? = nil
    var pulsado = false
    var eje: CGPoint = .zero        // stick: -1…1, y hacia arriba
    var centroExtra: CGPoint? = nil // stick flotante bajo el pulgar
    var crucetaBits: UInt64 = 0

    var body: some View {
        let lado = GeometriaTactil.lado(elemento,
                                        disposicion: disposicion,
                                        en: tamano)
        let centro = centroExtra ?? GeometriaTactil.centro(
            elemento, disposicion: disposicion, en: tamano,
            lado: lado)
        // La propia sustituye a la del juego y esta a la
        // de la disposición, como el original; antes la
        // del juego multiplicaba (r62/r63).
        let opacidad = elemento.opacidadPropia
            ?? opacidadJuego ?? disposicion.opacidadGlobal
        return contenido(lado: lado)
            .opacity(pulsado ? min(1, opacidad * 1.8 + 0.25) : opacidad)
            .position(centro)
    }

    @ViewBuilder private func contenido(lado: CGFloat) -> some View {
        if elemento.id.hasPrefix("stick") {
            ZStack {
                Circle().fill(Color.black.opacity(0.30))
                    .overlay(Circle().stroke(
                        GeometriaTactil.color(elemento), lineWidth: 1.5))
                Circle().fill(pulsado ? Color.white.opacity(0.75)
                              : Color.black.opacity(0.42))
                    .overlay(Circle().stroke(Color.white.opacity(0.8),
                                             lineWidth: 1.5))
                    .frame(width: lado * 0.46, height: lado * 0.46)
                    .offset(x: eje.x * lado * 0.27,
                            y: -eje.y * lado * 0.27)
                Text(elemento.id == "stickL" ? "L" : "R")
                    .font(.system(size: max(10, lado * 0.16),
                                  weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.85))
                    .offset(y: lado * 0.36)
            }
            .frame(width: lado, height: lado)
        } else if elemento.id == "cruceta" && disposicion.crucetaSeparada {
            ZStack {
                RoundedRectangle(cornerRadius: lado * 0.10)
                    .fill(Color.black.opacity(0.42))
                    .frame(width: lado, height: lado * 0.36)
                RoundedRectangle(cornerRadius: lado * 0.10)
                    .fill(Color.black.opacity(0.42))
                    .frame(width: lado * 0.36, height: lado)
                direccion("▲", bit: 1 << 13, dx: 0, dy: -lado * 0.32, lado: lado)
                direccion("▼", bit: 1 << 15, dx: 0, dy: lado * 0.32, lado: lado)
                direccion("◀", bit: 1 << 12, dx: -lado * 0.32, dy: 0, lado: lado)
                direccion("▶", bit: 1 << 14, dx: lado * 0.32, dy: 0, lado: lado)
            }
            .frame(width: lado, height: lado)
        } else {
            // Solo si pasa de tres (r173-07.5):
            // count contaba los grafemas de la
            // etiqueta entera por elemento y
            // render; el prefijo de cuatro
            // dice lo mismo.
            let fuente: Font = .system(
                size: max(10, lado * (elemento.etiqueta.prefix(4).count > 3
                                      ? 0.24 : 0.34)),
                weight: disposicion.skin == "Negrita" ? .heavy : .semibold)
            Text(elemento.etiqueta)
                .font(fuente)
                .foregroundStyle(pulsado ? Color.black : Color.white)
                .frame(width: lado, height: lado)
                .background(pulsado ? Color.white.opacity(0.75)
                            : Color.black.opacity(0.42), in: Circle())
                .overlay(Circle().stroke(
                    GeometriaTactil.color(elemento), lineWidth: 1.5))
        }
    }

    private func direccion(_ simbolo: String, bit: UInt64,
                           dx: CGFloat, dy: CGFloat,
                           lado: CGFloat) -> some View {
        Text(simbolo)
            .font(.system(size: max(10, lado * 0.20), weight: .bold))
            .foregroundStyle(crucetaBits & bit != 0
                             ? Color.yellow : Color.white.opacity(0.85))
            .offset(x: dx, y: dy)
    }
}

/// Vista previa no editable del mando, para el menú en el juego:
/// la misma disposición que se aplicará al jugar, sin fingir que
/// estos botones responden aquí.
struct MandoTactilVista: View {
    let disposicion: DisposicionTactil
    var opacidadJuego: Double? = nil

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // Como al jugar: el stick derecho en modo
                // cámara no se dibuja en su sitio; la
                // previa lo enseñaba quieto donde en el
                // juego no hay nada (r65).
                // Por índices (r163-07.6): filter
                // copiaba cada elemento dibujado en
                // cada render de la previa; mismo
                // orden, stick de cámara fuera igual.
                ForEach(disposicion.elementos.indices
                    .filter { indice in
                        let elemento =
                            disposicion.elementos[indice]
                        return elemento.visible
                            && GeometriaTactil.vivo(elemento)
                            && !(elemento.id == "stickR"
                                && disposicion
                                    .stickDerechoCamara)
                    }, id: \.self) { indice in
                    ElementoTactilDibujo(
                        disposicion: disposicion,
                        elemento: disposicion
                            .elementos[indice],
                        tamano: geo.size, opacidadJuego: opacidadJuego)
                }
                combinados(geo.size)
                if disposicion.botonMostrarOcultar {
                    Image(systemName: "eye")
                        .padding(8)
                        .background(Color.black.opacity(0.45), in: Circle())
                        .foregroundStyle(Color.white)
                        .position(x: geo.size.width / 2, y: 22)
                }
            }
        }
        // Sin fingir que responden, tampoco a
        // VoiceOver: cada etiqueta (A, L, ▲…) y el ojo
        // eran paradas sueltas en la vista previa (r96).
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func combinados(_ tamano: CGSize) -> some View {
        let lista = GeometriaTactil.combinadosQueCaben(
            disposicion, ancho: tamano.width)
        return HStack(spacing: 6) {
            ForEach(lista, id: \.self) { texto in
                // Ancho fijo el de anchoPildora: con el
                // ancho real del texto, los centros dibujados
                // no eran los centros de toque calculados.
                Text(textoSeguroAcotado(texto, maximo: 64)).font(.caption.bold())
                    .lineLimit(1)
                    .foregroundStyle(Color.white)
                    .frame(width: GeometriaTactil.anchoPildora(texto))
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.45), in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.8)))
            }
        }
        .opacity(opacidadJuego ?? disposicion.opacidadGlobal)
        .accessibilityHidden(true)
        .position(GeometriaTactil.centroPildoras(
            disposicion, en: tamano))
    }
}

/// El mando táctil real sobre el juego en marcha: la disposición
/// guardada (global o la de este juego) dibujada donde el editor
/// la dejó, y cada botón/stick/cruceta inyectando en el motor por
/// la fuente externa del front (dm_touch_ext_set → publish() →
/// dm_input_set, el mismo camino que el pad fijo de DmGamepad.m,
/// el teclado físico y el shake). Los toques que ningún control
/// toma caen a la vista del front y van a la pantalla táctil del
/// juego, como en el original. Con un mando físico conectado se
/// esconde entero (el Auto del original y lo que ya hacía el pad
/// fijo), y vuelve al desconectarlo.
/// Home abre el menú de sesión y Capture hace la captura limpia
/// del front: son del launcher y no llegan al juego, como en el
/// original. El stick derecho en modo cámara (swipe) no se dibuja
/// en su sitio, como en el original: deslizar en la mitad derecha
/// lo inclina por velocidad y vuelve al centro al parar.
struct MandoTactilEnJuegoView: View {
    let disposicion: DisposicionTactil
    let opacidadJuego: Double?
    let vibracionApp: Bool
    /// false con un menú/panel abierto o en pausa: se esconde y
    /// suelta todo, para que nada quede pulsado tras el menú.
    var activo = true
    var abrirSesion: () -> Void = {}
    @Environment(\.scenePhase) private var faseEscena

    @State private var cuentas: [String: Int] = [:]
    /// Comportamiento `.pnc` en curso: interruptores
    /// enclavados, botones en la fase baja de su turbo,
    /// bits que una macro está pulsando y generaciones
    /// por botón para cancelar turbo/macro al soltar
    /// todo (menú/pausa/escena/mando físico) sin que un
    /// temporizador viejo siga pulsando tras el menú.
    @State private var enclavados: Set<String> = []
    @State private var turboApagado: Set<String> = []
    @State private var turboEnCurso: Set<String> = []
    @State private var macroBits: [String: UInt64] = [:]
    @State private var macroEnCurso: Set<String> = []
    /// Macro ya secuenciada pero con el dedo aún puesto:
    /// su botón no pasa a pulsar lo suyo hasta levantarse.
    @State private var macroTerminada: Set<String> = []
    @State private var generaciones: [String: Int] = [:]
    @State private var ejeL: CGPoint = .zero
    @State private var ejeR: CGPoint = .zero
    @State private var crucetaBits: UInt64 = 0
    @State private var centrosFlotantes: [String: CGPoint] = [:]
    @State private var visible = true
    /// Ocultos por «Ocultar tras no tocar», no por el ojo:
    /// el siguiente toque solo los trae de vuelta y no va
    /// al juego (AutoHide.down del original). Ocultos a
    /// mano con el ojo, un toque en la pantalla sigue
    /// siendo del juego y solo el ojo los trae.
    @State private var ocultaPorTiempo = false
    @State private var mandoFisico = false
    @State private var generacionSuelta = 0
    @State private var ultimoToque = ProcessInfo.processInfo.systemUptime // r267 (01-1)
    /// Dedos que la vista de toques tiene agarrados, tal
    /// cual (AutoHide.down del original): un stick o la
    /// cámara swipe con el dedo puesto y el eje a cero
    /// —centrado o quieto— no salía en cuentas/eje/
    /// cruceta y el auto-ocultado escondía y soltaba
    /// bajo el dedo (r36/r37 nombrado).
    @State private var dedosPuestos = 0
    /// Línea de la píldora combinada dibujada
    /// (.caption.bold): 16 pt a tamaño por defecto,
    /// ScaledMetric la sigue con Dynamic Type (r104 10-14).
    @ScaledMetric(relativeTo: .caption)
    private var alturaLineaPildora: CGFloat = 16

    /// Mostrar del original (AutoHide.shown): Siempre
    /// aguanta con mando físico, Nunca no sale y
    /// Automático se esconde con él (r62).
    private var puedeMostrar: Bool {
        disposicion.mostrarMando != "Nunca"
            && (disposicion.mostrarMando == "Siempre"
                || !mandoFisico)
    }
    private var mostrado: Bool {
        activo && visible && puedeMostrar
    }
    /// Radio de toque de la píldora desde su altura
    /// dibujada (línea caption + padding vertical 6+6),
    /// no un 22 fijo: con Dynamic Type grande el dibujo
    /// crece y el toque también; con pequeña no invade
    /// las píldoras vecinas (r104 10-14).
    private var radioPildora: CGFloat {
        (alturaLineaPildora + 12) / 2
    }
    /// Puede llegar a mostrarse sin depender del poll:
    /// si es false (menú/pausa, Nunca, fuera de activa)
    /// el poll duerme largo; el .task(id:) lo relanza al
    /// cambiar esto, así que no retrasa la reaparición.
    /// Con mando físico en Automático sigue true: ese
    /// poll es el que detecta la desconexión (r104 10-13).
    private var puedeLlegarAMostrar: Bool {
        activo && disposicion.mostrarMando != "Nunca"
            && faseEscena == .active
    }
    /// r298 (10-1): con «Siempre» el mando fisico no
    /// esconde nada y sin auto-ocultado (0, el defecto)
    /// el poll de 500 ms no decide nada: despertaba
    /// toda la partida para releer el mando. Duerme
    /// largo como sin poder mostrar; el id relanza al
    /// cambiar de modo o de segundos.
    private var sondeoRapido: Bool {
        puedeLlegarAMostrar
            && (disposicion.mostrarMando != "Siempre"
                || disposicion.ocultarTrasSegundos > 0)
    }

    var body: some View {
        GeometryReader { geo in
            // Combinados una vez (r161-07.6):
            // dibujo y controles llamaban a
            // combinadosQueCaben por separado
            // en cada render del mando (conjunto
            // de extras y bits por combinado).
            let listaCombinados = mostrado
                ? GeometriaTactil.combinadosQueCaben(
                    disposicion, ancho: geo.size.width)
                : []
            // Vivos una vez (r162-07.7):
            // dibujo y controles filtraban los
            // elementos (hasta 239, con vivo()
            // por elemento) cada uno en cada
            // render del mando. El stick
            // derecho en cámara sigue en
            // controles y fuera del dibujo.
            let indicesVivos: [Int] = mostrado
                ? disposicion.elementos.indices.filter {
                    disposicion.elementos[$0].visible
                        && GeometriaTactil.vivo(
                            disposicion.elementos[$0])
                } : []
            // Sin compactMap (r165-07.1): copiaba cada
            // elemento dibujado (hasta 239) en cada
            // render del mando en juego; el ForEach va
            // por índices como la previa (r163-07.6) y
            // el stick de cámara sigue fuera.
            ZStack {
                if mostrado {
                    ForEach(indicesVivos, id: \.self) { indice in
                        let elemento =
                            disposicion.elementos[indice]
                        if !(elemento.id == "stickR"
                             && disposicion
                                 .stickDerechoCamara) {
                        ElementoTactilDibujo(
                            disposicion: disposicion, elemento: elemento,
                            tamano: geo.size, opacidadJuego: opacidadJuego,
                            pulsado: pulsado(elemento.id),
                            eje: elemento.id == "stickL" ? ejeL
                                : elemento.id == "stickR" ? ejeR : .zero,
                            centroExtra: centrosFlotantes[elemento.id],
                            crucetaBits: crucetaBits)
                        // Dibujo bajo la representable de
                        // toques: no es activable y VoiceOver
                        // lo recorría etiqueta a etiqueta
                        // sobre el juego (r96). El ojo sí es
                        // botón y va etiquetado aparte.
                        .accessibilityHidden(true)
                        }
                    }
                    combinados(geo.size,
                               lista: listaCombinados)
                    ToquesTactilesRepresentable(
                        generacionSuelta: generacionSuelta,
                        controles: controles(
                            geo.size,
                            combinados: listaCombinados,
                            indicesVivos: indicesVivos),
                        flotantes: disposicion.sticksNacenBajoPulgar,
                        camaraDerecha: disposicion.stickDerechoCamara,
                        sensibilidad: disposicion.sensibilidadDeslizar,
                        invertirDerecho: disposicion.invertirStickDerecho,
                        invertirDerechoX: disposicion.invertirStickDerechoX,
                        juntoBotones: disposicion.toqueJuntoBotones,
                        alPulsar: pulsar,
                        alEje: moverEje,
                        alCruceta: moverCruceta,
                        alAccion: accion,
                        alDedos: { dedosPuestos = $0 })
                }
                if activo && puedeMostrar && ocultaPorTiempo {
                    // Capa de despertar bajo el ojo: sin
                    // botón mostrar/ocultar también hay
                    // auto-ocultado (wouldShow del
                    // original incluye !button) y sin esta
                    // capa no había forma de traerlos de
                    // vuelta. El toque se consume, como el
                    // waking touch del original.
                    Color.clear
                        .contentShape(Rectangle())
                        // Cualquier toque abajo despierta
                        // (AutoHide.down), no solo el tap:
                        // empezar arrastrando sobre la
                        // pantalla dejaba los controles
                        // escondidos y el arrastre se lo
                        // comía esta capa sin traerlos
                        // (r37 nombrado). El toque se
                        // consume igual que el tap.
                        .gesture(DragGesture(minimumDistance: 0)
                            .onChanged { _ in despertar() }
                            .onEnded { _ in despertar() })
                        .accessibilityHidden(true)
                }
                if activo && puedeMostrar
                    && disposicion.botonMostrarOcultar {
                    Button {
                        visible.toggle()
                        ocultaPorTiempo = false
                        ultimoToque = ProcessInfo.processInfo.systemUptime // r267 (01-1)
                        if !visible { soltarTodo() }
                    } label: {
                        Image(systemName: visible ? "eye" : "eye.slash")
                            .padding(8)
                            .background(Color.black.opacity(0.45),
                                        in: Circle())
                            .foregroundStyle(Color.white)
                            // Objetivo táctil 44 pt (r86), círculo
                            // visual igual: fallar el ojo tocaba
                            // el mando táctil de debajo.
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(visible
                        ? "Ocultar controles táctiles"
                        : "Mostrar controles táctiles")
                    // En vertical la Dynamic Island tapa el
                    // centro superior: el botón baja tras ella.
                    .position(x: geo.size.width / 2,
                              y: 22 + AreaSeguraVentana.insets.top)
                }
            }
        }
        .onAppear {
            PuenteTactil.gobernar()
            publicar()
            // El reloj nace al crear la vista: si esta
            // tardaba en aparecer (menú, ventana), los
            // controles se auto-ocultaban nada más salir.
            ultimoToque = ProcessInfo.processInfo.systemUptime // r267 (01-1)
        }
        .onDisappear { soltarTodo() }
        .onChange(of: activo) { _, ahora in
            if !ahora { soltarTodo() }
            // El reloj de auto-ocultado no corre con un
            // menú/panel abierto ni en pausa: al volver
            // al juego los controles se escondían al
            // instante por el tiempo pasado en el menú.
            if ahora { ultimoToque = ProcessInfo.processInfo.systemUptime } // r267 (01-1)
        }
        .onChange(of: faseEscena) { _, nueva in
            // El reloj no corre en fondo: al volver,
            // el tiempo fuera contaba como sin tocar
            // y los controles se auto-ocultaban al
            // instante (como con el menú, r36).
            if nueva == .active {
                ultimoToque = ProcessInfo.processInfo.systemUptime // r267 (01-1)
            } else {
                // Botón/stick mantenido al salir: si el
                // touchesCancelled no llega (o el cero
                // del swipe queda suspendido con la
                // app), al volver seguía pulsado sin
                // dedo. Como con menú/pausa: soltar.
                soltarTodo()
            }
        }
        .onChange(of: disposicion) { _, _ in
            // Editar la disposición en el menú rápido manda ya:
            // lo pulsado se suelta y el dibujo sigue a la nueva.
            soltarTodo()
        }
        .task(id: sondeoRapido) {
            while !Task.isCancelled {
                let fisico = dm_touch_ext_pad_connected()
                if fisico != mandoFisico {
                    mandoFisico = fisico
                    // Al desconectar el mando físico el
                    // reloj seguía contando desde el
                    // último toque táctil: los controles
                    // reaparecían y se auto-ocultaban al
                    // instante (el menú sí reinicia, r36).
                    ultimoToque = ProcessInfo.processInfo.systemUptime // r267 (01-1)
                    if fisico { soltarTodo() }
                }
                // Independiente del botón mostrar/ocultar
                // (wouldShow: shown || !button) y nunca con
                // un dedo puesto (AutoHide.tick: down > 0
                // no oculta): antes, sin ojo no se
                // ocultaban nunca, y con ojo se ocultaban
                // y soltaban el botón/stick que se estaba
                // manteniendo quieto más de los segundos.
                let dedoPuesto = dedosPuestos > 0
                    || cuentas.values.contains { $0 > 0 }
                    || ejeL != .zero || ejeR != .zero
                    || crucetaBits != 0
                    || !enclavados.isEmpty
                    || !macroEnCurso.isEmpty
                if activo && visible && puedeMostrar
                    && !dedoPuesto
                    && disposicion.ocultarTrasSegundos > 0
                    && ProcessInfo.processInfo.systemUptime
                        - ultimoToque
                        > Double(disposicion.ocultarTrasSegundos) { // r267 (01-1)
                    visible = false
                    ocultaPorTiempo = true
                    soltarTodo()
                }
                // r104 (10-13): sin poder mostrar, dormir
                // largo (10 s) en vez de despertar 2/s; el
                // id de la task relanza el poll al volver
                // activo/Nunca/escena, sin esperar el resto.
                // r266 (01-4): sin tolerancia, el poll de
                // auto-ocultado despertaba exacto toda la
                // partida; el plazo se juzga en segundos
                // enteros y el id relanza al cambiar.
                try? await Task.sleep(
                    for: sondeoRapido
                        ? .milliseconds(500) : .seconds(10),
                    tolerance: sondeoRapido
                        ? .milliseconds(100) : .seconds(1))
            }
        }
    }

    private func pulsado(_ id: String) -> Bool {
        // Conjuntos vacios sin hash
        // (r173-07.10): se pregunta por
        // elemento vivo (hasta 239) en cada
        // render y lo normal es sin
        // enclavados ni macros. Mismo
        // veredicto.
        (cuentas[id] ?? 0) > 0
            || (!enclavados.isEmpty
                && enclavados.contains(id))
            || (!macroEnCurso.isEmpty
                && macroEnCurso.contains(id))
            || (id == "cruceta" && crucetaBits != 0)
            || (id == "stickL" && ejeL != .zero)
            || (id == "stickR" && ejeR != .zero)
    }

    private func combinados(
        _ tamano: CGSize,
        lista: [String]) -> some View {
        return HStack(spacing: 6) {
            ForEach(lista, id: \.self) { texto in
                let pulsado = (cuentas["combo:" + texto] ?? 0) > 0
                Text(textoSeguroAcotado(texto, maximo: 64)).font(.caption.bold())
                    .lineLimit(1)
                    .foregroundStyle(pulsado ? Color.black : Color.white)
                    .frame(width: GeometriaTactil.anchoPildora(texto))
                    .padding(.vertical, 6)
                    .background(pulsado ? Color.white.opacity(0.75)
                                : Color.black.opacity(0.45),
                                in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.8)))
            }
        }
        .opacity(opacidadJuego ?? disposicion.opacidadGlobal)
        .position(GeometriaTactil.centroPildoras(
            disposicion, en: tamano))
    }

    /// Controles con su geometría en puntos para la vista de
    /// toques: elementos visibles y combinados sin sitio (en la
    /// fila de píldoras de abajo, centrada como se dibuja).
    private func controles(
        _ tamano: CGSize,
        combinados: [String],
        indicesVivos: [Int]) -> [ControlTactilReal] {
        // Un map, no dos (r163-07.8): el primero
        // copiaba cada elemento vivo a un array
        // intermedio en cada render del mando.
        // Stick derecho visto en el map
        // (r164-07.10): lista.contains lo
        // buscaba otra vez por render del
        // mando en juego.
        var hayStickR = false
        let factor = GeometriaTactil.factorLado(
            disposicion, en: tamano)
        let ejes = GeometriaTactil.ejesCentro(
            disposicion, en: tamano)
        var lista: [ControlTactilReal] = indicesVivos
            .map { indice in
                let elemento = disposicion.elementos[indice]
                if elemento.id == "stickR" {
                    hayStickR = true
                }
                let lado = GeometriaTactil.lado(
                    elemento, disposicion: disposicion,
                    en: tamano, factor: factor)
                return ControlTactilReal(
                    id: elemento.id,
                    centro: GeometriaTactil.centro(
                        elemento, disposicion: disposicion,
                        en: tamano, lado: lado,
                        ejes: ejes),
                    radio: lado / 2,
                    tipo: elemento.id == "stickL" ? .stickL
                        : elemento.id == "stickR" ? .stickR
                        : elemento.id == "cruceta" ? .cruceta
                        : elemento.id == "home" || elemento.id == "capture"
                            ? .accion : .boton)
            }
        // Cámara sin stick derecho visible: el control tiene
        // que existir igual (deslizar en la mitad derecha),
        // aunque no se dibuje; antes apagar el stick en el
        // editor mataba el modo cámara en silencio.
        if disposicion.stickDerechoCamara,
           !hayStickR,
           let stickR = disposicion.elementos.first(where: {
               $0.id == "stickR"
           }) {
            let ladoStickR = GeometriaTactil.lado(
                stickR, disposicion: disposicion, en: tamano)
            lista.append(ControlTactilReal(
                id: "stickR",
                centro: GeometriaTactil.centro(
                    stickR, disposicion: disposicion,
                    en: tamano, lado: ladoStickR),
                radio: ladoStickR / 2,
                tipo: .stickR))
        }
        // Total al medir (r164-07.10): el
        // reduce recorría los anchos otra vez
        // y zip montaba las parejas por render.
        var totalAnchos: CGFloat = 0
        let anchos = combinados.map { texto in
            let ancho = GeometriaTactil.anchoPildora(texto)
            totalAnchos += ancho
            return ancho
        }
        let centroFila = GeometriaTactil.centroPildoras(
            disposicion, en: tamano)
        var x = centroFila.x
            - (totalAnchos + CGFloat(max(combinados.count - 1, 0)) * 6) / 2
        for indice in combinados.indices {
            let texto = combinados[indice]
            let ancho = anchos[indice]
            lista.append(ControlTactilReal(
                id: "combo:" + texto,
                centro: CGPoint(x: x + ancho / 2, y: centroFila.y),
                radio: radioPildora, tipo: .boton,
                // r105: elipse, no circulo de radio
                // radioPildora: con ancho hasta 154 pt
                // solo el centro (42 pt) era tocable y
                // los extremos dibujados estaban muertos.
                semiancho: ancho / 2))
            x += ancho + 6
        }
        return lista
    }

    // MARK: Entrada → motor

    private func publicar() {
        var mascara: UInt64 = crucetaBits
        for bits in macroBits.values { mascara |= bits }
        // Pulsado por dedo o enclavado por interruptor; en
        // la fase baja del turbo el botón no cuenta aunque
        // el dedo siga puesto (esa es la repetición). Una
        // macro no suma su propio botón: pulsa sus pasos.
        // Sin conjunto intermedio
        // (r162-07.10): publicar() corre en
        // cada movimiento de dedo/stick y
        // construía un Set con los activos
        // y su unión con los enclavados en
        // cada llamada. Sumar bits es
        // idempotente: un id en las dos
        // listas suma lo mismo dos veces.
        // Con muchos ids, una pasada
        // (r173-07.4): el indice de r172 se
        // reconstruia entero (hash de los
        // hasta 239 ids) en cada
        // publicar(), es decir en cada
        // movimiento de dedo/stick, para
        // buscar unas decenas. Se recogen
        // los activos (decenas) y los
        // elementos se recorren una vez;
        // el primero con cada id gana y se
        // retira, como first(where:), y
        // los combinados suman aparte como
        // antes. Con pocos ids manda la
        // busqueda lineal de siempre.
        // Conjuntos vacios sin hash: lo
        // normal es sin turbo ni macro.
        func excluido(_ id: String) -> Bool {
            (!turboApagado.isEmpty
                && turboApagado.contains(id))
                || (!macroEnCurso.isEmpty
                    && macroEnCurso.contains(id))
        }
        if cuentas.count + enclavados.count > 8 {
            var activos: Set<String> = []
            func recoge(_ id: String) {
                if excluido(id) { return }
                if id.hasPrefix("combo:") {
                    mascara |= GeometriaTactil
                        .bitsCombinado(String(
                            id.dropFirst(
                                "combo:".count)))
                } else {
                    activos.insert(id)
                }
            }
            for (id, cuenta) in cuentas
            where cuenta > 0 {
                recoge(id)
            }
            for id in enclavados { recoge(id) }
            for elemento in disposicion.elementos
            where !activos.isEmpty {
                if activos.remove(elemento.id) != nil {
                    mascara |= GeometriaTactil
                        .bits(elemento)
                }
            }
        } else {
            func suma(_ id: String) {
                if excluido(id) { return }
                if id.hasPrefix("combo:") {
                    mascara |= GeometriaTactil
                        .bitsCombinado(String(
                            id.dropFirst(
                                "combo:".count)))
                } else if let elemento = disposicion
                            .elementos.first(
                                where: { $0.id == id }) {
                    mascara |= GeometriaTactil
                        .bits(elemento)
                }
            }
            for (id, cuenta) in cuentas
            where cuenta > 0 {
                suma(id)
            }
            for id in enclavados { suma(id) }
        }
        // Eje finito y dentro de -1...1 antes de convertir:
        // un NaN (sensibilidad guardada rota) crasheaba en
        // Int32(NaN) al primer toque del stick.
        func ejeC(_ valor: CGFloat) -> Int32 {
            guard valor.isFinite else { return 0 }
            return Int32((min(max(valor, -1), 1) * 32767).rounded())
        }
        dm_touch_ext_set(
            mascara,
            ejeC(ejeL.x), ejeC(ejeL.y), ejeC(ejeR.x), ejeC(ejeR.y))
    }

    private func despertar() {
        visible = true
        ocultaPorTiempo = false
        ultimoToque = ProcessInfo.processInfo.systemUptime // r267 (01-1)
    }

    private func soltarTodo() {
        // La vista de toques olvida sus dueños: un dedo que
        // sigue puesto tras soltar (menú, ojo, mando físico,
        // disposición editada) no descuenta al levantarse
        // la pulsación siguiente del mismo botón.
        generacionSuelta += 1
        // La vista olvida a sus dueños con la generación
        // y vuelve a avisar de los dedos que siguen
        // puestos aunque ya no manden (olvidados):
        // cuentan para el auto-ocultado, como el dedo
        // físico del original, hasta levantarse. Si la
        // vista se va (menú, ojo, mando físico), la
        // cuenta queda a cero aquí.
        dedosPuestos = 0
        cuentas = [:]
        // Nada enclavado ni secuenciando tras soltar: las
        // generaciones se vacían y los temporizadores de
        // turbo/macro ya no casan al despertar.
        enclavados = []
        turboApagado = []
        turboEnCurso = []
        macroBits = [:]
        macroEnCurso = []
        macroTerminada = []
        generaciones = [:]
        ejeL = .zero
        ejeR = .zero
        crucetaBits = 0
        centrosFlotantes = [:]
        PuenteTactil.soltar()
    }

    private func pulsar(_ id: String, _ abajo: Bool) {
        ultimoToque = ProcessInfo.processInfo.systemUptime // r267 (01-1)
        let antes = cuentas[id] ?? 0
        let ahora = max(0, antes + (abajo ? 1 : -1))
        cuentas[id] = ahora
        let elemento = disposicion.elementos
            .first { $0.id == id }
        if abajo && antes == 0 {
            vibrar()
            if let elemento, let macro = elemento.macro,
               !macro.isEmpty {
                lanzarMacro(id, pasos: macro)
            } else if let elemento, elemento.interruptor {
                // Un toque enclava, el siguiente suelta;
                // con turbo, repite mientras esté enclavado.
                if enclavados.contains(id) {
                    enclavados.remove(id)
                    pararTurbo(id)
                } else {
                    enclavados.insert(id)
                    arrancarTurbo(id, elemento: elemento)
                }
            } else if let elemento {
                arrancarTurbo(id, elemento: elemento)
            }
        }
        if !abajo && ahora == 0 {
            if macroTerminada.contains(id) {
                macroTerminada.remove(id)
                macroEnCurso.remove(id)
            }
            if !enclavados.contains(id) {
                pararTurbo(id)
            }
        }
        publicar()
    }

    /// Turbo del `.pnc`: repite a `turbo` pulsaciones en
    /// `turboSegundos` mientras el dedo (o el enclavado)
    /// siga puesto, mitad encendido y mitad apagado.
    private func arrancarTurbo(_ id: String,
                               elemento: ElementoTactil) {
        guard elemento.turbo > 0 else { return }
        let frecuencia = Double(elemento.turbo)
            / Double(max(1, elemento.turboSegundos))
        guard frecuencia > 0 else { return }
        generaciones[id] = (generaciones[id] ?? 0) + 1
        turboApagado.remove(id)
        turboEnCurso.insert(id)
        programarTurbo(id, generacion: generaciones[id] ?? 0,
                       epoch: generacionSuelta,
                       mitad: 0.5 / frecuencia,
                       vence: DispatchTime.now()
                           + 0.5 / frecuencia)
    }

    private func programarTurbo(_ id: String, generacion: Int,
                                epoch: Int, mitad: Double,
                                vence: DispatchTime) {
        // r103: vencimiento absoluto acumulado; la carga del
        // hilo principal no se suma en cada mitad.
        DispatchQueue.main.asyncAfter(deadline: vence) {
            guard self.generaciones[id] == generacion,
                  self.generacionSuelta == epoch,
                  (self.cuentas[id] ?? 0) > 0
                    || self.enclavados.contains(id)
            else { return }
            if self.turboApagado.contains(id) {
                self.turboApagado.remove(id)
            } else {
                self.turboApagado.insert(id)
            }
            self.publicar()
            var siguiente = vence + mitad
            if siguiente < DispatchTime.now() {
                siguiente = DispatchTime.now() + mitad
            }
            self.programarTurbo(id, generacion: generacion,
                                epoch: epoch, mitad: mitad,
                                vence: siguiente)
        }
    }

    private func pararTurbo(_ id: String) {
        // Solo si había turbo: incrementar la generación
        // de un botón con macro al levantar el dedo
        // cancelaba su secuencia, que debe seguir.
        guard turboEnCurso.remove(id) != nil else { return }
        generaciones[id] = (generaciones[id] ?? 0) + 1
        turboApagado.remove(id)
    }

    /// Macro del `.pnc`: cada paso pulsa sus botones
    /// `mantiene` ms y espera `pausa` ms tras soltarlos.
    /// Soltar el dedo no la corta; soltar todo sí (la
    /// generación deja de casar). Sin re-disparo mientras
    /// secuencia, para no solapar dos macros del botón.
    private func lanzarMacro(_ id: String,
                             pasos: [PasoMacroTactil]) {
        guard !macroEnCurso.contains(id) else { return }
        macroEnCurso.insert(id)
        macroTerminada.remove(id)
        generaciones[id] = (generaciones[id] ?? 0) + 1
        pasoMacro(id, pasos: pasos, indice: 0,
                  generacion: generaciones[id] ?? 0,
                  epoch: generacionSuelta)
    }

    private func pasoMacro(_ id: String,
                           pasos: [PasoMacroTactil],
                           indice: Int, generacion: Int,
                           epoch: Int) {
        guard generaciones[id] == generacion,
              generacionSuelta == epoch else { return }
        guard indice < pasos.count else {
            macroBits[id] = nil
            macroTerminada.insert(id)
            if (cuentas[id] ?? 0) == 0 {
                macroTerminada.remove(id)
                macroEnCurso.remove(id)
            }
            publicar()
            return
        }
        let paso = pasos[indice]
        macroBits[id] = GeometriaTactil.bitsPulsaciones(paso.pulsa)
        publicar()
        DispatchQueue.main.asyncAfter(
            deadline: .now()
                + Double(paso.mantiene) / 1000) {
            guard self.generaciones[id] == generacion,
                  self.generacionSuelta == epoch else { return }
            self.macroBits[id] = 0
            self.publicar()
            // r103: tras el último paso no hay pausa.
            let pausa = indice + 1 < pasos.count
                ? Double(paso.pausa) / 1000 : 0
            DispatchQueue.main.asyncAfter(
                deadline: .now() + pausa) {
                self.pasoMacro(id, pasos: pasos,
                               indice: indice + 1,
                               generacion: generacion,
                               epoch: epoch)
            }
        }
    }

    private func moverEje(_ id: String, _ eje: CGPoint,
                          _ centroFlotante: CGPoint?) {
        ultimoToque = ProcessInfo.processInfo.systemUptime // r267 (01-1)
        if id == "stickL" { ejeL = eje } else { ejeR = eje }
        if let centroFlotante {
            centrosFlotantes[id] = centroFlotante
        } else {
            centrosFlotantes[id] = nil
        }
        publicar()
    }

    private func moverCruceta(_ bits: UInt64) {
        ultimoToque = ProcessInfo.processInfo.systemUptime // r267 (01-1)
        if bits != 0 && crucetaBits == 0 { vibrar() }
        crucetaBits = bits
        publicar()
    }

    private func accion(_ id: String) {
        ultimoToque = ProcessInfo.processInfo.systemUptime // r267 (01-1)
        vibrar()
        if id == "home" {
            soltarTodo()
            abrirSesion()
        } else if id == "capture" {
            front_screenshot_take()
        }
    }

    private func vibrar() {
        guard disposicion.vibracion, vibracionApp else { return }
        TactoVibracion.tocar(disposicion)
    }
}

/// Un control con su sitio en puntos, para la vista de toques.
struct ControlTactilReal: Equatable {
    enum Tipo { case boton, stickL, stickR, cruceta, accion }
    let id: String
    let centro: CGPoint
    let radio: CGFloat
    let tipo: Tipo
    /// Semiancho horizontal si difiere del radio
    /// (pildora combinada: elipse ancho x alto).
    var semiancho: CGFloat? = nil
}

/// Vista UIKit multitáctil del mando real. SwiftUI no garantiza
/// dos pulgares a la vez sobre gestos hermanos; esta vista sí:
/// cada toque tiene su control dueño hasta que se levanta, como
/// TouchControls del original y DmGamepad.m. Su hitTest solo
/// reclama toques sobre un control (grab del original: botón
/// 1,5 radios, cruceta 1,3, stick 1,4; el más cercano en radios
/// gana), la zona flotante de un stick (2,5 radios) o la mitad
/// derecha en modo cámara; el resto cae a la vista del front y
/// va a la pantalla táctil del juego.
private struct ToquesTactilesRepresentable: UIViewRepresentable {
    let generacionSuelta: Int
    let controles: [ControlTactilReal]
    let flotantes: Bool
    let camaraDerecha: Bool
    let sensibilidad: Double
    let invertirDerecho: Bool
    let invertirDerechoX: Bool
    let juntoBotones: Bool
    let alPulsar: (String, Bool) -> Void
    let alEje: (String, CGPoint, CGPoint?) -> Void
    let alCruceta: (UInt64) -> Void
    let alAccion: (String) -> Void
    let alDedos: (Int) -> Void

    func makeUIView(context: Context) -> VistaToquesTactiles {
        let vista = VistaToquesTactiles()
        aplicar(vista)
        return vista
    }

    func updateUIView(_ vista: VistaToquesTactiles, context: Context) {
        aplicar(vista)
    }

    private func aplicar(_ vista: VistaToquesTactiles) {
        if vista.generacionAplicada != generacionSuelta {
            vista.generacionAplicada = generacionSuelta
            vista.olvidarDuenos()
        }
        vista.controles = controles
        vista.flotantes = flotantes
        vista.camaraDerecha = camaraDerecha
        vista.sensibilidad = sensibilidad
        vista.invertirDerecho = invertirDerecho
        vista.invertirDerechoX = invertirDerechoX
        vista.juntoBotones = juntoBotones
        vista.alPulsar = alPulsar
        vista.alEje = alEje
        vista.alCruceta = alCruceta
        vista.alAccion = alAccion
        vista.alDedos = alDedos
    }
}

private final class VistaToquesTactiles: UIView {
    var controles: [ControlTactilReal] = []
    var flotantes = false
    var camaraDerecha = false
    var sensibilidad: Double = 1
    var invertirDerecho = false
    var invertirDerechoX = false
    var juntoBotones = true
    var alPulsar: (String, Bool) -> Void = { _, _ in }
    var alEje: (String, CGPoint, CGPoint?) -> Void = { _, _, _ in }
    var alCruceta: (UInt64) -> Void = { _ in }
    var alAccion: (String) -> Void = { _ in }
    var alDedos: (Int) -> Void = { _ in }

    var generacionAplicada = 0
    private var duenos: [ObjectIdentifier: (id: String,
                                            tipo: ControlTactilReal.Tipo)] = [:]
    /// Dedos olvidados por soltarTodo que siguen
    /// puestos: ya no mandan, pero cuentan como dedo
    /// para el auto-ocultado hasta levantarse (antes
    /// la cuenta caía a cero y los controles se
    /// escondían bajo un dedo quieto, r39 nombrado).
    private var olvidados: Set<ObjectIdentifier> = []
    private var inicios: [ObjectIdentifier: CGPoint] = [:]
    /// Cuándo bajó cada dedo: el toque corto sobre un
    /// stick flotante se distingue del arrastre por
    /// duración y desplazamiento al levantarse.
    private var iniciosFecha: [ObjectIdentifier: Double] = [:] // r267 (01-2)
    private var ultimoSwipe: [ObjectIdentifier: (CGPoint, Double)] = [:] // r267 (01-2)
    private var generacionSwipe: [ObjectIdentifier: Int] = [:]
    /// Monótona de la vista, no por dedo: al soltar se
    /// borra la entrada del dedo y un UITouch nuevo
    /// puede reusar el mismo ObjectIdentifier; con la
    /// cuenta por dedo el cero tardío de antes (60 ms,
    /// o suspendido con la app) casaba con la
    /// generación 1 del dedo nuevo y le centraba el
    /// eje en pleno arrastre.
    private var generacionSwipeGlobal = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        multipleTouchEnabled = true
        backgroundColor = .clear
        isOpaque = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("sin storyboard") }

    func olvidarDuenos() {
        olvidados.formUnion(duenos.keys)
        duenos = [:]
        inicios = [:]
        iniciosFecha = [:]
        ultimoSwipe = [:]
        generacionSwipe = [:]
        // Avisar fuera del update de SwiftUI (esto
        // corre en updateUIView y mutar el @State
        // ahí se pierde o avisa): la cuenta se
        // recalcula al entregar, así un dedo que se
        // levanta o baja entre tanto no la deja mal.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.alDedos(self.duenos.count
                         + self.olvidados.count)
        }
    }

    private func control(_ id: String) -> ControlTactilReal? {
        controles.first { $0.id == id }
    }

    private func ocupado(_ id: String) -> Bool {
        duenos.values.contains { $0.id == id }
    }

    /// El control que toma un toque en `p`, o nil si es de la
    /// pantalla táctil del juego. Primero el hit del original;
    /// después la zona flotante / la mitad de cámara, solo si
    /// ningún control lo tomó (StickFloat.pick del original).
    private func controlEn(_ p: CGPoint) -> ControlTactilReal? {
        var mejor: ControlTactilReal?
        var mejorDistancia: CGFloat = .greatestFiniteMagnitude
        var ocupadaDistancia: CGFloat =
            .greatestFiniteMagnitude
        for control in controles {
            let grab: CGFloat = control.tipo == .cruceta ? 1.3
                : control.tipo == .stickL || control.tipo == .stickR
                    ? 1.4 : 1.5
            // Elipse: x se normaliza por el semiancho
            // (pildora) e y por el radio; en circulos
            // semiancho == radio y no cambia nada.
            let distancia = hypot(
                (p.x - control.centro.x)
                    / max(control.semiancho ?? control.radio, 1),
                (p.y - control.centro.y)
                    / max(control.radio, 1))
            if (control.tipo == .stickL || control.tipo == .stickR
                || control.tipo == .cruceta) && ocupado(control.id) {
                // r251 (10-2): sobre un stick/cruceta
                // ocupado el dedo se consume (r239),
                // pero controlEn lo saltaba y caia al
                // boton lejano en grab, al otro stick
                // flotante o a la camara: la palma
                // sobre un stick agarraba el otro.
                // Solo un control mas cercano que el
                // ocupado manda.
                if distancia <= grab {
                    ocupadaDistancia = min(
                        ocupadaDistancia, distancia)
                }
                continue
            }
            if distancia <= grab && distancia < mejorDistancia {
                mejor = control
                mejorDistancia = distancia
            }
        }
        if let mejor, mejorDistancia < ocupadaDistancia {
            return mejor
        }
        if ocupadaDistancia != .greatestFiniteMagnitude {
            return nil
        }
        if let mejor { return mejor }
        if flotantes {
            // r106: el mas cercano, no el primero de la lista:
            // con los sticks cerca (disposicion propia) un
            // toque en la zona de ambos iba al primero aunque
            // el otro estuviera bajo el dedo.
            var mejorFlotante: ControlTactilReal?
            var mejorFlotanteDistancia: CGFloat =
                .greatestFiniteMagnitude
            for control in controles
            where (control.tipo == .stickL || control.tipo == .stickR)
                && !ocupado(control.id)
                && !(control.tipo == .stickR && camaraDerecha) {
                let distancia = hypot(p.x - control.centro.x,
                                      p.y - control.centro.y)
                    / max(control.radio, 1)
                if distancia <= 2.5
                    && distancia < mejorFlotanteDistancia {
                    mejorFlotante = control
                    mejorFlotanteDistancia = distancia
                }
            }
            if let mejorFlotante { return mejorFlotante }
        }
        if camaraDerecha, let derecho = control("stickR"),
           !ocupado(derecho.id), p.x >= bounds.width / 2 {
            return derecho
        }
        return nil
    }

    /// ¿El punto cae sobre un stick/cruceta ya ocupado
    /// por otro dedo? controlEn lo salta (un dueño por
    /// stick/cruceta), pero el toque es sobre el mando
    /// dibujado: sin reclamarlo aquí, hitTest lo dejaba
    /// caer a la pantalla táctil del juego y el segundo
    /// dedo (o la palma) sobre el stick tocaba el juego
    /// (r239 10-2). Misma elipse/grab que controlEn.
    private func sobreOcupado(_ p: CGPoint) -> Bool {
        for control in controles
        where (control.tipo == .stickL
               || control.tipo == .stickR
               || control.tipo == .cruceta)
            && ocupado(control.id) {
            let grab: CGFloat = control.tipo == .cruceta
                ? 1.3 : 1.4
            let distancia = hypot(
                (p.x - control.centro.x)
                    / max(control.semiancho
                          ?? control.radio, 1),
                (p.y - control.centro.y)
                    / max(control.radio, 1))
            if distancia <= grab { return true }
        }
        return false
    }

    override func hitTest(_ point: CGPoint,
                          with event: UIEvent?) -> UIView? {
        // Touch beside apagado: el toque sin control
        // se consume aquí y no va a la pantalla del
        // juego (dropped del original, r61). Sobre un
        // stick/cruceta ocupado también se consume
        // (r239 10-2), aunque no tome dueño.
        controlEn(point) != nil || sobreOcupado(point)
            || !juntoBotones ? self : nil
    }

    override func touchesBegan(_ touches: Set<UITouch>,
                               with event: UIEvent?) {
        // r248 (10-5): Set<UITouch> no tiene orden; dos
        // dedos en el mismo evento sobre el mismo
        // stick/cruceta/acción dejaban el dueño (y el
        // eje/bits de su posición) al orden del hash.
        // Por posición (x, luego y) el dueño es fijo;
        // con un dedo o controles distintos no cambia
        // el estado final.
        let ordenados = touches.sorted(by: {
            let a = $0.location(in: self)
            let b = $1.location(in: self)
            return a.x != b.x ? a.x < b.x : a.y < b.y
        })
        for (posicion, toque) in ordenados.enumerated() {
            let p = toque.location(in: self)
            guard let control = controlEn(p) else {
                // Sin dueño pero reclamado por hitTest
                // (touch beside apagado o stick/cruceta
                // ocupado, r239 10-2): cuenta como dedo
                // puesto hasta levantarse y no descuenta
                // ninguna pulsación al salir.
                olvidados.insert(ObjectIdentifier(toque))
                continue
            }
            let clave = ObjectIdentifier(toque)
            olvidados.remove(clave)
            // Acción ya con un dedo encima: el segundo
            // no re-dispara home/capture (r239 10-3);
            // queda de dueño y al levantarse no hace
            // nada, como el primero al salir.
            let accionYaPuesta = control.tipo == .accion
                && ocupado(control.id)
            duenos[clave] = (control.id, control.tipo)
            inicios[clave] = p
            iniciosFecha[clave] = ProcessInfo.processInfo.systemUptime // r267 (01-2)
            switch control.tipo {
            case .boton:
                alPulsar(control.id, true)
            case .accion:
                if !accionYaPuesta {
                    alAccion(control.id)
                    if control.id == "home" {
                        // r251 (10-1): home suelta todo
                        // (soltarTodo) a mitad del lote:
                        // un dedo posterior del mismo
                        // evento pulsaba tras la suelta
                        // y al levantarse ya era olvidado,
                        // sin descuento: boton/eje/cruceta
                        // quedaban puestos sin dedo. El
                        // resto del lote cuenta como dedo
                        // olvidado y no manda.
                        for resto in ordenados
                            .dropFirst(posicion + 1) {
                            olvidados.insert(
                                ObjectIdentifier(resto))
                        }
                        alDedos(duenos.count
                                + olvidados.count)
                        return
                    }
                }
            case .cruceta:
                alCruceta(bitsCruceta(control, en: p))
            case .stickL, .stickR:
                ultimoSwipe[clave] = (p, ProcessInfo.processInfo.systemUptime) // r267 (01-2)
                moverStick(control, clave: clave, en: p)
            }
        }
        alDedos(duenos.count + olvidados.count)
    }

    override func touchesMoved(_ touches: Set<UITouch>,
                               with event: UIEvent?) {
        // r251 (10-3): como touchesBegan (r248), por
        // posicion: dos dedos cruzandose entre botones
        // de la cara en el mismo evento transferian en
        // orden de hash y el re-disparo (macro/
        // interruptor/turbo) caia en un boton u otro.
        for toque in touches.sorted(by: {
            let a = $0.location(in: self)
            let b = $1.location(in: self)
            return a.x != b.x ? a.x < b.x : a.y < b.y
        }) {
            let clave = ObjectIdentifier(toque)
            guard let dueno = duenos[clave] else { continue }
            let p = toque.location(in: self)
            // Deslizar entre botones de la cara sin
            // levantar cambia de botón, como el diamante
            // del front: se reevalúa el control bajo el
            // dedo y el dueño se transfiere con las
            // cuentas (soltar el anterior, pulsar el
            // nuevo); fuera de la cara no pulsa nada y
            // volver a entrar vuelve a pulsar. El resto
            // de botones queda bloqueado al bajar.
            if dueno.tipo == .boton,
               ["A", "B", "X", "Y"].contains(dueno.id)
                || dueno.id.isEmpty {
                // r106: destino solo entre botones de la cara
                // (grab 1,5 como en controlEn), no el control
                // global mas cercano: un stick/cruceta cercano
                // en distancia normalizada soltaba el boton
                // con el dedo aun sobre el.
                var destino: ControlTactilReal?
                var destinoDistancia: CGFloat =
                    .greatestFiniteMagnitude
                for control in controles
                where control.tipo == .boton
                    && ["A", "B", "X", "Y"].contains(control.id) {
                    let distancia = hypot(
                        (p.x - control.centro.x)
                            / max(control.semiancho
                                  ?? control.radio, 1),
                        (p.y - control.centro.y)
                            / max(control.radio, 1))
                    if distancia <= 1.5
                        && distancia < destinoDistancia {
                        destino = control
                        destinoDistancia = distancia
                    }
                }
                if (destino?.id ?? "") != dueno.id {
                    if !dueno.id.isEmpty {
                        alPulsar(dueno.id, false)
                    }
                    duenos[clave] = (destino?.id ?? "", .boton)
                    if let destino {
                        alPulsar(destino.id, true)
                    }
                }
                continue
            }
            guard let control = control(dueno.id) else { continue }
            switch control.tipo {
            case .cruceta:
                alCruceta(bitsCruceta(control, en: p))
            case .stickL, .stickR:
                moverStick(control, clave: clave, en: p)
            case .boton, .accion:
                break   // bloqueado al bajar, como las teclas del front
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>,
                               with event: UIEvent?) {
        soltar(touches, esFin: true)
    }

    override func touchesCancelled(_ touches: Set<UITouch>,
                                   with event: UIEvent?) {
        soltar(touches, esFin: false)
    }

    private func soltar(_ touches: Set<UITouch>, esFin: Bool) {
        // r251 (10-3): orden fijo tambien al soltar:
        // dos toques cortos L/R devueltos a la pantalla
        // del juego llegaban en orden de hash.
        for toque in touches.sorted(by: {
            let a = $0.location(in: self)
            let b = $1.location(in: self)
            return a.x != b.x ? a.x < b.x : a.y < b.y
        }) {
            let clave = ObjectIdentifier(toque)
            // Dedo olvidado que se levanta: solo deja
            // de contar, no descuenta ninguna
            // pulsación (ya se soltó todo al olvidar).
            if olvidados.remove(clave) != nil { continue }
            // El tipo guardado al bajar: si el control ya no
            // está en la lista (disposición editada con el
            // dedo puesto), soltar sigue avisando y nada
            // queda pulsado.
            guard let dueno = duenos.removeValue(forKey: clave)
            else { continue }
            let inicio = inicios.removeValue(forKey: clave)
            let inicioFecha = iniciosFecha.removeValue(
                forKey: clave)
            ultimoSwipe[clave] = nil
            // Fuera la generación: el aviso tardío del
            // swipe ya no casa (nil != generación) y
            // el diccionario no guarda una entrada por
            // cada dedo de la sesión.
            generacionSwipe[clave] = nil
            switch dueno.tipo {
            case .boton:
                // Vacío: dedo de la cara fuera de los
                // botones al levantarse, ya soltó al salir.
                if !dueno.id.isEmpty {
                    alPulsar(dueno.id, false)
                }
            case .cruceta:
                alCruceta(0)
            case .stickL, .stickR:
                alEje(dueno.id, .zero, nil)
                // Toque corto sobre un stick flotante:
                // no era un arrastre, era un toque de la
                // pantalla táctil del juego y se le
                // devuelve por la misma vía que los
                // toques no reclamados (el front mapea
                // el punto a su viewport). Con «toque
                // junto a botones» apagado se consume,
                // como el resto de toques sin control.
                if esFin, flotantes, juntoBotones,
                   !(dueno.tipo == .stickR && camaraDerecha),
                   let inicio, let inicioFecha,
                   ProcessInfo.processInfo.systemUptime - inicioFecha <= 0.25, // r267 (01-2)
                   bounds.width > 0, bounds.height > 0 {
                    let p = toque.location(in: self)
                    if hypot(p.x - inicio.x,
                             p.y - inicio.y) <= 10 {
                        // r103: coordenadas de ventana, no
                        // fracción del overlay.
                        let v = convert(p, to: nil)
                        dm_touch_ext_tap(Double(v.x),
                                         Double(v.y))
                    }
                }
            case .accion:
                break
            }
        }
        alDedos(duenos.count + olvidados.count)
    }

    /// Cruceta de 8 vías (diagonales = dos bits), centro muerto
    /// de 0,25 radios: la misma regla que DmGamepad.m.
    private func bitsCruceta(_ control: ControlTactilReal,
                             en p: CGPoint) -> UInt64 {
        let dx = p.x - control.centro.x
        let dy = p.y - control.centro.y
        // r264 (10-2): radio no finito o no positivo
        // dejaba pasar el centro muerto (hypot < NaN
        // es falso) y atan2(0, 0) = 0 pulsaba derecha
        // con el dedo en el centro.
        let distancia = hypot(dx, dy)
        guard control.radio.isFinite, control.radio > 0,
              distancia.isFinite,
              distancia >= control.radio * 0.25
        else { return 0 }
        let angulo = atan2(-dy, dx) * 180 / .pi
        var bits: UInt64 = 0
        if angulo > -67.5 && angulo < 67.5 { bits |= 1 << 14 }
        if angulo > 22.5 && angulo < 157.5 { bits |= 1 << 13 }
        if angulo > 112.5 || angulo < -112.5 { bits |= 1 << 12 }
        if angulo < -22.5 && angulo > -157.5 { bits |= 1 << 15 }
        return bits
    }

    private func moverStick(_ control: ControlTactilReal,
                            clave: ObjectIdentifier, en p: CGPoint) {
        if control.tipo == .stickR && camaraDerecha {
            moverSwipe(control, clave: clave, en: p)
            return
        }
        let inicio = inicios[clave] ?? control.centro
        let centro = flotantes ? inicio : control.centro
        var eje = ejeDesde(dx: p.x - centro.x, dy: p.y - centro.y,
                           radio: control.radio)
        if control.tipo == .stickR && invertirDerecho { eje.y = -eje.y }
        if control.tipo == .stickR && invertirDerechoX { eje.x = -eje.x }
        alEje(control.id, eje, flotantes ? centro : nil)
    }

    /// Inclinación desde el centro: zona muerta 0,1 radios y
    /// tope a 0,8 radios, como el stick del front. y hacia
    /// arriba, como lo espera el motor.
    private func ejeDesde(dx: CGFloat, dy: CGFloat,
                          radio: CGFloat) -> CGPoint {
        let distancia = hypot(dx, dy)
        let muerta = radio * 0.1
        // r252 (10-2): dx/dy o radio no finitos daban
        // eje NaN (inf/inf al normalizar): ejeC lo
        // publicaba a cero, pero el knob dibujaba un
        // offset NaN y ejeL != .zero contaba como
        // inclinado. Como knobOffset del front
        // (r190-01.1): sin geometria finita, a cero.
        guard distancia.isFinite, radio.isFinite,
              distancia > muerta, radio > 0 else { return .zero }
        let magnitud = min((distancia - muerta) / (radio * 0.8 - muerta), 1)
        return CGPoint(x: dx / distancia * magnitud,
                       y: -dy / distancia * magnitud)
    }

    /// Modo cámara (swipe del original, StickFloat.swipe): el
    /// stick sigue la velocidad del dedo, no su sitio, y vuelve
    /// al centro tras 60 ms sin moverse.
    private func moverSwipe(_ control: ControlTactilReal,
                            clave: ObjectIdentifier, en p: CGPoint) {
        let ahora = ProcessInfo.processInfo.systemUptime // r267 (01-2)
        let (antes, fechaAntes) = ultimoSwipe[clave] ?? (p, ahora)
        ultimoSwipe[clave] = (p, ahora)
        let ms = min(max((ahora - fechaAntes) * 1000, 4), 60)
        let k = CGFloat(sensibilidad) * (1000.0 / 60.0)
            / (CGFloat(ms) * 0.15 * max(control.radio, 1))
        var eje = CGPoint(x: (p.x - antes.x) * k,
                          y: -(p.y - antes.y) * k)
        // r264 (10-1): sensibilidad o radio no finitos
        // daban eje NaN en swipe (magnitud NaN no pasa
        // de 1 y no se normaliza): ejeC lo publicaba a
        // cero, pero el knob y ejeR != .zero lo
        // contaban inclinado, como ejeDesde (r252).
        if !eje.x.isFinite || !eje.y.isFinite {
            eje = .zero
        }
        let magnitud = hypot(eje.x, eje.y)
        if magnitud > 1 {
            eje.x /= magnitud
            eje.y /= magnitud
        }
        if invertirDerecho { eje.y = -eje.y }
        if invertirDerechoX { eje.x = -eje.x }
        alEje(control.id, eje, nil)
        generacionSwipeGlobal += 1
        let generacion = generacionSwipeGlobal
        generacionSwipe[clave] = generacion
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            [weak self] in
            guard let self, self.generacionSwipe[clave] == generacion,
                  self.duenos[clave]?.id == control.id else { return }
            self.alEje(control.id, .zero, nil)
        }
    }
}

// Símbolos del front enlazado (DmGamepad.m / front_ios.m), fuera
// de la cabecera puente como los de PuenteMotor.swift.
@_silgen_name("dm_touch_ext_active")
private func dm_touch_ext_active(_ activo: Bool)
@_silgen_name("dm_touch_ext_set")
private func dm_touch_ext_set(_ botones: UInt64, _ lx: Int32,
                              _ ly: Int32, _ rx: Int32, _ ry: Int32)
@_silgen_name("dm_touch_ext_pad_connected")
private func dm_touch_ext_pad_connected() -> Bool
@_silgen_name("dm_touch_ext_tap")
private func dm_touch_ext_tap(_ x: Double, _ y: Double)
@_silgen_name("dm_pad_map_set")
private func dm_pad_map_set(_ spec: UnsafePointer<CChar>?)   // r264 (01-3): DmLayout.h lo declara _Nullable (NULL = mapa por defecto)
@_silgen_name("front_screenshot_take")
private func front_screenshot_take()
